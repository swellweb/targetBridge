/* decoder.c — FFmpeg HEVC hardware decoder.
 *
 * Strategy: VideoToolbox HW decode → av_hwframe_transfer_data → NV12 in CPU
 * memory → upload to SDL texture (Metal renderer). Single GPU→CPU→GPU hop,
 * acceptable for ~30 fps 2560×1440. Zero ObjC at this layer.
 */

#include "decoder.h"

#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__APPLE__)
#  include <CoreVideo/CoreVideo.h>
#  include <VideoToolbox/VideoToolbox.h>
#  include <fcntl.h>
#  include <pthread.h>
#  include <unistd.h>

/* Direct VideoToolbox decoding (experimental receiver option): the AVCC
 * frames go to a VTDecompressionSession as they arrive, without FFmpeg's
 * Annex B round trip, marked real-time and decoded asynchronously, so the
 * main loop keeps reading the network while a frame decodes. Decoded frames
 * queue here and reach the caller on the main thread in tb_dec_poll(). */
#define TB_VT_QUEUE        8
#define TB_VT_MAX_ERRORS   30
#define TB_VT_MAX_PARAMS   8

struct tb_vt {
    VTDecompressionSessionRef   session;
    CMVideoFormatDescriptionRef format;
    pthread_mutex_t             lock;
    CVPixelBufferRef            queue[TB_VT_QUEUE];
    int                         head;
    int                         count;
    int                         wake[2];    /* pipe: a decoded frame is waiting */
    volatile int                errors;     /* in a row; reset by a good frame */
};
#endif

#define ANNEXB_START   "\x00\x00\x00\x01"
#define ANNEXB_START_N 4

struct tb_decoder {
    const AVCodec    *codec;
    enum AVCodecID    codec_id;
    AVCodecContext   *ctx;
    AVBufferRef      *hw_dev;
    AVFrame          *hw_frame;
    AVFrame          *sw_frame;
    AVFrame          *nv12_frame;
    AVPacket         *pkt;
    struct SwsContext *sws;
    enum AVPixelFormat hw_pix_fmt;
    int               using_software_decode;

    uint8_t          *extradata;
    int               extradata_size;

    /* scratch for AVCC→Annex B conversion */
    uint8_t          *scratch;
    size_t            scratch_cap;

    tb_frame_cb       cb;
    tb_pixbuf_cb      pixbuf_cb;
    void             *ud;

    int               opened;

    int               want_direct_vt;  /* option: decode with VideoToolbox directly */
    int               direct_vt_failed; /* gave up for this session; FFmpeg decodes */
    int               ffmpeg_wait_key;  /* FFmpeg took over mid-stream: drop frames
                                         * until the next parameter sets (keyframe) */
#if defined(__APPLE__)
    struct tb_vt      vt;
#endif
};

/* Detect available HW device type (platform-specific). */
static enum AVHWDeviceType pick_hwdev(void) {
#if defined(__APPLE__)
    return AV_HWDEVICE_TYPE_VIDEOTOOLBOX;
#elif defined(__linux__)
    return AV_HWDEVICE_TYPE_VAAPI;
#elif defined(_WIN32)
    return AV_HWDEVICE_TYPE_D3D11VA;
#else
    return AV_HWDEVICE_TYPE_NONE;
#endif
}

static enum AVPixelFormat get_hw_format(AVCodecContext *ctx,
                                        const enum AVPixelFormat *pix_fmts) {
    struct tb_decoder *d = (struct tb_decoder *)ctx->opaque;
    for (const enum AVPixelFormat *p = pix_fmts; *p != -1; p++) {
        if (d && *p == d->hw_pix_fmt) return *p;
    }

    /* VideoToolbox can advertise a codec but still reject an individual
     * stream on older GPUs. FFmpeg calls get_format again with software
     * formats in that case; accepting one keeps the session usable. */
    if (pix_fmts && *pix_fmts != AV_PIX_FMT_NONE) {
        if (d && !d->using_software_decode) {
            d->using_software_decode = 1;
            fprintf(stderr, "[dec] hardware decode unavailable for this stream; using software (%s)\n",
                    av_get_pix_fmt_name(*pix_fmts));
        }
        return *pix_fmts;
    }

    fprintf(stderr, "[dec] no compatible pixel format available\n");
    return AV_PIX_FMT_NONE;
}

struct tb_decoder *tb_dec_create(tb_frame_cb cb, void *ud) {
    struct tb_decoder *d = (struct tb_decoder *)calloc(1, sizeof(*d));
    if (!d) return NULL;
    d->cb       = cb;
    d->ud       = ud;
    d->hw_frame = av_frame_alloc();
    d->sw_frame = av_frame_alloc();
    d->nv12_frame = av_frame_alloc();
    d->pkt      = av_packet_alloc();
#if defined(__APPLE__)
    pthread_mutex_init(&d->vt.lock, NULL);
    d->vt.wake[0] = d->vt.wake[1] = -1;
    if (pipe(d->vt.wake) == 0) {
        fcntl(d->vt.wake[0], F_SETFL, O_NONBLOCK);
        fcntl(d->vt.wake[1], F_SETFL, O_NONBLOCK);
    } else {
        d->vt.wake[0] = d->vt.wake[1] = -1;
    }
#endif
    if (!d->hw_frame || !d->sw_frame || !d->nv12_frame || !d->pkt) {
        tb_dec_destroy(d); return NULL;
    }
    return d;
}

/* Hands one decoded surface to the caller: the pixel-buffer callback when
 * set, otherwise the mapped NV12 planes. */
#if defined(__APPLE__)
static void deliver_pixbuf(struct tb_decoder *d, CVPixelBufferRef pb) {
    if (d->pixbuf_cb) {
        d->pixbuf_cb((void *)pb, d->ud);
        return;
    }
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == 0) {
        uint8_t *y   = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        size_t   ys  =            CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        uint8_t *uv  = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t   uvs =            CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        int      w   = (int)CVPixelBufferGetWidth(pb);
        int      h   = (int)CVPixelBufferGetHeight(pb);
        d->cb(y, (int)ys, uv, (int)uvs, w, h, d->ud);
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    }
}

static void vt_output(void *refcon, void *frame_refcon, OSStatus status,
                      VTDecodeInfoFlags flags, CVImageBufferRef image,
                      CMTime pts, CMTime duration) {
    (void)frame_refcon; (void)flags; (void)pts; (void)duration;
    struct tb_decoder *d = (struct tb_decoder *)refcon;
    if (status != noErr || !image) {
        if (status != noErr) __atomic_add_fetch(&d->vt.errors, 1, __ATOMIC_RELAXED);
        return;
    }
    __atomic_store_n(&d->vt.errors, 0, __ATOMIC_RELAXED);
    pthread_mutex_lock(&d->vt.lock);
    if (d->vt.count == TB_VT_QUEUE) {
        /* The main loop is far behind: drop the oldest. */
        CVPixelBufferRelease(d->vt.queue[d->vt.head]);
        d->vt.head = (d->vt.head + 1) % TB_VT_QUEUE;
        d->vt.count--;
    }
    d->vt.queue[(d->vt.head + d->vt.count) % TB_VT_QUEUE] = CVPixelBufferRetain(image);
    d->vt.count++;
    pthread_mutex_unlock(&d->vt.lock);
    if (d->vt.wake[1] >= 0) {
        const char byte = 1;
        ssize_t ignored = write(d->vt.wake[1], &byte, 1);
        (void)ignored;
    }
}

static CVPixelBufferRef vt_pop(struct tb_decoder *d) {
    CVPixelBufferRef pb = NULL;
    pthread_mutex_lock(&d->vt.lock);
    if (d->vt.count > 0) {
        pb = d->vt.queue[d->vt.head];
        d->vt.head = (d->vt.head + 1) % TB_VT_QUEUE;
        d->vt.count--;
    }
    pthread_mutex_unlock(&d->vt.lock);
    return pb;
}

static void vt_close(struct tb_decoder *d) {
    if (d->vt.session) {
        VTDecompressionSessionWaitForAsynchronousFrames(d->vt.session);
        VTDecompressionSessionInvalidate(d->vt.session);
        CFRelease(d->vt.session);
        d->vt.session = NULL;
    }
    if (d->vt.format) {
        CFRelease(d->vt.format);
        d->vt.format = NULL;
    }
    CVPixelBufferRef pb;
    while ((pb = vt_pop(d)) != NULL) CVPixelBufferRelease(pb);
    d->vt.errors = 0;
}

/* Builds the format description from the parameter-set payload (see
 * tb_dec_set_param_sets) and opens a session, or keeps the open one when it
 * accepts the new format. */
static int vt_open(struct tb_decoder *d, const uint8_t *payload, size_t len) {
    if (len < 2 || (payload[0] != 1 && payload[0] != 2)) return -1;
    const int count = payload[1];
    if (count < 1 || count > TB_VT_MAX_PARAMS) return -1;
    const uint8_t *sets[TB_VT_MAX_PARAMS];
    size_t sizes[TB_VT_MAX_PARAMS];
    size_t off = 2;
    for (int i = 0; i < count; ++i) {
        if (off + 4 > len) return -1;
        const uint32_t sz = ((uint32_t)payload[off] << 24) | ((uint32_t)payload[off + 1] << 16) |
                            ((uint32_t)payload[off + 2] << 8) | (uint32_t)payload[off + 3];
        off += 4;
        if (sz == 0 || off + sz > len) return -1;
        sets[i] = payload + off;
        sizes[i] = sz;
        off += sz;
    }

    CMVideoFormatDescriptionRef format = NULL;
    OSStatus st;
    if (payload[0] == 1) {
        st = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, (size_t)count,
                                                                 sets, sizes, 4, &format);
    } else {
        st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, (size_t)count,
                                                                 sets, sizes, 4, NULL, &format);
    }
    if (st != noErr || !format) {
        fprintf(stderr, "[dec] VideoToolbox: format description failed (%d)\n", (int)st);
        return -1;
    }

    if (d->vt.session && VTDecompressionSessionCanAcceptFormatDescription(d->vt.session, format)) {
        if (d->vt.format) CFRelease(d->vt.format);
        d->vt.format = format;
        return 0;
    }
    vt_close(d);

    const void *spec_keys[] = { kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder };
    const void *spec_values[] = { kCFBooleanTrue };
    CFDictionaryRef spec = CFDictionaryCreate(kCFAllocatorDefault, spec_keys, spec_values, 1,
                                              &kCFTypeDictionaryKeyCallBacks,
                                              &kCFTypeDictionaryValueCallBacks);
    /* NV12 in video range on IOSurfaces Metal can read: what the zero-copy
     * path shows without a copy. */
    const int32_t pixel_format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFNumberRef pixel_format_number = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixel_format);
    CFDictionaryRef surface = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                                                 &kCFTypeDictionaryKeyCallBacks,
                                                 &kCFTypeDictionaryValueCallBacks);
    const void *attr_keys[] = { kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferIOSurfacePropertiesKey,
                                kCVPixelBufferMetalCompatibilityKey };
    const void *attr_values[] = { pixel_format_number, surface, kCFBooleanTrue };
    CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, attr_keys, attr_values, 3,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    VTDecompressionOutputCallbackRecord callback = { vt_output, d };
    VTDecompressionSessionRef session = NULL;
    st = VTDecompressionSessionCreate(kCFAllocatorDefault, format, spec, attrs, &callback, &session);
    CFRelease(spec);
    CFRelease(attrs);
    CFRelease(surface);
    CFRelease(pixel_format_number);
    if (st != noErr || !session) {
        fprintf(stderr, "[dec] VideoToolbox: session failed (%d); FFmpeg decodes\n", (int)st);
        CFRelease(format);
        return -1;
    }
    VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    d->vt.session = session;
    d->vt.format = format;
    d->vt.errors = 0;
    fprintf(stderr, "[dec] VideoToolbox direct: %s session open\n", payload[0] == 1 ? "H.264" : "HEVC");
    return 0;
}

static int vt_feed(struct tb_decoder *d, const uint8_t *avcc, size_t len) {
    /* The data has to outlive this call (asynchronous decode): copy it. */
    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, len, kCFAllocatorDefault,
                                                     NULL, 0, len, kCMBlockBufferAssureMemoryNowFlag, &block);
    if (st != noErr || !block) return -1;
    st = CMBlockBufferReplaceDataBytes(avcc, block, 0, len);
    CMSampleBufferRef sample = NULL;
    const size_t sample_size = len;
    if (st == noErr) {
        st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, d->vt.format, 1, 0, NULL,
                                       1, &sample_size, &sample);
    }
    CFRelease(block);
    if (st != noErr || !sample) return -1;
    VTDecodeInfoFlags info = 0;
    st = VTDecompressionSessionDecodeFrame(d->vt.session, sample,
                                           kVTDecodeFrame_EnableAsynchronousDecompression |
                                           kVTDecodeFrame_1xRealTimePlayback,
                                           NULL, &info);
    CFRelease(sample);
    if (st != noErr) {
        __atomic_add_fetch(&d->vt.errors, 1, __ATOMIC_RELAXED);
        return -1;
    }
    return 0;
}
#endif

void tb_dec_set_direct_videotoolbox(struct tb_decoder *d, int on) {
    if (!d) return;
    d->want_direct_vt = on ? 1 : 0;
    d->direct_vt_failed = 0;
#if defined(__APPLE__)
    /* Off: FFmpeg takes over from the next keyframe. On: VideoToolbox
     * starts with the next parameter sets, which come with every keyframe. */
    if (!on && d->vt.session) {
        vt_close(d);
        d->ffmpeg_wait_key = 1;
    }
#endif
}

int tb_dec_direct_videotoolbox_active(const struct tb_decoder *d) {
#if defined(__APPLE__)
    return d && d->vt.session != NULL;
#else
    (void)d;
    return 0;
#endif
}

int tb_dec_wake_fd(const struct tb_decoder *d) {
#if defined(__APPLE__)
    return d ? d->vt.wake[0] : -1;
#else
    (void)d;
    return -1;
#endif
}

void tb_dec_poll(struct tb_decoder *d) {
#if defined(__APPLE__)
    if (!d) return;
    if (d->vt.wake[0] >= 0) {
        char drain[64];
        while (read(d->vt.wake[0], drain, sizeof(drain)) > 0) { }
    }
    CVPixelBufferRef pb;
    while ((pb = vt_pop(d)) != NULL) {
        deliver_pixbuf(d, pb);
        CVPixelBufferRelease(pb);
    }
    if (d->vt.session && d->vt.errors > TB_VT_MAX_ERRORS) {
        fprintf(stderr, "[dec] VideoToolbox direct: %d errors in a row; FFmpeg decodes from the next keyframe\n",
                d->vt.errors);
        vt_close(d);
        d->direct_vt_failed = 1;
        d->ffmpeg_wait_key = 1;
    }
#else
    (void)d;
#endif
}

void tb_dec_set_pixbuf_cb(struct tb_decoder *d, tb_pixbuf_cb cb) {
    if (d) d->pixbuf_cb = cb;
}

int tb_dec_supports_hevc_softwaredecode(void) {
    return avcodec_find_decoder(AV_CODEC_ID_HEVC) != NULL;
}

int tb_dec_supports_hevc_hwdecode(void) {
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_HEVC);
    if (!codec) return 0;

#if defined(__APPLE__)
    /* FFmpeg's videotoolbox hwaccel config and a successful hwdevice context
     * only prove that VideoToolbox exists, not that this GPU can decode HEVC.
     * On Macs without an HEVC decode block (e.g. Haswell/Broadwell iMacs)
     * VideoToolbox silently falls back to its software decoder in
     * VTDecoderXPCService, so advertising HEVC makes the sender pick a codec
     * this receiver can only decode on the CPU. Ask VideoToolbox directly. */
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) return 0;
#endif

    enum AVHWDeviceType type = pick_hwdev();
    if (type == AV_HWDEVICE_TYPE_NONE) return 0;

    enum AVPixelFormat supported_hw_pix_fmt = AV_PIX_FMT_NONE;
    for (int i = 0;; i++) {
        const AVCodecHWConfig *cfg = avcodec_get_hw_config(codec, i);
        if (!cfg) break;
        if ((cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
            cfg->device_type == type) {
            supported_hw_pix_fmt = cfg->pix_fmt;
            break;
        }
    }
    if (supported_hw_pix_fmt == AV_PIX_FMT_NONE) {
        return 0;
    }

    AVBufferRef *hw_dev = NULL;
    int status = av_hwdevice_ctx_create(&hw_dev, type, NULL, NULL, 0);
    if (hw_dev) {
        av_buffer_unref(&hw_dev);
    }
    return status >= 0 ? 1 : 0;
}

void tb_dec_reset(struct tb_decoder *d) {
    if (!d) return;
#if defined(__APPLE__)
    vt_close(d);
#endif
    d->direct_vt_failed = 0;
    d->ffmpeg_wait_key = 0;
    if (d->ctx) avcodec_free_context(&d->ctx);
    av_free(d->extradata);
    d->extradata      = NULL;
    d->extradata_size = 0;
    d->opened         = 0;
    /* hw_dev, hw_frame, sw_frame, pkt stay allocated for reuse. */
}

void tb_dec_destroy(struct tb_decoder *d) {
    if (!d) return;
#if defined(__APPLE__)
    vt_close(d);
    if (d->vt.wake[0] >= 0) close(d->vt.wake[0]);
    if (d->vt.wake[1] >= 0) close(d->vt.wake[1]);
    pthread_mutex_destroy(&d->vt.lock);
#endif
    if (d->ctx)      avcodec_free_context(&d->ctx);
    if (d->hw_dev)   av_buffer_unref(&d->hw_dev);
    if (d->hw_frame) av_frame_free(&d->hw_frame);
    if (d->sw_frame) av_frame_free(&d->sw_frame);
    if (d->nv12_frame) av_frame_free(&d->nv12_frame);
    if (d->pkt)      av_packet_free(&d->pkt);
    if (d->sws)      sws_freeContext(d->sws);
    av_free(d->extradata);   /* allocated with av_malloc */
    free(d->scratch);
    free(d);
}

/* Parse param-set payload and build Annex B extradata buffer. */
static int build_extradata(struct tb_decoder *d,
                           const uint8_t *payload, size_t len) {
    if (len < 2) return -1;

    switch (payload[0]) {
    case 1:
        d->codec_id = AV_CODEC_ID_H264;
        break;
    case 2:
        d->codec_id = AV_CODEC_ID_HEVC;
        break;
    default:
        fprintf(stderr, "[dec] unsupported codec marker %u\n", (unsigned)payload[0]);
        return -1;
    }

    int count = payload[1];
    size_t off = 2;

    size_t need = 0;
    /* first pass: compute size */
    size_t tmp_off = off;
    for (int i = 0; i < count; i++) {
        if (tmp_off + 4 > len) return -1;
        uint32_t sz = ((uint32_t)payload[tmp_off]     << 24) |
                      ((uint32_t)payload[tmp_off + 1] << 16) |
                      ((uint32_t)payload[tmp_off + 2] << 8)  |
                       (uint32_t)payload[tmp_off + 3];
        tmp_off += 4;
        if (tmp_off + sz > len) return -1;
        need += ANNEXB_START_N + sz;
        tmp_off += sz;
    }

    av_free(d->extradata);
    d->extradata = (uint8_t *)av_malloc(need + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!d->extradata) return -1;
    memset(d->extradata + need, 0, AV_INPUT_BUFFER_PADDING_SIZE);

    size_t out = 0;
    for (int i = 0; i < count; i++) {
        uint32_t sz = ((uint32_t)payload[off]     << 24) |
                      ((uint32_t)payload[off + 1] << 16) |
                      ((uint32_t)payload[off + 2] << 8)  |
                       (uint32_t)payload[off + 3];
        off += 4;
        memcpy(d->extradata + out, ANNEXB_START, ANNEXB_START_N);
        out += ANNEXB_START_N;
        memcpy(d->extradata + out, payload + off, sz);
        out += sz;
        off += sz;
    }
    d->extradata_size = (int)need;
    return 0;
}

static int open_decoder(struct tb_decoder *d) {
    if (d->codec_id == AV_CODEC_ID_NONE) d->codec_id = AV_CODEC_ID_H264;
    d->codec = avcodec_find_decoder(d->codec_id);
    if (!d->codec) {
        fprintf(stderr, "[dec] decoder not found for codec id %d\n", d->codec_id);
        return -1;
    }

    /* find HW pix fmt that the codec advertises */
    enum AVHWDeviceType type = pick_hwdev();
    d->hw_pix_fmt = AV_PIX_FMT_NONE;
    d->using_software_decode = 0;
    for (int i = 0;; i++) {
        const AVCodecHWConfig *cfg = avcodec_get_hw_config(d->codec, i);
        if (!cfg) break;
        if ((cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
            cfg->device_type == type) {
            d->hw_pix_fmt = cfg->pix_fmt;
            break;
        }
    }
    if (d->hw_pix_fmt == AV_PIX_FMT_NONE) {
        fprintf(stderr, "[dec] WARNING: no HW pix fmt for codec, using SW decode (slow!)\n");
    } else {
        fprintf(stderr, "[dec] HW decode pix_fmt=%s device=%s\n",
                av_get_pix_fmt_name(d->hw_pix_fmt),
                av_hwdevice_get_type_name(type));
    }

    if (d->ctx) avcodec_free_context(&d->ctx);
    d->ctx = avcodec_alloc_context3(d->codec);
    if (!d->ctx) return -1;

    if (d->hw_pix_fmt != AV_PIX_FMT_NONE) {
        if (!d->hw_dev) {
            if (av_hwdevice_ctx_create(&d->hw_dev, type, NULL, NULL, 0) < 0) {
                fprintf(stderr, "[dec] av_hwdevice_ctx_create failed\n");
            }
        }
        if (d->hw_dev) {
            d->ctx->hw_device_ctx = av_buffer_ref(d->hw_dev);
            d->ctx->get_format    = get_hw_format;
            d->ctx->opaque        = d;
        }
    }

    /* The Sender never reorders frames; output each one as soon as it is
     * decoded instead of waiting for a possible reorder. */
    d->ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;

    /* Install extradata so FFmpeg knows VPS/SPS/PPS up front. */
    if (d->extradata && d->extradata_size > 0) {
        d->ctx->extradata =
            (uint8_t *)av_malloc(d->extradata_size + AV_INPUT_BUFFER_PADDING_SIZE);
        memcpy(d->ctx->extradata, d->extradata, d->extradata_size);
        memset(d->ctx->extradata + d->extradata_size, 0, AV_INPUT_BUFFER_PADDING_SIZE);
        d->ctx->extradata_size = d->extradata_size;
    }

    if (avcodec_open2(d->ctx, d->codec, NULL) < 0) {
        fprintf(stderr, "[dec] avcodec_open2 failed\n");
        avcodec_free_context(&d->ctx);
        return -1;
    }
    d->opened = 1;
    return 0;
}

static int set_param_sets_ffmpeg(struct tb_decoder *d, const uint8_t *payload, size_t len, int *changed);

int tb_dec_set_param_sets(struct tb_decoder *d, const uint8_t *payload, size_t len) {
    int changed = 0;
    const int r = set_param_sets_ffmpeg(d, payload, len, &changed);
    if (d->ffmpeg_wait_key) {
        /* The keyframe follows these parameter sets: FFmpeg starts clean. */
        d->ffmpeg_wait_key = 0;
        if (d->opened && d->ctx) avcodec_flush_buffers(d->ctx);
    }
#if defined(__APPLE__)
    /* FFmpeg stays open either way, so it can take over at a keyframe. */
    if (d->want_direct_vt && !d->direct_vt_failed && (changed || !d->vt.session)) {
        if (vt_open(d, payload, len) != 0) d->direct_vt_failed = 1;
    }
#endif
    return r;
}

static int set_param_sets_ffmpeg(struct tb_decoder *d, const uint8_t *payload, size_t len, int *changed) {
    /* Sender re-emits VPS/SPS/PPS with every keyframe (every ~2 seconds).
     * Re-creating the decoder each time stalls decode for ~200ms causing
     * the fps drops to 4 seen in the logs. Only rebuild if param sets
     * actually changed (resolution change, codec reconfig, etc.). */
    uint8_t *prev_ed  = d->extradata;
    int      prev_sz  = d->extradata_size;
    d->extradata      = NULL;
    d->extradata_size = 0;

    if (build_extradata(d, payload, len) < 0) {
        d->extradata      = prev_ed;
        d->extradata_size = prev_sz;
        fprintf(stderr, "[dec] build_extradata failed\n");
        return -1;
    }

    if (d->opened && prev_ed && prev_sz == d->extradata_size &&
        memcmp(prev_ed, d->extradata, prev_sz) == 0) {
        /* Identical → no rebuild. Keep old, drop new. */
        av_free(d->extradata);
        d->extradata      = prev_ed;
        d->extradata_size = prev_sz;
        return 0;
    }

    av_free(prev_ed);
    *changed = 1;
    fprintf(stderr, "[dec] param sets changed, opening decoder\n");
    return open_decoder(d);
}

/* Convert AVCC (length-prefixed) frame to Annex B (start codes) in scratch. */
static int avcc_to_annexb(struct tb_decoder *d,
                          const uint8_t *in, size_t in_len,
                          uint8_t **out, size_t *out_len) {
    if (d->scratch_cap < in_len + AV_INPUT_BUFFER_PADDING_SIZE) {
        size_t nc = in_len + AV_INPUT_BUFFER_PADDING_SIZE;
        uint8_t *nb = (uint8_t *)realloc(d->scratch, nc);
        if (!nb) return -1;
        d->scratch     = nb;
        d->scratch_cap = nc;
    }

    size_t off = 0, dst = 0;
    while (off + 4 <= in_len) {
        uint32_t nal = ((uint32_t)in[off]     << 24) |
                       ((uint32_t)in[off + 1] << 16) |
                       ((uint32_t)in[off + 2] << 8)  |
                        (uint32_t)in[off + 3];
        off += 4;
        if (off + nal > in_len) return -1;
        if (dst + 4 + nal > d->scratch_cap) return -1;
        memcpy(d->scratch + dst, ANNEXB_START, ANNEXB_START_N);
        dst += ANNEXB_START_N;
        memcpy(d->scratch + dst, in + off, nal);
        dst += nal;
        off += nal;
    }
    memset(d->scratch + dst, 0, AV_INPUT_BUFFER_PADDING_SIZE);
    *out     = d->scratch;
    *out_len = dst;
    return 0;
}

int tb_dec_feed_frame(struct tb_decoder *d, const uint8_t *avcc, size_t len) {
#if defined(__APPLE__)
    if (d->vt.session) return vt_feed(d, avcc, len);
#endif
    if (!d->opened) return -1;
    /* FFmpeg has no reference frames for what VideoToolbox decoded: the
     * picture stays as it is until the next keyframe. */
    if (d->ffmpeg_wait_key) return 0;

    uint8_t *anb = NULL;
    size_t   anb_len = 0;
    if (avcc_to_annexb(d, avcc, len, &anb, &anb_len) < 0) return -1;

    d->pkt->data = anb;
    d->pkt->size = (int)anb_len;

    int r = avcodec_send_packet(d->ctx, d->pkt);
    if (r < 0 && r != AVERROR(EAGAIN)) {
        fprintf(stderr, "[dec] send_packet=%d\n", r);
        return -1;
    }

    while (1) {
        r = avcodec_receive_frame(d->ctx, d->hw_frame);
        if (r == AVERROR(EAGAIN) || r == AVERROR_EOF) return 0;
        if (r < 0) { fprintf(stderr, "[dec] recv_frame=%d\n", r); return -1; }

#if defined(__APPLE__)
        /* Zero-copy fast path: VideoToolbox decoded frames carry a
         * CVPixelBufferRef in data[3]. Locking its base address gives direct
         * access to the IOSurface-backed NV12 planes without the
         * GPU→staging→CPU copy that av_hwframe_transfer_data performs.
         * Major win on Intel iMac + Radeon (~6× faster in practice). */
        if (d->hw_frame->format == d->hw_pix_fmt && d->hw_frame->data[3]) {
            /* Hand the decoded surface to the caller, which decides when
             * (and whether) to upload it. */
            deliver_pixbuf(d, (CVPixelBufferRef)d->hw_frame->data[3]);
            av_frame_unref(d->hw_frame);
            continue;
        }
#endif

        /* Generic path: HW transfer (Linux VAAPI / Windows D3D11VA / SW). */
        AVFrame *out = d->hw_frame;
        if (d->hw_frame->format == d->hw_pix_fmt) {
            d->sw_frame->format = AV_PIX_FMT_NV12;
            if (av_hwframe_transfer_data(d->sw_frame, d->hw_frame, 0) < 0) {
                fprintf(stderr, "[dec] hwframe_transfer failed\n");
                av_frame_unref(d->hw_frame);
                continue;
            }
            out = d->sw_frame;
        }

        if (out->format == AV_PIX_FMT_NV12) {
            d->cb(out->data[0], out->linesize[0],
                  out->data[1], out->linesize[1],
                  out->width,   out->height, d->ud);
        } else {
            d->sws = sws_getCachedContext(d->sws,
                                          out->width, out->height, (enum AVPixelFormat)out->format,
                                          out->width, out->height, AV_PIX_FMT_NV12,
                                          SWS_BILINEAR, NULL, NULL, NULL);
            av_frame_unref(d->nv12_frame);
            d->nv12_frame->format = AV_PIX_FMT_NV12;
            d->nv12_frame->width = out->width;
            d->nv12_frame->height = out->height;
            if (!d->sws || av_frame_get_buffer(d->nv12_frame, 32) < 0) {
                fprintf(stderr, "[dec] could not allocate NV12 software frame\n");
            } else if (sws_scale(d->sws, (const uint8_t * const *)out->data, out->linesize,
                                 0, out->height, d->nv12_frame->data, d->nv12_frame->linesize) <= 0) {
                fprintf(stderr, "[dec] software frame conversion failed\n");
            } else {
                d->cb(d->nv12_frame->data[0], d->nv12_frame->linesize[0],
                      d->nv12_frame->data[1], d->nv12_frame->linesize[1],
                      d->nv12_frame->width, d->nv12_frame->height, d->ud);
            }
        }
        av_frame_unref(d->nv12_frame);
        av_frame_unref(d->sw_frame);
        av_frame_unref(d->hw_frame);
    }
}

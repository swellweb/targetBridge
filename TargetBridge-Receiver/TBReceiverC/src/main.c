/* main.c — TBReceiver pure-C entry point.
 *
 * Single-threaded event loop:
 *   - SDL_PollEvent (non-blocking)  → quit detection
 *   - non-blocking socket read     → packet parser → decoder → renderer
 *   - 1ms sleep when idle           → CPU yield
 *
 * No ObjC. No Cocoa NSApplication. No autoreleasepool.
 * Crashes from objc_release/__CFAutoreleasePoolPop cannot happen here:
 * no Objective-C runtime objects are managed by us. SDL2 may use Cocoa
 * windowing internally on macOS, but with this minimal setup the OCLP-
 * triggered bug pattern (corrupt object in main-thread ARP) is dramatically
 * less likely than with SwiftUI / AppKit programmatic UIs.
 */

#include "net.h"
#include "decoder.h"
#include "display.h"
#include "idle_watchdog.h"
#include "connection_log.h"
#include "receiver_profile.h"
#include "raw_regions.h"
#include "version_check.h"
#include "color_space.h"
#include "tb_metal_view.h"   /* tb_screen_supports_display_p3 */
#include "tb_idle_wait.h"
#include "proto.h"
#include "tb_gesture_bridge.h"
#include "tb_display_tweaks.h"
#include "tb_background_ui.h"
#include "tb_signin_mode.h"
#include "signin_policy.h"
#include "tb_i18n.h"

#include <SDL.h>
#include <ApplicationServices/ApplicationServices.h>
#include <dns_sd.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreVideo/CoreVideo.h>

/* kAudioObjectPropertyElementMain is the macOS 12+ SDK spelling; older SDKs
 * only define kAudioObjectPropertyElementMaster (both are numerically 0). */
#ifndef kAudioObjectPropertyElementMain
#define kAudioObjectPropertyElementMain kAudioObjectPropertyElementMaster
#endif

#include <CoreVideo/CoreVideo.h>
#include <compression.h>

#ifndef TB_RECEIVER_VERSION
#define TB_RECEIVER_VERSION "4.0"
#endif
#include <errno.h>
#include <poll.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <stdarg.h>
#include <time.h>
#include <unistd.h>

#define AUDIO_BUF_CAP (192000) // 1 second buffer of 48000Hz stereo 16-bit PCM

/* Reap a connected sender that has gone completely silent. The sender
 * heartbeats every 2s and streams frames continuously, so 10s of silence
 * (5 missed heartbeats) means it died without a FIN. */
#define TB_SENDER_IDLE_TIMEOUT_MS 10000

/* Extra TCP connections a sender opens for raw frames ("Uncompressed,
 * enhanced"). A connection only counts once its first packet carries this
 * session's stream token. */
#define TB_MAX_DATA_STREAMS 4
#define TB_DATA_STREAM_HELLO_MAX_BYTES 4096

struct app;

/* Sign-in screen mode: no new session this long after one was ended on the iMac. */
#define TB_SIGNIN_REFUSE_MS (5u * 60u * 1000u)

struct tb_data_stream {
    int              fd;
    int              accepted;
    int              rejected;
    uint64_t         opened_ms;
    struct tb_parser parser;
    struct app      *app;
};

struct app {
    struct tb_display *disp;
    struct tb_decoder *dec;
    struct tb_parser   parser;

    /* Newest decoded VideoToolbox frame not yet presented (retained).
     * Every frame is decoded so the reference chain stays intact, but only
     * the newest is uploaded and presented. When the receiver falls behind
     * (a keyframe burst, a slow present) it skips stale frames and catches
     * up instead of rendering a backlog one 5K upload at a time. */
    CVPixelBufferRef pending_pixbuf;
    uint64_t decoded_frames;
    uint64_t skipped_frames;
    uint64_t last_fps_decoded;
    uint64_t last_fps_skipped;

    int      server_fd;
    int      client_fd;

    uint64_t frames;
    uint64_t last_fps_tick_ms;
    uint64_t last_fps_count;
    uint64_t last_ip_check_ms;
    /* Last display-tweak state reported to the sender, so changes made on this
     * Mac (Control Center, System Settings) propagate back and the sender's
     * toggles stay truthful. -1 = nothing sent yet. */
    int      reported_night_shift;
    int      reported_true_tone;
    uint64_t last_tweak_poll_ms;

    uint64_t last_recv_ms;      /* idle watchdog: last time the sender sent anything */
    int      close_requested;
    int      background_mode;   /* background or faceless: window only on demand */
    int      presentation;      /* enum tb_app_presentation */
    /* Performance switches (Receiver menu bar > Performance). */
    int      perf_newest_frame;
    int      perf_wake_on_data;
    int      video_renderer;   /* enum tb_disp_renderer, applies at start */
    int      display_sync;     /* Metal: raw modes wait for the refresh */
    int      low_latency;      /* Metal: two drawables instead of three */
    int      direct_vt;        /* decode with VideoToolbox directly (experimental) */
    char     sender_latency[16]; /* latency setting the Sender applies ("" = standard) */
    uint64_t stats_scaled_packets; /* raw packets with rows at reduced size */
    int      perf_show_stats;
    int      perf_zero_copy;   /* Metal: decoded frames shown without a copy (experimental) */
    int      energy_saving;    /* sleep while waiting, background priority (default on) */
    int      color_space;      /* enum tb_color_space, as announced by the Sender */
    /* Changed-rows raw frames: the receiver's copy of the picture, and the
     * rows patched since the last draw (drawn once per loop with
     * "draw only the newest frame"). */
    struct tb_raw_frame raw_frame;
    struct tb_data_stream data_streams[TB_MAX_DATA_STREAMS];
    char     stream_token[24];
    uint64_t version_notice_until_ms; /* overlay hides then; menu item stays */
    int      raw_pending;       /* rows patched but not drawn yet */
    int      raw_pending_first;
    int      raw_pending_end;
    int      raw_ready;         /* a whole frame is in the pending rows */
    uint64_t raw_pending_since_ms;
    uint32_t raw_newest_seq;    /* newest frame seen over the data streams */
    uint32_t raw_newest_parts;  /* its part count, 0 = unknown */
    uint32_t raw_newest_got;    /* its parts received so far */
    uint64_t stats_region_rows;
    uint64_t stats_rgb10_frames;
    uint64_t stats_region_height;
    uint64_t stats_skipped;
    uint64_t stats_draw_us_total;
    uint64_t stats_draw_us_max;
    uint64_t stats_draw_count;
    uint64_t stats_zero_copy_frames; /* decoded frames shown without a copy */
    uint64_t stats_copy_frames;      /* decoded frames copied into textures */
    uint64_t stats_dpcm_frames;      /* lossless DPCM frames decoded on the GPU */
    uint64_t stats_bytes;
    int      show_window_at_start;
    int      window_requested;
    /* Sign-in screen mode ("--login-window", started by macOS at the
     * sign-in window when the mode is installed). */
    int      signin_mode;
    int      signin_window_shown;
    uint64_t signin_refuse_until_ms;   /* after Esc / double-click on the iMac */
    uint64_t signin_last_console_check_ms;
    uint64_t signin_ignored_logged;    /* one bit per ignored packet type, per session */
    int      have_video_frame;
    /* A real streaming session has begun (the sender sent a session packet, not
     * just a transient probe like a UI-language push). Gates the fullscreen
     * "connecting" splash so a bare/short-lived connection doesn't flash it. */
    int      session_active;

    char     ip_text[64];
    char     tb_ip_text[64];
    char     usb_ip_text[64];
    char     net_ip_text[64];
    char     ethernet_ip_text[64];
    char     wifi_ip_text[64];
    char     receiver_id[64];
    char     display_host[128]; /* short hostname (or hostname+IP), cached at startup */
    char     status_text[128];
    char     sender_text[128];
    char     panel_text[128];
    char     mode_text[128];
    char     language_pref[8];
    char     language_text[96];
    char     permissions_text[160];
    char     sender_ui_language[8];
    char     input_control_mode[32];
    int      last_input_monitoring_trusted;
    int      last_accessibility_trusted;
    uint64_t last_permissions_poll_ms;

    DNSServiceRef bonjour_ref;
    char     bonjour_name[128];
    CFMachPortRef input_tap;
    CFRunLoopSourceRef input_tap_source;
    int      input_tap_consumes_events;

    SDL_AudioDeviceID audio_device;
    uint64_t audio_retry_after_ms;

    uint8_t audio_buf[AUDIO_BUF_CAP];
    int     audio_buf_head;
    int     audio_buf_tail;
    int     audio_buf_size;

    uint64_t input_events_sent;
    uint64_t input_events_received;
    uint64_t last_target_switch_ms;
    uint64_t last_space_switch_ms;
    uint64_t last_space_gesture_ms;
    int      space_gesture_accum_x;
    int      sent_command_down;
    int      sent_shift_down;
    int      sent_option_down;
    int      sent_control_down;
    int      sent_caps_down;
    uint64_t last_clipboard_poll_ms;
    char     last_clipboard_text[4096];
};

static int tb_should_log_input_event(uint64_t count) {
    return count <= 20 || (count % 100) == 0;
}

static void tb_receiver_input_log(const char *fmt, ...) {
    char message[1024];
    va_list args;
    va_start(args, fmt);
    vsnprintf(message, sizeof(message), fmt, args);
    va_end(args);

    fprintf(stderr, "%s\n", message);

    const char *home = getenv("HOME");
    if (!home || !*home) return;

    char dir[PATH_MAX];
    snprintf(dir, sizeof(dir), "%s/Library/Application Support/TargetBridge Receiver/Logs", home);
    mkdir(dir, 0755);

    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/input-debug.log", dir);
    FILE *f = fopen(path, "a");
    if (!f) return;

    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);
    char timestamp[64];
    strftime(timestamp, sizeof(timestamp), "%Y-%m-%dT%H:%M:%S%z", &tm_now);
    fprintf(f, "%s %s\n", timestamp, message);
    fclose(f);
}

static volatile sig_atomic_t g_term = 0;
/* Sign-in screen mode without a session: nothing to clean up, so quit at
 * once when macOS ends the sign-in window's session (someone logs in, or a
 * restart), instead of making launchd wait for us. */
static volatile sig_atomic_t g_exit_immediately = 0;
static void on_sigint(int s) {
    (void)s;
    if (g_exit_immediately) _exit(0);
    g_term = 1;
}

static uint64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + ts.tv_nsec / 1000ULL;
}

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + ts.tv_nsec / 1000000ULL;
}

static void tb_copy_i18n(char *dest, size_t size, const char *key);
static void tb_format_i18n(char *dest,
                           size_t size,
                           const char *key,
                           const struct tb_i18n_pair *pairs,
                           size_t pair_count);
static void tb_set_receiver_mode_requested(char *dest,
                                           size_t size,
                                           int width,
                                           int height,
                                           const char *source,
                                           const char *preset,
                                           const char *codec);
static void tb_refresh_idle_localized_strings(struct app *a);
static void tb_receiver_load_language_preference(char *dest, size_t size);
static void tb_receiver_save_language_preference(const char *language_pref);
static void tb_receiver_apply_language_preference(struct app *a);
static void tb_receiver_cycle_language_preference(struct app *a);
static void tb_receiver_refresh_language_text(struct app *a);
static void tb_receiver_refresh_permissions_text(struct app *a);
static void tb_receiver_poll_permissions(struct app *a);
static int tb_receiver_input_monitoring_trusted(void);
static int tb_receiver_accessibility_trusted(void);
static void send_receiver_info(struct app *a);
static void tb_receiver_apply_input_event(const uint8_t *payload, size_t len);
static void tb_receiver_apply_input_control_mode(struct app *a, const uint8_t *payload, size_t len);
static void tb_receiver_refresh_input_capture(struct app *a);
static void tb_receiver_set_clipboard_text(const char *text);
static int tb_receiver_get_clipboard_text(char *dest, size_t size);
static void tb_receiver_send_clipboard_if_changed(struct app *a);
static void write_be32(uint8_t *dst, uint32_t value);
static void tb_receiver_send_display_tweaks_if_changed(struct app *a);

static int tb_receiver_is_valid_language_pref(const char *language_pref) {
    return language_pref &&
           (strcmp(language_pref, "auto") == 0 ||
            strcmp(language_pref, "it") == 0 ||
            strcmp(language_pref, "en") == 0 ||
            strcmp(language_pref, "de") == 0 ||
            strcmp(language_pref, "fr") == 0 ||
            strcmp(language_pref, "zh") == 0);
}

static void tb_receiver_settings_path(char *dest, size_t size) {
    const char *home = getenv("HOME");
    if (!dest || size == 0) return;
    dest[0] = '\0';
    if (!home || !*home) return;
    snprintf(dest, size, "%s/Library/Application Support/TargetBridge Receiver/settings.json", home);
}

static void tb_receiver_ensure_settings_dir(void) {
    const char *home = getenv("HOME");
    if (!home || !*home) return;

    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/Library", home);
    mkdir(path, 0755);
    snprintf(path, sizeof(path), "%s/Library/Application Support", home);
    mkdir(path, 0755);
    snprintf(path, sizeof(path), "%s/Library/Application Support/TargetBridge Receiver", home);
    mkdir(path, 0755);
}

static void tb_receiver_load_language_preference(char *dest, size_t size) {
    if (!dest || size == 0) return;
    snprintf(dest, size, "%s", "auto");

    char path[PATH_MAX];
    tb_receiver_settings_path(path, sizeof(path));
    if (!path[0]) return;

    FILE *fp = fopen(path, "rb");
    if (!fp) return;

    char buf[256];
    size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
    fclose(fp);
    buf[n] = '\0';

    const char *pos = strstr(buf, "\"language\"");
    if (!pos) return;
    pos = strchr(pos, ':');
    if (!pos) return;
    pos = strchr(pos, '"');
    if (!pos) return;
    pos++;

    char code[8];
    size_t i = 0;
    while (*pos && *pos != '"' && i + 1 < sizeof(code)) code[i++] = *pos++;
    code[i] = '\0';

    if (tb_receiver_is_valid_language_pref(code)) {
        snprintf(dest, size, "%s", code);
    }
}

static void tb_receiver_save_language_preference(const char *language_pref) {
    if (!tb_receiver_is_valid_language_pref(language_pref)) return;
    tb_receiver_ensure_settings_dir();

    char path[PATH_MAX];
    tb_receiver_settings_path(path, sizeof(path));
    if (!path[0]) return;

    FILE *fp = fopen(path, "wb");
    if (!fp) return;
    fprintf(fp, "{\n  \"language\": \"%s\"\n}\n", language_pref);
    fclose(fp);
}

static const char *tb_receiver_language_display_name(const char *language_code) {
    if (!language_code || !*language_code) language_code = "en";
    if (strcmp(language_code, "it") == 0) return tb_i18n_get("common.language.italian");
    if (strcmp(language_code, "de") == 0) return tb_i18n_get("common.language.german");
    if (strcmp(language_code, "fr") == 0) return tb_i18n_get("common.language.french");
    if (strcmp(language_code, "zh") == 0) return tb_i18n_get("common.language.chinese");
    return tb_i18n_get("common.language.english");
}

static void tb_receiver_refresh_language_text(struct app *a) {
    if (!a) return;
    if (strcmp(a->language_pref, "auto") == 0) {
        snprintf(a->language_text,
                 sizeof(a->language_text),
                 "%s · %s",
                 tb_i18n_get("receiver.language.auto"),
                 tb_receiver_language_display_name(tb_i18n_current_language()));
    } else {
        snprintf(a->language_text,
                 sizeof(a->language_text),
                 "%s",
                 tb_receiver_language_display_name(a->language_pref));
    }
}

static void tb_receiver_refresh_permissions_text(struct app *a) {
    if (!a) return;

    const int input_monitoring = (a->last_input_monitoring_trusted >= 0)
        ? a->last_input_monitoring_trusted
        : tb_receiver_input_monitoring_trusted();
    const int accessibility = (a->last_accessibility_trusted >= 0)
        ? a->last_accessibility_trusted
        : tb_receiver_accessibility_trusted();
    const char *lang = tb_i18n_current_language();

    if (lang && strncmp(lang, "it", 2) == 0) {
        snprintf(
            a->permissions_text,
            sizeof(a->permissions_text),
            "Monitoraggio input: %s   Accessibilità: %s",
            input_monitoring ? "OK" : "Mancante",
            accessibility ? "OK" : "Mancante"
        );
    } else if (lang && strncmp(lang, "de", 2) == 0) {
        snprintf(
            a->permissions_text,
            sizeof(a->permissions_text),
            "Input-Monitoring: %s   Bedienungshilfen: %s",
            input_monitoring ? "OK" : "Fehlt",
            accessibility ? "OK" : "Fehlt"
        );
    } else if (lang && strncmp(lang, "zh", 2) == 0) {
        snprintf(
            a->permissions_text,
            sizeof(a->permissions_text),
            "输入监控：%s   辅助功能：%s",
            input_monitoring ? "正常" : "缺失",
            accessibility ? "正常" : "缺失"
        );
    } else {
        snprintf(
            a->permissions_text,
            sizeof(a->permissions_text),
            "Input Monitoring: %s   Accessibility: %s",
            input_monitoring ? "OK" : "Missing",
            accessibility ? "OK" : "Missing"
        );
    }
}

static void tb_receiver_poll_permissions(struct app *a) {
    if (!a) return;

    const int input_monitoring = tb_receiver_input_monitoring_trusted();
    const int accessibility = tb_receiver_accessibility_trusted();

    const int changed =
        input_monitoring != a->last_input_monitoring_trusted ||
        accessibility != a->last_accessibility_trusted;

    a->last_input_monitoring_trusted = input_monitoring;
    a->last_accessibility_trusted = accessibility;

    if (!changed) return;

    tb_receiver_refresh_permissions_text(a);
    tb_receiver_refresh_input_capture(a);
    if (a->client_fd >= 0) {
        send_receiver_info(a);
    }
    tb_receiver_input_log("[input] permission state changed inputMonitoring=%s accessibility=%s",
                          input_monitoring ? "true" : "false",
                          accessibility ? "true" : "false");
}

static void tb_receiver_apply_language_preference(struct app *a) {
    if (!a) return;

    if (strcmp(a->language_pref, "auto") == 0) {
        if (a->sender_ui_language[0] != '\0') {
            tb_i18n_set_runtime_language(a->sender_ui_language);
        } else {
            tb_i18n_set_runtime_language("auto");
        }
    } else {
        tb_i18n_set_runtime_language(a->language_pref);
    }

    tb_refresh_idle_localized_strings(a);
    tb_receiver_refresh_language_text(a);
    tb_receiver_refresh_permissions_text(a);
}

static int tb_receiver_input_monitoring_trusted(void) {
    /* Input Monitoring exists since macOS 10.15; before that no permission
     * is needed to listen to input events. */
    if (__builtin_available(macOS 10.15, *)) {
        return CGPreflightListenEventAccess() ? 1 : 0;
    }
    return 1;
}

static int tb_receiver_accessibility_trusted(void) {
    return AXIsProcessTrusted() ? 1 : 0;
}

static void tb_receiver_cycle_language_preference(struct app *a) {
    if (!a) return;

    if (strcmp(a->language_pref, "auto") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "it");
    } else if (strcmp(a->language_pref, "it") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "en");
    } else if (strcmp(a->language_pref, "en") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "de");
    } else if (strcmp(a->language_pref, "de") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "fr");
    } else if (strcmp(a->language_pref, "fr") == 0) {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "zh");
    } else {
        snprintf(a->language_pref, sizeof(a->language_pref), "%s", "auto");
    }

    tb_receiver_save_language_preference(a->language_pref);
    tb_receiver_apply_language_preference(a);
}

static void tb_refresh_idle_localized_strings(struct app *a) {
    if (!a) return;
    tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.waiting_for_sender");
    tb_copy_i18n(a->sender_text, sizeof(a->sender_text), "receiver.status.waiting");
    tb_copy_i18n(a->mode_text, sizeof(a->mode_text), "receiver.mode.default");
    tb_receiver_refresh_permissions_text(a);
    if (a->ip_text[0] == '\0') {
        tb_copy_i18n(a->ip_text, sizeof(a->ip_text), "receiver.network.not_detected");
    }
}

static void tb_copy_i18n(char *dest, size_t size, const char *key) {
    if (!dest || size == 0) return;
    snprintf(dest, size, "%s", tb_i18n_get(key));
}

static void tb_json_escape_string(const char *src, char *dest, size_t size) {
    if (!dest || size == 0) return;
    if (!src) {
        dest[0] = '\0';
        return;
    }

    size_t j = 0;
    for (size_t i = 0; src[i] != '\0' && j + 1 < size; i++) {
        char c = src[i];
        const char *escape = NULL;
        switch (c) {
        case '\\': escape = "\\\\"; break;
        case '"': escape = "\\\""; break;
        case '\n': escape = "\\n"; break;
        case '\r': escape = "\\r"; break;
        case '\t': escape = "\\t"; break;
        default: break;
        }

        if (escape) {
            for (size_t k = 0; escape[k] != '\0' && j + 1 < size; k++) {
                dest[j++] = escape[k];
            }
        } else {
            dest[j++] = c;
        }
    }
    dest[j] = '\0';
}

static void tb_receiver_set_clipboard_text(const char *text) {
    FILE *pipe = popen("pbcopy", "w");
    if (!pipe) return;
    if (text && *text) {
        fwrite(text, 1, strlen(text), pipe);
    }
    pclose(pipe);
}

static int tb_receiver_get_clipboard_text(char *dest, size_t size) {
    if (!dest || size == 0) return 0;
    dest[0] = '\0';

    FILE *pipe = popen("pbpaste", "r");
    if (!pipe) return 0;

    size_t total = 0;
    while (!feof(pipe) && total + 1 < size) {
        size_t n = fread(dest + total, 1, size - total - 1, pipe);
        total += n;
        if (n == 0) break;
    }
    dest[total] = '\0';
    pclose(pipe);
    return 1;
}

static void tb_receiver_send_clipboard_if_changed(struct app *a) {
    if (!a || strcmp(a->input_control_mode, "receiverMaster") != 0 || a->client_fd < 0) return;

    char text[4096];
    if (!tb_receiver_get_clipboard_text(text, sizeof(text))) return;
    if (strcmp(text, a->last_clipboard_text) == 0) return;

    snprintf(a->last_clipboard_text, sizeof(a->last_clipboard_text), "%s", text);

    char escaped[8192];
    tb_json_escape_string(text, escaped, sizeof(escaped));

    char json[8300];
    int len = snprintf(json, sizeof(json), "{\"text\":\"%s\"}", escaped);
    if (len <= 0 || (size_t)len >= sizeof(json)) return;

    uint8_t header[TB_HDR_BYTES];
    write_be32(header, (uint32_t)(1 + len));
    header[4] = TB_PKT_CLIPBOARD;
    if (write(a->client_fd, header, TB_HDR_BYTES) != TB_HDR_BYTES) return;
    (void)write(a->client_fd, json, (size_t)len);
}

static void tb_format_i18n(char *dest,
                           size_t size,
                           const char *key,
                           const struct tb_i18n_pair *pairs,
                           size_t pair_count) {
    tb_i18n_format(dest, size, key, pairs, pair_count);
}

static void tb_set_receiver_mode_requested(char *dest,
                                           size_t size,
                                           int width,
                                           int height,
                                           const char *source,
                                           const char *preset,
                                           const char *codec) {
    char width_text[16];
    char height_text[16];
    snprintf(width_text, sizeof(width_text), "%d", width);
    snprintf(height_text, sizeof(height_text), "%d", height);

    struct tb_i18n_pair pairs[] = {
        { "width", width_text },
        { "height", height_text },
        { "source", source ? source : "" },
        { "preset", preset ? preset : "" },
        { "codec", codec ? codec : "" }
    };

    if (width > 0 && height > 0 && source && *source && preset && *preset && codec && *codec) {
        tb_format_i18n(dest, size, "receiver.mode.requested_source_preset_codec", pairs, 5);
    } else if (width > 0 && height > 0 && preset && *preset && codec && *codec) {
        tb_format_i18n(dest, size, "receiver.mode.requested_preset_codec", pairs, 5);
    } else if (width > 0 && height > 0 && preset && *preset) {
        tb_format_i18n(dest, size, "receiver.mode.requested_preset", pairs, 5);
    } else if (width > 0 && height > 0 && codec && *codec) {
        tb_format_i18n(dest, size, "receiver.mode.requested_codec", pairs, 5);
    } else if (width > 0 && height > 0) {
        tb_format_i18n(dest, size, "receiver.mode.requested", pairs, 5);
    }
}

static void bonjour_deinit(struct app *a) {
    if (a->bonjour_ref) {
        DNSServiceRefDeallocate(a->bonjour_ref);
        a->bonjour_ref = NULL;
    }
}

static int tb_receiver_load_or_create_id(char *dest, size_t size, CFStringRef app_id) {
    if (!dest || size == 0) return -1;
    dest[0] = '\0';
    if (size < 37 || !app_id) return -1;

    CFStringRef key = CFSTR("receiverID");
    CFPropertyListRef stored = CFPreferencesCopyAppValue(key, app_id);
    CFUUIDRef uuid = NULL;
    if (stored && CFGetTypeID(stored) == CFStringGetTypeID() &&
        CFStringGetLength((CFStringRef)stored) == 36) {
        uuid = CFUUIDCreateFromString(kCFAllocatorDefault, (CFStringRef)stored);
    }
    if (stored) CFRelease(stored);

    const Boolean needs_persistence = uuid == NULL;
    if (!uuid) uuid = CFUUIDCreate(kCFAllocatorDefault);
    if (!uuid) return -1;
    CFStringRef value = CFUUIDCreateString(kCFAllocatorDefault, uuid);
    CFRelease(uuid);
    if (!value) return -1;

    const Boolean copied = CFStringGetCString(value, dest, (CFIndex)size, kCFStringEncodingUTF8);
    Boolean persisted = true;
    if (copied && dest[0] != '\0' && needs_persistence) {
        CFPreferencesSetAppValue(key, value, app_id);
        persisted = CFPreferencesAppSynchronize(app_id);
    }
    CFRelease(value);
    if (!copied || !persisted) {
        dest[0] = '\0';
        return -1;
    }
    return dest[0] != '\0' ? 0 : -1;
}

static void on_bonjour_register(DNSServiceRef sdRef,
                                DNSServiceFlags flags,
                                DNSServiceErrorType errorCode,
                                const char *name,
                                const char *regtype,
                                const char *domain,
                                void *context) {
    (void)sdRef;
    (void)flags;
    (void)context;
    if (errorCode == kDNSServiceErr_NoError) {
        fprintf(stderr, "[bonjour] published %s.%s%s\n", name ? name : "TargetBridge Receiver", regtype ? regtype : "", domain ? domain : "");
    } else {
        fprintf(stderr, "[bonjour] register failed: %d\n", (int)errorCode);
    }
}

static void bonjour_update(struct app *a, uint16_t port) {
    bonjour_deinit(a);

    if (a->ip_text[0] == '\0' || strcmp(a->ip_text, tb_i18n_get("receiver.network.not_detected")) == 0) return;

    TXTRecordRef txt;
    TXTRecordCreate(&txt, 0, NULL);
    TXTRecordSetValue(&txt, "name", (uint8_t)strlen(a->bonjour_name), a->bonjour_name);
    if (a->receiver_id[0] != '\0') {
        TXTRecordSetValue(&txt, "receiverID", (uint8_t)strlen(a->receiver_id), a->receiver_id);
    }
    TXTRecordSetValue(&txt, "ip", (uint8_t)strlen(a->ip_text), a->ip_text);
    if (a->tb_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "tbIP", (uint8_t)strlen(a->tb_ip_text), a->tb_ip_text);
    }
    if (a->usb_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "usbIP", (uint8_t)strlen(a->usb_ip_text), a->usb_ip_text);
    }
    if (a->net_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "netIP", (uint8_t)strlen(a->net_ip_text), a->net_ip_text);
    }
    if (a->ethernet_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "ethernetIP", (uint8_t)strlen(a->ethernet_ip_text), a->ethernet_ip_text);
    }
    if (a->wifi_ip_text[0] != '\0') {
        TXTRecordSetValue(&txt, "wifiIP", (uint8_t)strlen(a->wifi_ip_text), a->wifi_ip_text);
    }
    TXTRecordSetValue(&txt, "panel", (uint8_t)strlen(a->panel_text), a->panel_text);
    TXTRecordSetValue(&txt, "version", (uint8_t)strlen(TB_RECEIVER_VERSION), TB_RECEIVER_VERSION);
    TXTRecordSetValue(&txt, "supportsHEVCDecode", 1, tb_dec_supports_hevc_hwdecode() ? "1" : "0");
    TXTRecordSetValue(&txt, "supportsHEVCSoftwareDecode", 1, tb_dec_supports_hevc_softwaredecode() ? "1" : "0");
    TXTRecordSetValue(&txt, "supportsRawNV12", 1, "1");

    struct tb_display_info info;
    if (tb_disp_get_info(a->disp, &info) == 0) {
        char panel_w[16];
        char panel_h[16];
        snprintf(panel_w, sizeof(panel_w), "%u", info.active_w);
        snprintf(panel_h, sizeof(panel_h), "%u", info.active_h);
        TXTRecordSetValue(&txt, "panelWidth", (uint8_t)strlen(panel_w), panel_w);
        TXTRecordSetValue(&txt, "panelHeight", (uint8_t)strlen(panel_h), panel_h);
    }

    DNSServiceErrorType err = DNSServiceRegister(
        &a->bonjour_ref,
        0,
        0,
        a->bonjour_name,
        "_targetbridge._tcp",
        "local.",
        NULL,
        htons(port),
        TXTRecordGetLength(&txt),
        TXTRecordGetBytesPtr(&txt),
        on_bonjour_register,
        a
    );
    TXTRecordDeallocate(&txt);

    if (err != kDNSServiceErr_NoError) {
        fprintf(stderr, "[bonjour] unable to publish receiver service: %d\n", (int)err);
        bonjour_deinit(a);
    }
}

static void extract_json_string_field(const uint8_t *payload,
                                      size_t len,
                                      const char *key,
                                      char *out,
                                      size_t out_size) {
    if (!payload || !key || !out || out_size == 0) return;
    out[0] = '\0';

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return;

    pos = strchr(pos, ':');
    if (!pos) return;
    pos = strchr(pos, '"');
    if (!pos) return;
    pos++;

    size_t i = 0;
    while ((size_t)(pos - text) < len && *pos && *pos != '"' && i + 1 < out_size) {
        if (*pos == '\\' && (size_t)(pos - text + 1) < len && pos[1] != '\0') pos++;
        out[i++] = *pos++;
    }
    out[i] = '\0';
}

static int extract_json_int_field(const uint8_t *payload,
                                  size_t len,
                                  const char *key,
                                  int *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    char *end = NULL;
    long value = strtol(pos, &end, 10);
    if (end == pos) return 0;
    *out_value = (int)value;
    return 1;
}

static int extract_json_bool_field(const uint8_t *payload,
                                   size_t len,
                                   const char *key,
                                   int *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    if (strncmp(pos, "true", 4) == 0) {
        *out_value = 1;
        return 1;
    }
    if (strncmp(pos, "false", 5) == 0) {
        *out_value = 0;
        return 1;
    }
    return extract_json_int_field(payload, len, key, out_value);
}

static int extract_json_double_field(const uint8_t *payload,
                                     size_t len,
                                     const char *key,
                                     double *out_value) {
    if (!payload || !key || !out_value) return 0;

    const char *text = (const char *)payload;
    const char *pos = strstr(text, key);
    if (!pos) return 0;

    pos = strchr(pos, ':');
    if (!pos) return 0;
    pos++;
    while ((size_t)(pos - text) < len && (*pos == ' ' || *pos == '\t')) pos++;
    if ((size_t)(pos - text) >= len) return 0;

    char *end = NULL;
    double value = strtod(pos, &end);
    if (end == pos) return 0;
    *out_value = value;
    return 1;
}

static CGPoint tb_receiver_current_mouse_location(void) {
    CGPoint point = CGPointZero;
    CGEventRef event = CGEventCreate(NULL);
    if (event) {
        point = CGEventGetLocation(event);
        CFRelease(event);
    }
    return point;
}

static void tb_receiver_post_mouse_move(int dx, int dy, CGEventType type, CGMouseButton button) {
    CGPoint current = tb_receiver_current_mouse_location();
    CGPoint target = CGPointMake(current.x + dx, current.y + dy);
    CGEventRef event = CGEventCreateMouseEvent(NULL, type, target, button);
    if (!event) return;
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

static void tb_receiver_post_mouse_button(CGEventType type, CGMouseButton button) {
    CGPoint current = tb_receiver_current_mouse_location();
    CGEventRef event = CGEventCreateMouseEvent(NULL, type, current, button);
    if (!event) return;
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

static void tb_receiver_post_scroll(int scroll_x, int scroll_y) {
    CGEventRef event = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 2, scroll_y, scroll_x);
    if (!event) return;
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

static void tb_receiver_post_key(uint16_t key_code, int is_down) {
    CGEventRef event = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)key_code, is_down ? true : false);
    if (!event) return;
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

static void tb_receiver_apply_input_event(const uint8_t *payload, size_t len) {
    char kind[32];
    kind[0] = '\0';
    extract_json_string_field(payload, len, "\"kind\"", kind, sizeof(kind));
    if (kind[0] == '\0') return;
    tb_receiver_input_log("[input][sender->receiver] received kind=%s len=%zu", kind, len);

    if (strcmp(kind, "move") == 0) {
        int dx = 0;
        int dy = 0;
        (void)extract_json_int_field(payload, len, "\"dx\"", &dx);
        (void)extract_json_int_field(payload, len, "\"dy\"", &dy);
        tb_receiver_post_mouse_move(dx, dy, kCGEventMouseMoved, kCGMouseButtonLeft);
        return;
    }

    if (strcmp(kind, "leftDrag") == 0) {
        int dx = 0;
        int dy = 0;
        (void)extract_json_int_field(payload, len, "\"dx\"", &dx);
        (void)extract_json_int_field(payload, len, "\"dy\"", &dy);
        tb_receiver_post_mouse_move(dx, dy, kCGEventLeftMouseDragged, kCGMouseButtonLeft);
        return;
    }

    if (strcmp(kind, "rightDrag") == 0) {
        int dx = 0;
        int dy = 0;
        (void)extract_json_int_field(payload, len, "\"dx\"", &dx);
        (void)extract_json_int_field(payload, len, "\"dy\"", &dy);
        tb_receiver_post_mouse_move(dx, dy, kCGEventRightMouseDragged, kCGMouseButtonRight);
        return;
    }

    if (strcmp(kind, "otherDrag") == 0) {
        int dx = 0;
        int dy = 0;
        (void)extract_json_int_field(payload, len, "\"dx\"", &dx);
        (void)extract_json_int_field(payload, len, "\"dy\"", &dy);
        tb_receiver_post_mouse_move(dx, dy, kCGEventOtherMouseDragged, kCGMouseButtonCenter);
        return;
    }

    if (strcmp(kind, "leftDown") == 0) {
        tb_receiver_post_mouse_button(kCGEventLeftMouseDown, kCGMouseButtonLeft);
        return;
    }
    if (strcmp(kind, "leftUp") == 0) {
        tb_receiver_post_mouse_button(kCGEventLeftMouseUp, kCGMouseButtonLeft);
        return;
    }
    if (strcmp(kind, "rightDown") == 0) {
        tb_receiver_post_mouse_button(kCGEventRightMouseDown, kCGMouseButtonRight);
        return;
    }
    if (strcmp(kind, "rightUp") == 0) {
        tb_receiver_post_mouse_button(kCGEventRightMouseUp, kCGMouseButtonRight);
        return;
    }
    if (strcmp(kind, "otherDown") == 0) {
        tb_receiver_post_mouse_button(kCGEventOtherMouseDown, kCGMouseButtonCenter);
        return;
    }
    if (strcmp(kind, "otherUp") == 0) {
        tb_receiver_post_mouse_button(kCGEventOtherMouseUp, kCGMouseButtonCenter);
        return;
    }
    if (strcmp(kind, "scroll") == 0) {
        int scroll_x = 0;
        int scroll_y = 0;
        (void)extract_json_int_field(payload, len, "\"scrollX\"", &scroll_x);
        (void)extract_json_int_field(payload, len, "\"scrollY\"", &scroll_y);
        tb_receiver_post_scroll(scroll_x, scroll_y);
        return;
    }
    if (strcmp(kind, "keyDown") == 0 || strcmp(kind, "keyUp") == 0) {
        int key_code = 0;
        if (extract_json_int_field(payload, len, "\"keyCode\"", &key_code)) {
            tb_receiver_post_key((uint16_t)key_code, strcmp(kind, "keyDown") == 0);
        }
    }
}

static void tb_receiver_apply_input_control_mode(struct app *a, const uint8_t *payload, size_t len) {
    char mode[32];
    mode[0] = '\0';
    extract_json_string_field(payload, len, "\"mode\"", mode, sizeof(mode));
    if (mode[0] == '\0') {
        snprintf(a->input_control_mode, sizeof(a->input_control_mode), "off");
    } else {
        snprintf(a->input_control_mode, sizeof(a->input_control_mode), "%s", mode);
    }
    tb_receiver_input_log("[input] control mode updated to %s", a->input_control_mode);
    if (strcmp(a->input_control_mode, "receiverMaster") != 0) {
        a->sent_command_down = 0;
        a->sent_shift_down = 0;
        a->sent_option_down = 0;
        a->sent_control_down = 0;
        a->sent_caps_down = 0;
    }
    tb_receiver_refresh_input_capture(a);
}

/* ---- Version check ---------------------------------------------------- */

/* Sender and Receiver should run the same version: newer performance
 * features need both. A mismatch is shown on the picture for a while and in
 * the menu bar with a download link until the session ends. */
static void tb_receiver_update_version_notice(struct app *a, const char *sender_version) {
    const char *receiver_version = TB_RECEIVER_VERSION;
    const int order = tb_version_compare(sender_version, receiver_version);
    if (order == 0) {
        tb_disp_set_notice_text(a->disp, NULL);
        tb_background_ui_set_update_notice(NULL);
        a->version_notice_until_ms = 0;
        return;
    }
    const char *key = order > 0
        ? "receiver.version.receiver_older"
        : (sender_version && *sender_version ? "receiver.version.sender_older"
                                             : "receiver.version.sender_unknown");
    struct tb_i18n_pair pairs[] = {
        { "sender", sender_version ? sender_version : "" },
        { "receiver", receiver_version }
    };
    char text[512];
    tb_format_i18n(text, sizeof(text), key, pairs, 2);
    fprintf(stderr, "[main] version mismatch: %s\n", text);
    tb_disp_set_notice_text(a->disp, text);
    tb_background_ui_set_update_notice(text);
    a->version_notice_until_ms = now_ms() + 20000;
}

/* ---- Callbacks: decoder → display ------------------------------------ */

/* Status texts for a picture of w x h that is being shown. */
static void note_video_frame(struct app *a, int w, int h) {
    a->have_video_frame = 1;
    tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.stream_active");
    {
        char width_text[16];
        char height_text[16];
        struct tb_i18n_pair pairs[] = {
            { "width", width_text },
            { "height", height_text }
        };
        snprintf(width_text, sizeof(width_text), "%d", w);
        snprintf(height_text, sizeof(height_text), "%d", h);
        tb_format_i18n(a->mode_text, sizeof(a->mode_text), "receiver.mode.receiving", pairs, 2);
    }
}

static void note_draw_time(struct app *a, uint64_t draw_start) {
    const uint64_t draw_us = now_us() - draw_start;
    a->stats_draw_us_total += draw_us;
    if (draw_us > a->stats_draw_us_max) a->stats_draw_us_max = draw_us;
    a->stats_draw_count++;
    a->frames++;
}

static void on_frame(const uint8_t *y, int y_stride,
                     const uint8_t *uv, int uv_stride,
                     int w, int h, void *ud) {
    struct app *a = (struct app *)ud;
    note_video_frame(a, w, h);
    const uint64_t draw_start = now_us();
    tb_disp_render_nv12(a->disp, y, y_stride, uv, uv_stride, w, h);
    note_draw_time(a, draw_start);
}

/* Lossless DPCM frame (TBD2), decoded on the GPU by the TargetBridge Metal
 * renderer. Malformed frames are rejected there and leave the picture. */
static void handle_raw_dpcm(struct app *a, const uint8_t *payload, size_t len) {
    if (!payload || len < 12) return;
    const uint64_t draw_start = now_us();
    if (tb_disp_render_dpcm(a->disp, payload, len) != 0) return;
    /* Width and height: little-endian, bytes 4..11 of the TBD2 header. */
    const int w = (int)((uint32_t)payload[4] | (uint32_t)payload[5] << 8 |
                        (uint32_t)payload[6] << 16 | (uint32_t)payload[7] << 24);
    const int h = (int)((uint32_t)payload[8] | (uint32_t)payload[9] << 8 |
                        (uint32_t)payload[10] << 16 | (uint32_t)payload[11] << 24);
    note_video_frame(a, w, h);
    note_draw_time(a, draw_start);
    a->stats_dpcm_frames++;
}

/* Draws one decoded frame: without a copy when "Zero-copy" is on and the
 * frame allows it, otherwise uploaded into textures. */
static void present_pixbuf(struct app *a, CVPixelBufferRef pb) {
    if (a->perf_zero_copy) {
        const uint64_t draw_start = now_us();
        if (tb_disp_render_pixbuf(a->disp, pb) == 0) {
            note_video_frame(a, (int)CVPixelBufferGetWidth(pb), (int)CVPixelBufferGetHeight(pb));
            note_draw_time(a, draw_start);
            a->stats_zero_copy_frames++;
            return;
        }
    }
    a->stats_copy_frames++;
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != 0) return;
    const uint8_t *y  = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t         ys =                  CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    const uint8_t *uv = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t         us =                  CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    int w = (int)CVPixelBufferGetWidth(pb);
    int h = (int)CVPixelBufferGetHeight(pb);
    if (y && uv && w > 0 && h > 0) {
        on_frame(y, (int)ys, uv, (int)us, w, h, a);
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}

/* With "draw only the newest frame" (on by default), every frame is still
 * decoded, because later frames depend on it, but only the newest one per
 * loop is uploaded and drawn. With it off, every frame is drawn. */
static void on_pixbuf(void *cv_pixel_buffer, void *ud) {
    struct app *a = (struct app *)ud;
    CVPixelBufferRef pb = (CVPixelBufferRef)cv_pixel_buffer;
    if (!pb) return;
    a->decoded_frames++;
    if (!a->perf_newest_frame) {
        present_pixbuf(a, pb);
        return;
    }
    CVPixelBufferRetain(pb);
    if (a->pending_pixbuf) {
        CVPixelBufferRelease(a->pending_pixbuf);
        a->skipped_frames++;
        a->stats_skipped++;
    }
    a->pending_pixbuf = pb;
}

static void drop_pending_frame(struct app *a) {
    if (a->pending_pixbuf) {
        CVPixelBufferRelease(a->pending_pixbuf);
        a->pending_pixbuf = NULL;
    }
}

/* Upload + present the newest decoded frame, if any. Called once per main
 * loop iteration, after the socket has been drained. */
static void present_pending_frame(struct app *a) {
    CVPixelBufferRef pb = a->pending_pixbuf;
    if (!pb) return;
    a->pending_pixbuf = NULL;
    present_pixbuf(a, pb);
    CVPixelBufferRelease(pb);
}

/* Raw passthrough: render received NV12 planes directly, bypassing the decoder.
 * Payload: [1: format=1(NV12)][BE32 w][BE32 h][BE32 yStride][BE32 uvStride]
 *          [Y plane: yStride*h][CbCr plane: uvStride*(h/2)] */
static void handle_raw_frame(struct app *a, const uint8_t *p, size_t len) {
    if (len < 17) return;
    if (p[0] != 1) return; /* only NV12 is supported */
    uint32_t w  = ((uint32_t)p[1]  << 24) | ((uint32_t)p[2]  << 16) | ((uint32_t)p[3]  << 8) | (uint32_t)p[4];
    uint32_t h  = ((uint32_t)p[5]  << 24) | ((uint32_t)p[6]  << 16) | ((uint32_t)p[7]  << 8) | (uint32_t)p[8];
    uint32_t ys = ((uint32_t)p[9]  << 24) | ((uint32_t)p[10] << 16) | ((uint32_t)p[11] << 8) | (uint32_t)p[12];
    uint32_t us = ((uint32_t)p[13] << 24) | ((uint32_t)p[14] << 16) | ((uint32_t)p[15] << 8) | (uint32_t)p[16];
    /* Keep malformed peer data from turning into oversized stride arithmetic or
     * an out-of-bounds render. TargetBridge RAW is intentionally limited to
     * practical 4:2:0 display sizes and the protocol packet cap. */
    if (w == 0 || h == 0 || (w & 1) || (h & 1) ||
        w > 8192 || h > 8192 || ys < w || us < w ||
        ys > 16384 || us > 16384) return;
    size_t y_size  = (size_t)ys * h;
    size_t uv_size = (size_t)us * (h / 2);
    size_t payload_size = len - 17;
    if (y_size > payload_size || uv_size > payload_size - y_size) return;
    const uint8_t *y  = p + 17;
    const uint8_t *uv = y + y_size;

    a->have_video_frame = 1;
    tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.stream_active");
    {
        char width_text[16];
        char height_text[16];
        struct tb_i18n_pair pairs[] = {
            { "width", width_text },
            { "height", height_text }
        };
        snprintf(width_text, sizeof(width_text), "%u", w);
        snprintf(height_text, sizeof(height_text), "%u", h);
        tb_format_i18n(a->mode_text, sizeof(a->mode_text), "receiver.mode.receiving", pairs, 2);
    }
    const uint64_t draw_start = now_us();
    tb_disp_render_nv12(a->disp, y, (int)ys, uv, (int)us, (int)w, (int)h);
    const uint64_t draw_us = now_us() - draw_start;
    a->stats_draw_us_total += draw_us;
    if (draw_us > a->stats_draw_us_max) a->stats_draw_us_max = draw_us;
    a->stats_draw_count++;
    a->frames++;
}

static int tb_receiver_decode_lz4(uint8_t *dst, size_t dst_len,
                                  const uint8_t *src, size_t src_len) {
    const size_t n = compression_decode_buffer(dst, dst_len, src, src_len,
                                               NULL, COMPRESSION_LZ4_RAW);
    return n == dst_len ? 0 : -1;
}

static void tb_receiver_draw_raw_rows(struct app *a, int first_row, int end_row) {
    const uint64_t draw_start = now_us();
    if (a->raw_frame.format == TB_RAW_REGIONS_FORMAT_RGB10) {
        tb_disp_render_rgb10_rows(a->disp, a->raw_frame.y, a->raw_frame.y_capacity,
                                  (int)a->raw_frame.w, (int)a->raw_frame.h,
                                  first_row, end_row);
    } else {
        tb_disp_render_nv12_rows(a->disp, a->raw_frame.y, a->raw_frame.y_capacity,
                                 a->raw_frame.uv, a->raw_frame.uv_capacity,
                                 (int)a->raw_frame.w, (int)a->raw_frame.h,
                                 first_row, end_row);
    }
    const uint64_t draw_us = now_us() - draw_start;
    a->stats_draw_us_total += draw_us;
    if (draw_us > a->stats_draw_us_max) a->stats_draw_us_max = draw_us;
    a->stats_draw_count++;
    a->frames++;
}

static void tb_receiver_reset_pending_raw(struct app *a) {
    a->raw_pending = 0;
    a->raw_ready = 0;
    a->raw_newest_seq = 0;
    a->raw_newest_parts = 0;
    a->raw_newest_got = 0;
}

/* Draws the pending rows once a whole frame is in them. A frame whose parts
 * never all arrive (the sender gave up on a stream) is drawn after 100 ms. */
static void tb_receiver_present_pending_raw(struct app *a) {
    if (!a->raw_pending) return;
    if (!a->raw_ready && now_ms() - a->raw_pending_since_ms < 100) return;
    a->raw_pending = 0;
    a->raw_ready = 0;
    tb_receiver_draw_raw_rows(a, a->raw_pending_first, a->raw_pending_end);
}

/* Counts a part of a frame sent over parallel data streams and returns 1 once
 * every part of the newest frame has arrived. Parts of older frames only
 * fill rows the newer one didn't touch, so they never complete a frame. */
static int tb_receiver_count_part(struct app *a, const struct tb_raw_regions_result *result) {
    const uint32_t seq = result->sequence;
    if (a->raw_newest_seq == 0 || (int32_t)(seq - a->raw_newest_seq) > 0) {
        a->raw_newest_seq = seq;
        a->raw_newest_parts = result->parts;
        a->raw_newest_got = 1;
    } else if (seq == a->raw_newest_seq) {
        a->raw_newest_got++;
    } else {
        return 0;
    }
    return a->raw_newest_parts == 0 || a->raw_newest_got >= a->raw_newest_parts;
}

/* Changed rows of a raw NV12 frame (see raw_regions.h). The rows are patched
 * into the receiver's copy of the picture and only they are uploaded. */
static void handle_raw_regions(struct app *a, const uint8_t *p, size_t len, int is_part) {
    struct tb_raw_regions_result result;
    memset(&result, 0, sizeof(result));
    const uint8_t previous_format = a->raw_frame.format;
    const int status = is_part
        ? tb_raw_regions_apply_part(&a->raw_frame, p, len, tb_receiver_decode_lz4, &result)
        : tb_raw_regions_apply(&a->raw_frame, p, len, tb_receiver_decode_lz4, &result);
    if (status != -1 && a->raw_frame.format != previous_format) {
        /* A pending draw of the old format no longer matches the frame. */
        tb_receiver_reset_pending_raw(a);
    }
    if (status == -1) {
        fprintf(stderr, "[main] raw regions: malformed packet (%zu bytes) ignored\n", len);
        return;
    }
    if (status == -2) {
        fprintf(stderr, "[main] raw regions: LZ4 band could not be decoded\n");
    }

    if (!a->have_video_frame) {
        char width_text[16];
        char height_text[16];
        struct tb_i18n_pair pairs[] = {
            { "width", width_text },
            { "height", height_text }
        };
        snprintf(width_text, sizeof(width_text), "%u", result.w);
        snprintf(height_text, sizeof(height_text), "%u", result.h);
        tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.stream_active");
        tb_format_i18n(a->mode_text, sizeof(a->mode_text), "receiver.mode.receiving", pairs, 2);
    }
    a->have_video_frame = 1;
    a->stats_region_rows += result.rows;
    if (result.scaled_rows) a->stats_scaled_packets++;
    if (result.format == TB_RAW_REGIONS_FORMAT_RGB10) a->stats_rgb10_frames++;
    a->stats_region_height += result.h;

    if (a->raw_pending) {
        if ((int)result.first_row < a->raw_pending_first) a->raw_pending_first = (int)result.first_row;
        if ((int)result.end_row > a->raw_pending_end) a->raw_pending_end = (int)result.end_row;
    } else {
        a->raw_pending = 1;
        a->raw_pending_first = (int)result.first_row;
        a->raw_pending_end = (int)result.end_row;
        a->raw_pending_since_ms = now_ms();
    }
    const int complete = is_part ? tb_receiver_count_part(a, &result) : 1;
    if (!complete) return;
    /* A whole frame that is replaced before it was drawn counts as skipped. */
    if (a->raw_ready) a->stats_skipped++;
    a->raw_ready = 1;
    if (!a->perf_newest_frame) tb_receiver_present_pending_raw(a);
}

static void ring_read(struct app *a, Uint8 *dst, int len) {
    int first = AUDIO_BUF_CAP - a->audio_buf_tail;
    if (first >= len) {
        memcpy(dst, a->audio_buf + a->audio_buf_tail, len);
    } else {
        memcpy(dst, a->audio_buf + a->audio_buf_tail, first);
        memcpy(dst + first, a->audio_buf, len - first);
    }
    a->audio_buf_tail = (a->audio_buf_tail + len) % AUDIO_BUF_CAP;
    a->audio_buf_size -= len;
}

static void audio_callback(void *userdata, Uint8 *stream, int len) {
    struct app *a = (struct app *)userdata;
    if (a->audio_buf_size >= len) {
        ring_read(a, stream, len);
    } else {
        int available = a->audio_buf_size;
        if (available > 0) ring_read(a, stream, available);
        memset(stream + available, 0, len - available);
    }
}

/* Keep the output device closed while Receiver is waiting for a Sender.  On
 * macOS an open SDL output device is enough for coreaudiod to assert
 * PreventUserIdleSystemSleep, even when the callback only produces silence.
 * Opening lazily also means sessions with audio disabled never touch the
 * system output device. */
static int tb_audio_open_for_frame(struct app *a) {
    if (!a) return 0;
    if (a->audio_device != 0) return 1;

    uint64_t now = now_ms();
    if (now < a->audio_retry_after_ms) return 0;

    SDL_AudioSpec spec;
    SDL_zero(spec);
    spec.freq = 48000;
    spec.format = AUDIO_S16LSB;
    spec.channels = 2;
    spec.samples = 1024;
    spec.callback = audio_callback;
    spec.userdata = a;

    SDL_AudioSpec obtained;
    SDL_zero(obtained);
    a->audio_device = SDL_OpenAudioDevice(NULL, 0, &spec, &obtained, 0);
    if (a->audio_device == 0) {
        /* Audio packets arrive frequently.  Avoid retrying (and logging) for
         * every packet if the output device is temporarily unavailable. */
        a->audio_retry_after_ms = now + 5000;
        fprintf(stderr, "[main] warning: SDL_OpenAudioDevice failed: %s; retrying in 5s\n",
                SDL_GetError());
        return 0;
    }

    a->audio_retry_after_ms = 0;
    fprintf(stderr,
            "[main] SDL audio device opened on first audio frame: "
            "48000Hz stereo 16-bit PCM (obtained %d samples)\n",
            obtained.samples);
    return 1;
}

static void tb_audio_close_for_idle(struct app *a) {
    if (!a) return;

    if (a->audio_device != 0) {
        SDL_CloseAudioDevice(a->audio_device);
        a->audio_device = 0;
        fprintf(stderr, "[main] SDL audio device closed for idle Receiver\n");
    }

    a->audio_buf_head = 0;
    a->audio_buf_tail = 0;
    a->audio_buf_size = 0;
    a->audio_retry_after_ms = 0;
}

/* Drive the receiver's master output volume knob (with the system volume HUD).
 * level is clamped to 0.0..1.0. Sets the default output device's scalar volume,
 * preferring the master element and falling back to per-channel when a device
 * has no master volume control. Safe to call from the network/parser thread. */
static AudioDeviceID tb_default_output_device(void) {
    AudioObjectPropertyAddress dev_addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &dev_addr, 0, NULL,
                                   &size, &device) != noErr) {
        return kAudioObjectUnknown;
    }
    return device;
}

static int tb_get_system_volume(double *level) {
    AudioDeviceID device = tb_default_output_device();
    if (device == kAudioObjectUnknown) return 0;

    AudioObjectPropertyAddress vol_addr = {
        kAudioDevicePropertyVolumeScalar,
        kAudioDevicePropertyScopeOutput,
        kAudioObjectPropertyElementMain
    };
    /* Element 0 is the master; devices without one report on channel 1. */
    for (UInt32 element = 0; element <= 1; element++) {
        vol_addr.mElement = element;
        Float32 vol = 0;
        UInt32 size = sizeof(vol);
        if (AudioObjectHasProperty(device, &vol_addr) &&
            AudioObjectGetPropertyData(device, &vol_addr, 0, NULL, &size, &vol) == noErr) {
            *level = vol;
            return 1;
        }
    }
    return 0;
}

static void tb_set_system_volume(double level) {
    if (level < 0.0) level = 0.0;
    if (level > 1.0) level = 1.0;
    Float32 vol = (Float32)level;

    AudioDeviceID device = tb_default_output_device();
    if (device == kAudioObjectUnknown) return;

    AudioObjectPropertyAddress vol_addr = {
        kAudioDevicePropertyVolumeScalar,
        kAudioDevicePropertyScopeOutput,
        kAudioObjectPropertyElementMain   /* element 0 = master */
    };
    Boolean settable = false;
    if (AudioObjectHasProperty(device, &vol_addr) &&
        AudioObjectIsPropertySettable(device, &vol_addr, &settable) == noErr &&
        settable) {
        AudioObjectSetPropertyData(device, &vol_addr, 0, NULL, sizeof(vol), &vol);
        return;
    }

    /* No master element — set the left/right channels individually. */
    for (UInt32 ch = 1; ch <= 2; ch++) {
        vol_addr.mElement = ch;
        settable = false;
        if (AudioObjectHasProperty(device, &vol_addr) &&
            AudioObjectIsPropertySettable(device, &vol_addr, &settable) == noErr &&
            settable) {
            AudioObjectSetPropertyData(device, &vol_addr, 0, NULL, sizeof(vol), &vol);
        }
    }
}

/* Volume from before the session's first change, restored however it ends. */
static int g_volume_restore_pending = 0;
static double g_volume_restore_level = 0.0;

static void tb_restore_system_volume(void) {
    if (!g_volume_restore_pending) return;
    g_volume_restore_pending = 0;
    tb_set_system_volume(g_volume_restore_level);
}

static void tb_apply_session_volume(double level) {
    if (!g_volume_restore_pending) {
        g_volume_restore_pending = tb_get_system_volume(&g_volume_restore_level);
    }
    tb_set_system_volume(level);
}

/* ---- Callbacks: parser → decoder ------------------------------------- */

static void on_packet(uint8_t type, const uint8_t *payload, size_t len, void *ud) {
    struct app *a = (struct app *)ud;
    /* Sign-in screen mode: nobody is logged in and the connected device is
     * unknown, so it gets a picture and sound only. Mouse, keyboard and
     * clipboard data and changes to the iMac's volume, brightness, Night
     * Shift and True Tone are ignored. */
    if (a->signin_mode && tb_signin_blocks_packet(type)) {
        const uint64_t bit = 1ULL << (type & 63);
        if (!(a->signin_ignored_logged & bit)) {
            a->signin_ignored_logged |= bit;
            fprintf(stderr, "[signin] ignoring packets of type 0x%02x\n", type);
        }
        return;
    }
    switch (type) {
    case TB_PKT_UI_LANGUAGE:
        {
            char ui_language[16];
            ui_language[0] = '\0';
            extract_json_string_field(payload, len, "\"uiLanguage\"", ui_language, sizeof(ui_language));
            if (ui_language[0] != '\0') {
                snprintf(a->sender_ui_language, sizeof(a->sender_ui_language), "%s", ui_language);
                if (strcmp(a->language_pref, "auto") == 0) {
                    tb_i18n_set_runtime_language(ui_language);
                }
                if (a->client_fd < 0 || !a->have_video_frame) {
                    tb_refresh_idle_localized_strings(a);
                }
            }
        }
        break;
    case TB_PKT_HELLO_RECEIVER:
        extract_json_string_field(payload, len, "\"senderName\"", a->sender_text, sizeof(a->sender_text));
        {
            char ui_language[16];
            ui_language[0] = '\0';
            extract_json_string_field(payload, len, "\"uiLanguage\"", ui_language, sizeof(ui_language));
            if (ui_language[0] != '\0') {
                snprintf(a->sender_ui_language, sizeof(a->sender_ui_language), "%s", ui_language);
                if (strcmp(a->language_pref, "auto") == 0) {
                    tb_i18n_set_runtime_language(ui_language);
                }
            }
        }
        if (a->sender_text[0] == '\0') {
            tb_copy_i18n(a->sender_text, sizeof(a->sender_text), "receiver.status.sender_connected");
        }
        {
            char sender_version[32];
            sender_version[0] = '\0';
            extract_json_string_field(payload, len, "\"appVersion\"", sender_version, sizeof(sender_version));
            tb_receiver_update_version_notice(a, sender_version);
        }
        {
            char preset[64];
            char source[64];
            char codec[64];
            int capture_w = 0;
            int capture_h = 0;
            preset[0] = '\0';
            source[0] = '\0';
            codec[0] = '\0';
            extract_json_string_field(payload, len, "\"capturePreset\"", preset, sizeof(preset));
            extract_json_string_field(payload, len, "\"captureSource\"", source, sizeof(source));
            extract_json_string_field(payload, len, "\"codec\"", codec, sizeof(codec));
            (void)extract_json_int_field(payload, len, "\"captureWidth\"", &capture_w);
            (void)extract_json_int_field(payload, len, "\"captureHeight\"", &capture_h);

            tb_set_receiver_mode_requested(a->mode_text, sizeof(a->mode_text), capture_w, capture_h, source, preset, codec);
        }
        a->session_active = 1;
        fprintf(stderr, "[main] hello from sender\n");
        tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.sender_connected_profile_sent");
        break;
    case TB_PKT_RAW_DPCM:
        a->session_active = 1;
        handle_raw_dpcm(a, payload, len);
        break;
    case TB_PKT_CREATE_SESSION_ACK:
        a->session_active = 1;
        fprintf(stderr, "[main] sender session ack: %.*s\n", (int)len, (const char *)payload);
        {
            /* A Sender that labels its colour space (experimental) names it
             * here, before the first frame; older Senders leave the layer
             * untagged as before. */
            char color_space[32] = "";
            extract_json_string_field(payload, len, "\"colorSpace\"", color_space, sizeof(color_space));
            a->color_space = tb_disp_color_managed(a->disp)
                ? tb_color_space_from_name(color_space[0] ? color_space : NULL)
                : TB_COLOR_SPACE_UNMANAGED;
            tb_disp_set_color_space(a->disp, a->color_space);
            fprintf(stderr, "[main] video colour space: %s\n", tb_color_space_title(a->color_space));
            /* Shown in the statistics only; older Senders leave it out. */
            a->sender_latency[0] = '\0';
            extract_json_string_field(payload, len, "\"latency\"", a->sender_latency,
                                      sizeof(a->sender_latency));
        }
        tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.session_accepted_waiting_frames");
        break;
    case TB_PKT_PARAM_SETS:
        a->session_active = 1;
        /* tb_dec_set_param_sets is now a no-op if the sets are unchanged,
         * so we don't spam a log line per keyframe. */
        tb_dec_set_param_sets(a->dec, payload, len);
        break;
    case TB_PKT_FRAME:
        a->session_active = 1;
        tb_dec_feed_frame(a->dec, payload, len);
        break;
    case TB_PKT_RAW_FRAME:
        a->session_active = 1;
        handle_raw_frame(a, payload, len);
        break;
    case TB_PKT_RAW_REGIONS:
        a->session_active = 1;
        handle_raw_regions(a, payload, len, 0);
        break;
    case TB_PKT_RAW_REGIONS_PART:
        a->session_active = 1;
        handle_raw_regions(a, payload, len, 1);
        break;
    case TB_PKT_CURSOR:
        {
            int x = 0;
            int y = 0;
            int w = 0;
            int h = 0;
            int visible = 0;
            int type = 0;
            int large = 0;
            (void)extract_json_int_field(payload, len, "\"x\"", &x);
            (void)extract_json_int_field(payload, len, "\"y\"", &y);
            (void)extract_json_int_field(payload, len, "\"width\"", &w);
            (void)extract_json_int_field(payload, len, "\"height\"", &h);
            (void)extract_json_bool_field(payload, len, "\"visible\"", &visible);
            (void)extract_json_int_field(payload, len, "\"type\"", &type);
            (void)extract_json_bool_field(payload, len, "\"large\"", &large);
            tb_disp_set_cursor(a->disp, x, y, w, h, visible, type, large);
        }
        break;
    case TB_PKT_BRIGHTNESS:
        {
            double level = 1.0;
            (void)extract_json_double_field(payload, len, "\"level\"", &level);
            tb_disp_set_brightness(a->disp, level);
        }
        break;
    case TB_PKT_DISPLAY_TWEAKS:
        {
            /* Absent fields are left alone rather than defaulted, so the sender
             * can change one without disturbing the other. */
            int night = 0, tone = 0;
            if (extract_json_bool_field(payload, len, "\"nightShift\"", &night)) {
                tb_night_shift_set(night);
            }
            if (extract_json_bool_field(payload, len, "\"trueTone\"", &tone)) {
                tb_true_tone_set(tone);
            }
        }
        break;
    case TB_PKT_CLIPBOARD:
        {
            char text[4096];
            extract_json_string_field(payload, len, "\"text\"", text, sizeof(text));
            tb_receiver_set_clipboard_text(text);
        }
        break;
    case TB_PKT_VOLUME:
        {
            double level = 1.0;
            (void)extract_json_double_field(payload, len, "\"level\"", &level);
            tb_apply_session_volume(level);
        }
        break;
    case TB_PKT_AUDIO_FRAME:
        {
            int opened_for_frame = a->audio_device == 0;
            if (!tb_audio_open_for_frame(a)) break;

            SDL_LockAudioDevice(a->audio_device);

            // Limit audio backlog to 150ms (150 * 192 = 28800 bytes) to cushion
            // against network / scheduling jitter while still keeping playout tight.
            const int cap_bytes = 28800;
            if (a->audio_buf_size + len > cap_bytes) {
                int excess = (a->audio_buf_size + len) - cap_bytes;
                a->audio_buf_tail = (a->audio_buf_tail + excess) % AUDIO_BUF_CAP;
                a->audio_buf_size -= excess;
            }

            // Write payload to circular buffer
            if (a->audio_buf_size + (int)len <= AUDIO_BUF_CAP) {
                int first = AUDIO_BUF_CAP - a->audio_buf_head;
                if (first >= (int)len) {
                    memcpy(a->audio_buf + a->audio_buf_head, payload, len);
                } else {
                    memcpy(a->audio_buf + a->audio_buf_head, payload, first);
                    memcpy(a->audio_buf, payload + first, len - first);
                }
                a->audio_buf_head = (a->audio_buf_head + (int)len) % AUDIO_BUF_CAP;
                a->audio_buf_size += (int)len;
            }

            SDL_UnlockAudioDevice(a->audio_device);

            /* SDL opens devices paused.  Queue the first packet before
             * starting playback so the callback does not begin with silence. */
            if (opened_for_frame) SDL_PauseAudioDevice(a->audio_device, 0);
        }
        break;
    case TB_PKT_INPUT_EVENT:
        tb_receiver_apply_input_event(payload, len);
        break;
    case TB_PKT_INPUT_CONTROL:
        /* Never reached in sign-in screen mode (see the top of this
         * function): the iMac's keyboard and mouse never control the Mac, so
         * nobody at the locked iMac can use it. */
        tb_receiver_apply_input_control_mode(a, payload, len);
        break;
    case TB_PKT_HEARTBEAT:
        break;
    case TB_PKT_TEST_DATA:
        /* Performance test data; discard */
        break;
    case TB_PKT_TEARDOWN:
        tb_connection_log("sender_teardown", 0);
        fprintf(stderr, "[main] teardown requested by sender\n");
        tb_copy_i18n(a->status_text, sizeof(a->status_text), "receiver.status.session_closed_by_sender");
        a->close_requested = 1;
        break;
    default:
        fprintf(stderr, "[main] unknown pkt type=0x%02x\n", type);
        break;
    }
}

/* ---- Networking helpers ---------------------------------------------- */

/* Yield between packets after this budget. A single synchronous decode may
 * take longer; never discard encoded frames to meet the deadline. Applies to
 * the main connection and to each parallel data connection. */
#define TB_DRAIN_BUDGET_MS 8

struct tb_drain_budget {
    struct app *app;
    uint64_t deadline_ms;
};

static int drain_should_yield(void *ud) {
    struct tb_drain_budget *budget = ud;
    return budget->app->close_requested || now_ms() >= budget->deadline_ms;
}

static int drain_fd(struct app *a, int fd, struct tb_parser *parser) {
    /* Shared by all connections; the receiver reads them on one thread. */
    static uint8_t buf[1024 * 1024];
    int saw_data = 0;
    struct tb_drain_budget budget = { a, now_ms() + TB_DRAIN_BUDGET_MS };
    if (a->close_requested) return 0;
    size_t buffered = parser->len;
    int parsed = tb_parser_feed_until(parser, NULL, 0, drain_should_yield, &budget);
    if (parsed < 0) return -1;
    if (parser->len < buffered) saw_data = 1;
    if (parsed > 0) return saw_data;
    for (;;) {
        if (drain_should_yield(&budget)) return saw_data;
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) {
            saw_data = 1;
            a->stats_bytes += (uint64_t)n;
            parsed = tb_parser_feed_until(parser, buf, (size_t)n, drain_should_yield, &budget);
            if (parsed < 0) return -1;
            if (parsed > 0) return saw_data;
        } else if (n == 0) {
            return -1;  /* peer closed */
        } else {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) return saw_data;
            perror("[main] read");
            return -1;
        }
    }
}

static int drain_socket(struct app *a) {
    return drain_fd(a, a->client_fd, &a->parser);
}

/* ---- Parallel data streams ------------------------------------------- */

static void on_data_stream_packet(uint8_t type, const uint8_t *payload, size_t len, void *ud) {
    struct tb_data_stream *stream = (struct tb_data_stream *)ud;
    struct app *a = stream->app;
    if (stream->rejected) return;
    if (!stream->accepted) {
        char token[40];
        token[0] = '\0';
        if (type == TB_PKT_DATA_STREAM_HELLO) {
            extract_json_string_field(payload, len, "\"token\"", token, sizeof(token));
        }
        if (token[0] != '\0' && a->stream_token[0] != '\0' &&
            strcmp(token, a->stream_token) == 0) {
            stream->accepted = 1;
            stream->parser.max_packet = 0;
            fprintf(stderr, "[main] data stream connected\n");
        } else {
            stream->rejected = 1;
        }
        return;
    }
    switch (type) {
    case TB_PKT_RAW_REGIONS_PART:
        handle_raw_regions(a, payload, len, 1);
        break;
    case TB_PKT_RAW_REGIONS:
        handle_raw_regions(a, payload, len, 0);
        break;
    default:
        break;
    }
}

static void close_data_stream(struct tb_data_stream *stream) {
    if (stream->fd >= 0) close(stream->fd);
    stream->fd = -1;
    stream->accepted = 0;
    stream->rejected = 0;
    tb_parser_free(&stream->parser);
}

static void close_data_streams(struct app *a) {
    for (int i = 0; i < TB_MAX_DATA_STREAMS; ++i) close_data_stream(&a->data_streams[i]);
}

/* While a session runs, further connections may be data streams of the same
 * sender. They are accepted here and dropped unless their first packet
 * carries the session's stream token. */
static void accept_data_streams(struct app *a, uint64_t t) {
    for (;;) {
        int c = tb_net_accept(a->server_fd);
        if (c < 0) return;
        struct tb_data_stream *slot = NULL;
        for (int i = 0; i < TB_MAX_DATA_STREAMS; ++i) {
            if (a->data_streams[i].fd < 0) { slot = &a->data_streams[i]; break; }
        }
        if (!slot) {
            close(c);
            continue;
        }
        /* Data connections carry whole uncompressed frames: large buffer. */
        tb_net_set_large_rcvbuf(c);
        slot->fd = c;
        slot->accepted = 0;
        slot->rejected = 0;
        slot->opened_ms = t;
        slot->app = a;
        tb_parser_init(&slot->parser, on_data_stream_packet, slot);
        /* Until the first packet proved the session's token, the connection
         * may only send that small hello, so a stranger cannot make the
         * Receiver buffer a large packet. */
        slot->parser.max_packet = TB_DATA_STREAM_HELLO_MAX_BYTES;
    }
}

static int drain_data_streams(struct app *a, uint64_t t) {
    int activity = 0;
    for (int i = 0; i < TB_MAX_DATA_STREAMS; ++i) {
        struct tb_data_stream *stream = &a->data_streams[i];
        if (stream->fd < 0) continue;
        const int result = drain_fd(a, stream->fd, &stream->parser);
        if (result < 0 || stream->rejected ||
            (!stream->accepted && t - stream->opened_ms > 2000)) {
            fprintf(stderr, "[main] data stream closed%s\n",
                    stream->rejected ? " (wrong token)" : "");
            close_data_stream(stream);
            continue;
        }
        if (result > 0) activity = 1;
    }
    return activity;
}

static void write_be32(uint8_t *dst, uint32_t value) {
    dst[0] = (uint8_t)((value >> 24) & 0xff);
    dst[1] = (uint8_t)((value >> 16) & 0xff);
    dst[2] = (uint8_t)((value >> 8) & 0xff);
    dst[3] = (uint8_t)(value & 0xff);
}

static int send_all(int fd, const uint8_t *buf, size_t len) {
    /* Bound the EAGAIN retry loop: this runs on the event-loop thread, so an
     * unresponsive reader (half-open peer, saturated link) must not wedge
     * rendering and quit handling forever. 2s of zero progress means the
     * session is effectively dead; give up and let the caller/watchdog
     * tear it down. */
    const uint64_t deadline_ms = now_ms() + 2000;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (now_ms() >= deadline_ms) {
                fprintf(stderr, "[net] send stalled for 2s; dropping write\n");
                return -1;
            }
            usleep(1000);
            continue;
        }
        return -1;
    }
    return 0;
}

/* Tells the Sender that the session was ended here on purpose, so it shows
 * that and does not reconnect by itself. */
static void tb_receiver_send_teardown(int fd, const char *reason) {
    if (fd < 0) return;
    char json[96];
    const int json_len = snprintf(json, sizeof(json), "{\"reason\":\"%s\"}", reason ? reason : "");
    if (json_len <= 0 || (size_t)json_len >= sizeof(json)) return;
    uint8_t packet[5 + sizeof(json)];
    write_be32(packet, (uint32_t)json_len + 1u);
    packet[4] = TB_PKT_TEARDOWN;
    memcpy(packet + 5, json, (size_t)json_len);
    (void)send_all(fd, packet, 5u + (size_t)json_len);
}

static void tb_receiver_send_input_event(struct app *a,
                                         const char *kind,
                                         int has_dx, int dx,
                                         int has_dy, int dy,
                                         int has_scroll_x, int scroll_x,
                                         int has_scroll_y, int scroll_y,
                                         int has_key_code, uint16_t key_code) {
    if (!a || a->client_fd < 0) return;
    if (strcmp(a->input_control_mode, "receiverMaster") != 0) return;

    char json[256];
    int len = snprintf(json, sizeof(json), "{\"kind\":\"%s\"", kind ? kind : "");
    if (len <= 0 || (size_t)len >= sizeof(json)) return;

    if (has_dx) len += snprintf(json + len, sizeof(json) - (size_t)len, ",\"dx\":%d", dx);
    if (has_dy) len += snprintf(json + len, sizeof(json) - (size_t)len, ",\"dy\":%d", dy);
    if (has_scroll_x) len += snprintf(json + len, sizeof(json) - (size_t)len, ",\"scrollX\":%d", scroll_x);
    if (has_scroll_y) len += snprintf(json + len, sizeof(json) - (size_t)len, ",\"scrollY\":%d", scroll_y);
    if (has_key_code) len += snprintf(json + len, sizeof(json) - (size_t)len, ",\"keyCode\":%u", (unsigned int)key_code);
    len += snprintf(json + len, sizeof(json) - (size_t)len, "}");
    if (len <= 0 || (size_t)len >= sizeof(json)) return;

    uint8_t pkt[4 + 1 + sizeof(json)];
    write_be32(pkt, (uint32_t)(1 + len));
    pkt[4] = TB_PKT_INPUT_EVENT;
    memcpy(pkt + 5, json, (size_t)len);
    a->input_events_sent += 1;
    if (tb_should_log_input_event(a->input_events_sent)) {
        tb_receiver_input_log("[input][receiver->sender] send #%llu kind=%s dx=%d dy=%d sx=%d sy=%d key=%u mode=%s",
                              (unsigned long long)a->input_events_sent,
                              kind ? kind : "?",
                              has_dx ? dx : 0,
                              has_dy ? dy : 0,
                              has_scroll_x ? scroll_x : 0,
                              has_scroll_y ? scroll_y : 0,
                              has_key_code ? (unsigned int)key_code : 0,
                              a->input_control_mode);
    }
    (void)send_all(a->client_fd, pkt, 5 + (size_t)len);
}

static void tb_receiver_send_input_button_event(struct app *a,
                                                const char *kind,
                                                int click_count) {
    if (!a || a->client_fd < 0) return;
    if (strcmp(a->input_control_mode, "receiverMaster") != 0) return;

    if (click_count < 1) click_count = 1;
    if (click_count > 3) click_count = 3;

    char json[128];
    int len = snprintf(json, sizeof(json),
                       "{\"kind\":\"%s\",\"clickCount\":%d}",
                       kind ? kind : "",
                       click_count);
    if (len <= 0 || (size_t)len >= sizeof(json)) return;

    uint8_t pkt[4 + 1 + sizeof(json)];
    write_be32(pkt, (uint32_t)(1 + len));
    pkt[4] = TB_PKT_INPUT_EVENT;
    memcpy(pkt + 5, json, (size_t)len);
    a->input_events_sent += 1;
    if (tb_should_log_input_event(a->input_events_sent)) {
        tb_receiver_input_log("[input][receiver->sender] send #%llu kind=%s dx=%d dy=%d sx=%d sy=%d key=%u mode=%s",
                              (unsigned long long)a->input_events_sent,
                              kind ? kind : "?",
                              0,
                              0,
                              0,
                              0,
                              0,
                              a->input_control_mode);
    }
    (void)send_all(a->client_fd, pkt, 5 + (size_t)len);
}

static void tb_receiver_send_target_switch(struct app *a, int direction) {
    tb_receiver_send_input_event(a,
                                 direction < 0 ? "switchPrevTarget" : "switchNextTarget",
                                 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
}

static void tb_receiver_sync_modifier_state(struct app *a,
                                            int command_down,
                                            int shift_down,
                                            int option_down,
                                            int control_down,
                                            int caps_down) {
    if (!a) return;

    struct {
        int *state;
        int desired;
        uint16_t key_code;
    } modifiers[] = {
        { &a->sent_command_down, command_down, 55 },
        { &a->sent_shift_down,   shift_down,   56 },
        { &a->sent_option_down,  option_down,  58 },
        { &a->sent_control_down, control_down, 59 },
        { &a->sent_caps_down,    caps_down,    57 }
    };

    for (size_t i = 0; i < sizeof(modifiers) / sizeof(modifiers[0]); i++) {
        if (*modifiers[i].state == modifiers[i].desired) continue;
        tb_receiver_send_input_event(a,
                                     modifiers[i].desired ? "keyDown" : "keyUp",
                                     0, 0, 0, 0, 0, 0, 0, 0, 1, modifiers[i].key_code);
        *modifiers[i].state = modifiers[i].desired;
    }
}

static void tb_receiver_send_space_switch(struct app *a, int direction) {
    tb_receiver_send_input_event(a,
                                 direction < 0 ? "switchPrevSpace" : "switchNextSpace",
                                 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
}

static void tb_receiver_space_switch_callback(int direction, void *context) {
    struct app *a = (struct app *)context;
    if (!a || strcmp(a->input_control_mode, "receiverMaster") != 0 || a->client_fd < 0) return;
    tb_receiver_send_space_switch(a, direction);
}

static void tb_receiver_send_deactivate_control(struct app *a) {
    tb_receiver_send_input_event(a,
                                 "deactivateInputControl",
                                 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
}

static CGEventRef tb_receiver_input_tap_callback(CGEventTapProxy proxy,
                                                 CGEventType type,
                                                 CGEventRef event,
                                                 void *user_info) {
    (void)proxy;
    struct app *a = (struct app *)user_info;
    if (!a) return event;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (a->input_tap) CGEventTapEnable(a->input_tap, true);
        return event;
    }

    if (strcmp(a->input_control_mode, "receiverMaster") != 0) return event;

    /* Only drive the sender while the user is actually on the shared display
     * window's Space. The global tap also sees events from other receiver
     * Spaces; forwarding those would make the sender's cursor jump while the
     * user is doing local work on the receiver. When the window is on a
     * different Space, pass the event through untouched and forward nothing. */
    if (!tb_disp_window_on_active_space(a->disp)) return event;

    int should_consume = 0;

    switch (type) {
    case kCGEventMouseMoved:
    case kCGEventLeftMouseDragged:
    case kCGEventRightMouseDragged:
    case kCGEventOtherMouseDragged: {
        int dx = (int)CGEventGetIntegerValueField(event, kCGMouseEventDeltaX);
        int dy = (int)CGEventGetIntegerValueField(event, kCGMouseEventDeltaY);
        CGPoint location = CGEventGetLocation(event);
        CGRect bounds = CGDisplayBounds(CGMainDisplayID());
        uint64_t now = now_ms();
        if (now - a->last_target_switch_ms > 450) {
            if (location.x <= CGRectGetMinX(bounds) + 2.0 && dx < 0) {
                a->last_target_switch_ms = now;
                tb_receiver_send_target_switch(a, -1);
                should_consume = a->input_tap_consumes_events;
                break;
            }
            if (location.x >= CGRectGetMaxX(bounds) - 2.0 && dx > 0) {
                a->last_target_switch_ms = now;
                tb_receiver_send_target_switch(a, 1);
                should_consume = a->input_tap_consumes_events;
                break;
            }
        }
        const char *kind = "move";
        if (type == kCGEventLeftMouseDragged) kind = "leftDrag";
        else if (type == kCGEventRightMouseDragged) kind = "rightDrag";
        else if (type == kCGEventOtherMouseDragged) kind = "otherDrag";
        tb_receiver_send_input_event(a, kind, 1, dx, 1, dy, 0, 0, 0, 0, 0, 0);
        should_consume = a->input_tap_consumes_events;
        break;
    }
    case kCGEventLeftMouseDown:
        tb_receiver_send_input_button_event(
            a,
            "leftDown",
            (int)CGEventGetIntegerValueField(event, kCGMouseEventClickState));
        should_consume = a->input_tap_consumes_events;
        break;
    case kCGEventLeftMouseUp:
        tb_receiver_send_input_button_event(
            a,
            "leftUp",
            (int)CGEventGetIntegerValueField(event, kCGMouseEventClickState));
        should_consume = a->input_tap_consumes_events;
        break;
    case kCGEventRightMouseDown:
        tb_receiver_send_input_button_event(
            a,
            "rightDown",
            (int)CGEventGetIntegerValueField(event, kCGMouseEventClickState));
        should_consume = a->input_tap_consumes_events;
        break;
    case kCGEventRightMouseUp:
        tb_receiver_send_input_button_event(
            a,
            "rightUp",
            (int)CGEventGetIntegerValueField(event, kCGMouseEventClickState));
        should_consume = a->input_tap_consumes_events;
        break;
    case kCGEventOtherMouseDown:
        tb_receiver_send_input_button_event(
            a,
            "otherDown",
            (int)CGEventGetIntegerValueField(event, kCGMouseEventClickState));
        should_consume = a->input_tap_consumes_events;
        break;
    case kCGEventOtherMouseUp:
        tb_receiver_send_input_button_event(
            a,
            "otherUp",
            (int)CGEventGetIntegerValueField(event, kCGMouseEventClickState));
        should_consume = a->input_tap_consumes_events;
        break;
    case kCGEventScrollWheel: {
        int sx = (int)CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis2);
        int sy = (int)CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1);
        int point_sx = (int)CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2);
        int point_sy = (int)CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1);
        int is_continuous = (int)CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous);
        CGEventFlags flags = CGEventGetFlags(event);
        const CGEventFlags effective_flags = flags & ~kCGEventFlagMaskSecondaryFn;
        uint64_t now = now_ms();
        if ((effective_flags & kCGEventFlagMaskAlternate) &&
            (llabs((long long)point_sx) > llabs((long long)point_sy) * 2 || llabs((long long)sx) > llabs((long long)sy) * 2) &&
            now - a->last_space_switch_ms > 300) {
            int direction = 0;
            if (point_sx != 0) direction = point_sx > 0 ? 1 : -1;
            else if (sx != 0) direction = sx > 0 ? 1 : -1;
            if (direction != 0) {
                a->last_space_switch_ms = now;
                a->space_gesture_accum_x = 0;
                tb_receiver_send_space_switch(a, direction);
                should_consume = a->input_tap_consumes_events;
                break;
            }
        }
        if (is_continuous &&
            (point_sx != 0 || point_sy != 0) &&
            llabs((long long)point_sx) > llabs((long long)point_sy) * 2) {
            if (now - a->last_space_gesture_ms > 250) {
                a->space_gesture_accum_x = 0;
            }
            a->last_space_gesture_ms = now;
            a->space_gesture_accum_x += point_sx;
            if (llabs((long long)a->space_gesture_accum_x) >= 45 &&
                now - a->last_space_switch_ms > 450) {
                a->last_space_switch_ms = now;
                tb_receiver_send_space_switch(a, a->space_gesture_accum_x > 0 ? 1 : -1);
                a->space_gesture_accum_x = 0;
            }
            should_consume = a->input_tap_consumes_events;
            break;
        }
        if (now - a->last_space_gesture_ms > 250) {
            a->space_gesture_accum_x = 0;
        }
        tb_receiver_send_input_event(a, "scroll", 0, 0, 0, 0, 1, sx, 1, sy, 0, 0);
        should_consume = a->input_tap_consumes_events;
        break;
    }
    case kCGEventKeyDown: {
        uint16_t key_code = (uint16_t)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        CGEventFlags flags = CGEventGetFlags(event);
        const CGEventFlags effective_flags = flags & ~kCGEventFlagMaskSecondaryFn;
        tb_receiver_sync_modifier_state(a,
                                        (effective_flags & kCGEventFlagMaskCommand) != 0,
                                        (effective_flags & kCGEventFlagMaskShift) != 0,
                                        (effective_flags & kCGEventFlagMaskAlternate) != 0,
                                        (effective_flags & kCGEventFlagMaskControl) != 0,
                                        (effective_flags & kCGEventFlagMaskAlphaShift) != 0);
        if ((flags & kCGEventFlagMaskControl) &&
            (flags & kCGEventFlagMaskAlternate) &&
            (flags & kCGEventFlagMaskCommand) &&
            key_code == 40) {
            tb_receiver_send_deactivate_control(a);
            should_consume = a->input_tap_consumes_events;
            break;
        }
        if ((effective_flags & kCGEventFlagMaskControl) && (effective_flags & kCGEventFlagMaskCommand)) {
            if (key_code == 123) {
                tb_receiver_send_target_switch(a, -1);
                should_consume = a->input_tap_consumes_events;
                break;
            }
            if (key_code == 124) {
                tb_receiver_send_target_switch(a, 1);
                should_consume = a->input_tap_consumes_events;
                break;
            }
        }
        tb_receiver_send_input_event(a, "keyDown", 0, 0, 0, 0, 0, 0, 0, 0, 1, key_code);
        should_consume = a->input_tap_consumes_events;
        break;
    }
    case kCGEventKeyUp:
    {
        uint16_t key_code = (uint16_t)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        CGEventFlags flags = CGEventGetFlags(event);
        const CGEventFlags effective_flags = flags & ~kCGEventFlagMaskSecondaryFn;
        tb_receiver_sync_modifier_state(a,
                                        (effective_flags & kCGEventFlagMaskCommand) != 0,
                                        (effective_flags & kCGEventFlagMaskShift) != 0,
                                        (effective_flags & kCGEventFlagMaskAlternate) != 0,
                                        (effective_flags & kCGEventFlagMaskControl) != 0,
                                        (effective_flags & kCGEventFlagMaskAlphaShift) != 0);
        if ((flags & kCGEventFlagMaskControl) &&
            (flags & kCGEventFlagMaskAlternate) &&
            (flags & kCGEventFlagMaskCommand) &&
            key_code == 40) {
            should_consume = a->input_tap_consumes_events;
            break;
        }
        if ((effective_flags & kCGEventFlagMaskControl) && (effective_flags & kCGEventFlagMaskCommand) &&
            (key_code == 123 || key_code == 124)) {
            should_consume = a->input_tap_consumes_events;
            break;
        }
        tb_receiver_send_input_event(a, "keyUp", 0, 0, 0, 0, 0, 0, 0, 0, 1, key_code);
        should_consume = a->input_tap_consumes_events;
        break;
    }
    case kCGEventFlagsChanged: {
        CGEventFlags flags = CGEventGetFlags(event);
        const CGEventFlags effective_flags = flags & ~kCGEventFlagMaskSecondaryFn;
        should_consume = a->input_tap_consumes_events;
        tb_receiver_sync_modifier_state(a,
                                        (effective_flags & kCGEventFlagMaskCommand) != 0,
                                        (effective_flags & kCGEventFlagMaskShift) != 0,
                                        (effective_flags & kCGEventFlagMaskAlternate) != 0,
                                        (effective_flags & kCGEventFlagMaskControl) != 0,
                                        (effective_flags & kCGEventFlagMaskAlphaShift) != 0);
        break;
    }
    default:
        break;
    }

    return should_consume ? NULL : event;
}

static void tb_receiver_stop_input_tap(struct app *a) {
    if (!a) return;
    if (a->input_tap_source) {
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), a->input_tap_source, kCFRunLoopCommonModes);
        CFRelease(a->input_tap_source);
        a->input_tap_source = NULL;
    }
    if (a->input_tap) {
        CFMachPortInvalidate(a->input_tap);
        CFRelease(a->input_tap);
        a->input_tap = NULL;
    }
    a->input_tap_consumes_events = 0;
}

static void tb_receiver_start_input_tap(struct app *a) {
    if (!a || a->input_tap) return;

    if (!tb_receiver_input_monitoring_trusted()) {
        return;
    }

    const int can_consume = tb_receiver_accessibility_trusted() ? 1 : 0;
    CGEventTapOptions tap_options = can_consume ? kCGEventTapOptionDefault : kCGEventTapOptionListenOnly;

    CGEventMask mask =
        CGEventMaskBit(kCGEventMouseMoved) |
        CGEventMaskBit(kCGEventLeftMouseDragged) |
        CGEventMaskBit(kCGEventRightMouseDragged) |
        CGEventMaskBit(kCGEventOtherMouseDragged) |
        CGEventMaskBit(kCGEventLeftMouseDown) |
        CGEventMaskBit(kCGEventLeftMouseUp) |
        CGEventMaskBit(kCGEventRightMouseDown) |
        CGEventMaskBit(kCGEventRightMouseUp) |
        CGEventMaskBit(kCGEventOtherMouseDown) |
        CGEventMaskBit(kCGEventOtherMouseUp) |
        CGEventMaskBit(kCGEventScrollWheel) |
        CGEventMaskBit(kCGEventKeyDown) |
        CGEventMaskBit(kCGEventKeyUp) |
        CGEventMaskBit(kCGEventFlagsChanged);

    a->input_tap = CGEventTapCreate(
        kCGHIDEventTap,
        kCGHeadInsertEventTap,
        tap_options,
        mask,
        tb_receiver_input_tap_callback,
        a
    );
    if (!a->input_tap) {
        tb_receiver_input_log("[input] global event tap unavailable; will fall back to SDL window input");
        return;
    }

    a->input_tap_source = CFMachPortCreateRunLoopSource(NULL, a->input_tap, 0);
    if (!a->input_tap_source) {
        tb_receiver_stop_input_tap(a);
        tb_receiver_input_log("[input] failed to create runloop source for event tap; using SDL fallback");
        return;
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), a->input_tap_source, kCFRunLoopCommonModes);
    CGEventTapEnable(a->input_tap, true);
    a->input_tap_consumes_events = can_consume;
    tb_receiver_input_log("[input] global event tap enabled for receiverMaster mode (consume=%s)",
                          can_consume ? "true" : "false");
}

static void tb_receiver_refresh_input_capture(struct app *a) {
    if (!a) return;
    if (strcmp(a->input_control_mode, "receiverMaster") == 0 && a->client_fd >= 0) {
        const int wants_global_tap = tb_receiver_input_monitoring_trusted() ? 1 : 0;
        const int wants_consume = tb_receiver_accessibility_trusted() ? 1 : 0;
        if (a->input_tap && (!wants_global_tap || a->input_tap_consumes_events != wants_consume)) {
            tb_receiver_stop_input_tap(a);
        }
        tb_receiver_start_input_tap(a);
        tb_disp_set_input_intercept_active(a->disp, 1);
        tb_disp_set_input_capture_active(a->disp, a->input_tap == NULL ? 1 : 0);
        tb_gesture_bridge_set_active(1);
        tb_receiver_input_log("[input] receiverMaster capture path = %s",
                              a->input_tap ? "global-tap" : "sdl-fallback");
    } else {
        tb_receiver_stop_input_tap(a);
        tb_disp_set_input_intercept_active(a->disp, 0);
        tb_disp_set_input_capture_active(a->disp, 0);
        tb_gesture_bridge_set_active(0);
        tb_receiver_input_log("[input] input capture disabled");
    }
}


/* Report Night Shift / True Tone back to the sender when they change, so its
 * menu reflects the panel's real state rather than only what it last asked for. */
static void tb_receiver_send_display_tweaks_if_changed(struct app *a) {
    if (a->client_fd < 0) return;

    const int night = tb_night_shift_supported() ? tb_night_shift_enabled() : 0;
    const int tone  = tb_true_tone_supported() ? tb_true_tone_enabled() : 0;
    if (night == a->reported_night_shift && tone == a->reported_true_tone) return;

    a->reported_night_shift = night;
    a->reported_true_tone = tone;

    char json[192];
    int len = snprintf(json, sizeof(json),
                       "{\"nightShift\":%s,\"trueTone\":%s}",
                       night ? "true" : "false",
                       tone ? "true" : "false");
    if (len <= 0 || (size_t)len >= sizeof(json)) return;

    uint8_t pkt[4 + 1 + sizeof(json)];
    write_be32(pkt, (uint32_t)(1 + len));
    pkt[4] = TB_PKT_DISPLAY_TWEAKS;
    memcpy(pkt + 5, json, (size_t)len);
    (void)send_all(a->client_fd, pkt, 5 + (size_t)len);
}

static void send_receiver_info(struct app *a) {
    struct tb_display_info info;
    if (tb_disp_get_info(a->disp, &info) < 0) return;

    struct tb_receiver_profile profile;
    if (tb_receiver_profile_from_dimensions(info.logical_w, info.logical_h,
                                            info.active_w, info.active_h,
                                            &profile) < 0) {
        return;
    }

    char escaped_name[256];
    size_t out = 0;
    for (size_t i = 0; info.name[i] != '\0' && out + 2 < sizeof(escaped_name); i++) {
        unsigned char c = (unsigned char)info.name[i];
        if (c == '"' || c == '\\') {
            escaped_name[out++] = '\\';
            escaped_name[out++] = (char)c;
        } else if (c >= 0x20) {
            escaped_name[out++] = (char)c;
        }
    }
    escaped_name[out] = '\0';

    char json[1536];
    int json_len = snprintf(
        json,
        sizeof(json),
        "{\"receiverName\":\"%s\",\"panelWidth\":%u,\"panelHeight\":%u,"
        "\"modeWidth\":%u,\"modeHeight\":%u,\"refreshRate\":60,"
        "\"hiDPI\":%s,\"captureWidth\":%u,\"captureHeight\":%u,"
        "\"supportsHEVCDecode\":%s,\"supportsHEVCSoftwareDecode\":%s,\"supportsRawNV12\":true,\"supportsRawRegions\":true,\"supportsRawLZ4\":true,\"supportsScaledRows\":true,\"supportsRawRGB10\":%s,"
        "\"appVersion\":\"" TB_RECEIVER_VERSION "\",\"rawDataStreams\":%d,\"streamToken\":\"%s\",\"inputMonitoringTrusted\":%s,\"accessibilityTrusted\":%s,"
        "\"supportsNightShift\":%s,\"supportsTrueTone\":%s,"
        "\"supportsColorSpaceTags\":%s,\"panelColorSpace\":\"%s\","
        "\"supportsDPCM\":%s,\"supportsDPCMAdaptiveColor\":%s}",
        escaped_name,
        profile.panel_w,
        profile.panel_h,
        profile.mode_w,
        profile.mode_h,
        profile.hi_dpi ? "true" : "false",
        profile.capture_w,
        profile.capture_h,
        tb_dec_supports_hevc_hwdecode() ? "true" : "false",
        tb_dec_supports_hevc_softwaredecode() ? "true" : "false",
        /* Full 10-bit colour only where it is shown in 10 bits (Metal);
         * otherwise the Sender uses the 10-bit dithered mode instead. */
        tb_disp_native_rgb10(a->disp) ? "true" : "false",
        TB_MAX_DATA_STREAMS,
        a->stream_token,
        tb_receiver_input_monitoring_trusted() ? "true" : "false",
        tb_receiver_accessibility_trusted() ? "true" : "false",
        tb_night_shift_supported() ? "true" : "false",
        tb_true_tone_supported() ? "true" : "false",
        /* Colour management needs the TargetBridge Metal renderer. */
        tb_disp_color_managed(a->disp) ? "true" : "false",
        tb_color_space_panel_name(tb_screen_supports_display_p3()),
        /* Lossless DPCM needs the GPU decoder of the TargetBridge Metal
         * renderer; it always understands the adaptive-colour extension. */
        tb_disp_supports_dpcm(a->disp) ? "true" : "false",
        tb_disp_supports_dpcm(a->disp) ? "true" : "false");
    if (json_len <= 0 || (size_t)json_len >= sizeof(json)) return;

    const size_t packet_len = 4 + 1 + (size_t)json_len;
    uint8_t *pkt = (uint8_t *)calloc(1, packet_len);
    if (!pkt) return;

    write_be32(pkt, (uint32_t)(1 + json_len));
    pkt[4] = TB_PKT_DISPLAY_PROFILE;
    memcpy(pkt + 5, json, (size_t)json_len);

    if (send_all(a->client_fd, pkt, packet_len) == 0) {
        fprintf(stderr,
                "[main] sent display profile: panel=%ux%u mode=%ux%u hidpi=%d name=%s\n",
                profile.panel_w, profile.panel_h, profile.mode_w, profile.mode_h,
                profile.hi_dpi, info.name);
    }
    free(pkt);
}

static void tb_receiver_update_window_visibility(struct app *a) {
    const int session = a->client_fd >= 0 && a->session_active;
    /* The window shows during a session and when requested: at start
     * ("Always show this window at start", in every app mode), from the menu,
     * or by opening the app again (Finder, Dock). */
    const int visible = session || a->window_requested;

    /* Runs on every pass of the main loop: only touch AppKit when something
     * changed (or once a second, to be safe). */
    static int last_visible = -1, last_session = -1, last_presentation = -1;
    static int last_show_at_start = -1, last_background = -1;
    static char last_status[sizeof(a->status_text)];
    static uint64_t last_update_ms = 0;
    const uint64_t now = now_ms();
    if (visible == last_visible && session == last_session &&
        a->presentation == last_presentation && a->show_window_at_start == last_show_at_start &&
        a->background_mode == last_background && strcmp(a->status_text, last_status) == 0 &&
        now - last_update_ms < 1000) {
        return;
    }
    last_visible = visible;
    last_session = session;
    last_presentation = a->presentation;
    last_show_at_start = a->show_window_at_start;
    last_background = a->background_mode;
    snprintf(last_status, sizeof(last_status), "%s", a->status_text);
    last_update_ms = now;

    tb_disp_set_close_hides(a->disp, a->background_mode && !session);
    if (visible) {
        tb_background_ui_update(a->presentation, a->show_window_at_start, 1, session, a->status_text);
        tb_disp_set_window_visible(a->disp, 1);
        if (a->signin_mode && !a->signin_window_shown) {
            tb_signin_prepare_windows();
            a->signin_window_shown = 1;
        }
    } else {
        a->signin_window_shown = 0;
        tb_disp_set_window_visible(a->disp, 0);
        tb_background_ui_update(a->presentation, a->show_window_at_start, 0, session, a->status_text);
    }
}

static void close_client(struct app *a) {
    if (a->client_fd >= 0) tb_connection_log("session_closed", 0);
    if (a->client_fd >= 0) close(a->client_fd);
    a->client_fd = -1;
    tb_restore_system_volume();
    a->session_active = 0;
    a->close_requested = 0;
    /* Standard mode returns to the waiting window; background and faceless
     * hide it. */
    a->window_requested = !a->background_mode;
    tb_receiver_reset_pending_raw(a);
    tb_disp_reset_video(a->disp);
    a->color_space = TB_COLOR_SPACE_UNMANAGED;
    tb_disp_set_color_space(a->disp, a->color_space);
    a->sender_latency[0] = '\0';
    tb_raw_frame_free(&a->raw_frame);
    close_data_streams(a);
    a->stream_token[0] = '\0';
    a->version_notice_until_ms = 0;
    tb_disp_set_notice_text(a->disp, NULL);
    tb_background_ui_set_update_notice(NULL);
    tb_disp_set_stats_text(a->disp, NULL);
    a->have_video_frame = 0;
    snprintf(a->input_control_mode, sizeof(a->input_control_mode), "off");
    SDL_EnableScreenSaver();
    tb_disp_set_connection_state(a->disp, 0);
    tb_receiver_refresh_input_capture(a);
    tb_disp_set_cursor(a->disp, 0, 0, 1, 1, 0, 0, 0);
    tb_refresh_idle_localized_strings(a);
    a->last_clipboard_text[0] = '\0';
    a->signin_ignored_logged = 0;
    tb_parser_free(&a->parser);
    tb_parser_init(&a->parser, on_packet, a);
    drop_pending_frame(a);
    tb_dec_reset(a->dec);   /* fresh decoder for next session */
    tb_audio_close_for_idle(a);
    fprintf(stderr, "[main] client disconnected\n");
}

/* Build the display string for the host/IP line of the status screen.
 * have_ip: non-zero if ip_fallback is a real IP, zero if no IP is available.
 * Called once at startup (and when the IP changes) to cache the result in
 * a.display_host — do NOT call gethostname() in the render loop. */
static void build_display_host(char *buf, size_t bufsz, const char *ip_fallback, int have_ip) {
    if (!buf || bufsz == 0) return;
    char host[96] = {0};
    if (gethostname(host, sizeof(host)) == 0 && host[0] != '\0' && strcmp(host, "localhost") != 0) {
        char short_host[96] = {0};
        size_t i = 0;
        for (; host[i] != '\0' && host[i] != '.' && i + 1 < sizeof(short_host); i++) {
            short_host[i] = host[i];
        }
        short_host[i] = '\0';
        if (short_host[0] != '\0') {
            if (have_ip && ip_fallback && ip_fallback[0] != '\0') {
                snprintf(buf, bufsz, "%s (%s)", short_host, ip_fallback);
            } else {
                snprintf(buf, bufsz, "%s", short_host);
            }
            return;
        }
    }
    snprintf(buf, bufsz, "%s", (have_ip && ip_fallback && ip_fallback[0] != '\0')
             ? ip_fallback : tb_i18n_get("receiver.network.not_detected"));
}

/* ---- Main ------------------------------------------------------------ */

/* Energy saving: how long the loop may sleep while no Mac is connected. A
 * connecting Mac, a click or a key wakes it at once; this only paces the
 * periodic checks (network addresses, permissions). */
#define TB_IDLE_WAIT_HIDDEN_MS   1000
#define TB_IDLE_WAIT_VISIBLE_MS   250
/* During a session without new data, the loop wakes at least this often
 * (1 ms without energy saving, or while the iMac controls the Mac). */
#define TB_SESSION_IDLE_WAIT_MS     4

/* Sign-in screen mode: let the Mac finish starting up and showing the
 * sign-in window before the Receiver loads its graphics and video code.
 * Quits right away if someone logs in meanwhile (or FileVault logs in
 * automatically). */
#define TB_SIGNIN_START_DELAY_S    20

static int tb_signin_settle(void) {
    tb_idle_set_background_priority(1);
    for (int s = 0; s < TB_SIGNIN_START_DELAY_S && !g_term; ++s) {
        if (tb_signin_console_user_logged_in()) {
            fprintf(stderr, "[signin] a user logged in during start-up; quitting\n");
            return 0;
        }
        sleep(1);
    }
    return !g_term;
}

int main(int argc, char **argv) {
    int fullscreen = 1;
    int signin_mode = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--permission-status") == 0) {
            printf(
                "TB_PERMISSION_STATUS:screen_recording=0:accessibility=%d:input_monitoring=%d\n",
                tb_receiver_accessibility_trusted(),
                tb_receiver_input_monitoring_trusted()
            );
            return 0;
        }
        if (strcmp(argv[i], "--windowed") == 0) fullscreen = 0;
        if (strcmp(argv[i], "--login-window") == 0) signin_mode = 1;
    }

    char startup_language_pref[8];
    tb_receiver_load_language_preference(startup_language_pref, sizeof(startup_language_pref));
    if (strcmp(startup_language_pref, "auto") != 0) {
        tb_i18n_set_runtime_language(startup_language_pref);
    }
    (void)tb_i18n_init();

    signal(SIGINT,  on_sigint);
    signal(SIGTERM, on_sigint);
    signal(SIGPIPE, SIG_IGN);

    if (signin_mode) {
        g_exit_immediately = 1;
        fprintf(stderr, "[signin] waiting %d s before starting\n", TB_SIGNIN_START_DELAY_S);
        if (!tb_signin_settle()) return 0;   /* a normal exit: launchd won't restart it */
    }

    char tb_ip[64] = {0};
    char usb_ip[64] = {0};
    char net_ip[64] = {0};
    char ethernet_ip[64] = {0};
    char wifi_ip[64] = {0};
    if (tb_net_get_tb_ip(tb_ip, sizeof(tb_ip)) == 0) {
        printf("TBReceiver: Thunderbolt Bridge IP = %s\n", tb_ip);
    } else {
        printf("TBReceiver: warning, no bridge IP detected (169.254.x.x)\n");
    }
    if (tb_net_get_link_local_ip(usb_ip, sizeof(usb_ip)) == 0) {
        printf("TBReceiver: Direct USB-NCM IP = %s\n", usb_ip);
    } else {
        printf("TBReceiver: warning, no direct USB-NCM/link-local IP detected\n");
    }
    if (tb_net_get_lan_ip(net_ip, sizeof(net_ip)) == 0) {
        printf("TBReceiver: Local network IP = %s\n", net_ip);
    } else {
        printf("TBReceiver: warning, no LAN IP detected (RFC1918 IPv4)\n");
    }
    if (tb_net_get_ethernet_ip(ethernet_ip, sizeof(ethernet_ip)) == 0) {
        printf("TBReceiver: Ethernet IP = %s\n", ethernet_ip);
    }
    if (tb_net_get_wifi_ip(wifi_ip, sizeof(wifi_ip)) == 0) {
        printf("TBReceiver: Wi-Fi IP = %s\n", wifi_ip);
    }
    printf("TBReceiver: listening on TCP port %d\n", TB_PORT);

    struct app a;
    memset(&a, 0, sizeof(a));
    a.server_fd = -1;
    a.client_fd = -1;
    for (int i = 0; i < TB_MAX_DATA_STREAMS; ++i) a.data_streams[i].fd = -1;
    if (tb_receiver_load_or_create_id(a.receiver_id, sizeof(a.receiver_id),
                                     CFSTR("com.targetbridge.receiver")) == 0) {
        fprintf(stderr, "[identity] receiver ID ready\n");
    } else {
        fprintf(stderr, "[identity] unable to persist receiver ID; using Bonjour name fallback\n");
    }
    {
        char host[96] = {0};
        if (gethostname(host, sizeof(host)) != 0 || host[0] == '\0') {
            snprintf(host, sizeof(host), "%s", "Receiver");
        }
        snprintf(a.bonjour_name, sizeof(a.bonjour_name), "TargetBridge %s", host);
    }
    snprintf(a.tb_ip_text, sizeof(a.tb_ip_text), "%s", tb_ip);
    snprintf(a.usb_ip_text, sizeof(a.usb_ip_text), "%s", usb_ip);
    snprintf(a.net_ip_text, sizeof(a.net_ip_text), "%s", net_ip);
    snprintf(a.ethernet_ip_text, sizeof(a.ethernet_ip_text), "%s", ethernet_ip);
    snprintf(a.wifi_ip_text, sizeof(a.wifi_ip_text), "%s", wifi_ip);
    snprintf(a.ip_text, sizeof(a.ip_text), "%s",
             tb_ip[0] ? tb_ip
                      : (usb_ip[0] ? usb_ip
                                   : (net_ip[0] ? net_ip : tb_i18n_get("receiver.network.not_detected"))));
    snprintf(a.language_pref, sizeof(a.language_pref), "%s", startup_language_pref);
    snprintf(a.input_control_mode, sizeof(a.input_control_mode), "%s", "off");
    a.last_input_monitoring_trusted = -1;
    a.last_accessibility_trusted = -1;
    tb_refresh_idle_localized_strings(&a);
    build_display_host(a.display_host, sizeof(a.display_host), a.ip_text,
                       tb_ip[0] || usb_ip[0] || net_ip[0]);
    tb_receiver_apply_language_preference(&a);
    tb_gesture_bridge_install(tb_receiver_space_switch_callback, &a);
    tb_gesture_bridge_set_active(0);

    a.presentation = tb_app_presentation_load();
    a.background_mode = a.presentation != TB_APP_PRESENTATION_STANDARD;
    a.show_window_at_start = tb_show_window_at_start_load();
    a.signin_mode = signin_mode;
    if (a.signin_mode) {
        /* No waiting screen and no menu bar icon: the window exists only
         * while a Mac streams, above the sign-in window. */
        tb_signin_set_active(1);
        a.presentation = TB_APP_PRESENTATION_FACELESS;
        a.background_mode = 1;
        a.show_window_at_start = 0;
        SDL_SetHint(SDL_HINT_VIDEO_MAC_FULLSCREEN_SPACES, "0");
        fprintf(stderr, "[signin] sign-in screen mode (experimental)\n");
    }
    a.window_requested = a.show_window_at_start;
    a.perf_newest_frame = tb_pref_get("perfNewestFrameOnly", 1);
    a.perf_wake_on_data = tb_pref_get("perfWakeOnData", 1);
    a.video_renderer = tb_pref_get_int("videoRenderer", TB_DISP_RENDERER_TARGETBRIDGE);
    if (a.video_renderer < TB_DISP_RENDERER_TARGETBRIDGE || a.video_renderer > TB_DISP_RENDERER_SDL_OPENGL) {
        a.video_renderer = TB_DISP_RENDERER_TARGETBRIDGE;
    }
    a.display_sync = tb_pref_get("metalDisplaySync", 0);
    a.perf_show_stats = tb_pref_get("perfShowStats", 0);
    a.perf_zero_copy = tb_pref_get("metalZeroCopy", 0);
    a.energy_saving = a.signin_mode ? 1 : tb_pref_get("energySaving", 1);
    if (a.signin_mode) a.perf_show_stats = 0;   /* never on the sign-in screen */
    a.disp = tb_disp_create(fullscreen, !a.window_requested, a.video_renderer);
    if (!a.disp) { fprintf(stderr, "tb_disp_create failed\n"); return 1; }
    tb_disp_set_display_sync(a.disp, a.display_sync);
    a.low_latency = tb_pref_get("metalLowLatency", 0);
    a.direct_vt = tb_pref_get("videoToolboxDirect", 0);
    tb_disp_set_low_latency(a.disp, a.low_latency);
    if (a.signin_mode) {
        tb_disp_set_end_session_gestures(a.disp, 1);
        tb_signin_prepare_windows();
    } else {
        tb_background_ui_install();
    }

    /* SDL starts with screen-saver inhibition enabled. A Receiver that has not
     * accepted a client yet never reaches close_client(), so release the
     * assertion immediately while it is waiting for its first session. */
    SDL_EnableScreenSaver();
    fprintf(stderr, "[main] display sleep enabled while receiver is idle\n");

    struct tb_display_info boot_info;
    if (tb_disp_get_info(a.disp, &boot_info) == 0) {
        snprintf(a.panel_text, sizeof(a.panel_text), "%u x %u px (%s)",
                 boot_info.active_w, boot_info.active_h, boot_info.name);
    } else {
        tb_copy_i18n(a.panel_text, sizeof(a.panel_text), "receiver.panel.default");
    }
    bonjour_update(&a, TB_PORT);

    a.dec = tb_dec_create(on_frame, &a);
    if (a.dec) tb_dec_set_pixbuf_cb(a.dec, on_pixbuf);
    if (a.dec) tb_dec_set_direct_videotoolbox(a.dec, a.direct_vt);
    if (!a.dec) { fprintf(stderr, "tb_dec_create failed\n"); tb_disp_destroy(a.disp); return 1; }

    tb_parser_init(&a.parser, on_packet, &a);

    a.server_fd = tb_net_listen(TB_PORT);
    if (a.server_fd < 0) { fprintf(stderr, "tb_net_listen failed\n"); return 1; }
    tb_idle_wait_watch_listen_socket(a.server_fd);

    a.last_fps_tick_ms = now_ms();
    a.last_ip_check_ms = 0;

    while (!g_term) {
        unsigned int disp_actions = tb_disp_poll_actions(a.disp);
        int socket_activity = 0;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, true);
        if (disp_actions & TB_DISP_ACTION_QUIT) break;
        if (disp_actions & TB_DISP_ACTION_HIDE_WINDOW) a.window_requested = 0;
        if (a.signin_mode) {
            const uint64_t signin_now = now_ms();
            /* Esc or a double-click on the iMac: end the session, give the
             * sign-in window back and refuse new sessions for a while. */
            if ((disp_actions & TB_DISP_ACTION_END_SESSION) && a.client_fd >= 0) {
                fprintf(stderr, "[signin] session ended on the iMac\n");
                tb_receiver_send_teardown(a.client_fd, "ended_on_receiver");
                close_client(&a);
                a.signin_refuse_until_ms = signin_now + TB_SIGNIN_REFUSE_MS;
            }
            /* Someone logged in: the normal Receiver takes over. */
            if (signin_now - a.signin_last_console_check_ms >= 1000) {
                a.signin_last_console_check_ms = signin_now;
                if (tb_signin_console_user_logged_in()) {
                    fprintf(stderr, "[signin] a user logged in; quitting\n");
                    if (a.client_fd >= 0) close_client(&a);
                    break;
                }
            }
        }

        unsigned int ui_actions = tb_background_ui_take_actions();
        if (ui_actions & TB_BACKGROUND_UI_QUIT) break;
        if (ui_actions & TB_BACKGROUND_UI_SHOW_WINDOW) a.window_requested = 1;
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE) {
            const int requested = tb_background_ui_take_presentation_request();
            if (requested >= TB_APP_PRESENTATION_STANDARD && requested <= TB_APP_PRESENTATION_FACELESS) {
                a.presentation = requested;
                a.background_mode = requested != TB_APP_PRESENTATION_STANDARD;
                /* Keep the window open after the change; it hides when closed. */
                a.window_requested = 1;
                tb_app_presentation_save(a.presentation);
            }
        }
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE_NEWEST_FRAME) {
            a.perf_newest_frame = !a.perf_newest_frame;
            tb_pref_set("perfNewestFrameOnly", a.perf_newest_frame);
        }
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE_WAKE_ON_DATA) {
            a.perf_wake_on_data = !a.perf_wake_on_data;
            tb_pref_set("perfWakeOnData", a.perf_wake_on_data);
        }
        /* Expert settings. The renderer applies on the next launch: it is
         * chosen at startup. */
        if (ui_actions & TB_BACKGROUND_UI_RENDERER_TARGETBRIDGE) a.video_renderer = TB_DISP_RENDERER_TARGETBRIDGE;
        if (ui_actions & TB_BACKGROUND_UI_RENDERER_SDL_METAL) a.video_renderer = TB_DISP_RENDERER_SDL_METAL;
        if (ui_actions & TB_BACKGROUND_UI_RENDERER_SDL_OPENGL) a.video_renderer = TB_DISP_RENDERER_SDL_OPENGL;
        if (ui_actions & (TB_BACKGROUND_UI_RENDERER_TARGETBRIDGE | TB_BACKGROUND_UI_RENDERER_SDL_METAL |
                          TB_BACKGROUND_UI_RENDERER_SDL_OPENGL)) {
            tb_pref_set_int("videoRenderer", a.video_renderer);
        }
        if (ui_actions & (TB_BACKGROUND_UI_SIGNIN_INSTALL | TB_BACKGROUND_UI_SIGNIN_UNINSTALL)) {
            const int install = (ui_actions & TB_BACKGROUND_UI_SIGNIN_INSTALL) != 0;
            char error[256] = {0};
            const int result = install ? tb_signin_install(error, sizeof(error))
                                       : tb_signin_uninstall(error, sizeof(error));
            if (result == 0) {
                tb_background_ui_show_message(
                    tb_i18n_get(install ? "receiver.signin.installed_title" : "receiver.signin.uninstalled_title"),
                    tb_i18n_get(install ? "receiver.signin.installed_text" : "receiver.signin.uninstalled_text"));
            } else if (result == TB_SIGNIN_NOT_IN_APPLICATIONS) {
                tb_background_ui_show_message(tb_i18n_get("receiver.signin.failed_title"),
                                              tb_i18n_get("receiver.signin.not_in_applications"));
            } else if (result < 0) {
                tb_background_ui_show_message(tb_i18n_get("receiver.signin.failed_title"), error);
            }
            tb_background_ui_set_signin_installed(tb_signin_installed());
        }
        if (ui_actions & TB_BACKGROUND_UI_SIGNIN_HELP) {
            /* The same notes as after installing. */
            tb_background_ui_show_message(tb_i18n_get("receiver.signin.how_to_use_title"),
                                          tb_i18n_get("receiver.signin.installed_text"));
        }
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE_DISPLAY_SYNC) {
            a.display_sync = !a.display_sync;
            tb_pref_set("metalDisplaySync", a.display_sync);
            tb_disp_set_display_sync(a.disp, a.display_sync);
        }
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE_DIRECT_VT) {
            /* Takes effect with the next keyframe. */
            a.direct_vt = !a.direct_vt;
            tb_pref_set("videoToolboxDirect", a.direct_vt);
            tb_dec_set_direct_videotoolbox(a.dec, a.direct_vt);
        }
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE_LOW_LATENCY) {
            a.low_latency = !a.low_latency;
            tb_pref_set("metalLowLatency", a.low_latency);
            tb_disp_set_low_latency(a.disp, a.low_latency);
        }
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE_STATS) {
            a.perf_show_stats = !a.perf_show_stats;
            tb_pref_set("perfShowStats", a.perf_show_stats);
            if (!a.perf_show_stats) tb_disp_set_stats_text(a.disp, NULL);
        }
        if ((ui_actions & TB_BACKGROUND_UI_TOGGLE_ENERGY_SAVING) && !a.signin_mode) {
            a.energy_saving = !a.energy_saving;
            tb_pref_set("energySaving", a.energy_saving);
            if (!a.energy_saving) tb_idle_set_background_priority(0);
        }
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE_ZERO_COPY) {
            /* Takes effect with the next decoded frame. */
            a.perf_zero_copy = !a.perf_zero_copy;
            tb_pref_set("metalZeroCopy", a.perf_zero_copy);
        }
        tb_background_ui_set_performance(a.perf_newest_frame, a.perf_wake_on_data,
                                         a.video_renderer, a.display_sync, a.perf_show_stats,
                                         a.perf_zero_copy, a.energy_saving, a.low_latency,
                                         a.direct_vt);
        if (ui_actions & TB_BACKGROUND_UI_TOGGLE_SHOW_AT_START) {
            a.show_window_at_start = !a.show_window_at_start;
            tb_show_window_at_start_save(a.show_window_at_start);
        }
        tb_receiver_update_window_visibility(&a);

        if ((disp_actions & TB_DISP_ACTION_CYCLE_LANGUAGE) && a.client_fd < 0) {
            tb_receiver_cycle_language_preference(&a);
        }

        uint64_t t = now_ms();

        if (t - a.last_ip_check_ms >= 1000) {
            if (!a.signin_mode) tb_background_ui_set_signin_installed(tb_signin_installed());
            char refreshed_tb_ip[64] = {0};
            char refreshed_usb_ip[64] = {0};
            char refreshed_net_ip[64] = {0};
            char refreshed_ethernet_ip[64] = {0};
            char refreshed_wifi_ip[64] = {0};
            a.last_ip_check_ms = t;
            (void)tb_net_get_tb_ip(refreshed_tb_ip, sizeof(refreshed_tb_ip));
            (void)tb_net_get_link_local_ip(refreshed_usb_ip, sizeof(refreshed_usb_ip));
            (void)tb_net_get_lan_ip(refreshed_net_ip, sizeof(refreshed_net_ip));
            (void)tb_net_get_ethernet_ip(refreshed_ethernet_ip, sizeof(refreshed_ethernet_ip));
            (void)tb_net_get_wifi_ip(refreshed_wifi_ip, sizeof(refreshed_wifi_ip));

            const int have_refreshed_ip =
                refreshed_tb_ip[0] || refreshed_usb_ip[0] || refreshed_net_ip[0];
            const char *preferred_ip = refreshed_tb_ip[0] ? refreshed_tb_ip
                                     : (refreshed_usb_ip[0] ? refreshed_usb_ip
                                      : (refreshed_net_ip[0] ? refreshed_net_ip
                                      : tb_i18n_get("receiver.network.not_detected")));
            if (strcmp(a.tb_ip_text, refreshed_tb_ip) != 0 ||
                strcmp(a.usb_ip_text, refreshed_usb_ip) != 0 ||
                strcmp(a.net_ip_text, refreshed_net_ip) != 0 ||
                strcmp(a.ethernet_ip_text, refreshed_ethernet_ip) != 0 ||
                strcmp(a.wifi_ip_text, refreshed_wifi_ip) != 0 ||
                strcmp(a.ip_text, preferred_ip) != 0) {
                snprintf(a.tb_ip_text, sizeof(a.tb_ip_text), "%s", refreshed_tb_ip);
                snprintf(a.usb_ip_text, sizeof(a.usb_ip_text), "%s", refreshed_usb_ip);
                snprintf(a.net_ip_text, sizeof(a.net_ip_text), "%s", refreshed_net_ip);
                snprintf(a.ethernet_ip_text, sizeof(a.ethernet_ip_text), "%s", refreshed_ethernet_ip);
                snprintf(a.wifi_ip_text, sizeof(a.wifi_ip_text), "%s", refreshed_wifi_ip);
                snprintf(a.ip_text, sizeof(a.ip_text), "%s", preferred_ip);
                build_display_host(a.display_host, sizeof(a.display_host), preferred_ip, have_refreshed_ip);
                if (refreshed_tb_ip[0] != '\0') {
                    fprintf(stderr, "[main] Thunderbolt Bridge IP = %s\n", refreshed_tb_ip);
                }
                if (refreshed_usb_ip[0] != '\0') {
                    fprintf(stderr, "[main] Direct USB-NCM IP = %s\n", refreshed_usb_ip);
                }
                if (refreshed_net_ip[0] != '\0') {
                    fprintf(stderr, "[main] Local network IP = %s\n", refreshed_net_ip);
                }
                if (refreshed_ethernet_ip[0] != '\0') {
                    fprintf(stderr, "[main] Ethernet IP = %s\n", refreshed_ethernet_ip);
                }
                if (refreshed_wifi_ip[0] != '\0') {
                    fprintf(stderr, "[main] Wi-Fi IP = %s\n", refreshed_wifi_ip);
                }
                bonjour_update(&a, TB_PORT);
            }
        }

        /* Accept new client */
        if (a.client_fd < 0) {
            int c = tb_net_accept(a.server_fd);
            if (c >= 0 && a.signin_mode && t < a.signin_refuse_until_ms) {
                fprintf(stderr, "[signin] refusing a session for %llu s after it was ended on the iMac\n",
                        (unsigned long long)((a.signin_refuse_until_ms - t) / 1000));
                tb_receiver_send_teardown(c, "ended_on_receiver");
                close(c);
                c = -1;
            }
            if (c >= 0) {
                tb_idle_set_background_priority(0);
                g_exit_immediately = 0;
                a.client_fd = c;
                a.have_video_frame = 0;
                a.session_active = 0;
                a.reported_night_shift = -1;   /* force one report per session */
                a.reported_true_tone = -1;
                a.last_recv_ms = t;
                SDL_DisableScreenSaver();
                fprintf(stderr, "[main] client connected\n");
                tb_connection_log("client_connected", 0);
                tb_parser_free(&a.parser);
                tb_parser_init(&a.parser, on_packet, &a);
                snprintf(a.stream_token, sizeof(a.stream_token), "%08x%08x",
                         arc4random(), arc4random());
                tb_receiver_refresh_input_capture(&a);
                send_receiver_info(&a);
            }
        } else {
            /* Only a real session (hello received) has data streams. During a
             * short connection, such as a language update, the next one waits
             * in the listen queue: it may be the session itself. */
            if (a.session_active) accept_data_streams(&a, t);
            int drain_result = drain_socket(&a);
            if (drain_result >= 0 && drain_data_streams(&a, t) > 0 && drain_result == 0) {
                drain_result = 1;
            }
            if (drain_result < 0) {
                tb_connection_log("receive_closed_or_invalid", 0);
                close_client(&a);
            } else {
                socket_activity = drain_result;
                if (drain_result > 0) a.last_recv_ms = now_ms();
                if (a.close_requested) {
                    close_client(&a);
                } else {
                    const uint64_t watchdog_now_ms = now_ms();
                    uint64_t idle_ms = 0;
                    enum tb_idle_watchdog_result watchdog_result =
                        tb_idle_watchdog_check(watchdog_now_ms,
                                               &a.last_recv_ms,
                                               TB_SENDER_IDLE_TIMEOUT_MS,
                                               &idle_ms);
                    if (watchdog_result == TB_IDLE_WATCHDOG_CLOCK_REWOUND) {
                        fprintf(stderr,
                                "[main] monotonic clock moved backwards; "
                                "rebasing sender idle watchdog\n");
                    } else if (watchdog_result == TB_IDLE_WATCHDOG_EXPIRED) {
                        tb_connection_log("sender_idle_timeout_ms", (int64_t)idle_ms);
                        /* The sender streams frames continuously and heartbeats
                         * every 2s. Total silence means it died without a FIN
                         * (crash, pulled cable, force sleep). Without this reap,
                         * the dead fd is held forever and — because the receiver
                         * is single-client — every future connect is locked out
                         * until the app is restarted. */
                        fprintf(stderr,
                                "[main] no data from sender for %llu ms; closing stale session\n",
                                (unsigned long long)idle_ms);
                        close_client(&a);
                    }
                }
            }
        }

        if (a.client_fd >= 0) {
            /* Frames VideoToolbox decoded directly (option) arrive here. */
            tb_dec_poll(a.dec);
            present_pending_frame(&a);
        } else {
            drop_pending_frame(&a);
        }

        /* Permissions only matter on screen or in a session; slower otherwise. */
        if (t - a.last_permissions_poll_ms >=
            ((a.client_fd >= 0 || a.window_requested || !a.energy_saving) ? 250u : 2000u)) {
            a.last_permissions_poll_ms = t;
            tb_receiver_poll_permissions(&a);
        }

        /* Cheap enough to poll: two private-framework getters, twice a second. */
        if (t - a.last_tweak_poll_ms >= 500) {
            a.last_tweak_poll_ms = t;
            tb_receiver_send_display_tweaks_if_changed(&a);
        }

        if (a.client_fd >= 0) {
            tb_receiver_present_pending_raw(&a);
        }

        if (a.client_fd < 0 || !a.session_active) {
            /* No client, or a connection that hasn't started a real streaming
             * session (e.g. a transient UI-language push during discovery):
             * stay on the windowed waiting screen, don't flash fullscreen. */
            tb_disp_render_status(a.disp, a.display_host, a.status_text, a.sender_text, a.panel_text, a.mode_text, a.language_text, a.permissions_text);
        } else if (!a.have_video_frame) {
            tb_disp_render_connecting(a.disp);
        }

        if (strcmp(a.input_control_mode, "receiverMaster") == 0 && a.client_fd >= 0) {
            if (t - a.last_clipboard_poll_ms >= 100) {
                a.last_clipboard_poll_ms = t;
                tb_receiver_send_clipboard_if_changed(&a);
            }
            struct tb_input_event input_event;
            while (tb_disp_pop_input_event(a.disp, &input_event)) {
                switch (input_event.kind) {
                case TB_INPUT_EVENT_MOVE:
                    tb_receiver_send_input_event(&a, "move", 1, input_event.dx, 1, input_event.dy, 0, 0, 0, 0, 0, 0);
                    break;
                case TB_INPUT_EVENT_LEFT_DRAG:
                    tb_receiver_send_input_event(&a, "leftDrag", 1, input_event.dx, 1, input_event.dy, 0, 0, 0, 0, 0, 0);
                    break;
                case TB_INPUT_EVENT_RIGHT_DRAG:
                    tb_receiver_send_input_event(&a, "rightDrag", 1, input_event.dx, 1, input_event.dy, 0, 0, 0, 0, 0, 0);
                    break;
                case TB_INPUT_EVENT_OTHER_DRAG:
                    tb_receiver_send_input_event(&a, "otherDrag", 1, input_event.dx, 1, input_event.dy, 0, 0, 0, 0, 0, 0);
                    break;
                case TB_INPUT_EVENT_SCROLL:
                    tb_receiver_send_input_event(&a, "scroll", 0, 0, 0, 0, 1, input_event.scroll_x, 1, input_event.scroll_y, 0, 0);
                    break;
                case TB_INPUT_EVENT_LEFT_DOWN:
                    tb_receiver_send_input_button_event(&a, "leftDown", input_event.click_count);
                    break;
                case TB_INPUT_EVENT_LEFT_UP:
                    tb_receiver_send_input_button_event(&a, "leftUp", input_event.click_count);
                    break;
                case TB_INPUT_EVENT_RIGHT_DOWN:
                    tb_receiver_send_input_button_event(&a, "rightDown", input_event.click_count);
                    break;
                case TB_INPUT_EVENT_RIGHT_UP:
                    tb_receiver_send_input_button_event(&a, "rightUp", input_event.click_count);
                    break;
                case TB_INPUT_EVENT_OTHER_DOWN:
                    tb_receiver_send_input_button_event(&a, "otherDown", input_event.click_count);
                    break;
                case TB_INPUT_EVENT_OTHER_UP:
                    tb_receiver_send_input_button_event(&a, "otherUp", input_event.click_count);
                    break;
                case TB_INPUT_EVENT_KEY_DOWN:
                    tb_receiver_send_input_event(&a, "keyDown", 0, 0, 0, 0, 0, 0, 0, 0, 1, input_event.key_code);
                    break;
                case TB_INPUT_EVENT_KEY_UP:
                    tb_receiver_send_input_event(&a, "keyUp", 0, 0, 0, 0, 0, 0, 0, 0, 1, input_event.key_code);
                    break;
                case TB_INPUT_EVENT_SWITCH_PREV_TARGET:
                    tb_receiver_send_target_switch(&a, -1);
                    break;
                case TB_INPUT_EVENT_SWITCH_NEXT_TARGET:
                    tb_receiver_send_target_switch(&a, 1);
                    break;
                case TB_INPUT_EVENT_SWITCH_PREV_SPACE:
                    tb_receiver_send_space_switch(&a, -1);
                    break;
                case TB_INPUT_EVENT_SWITCH_NEXT_SPACE:
                    tb_receiver_send_space_switch(&a, 1);
                    break;
                case TB_INPUT_EVENT_DEACTIVATE_CONTROL:
                    tb_receiver_send_deactivate_control(&a);
                    break;
                case TB_INPUT_EVENT_NONE:
                default:
                    break;
                }
            }
        }

        if (a.version_notice_until_ms != 0 && t >= a.version_notice_until_ms) {
            a.version_notice_until_ms = 0;
            tb_disp_set_notice_text(a.disp, NULL);
        }

        /* FPS log */
        if (t - a.last_fps_tick_ms >= 1000) {
            uint64_t df = a.frames - a.last_fps_count;
            a.last_fps_count   = a.frames;
            a.last_fps_tick_ms = t;
            uint64_t dd = a.decoded_frames - a.last_fps_decoded;
            uint64_t ds = a.skipped_frames - a.last_fps_skipped;
            a.last_fps_decoded = a.decoded_frames;
            a.last_fps_skipped = a.skipped_frames;
            if (ds > 0) {
                fprintf(stderr, "[main] %llu fps (decoded %llu, skipped %llu stale)\n",
                        (unsigned long long)df, (unsigned long long)dd,
                        (unsigned long long)ds);
            }
            char stats[384];
            char changed[64] = "";
            char video_path[64] = "";
            char latency[64] = "";
            if (a.sender_latency[0]) {
                snprintf(latency, sizeof(latency), " | latency %s%s", a.sender_latency,
                         a.stats_scaled_packets ? " (simplified)" : "");
            }
            a.stats_scaled_packets = 0;
            /* Decoded video: how it reached the screen, and its colour space. */
            if (a.stats_dpcm_frames) {
                snprintf(video_path, sizeof(video_path), " | DPCM lossless");
            } else if (a.stats_zero_copy_frames || a.stats_copy_frames) {
                snprintf(video_path, sizeof(video_path), " | %s",
                         a.stats_copy_frames == 0 ? "zero-copy"
                             : a.stats_zero_copy_frames == 0 ? "copy" : "zero-copy + copy");
            }
            if (tb_dec_direct_videotoolbox_active(a.dec) && !a.stats_dpcm_frames) {
                const size_t used = strlen(video_path);
                snprintf(video_path + used, sizeof(video_path) - used, " | VT direct");
            }
            const double draw_avg_ms = a.stats_draw_count
                ? (double)a.stats_draw_us_total / 1000.0 / (double)a.stats_draw_count : 0.0;
            if (a.stats_region_height > 0) {
                /* Share of the screen's rows that the sender had to send. */
                snprintf(changed, sizeof(changed), " | changed %.0f%%%s",
                         100.0 * (double)a.stats_region_rows / (double)a.stats_region_height,
                         a.stats_rgb10_frames == 0 ? ""
                             : tb_disp_native_rgb10(a.disp) ? " | 10-bit RGB" : " | 10-bit RGB shown as 8-bit");
            }
            snprintf(stats, sizeof(stats),
                     "%llu fps | %llu skipped | draw %.1f ms (max %.1f) | %.0f Mbit/s%s%s%s | %s | %s",
                     (unsigned long long)df,
                     (unsigned long long)a.stats_skipped,
                     draw_avg_ms,
                     (double)a.stats_draw_us_max / 1000.0,
                     (double)a.stats_bytes * 8.0 / 1000000.0,
                     changed,
                     video_path,
                     latency,
                     tb_color_space_title(a.color_space),
                     tb_disp_renderer_name(a.disp));
            if (df > 0) fprintf(stderr, "[main] %s\n", stats);
            tb_disp_set_stats_text(a.disp, a.perf_show_stats && a.client_fd >= 0 ? stats : NULL);
            a.stats_skipped = 0;
            a.stats_draw_us_total = 0;
            a.stats_draw_us_max = 0;
            a.stats_draw_count = 0;
            a.stats_zero_copy_frames = 0;
            a.stats_copy_frames = 0;
            a.stats_dpcm_frames = 0;
            a.stats_bytes = 0;
            a.stats_region_rows = 0;
            a.stats_region_height = 0;
            a.stats_rgb10_frames = 0;
        }

        /* Yield when idle or when a nonblocking active socket had no data,
         * otherwise the receiver can busy-spin between incoming frame packets. */
        if (a.client_fd < 0 && a.energy_saving) {
            /* Nothing streams: sleep until a Mac connects, an event arrives
             * or the next periodic check, at background priority while the
             * window is hidden. */
            tb_idle_set_background_priority(!a.window_requested);
            g_exit_immediately = a.signin_mode;
            tb_idle_wait(a.window_requested ? TB_IDLE_WAIT_VISIBLE_MS : TB_IDLE_WAIT_HIDDEN_MS);
        } else if (a.client_fd < 0 || !a.have_video_frame || socket_activity == 0) {
            const int session_wait_ms =
                a.energy_saving && strcmp(a.input_control_mode, "receiverMaster") != 0
                    ? TB_SESSION_IDLE_WAIT_MS : 1;
            if (a.client_fd >= 0 && a.perf_wake_on_data) {
                /* Returns as soon as data arrives on the session or any of
                 * its data streams; otherwise after session_wait_ms. */
                struct pollfd pfds[2 + TB_MAX_DATA_STREAMS];
                nfds_t count = 0;
                pfds[count].fd = a.client_fd;
                pfds[count].events = POLLIN;
                pfds[count].revents = 0;
                count++;
                for (int i = 0; i < TB_MAX_DATA_STREAMS; ++i) {
                    if (a.data_streams[i].fd < 0) continue;
                    pfds[count].fd = a.data_streams[i].fd;
                    pfds[count].events = POLLIN;
                    pfds[count].revents = 0;
                    count++;
                }
                /* A frame VideoToolbox decoded directly wakes the loop too. */
                const int dec_fd = tb_dec_wake_fd(a.dec);
                if (dec_fd >= 0) {
                    pfds[count].fd = dec_fd;
                    pfds[count].events = POLLIN;
                    pfds[count].revents = 0;
                    count++;
                }
                (void)poll(pfds, count, session_wait_ms);
            } else {
                SDL_Delay(1);
            }
        }
    }

    if (a.client_fd >= 0) close(a.client_fd);
    close_data_streams(&a);
    tb_restore_system_volume();
    tb_receiver_stop_input_tap(&a);
    if (a.server_fd >= 0) close(a.server_fd);
    bonjour_deinit(&a);
    tb_parser_free(&a.parser);
    drop_pending_frame(&a);
    tb_dec_destroy(a.dec);
    tb_audio_close_for_idle(&a);
    tb_disp_destroy(a.disp);
    fprintf(stderr, "[main] bye\n");
    return 0;
}

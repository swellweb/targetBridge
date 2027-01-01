import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import AVFoundation
import IOSurface
import IOKit.pwr_mgt
import Network
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// Reserve network capacity before encoding. Once encoded, even a non-keyframe
/// may be a reference for subsequent frames and must not be discarded locally.
enum TBVideoQueueBudget {
    static func canEncode(pending: Int, inFlight: Int, packetLimit: Int, encodeLimit: Int) -> Bool {
        let limit = min(64, max(1, packetLimit))
        let encoding = min(64, max(1, encodeLimit))
        return pending >= 0 && inFlight >= 0 && pending < limit &&
            inFlight < encoding && inFlight < limit - pending
    }
}

/// The picture size the Sender streams, named like the displays that have it.
enum TBStreamResolution: String, CaseIterable, Identifiable, Codable {
    case fullHD
    case qhd
    case qhdPlus
    case uhd4K
    case retina4K
    case retina5K

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .fullHD: return 1920
        case .qhd: return 2560
        case .qhdPlus: return 3200
        case .uhd4K: return 3840
        case .retina4K: return 4096
        case .retina5K: return 5120
        }
    }

    var height: Int {
        switch self {
        case .fullHD: return 1080
        case .qhd: return 1440
        case .qhdPlus: return 1800
        case .uhd4K: return 2160
        case .retina4K: return 2304
        case .retina5K: return 2880
        }
    }

    /// Short name; the same in every language.
    var name: String {
        switch self {
        case .fullHD: return "Full HD"
        case .qhd: return "QHD"
        case .qhdPlus: return "QHD+"
        case .uhd4K: return "4K UHD"
        case .retina4K: return "Retina 4K"
        case .retina5K: return "5K"
        }
    }

    var sizeDescription: String { "\(width) × \(height)" }

    /// Automatic H.264/HEVC bitrate at 60 Hz (Mbit/s), from the earlier stream
    /// profiles; lower frame rates scale it down (`TBDisplayCapturePreset`).
    var bitRateAt60Mbps: Int {
        switch self {
        case .fullHD: return 30
        case .qhd: return 52
        case .qhdPlus: return 78
        case .uhd4K: return 105
        case .retina4K: return 120
        case .retina5K: return 150
        }
    }
}

/// What the Sender streams: resolution and frame rate. Every technical setting
/// (including the H.264/HEVC bitrate) derives from these by the rules
/// below, which reproduce the earlier fixed stream profiles (Full HD, Smooth,
/// 5K, 5K 60 …) for their resolution and frame rate.
struct TBDisplayCapturePreset: Equatable, Hashable {
    var resolution: TBStreamResolution
    /// One of `TBDisplayCapturePreset.frameRates`.
    var frameRate: Int

    init(resolution: TBStreamResolution, frameRate: Int) {
        self.resolution = resolution
        self.frameRate = Self.frameRates.contains(frameRate) ? frameRate : 60
    }

    /// Selectable frame rates. 24/48 suit film, 25/50 PAL video, 30/60 the
    /// desktop; 48 is the recommended rate for 5K with HEVC.
    static let frameRates = [24, 25, 30, 48, 50, 60]

    // The earlier fixed stream profiles, as resolution and frame rate.
    static let standard1080p = Self(resolution: .fullHD, frameRate: 30)
    static let smooth1080p60 = Self(resolution: .fullHD, frameRate: 60)
    static let standard1440p = Self(resolution: .qhd, frameRate: 30)
    static let smooth1440p60 = Self(resolution: .qhd, frameRate: 60)
    static let smooth1800p60 = Self(resolution: .qhdPlus, frameRate: 60)
    static let crisp2160p60 = Self(resolution: .uhd4K, frameRate: 60)
    static let retina4k60 = Self(resolution: .retina4K, frameRate: 60)
    static let native5k = Self(resolution: .retina5K, frameRate: 48)
    static let native5k60 = Self(resolution: .retina5K, frameRate: 60)

    /// Every resolution and frame rate.
    static var allCases: [Self] {
        TBStreamResolution.allCases.flatMap { resolution in
            frameRates.map { Self(resolution: resolution, frameRate: $0) }
        }
    }

    /// Earlier profile names (saved sessions, automation): resolution and frame
    /// rate, plus the compression the uncompressed profiles stood for.
    static let legacyProfiles: [String: (preset: TBDisplayCapturePreset, codec: TBDisplayCodecPreference?)] = [
        "standard1080p": (standard1080p, nil),
        "smooth1080p60": (smooth1080p60, nil),
        "standard1440p": (standard1440p, nil),
        "smooth1440p60": (smooth1440p60, nil),
        "smooth1800p60": (smooth1800p60, nil),
        "crisp2160p60": (crisp2160p60, nil),
        "retina4k60": (retina4k60, nil),
        "native5k": (native5k, nil),
        "native5k60Experimental": (native5k60, nil),
        "native5k60Uncompressed": (native5k60, .uncompressed),
        "native5k60UncompressedLZ4": (native5k60, .uncompressedLZ4),
        "native5k60Enhanced10Bit": (native5k60, .uncompressedEnhanced),
        "native5k60Full10Bit": (native5k60, .uncompressedFull10Bit),
        "native5k60DPCM": (native5k60, .losslessDPCM)
    ]

    /// "retina5K@48"
    var rawValue: String {
        "\(resolution.rawValue)@\(frameRate)"
    }

    /// Reads `rawValue`, or an earlier profile name.
    init?(rawValue: String) {
        if let legacy = Self.legacyProfiles[rawValue] {
            self = legacy.preset
            return
        }
        let parts = rawValue.split(separator: "@", maxSplits: 1).map(String.init)
        guard parts.count == 2, let resolution = TBStreamResolution(rawValue: parts[0]) else { return nil }
        let rateParts = parts[1].split(separator: "/", maxSplits: 1).map(String.init)
        // A "/<Mbit/s>" suffix from a short-lived fixed-bitrate setting is ignored.
        guard let frameRate = Int(rateParts[0]), Self.frameRates.contains(frameRate) else { return nil }
        self.init(resolution: resolution, frameRate: frameRate)
    }

    var width: Int { resolution.width }
    var height: Int { resolution.height }

    /// "5K 48 Hz"; the same in every language.
    var title: String { "\(resolution.name) \(frameRate) Hz" }

    /// "5120 × 2880 @ 48"
    var description: String { "\(resolution.sizeDescription) @ \(frameRate)" }

    /// High-frame-rate 5K: the setting that needs the tuned encoder below.
    private var isHighRate5K: Bool { resolution == .retina5K && frameRate >= 50 }

    /// H.264/HEVC target bitrate: the earlier profiles' 60 Hz value, scaled
    /// down for lower frame rates (Full HD 30 = 20, QHD 30 = 35, 5K 48 = 120
    /// Mbit/s). A target for the encoder, not a limit of the connection.
    var automaticBitRateMbps: Int {
        let factor: Double
        switch frameRate {
        case 50...: factor = frameRate == 60 ? 1.0 : 0.9
        case 48: factor = 0.8
        case 30: factor = 0.68
        default: factor = 0.6
        }
        return max(1, Int((Double(resolution.bitRateAt60Mbps) * factor).rounded()))
    }

    var averageBitRate: Int { automaticBitRateMbps * 1_000_000 }

    /// H.264 up to QHD+, HEVC from 4K on.
    var codecType: CMVideoCodecType {
        width >= 3840 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
    }

    var codecName: String { codecType == kCMVideoCodecType_HEVC ? "HEVC" : "H.264" }

    var queueDepth: Int {
        if let envVal = ProcessInfo.processInfo.environment["QD"], let parsed = Int(envVal) {
            return parsed
        }
        // Five surfaces protect WindowServer from starvation during
        // high-frame-rate 4K capture while the serial pipeline prevents an
        // application-side frame backlog.
        return frameRate > 30 ? 5 : 3
    }

    var expectedFrameRate: Int { frameRate }

    /// ScreenCaptureKit treats `minimumFrameInterval` as a throttle rather than
    /// a target cadence. Requesting headroom avoids losing refreshes to scheduler
    /// tolerance; `TBFrameRatePacer` applies the exact output ceiling later.
    var captureRequestFrameRate: Int {
        expectedFrameRate >= 48 ? expectedFrameRate * 2 : expectedFrameRate
    }

    /// A keyframe every 2 s up to 30 Hz, every second above. High-rate 5K: one
    /// every 4 s (see maxKeyFrameIntervalDuration).
    var maxKeyFrameInterval: Int { frameRate * maxKeyFrameIntervalDuration }

    var maxKeyFrameIntervalDuration: Int {
        // A 5K IDR is several times the size of a P-frame and costs the
        // receiver several frame budgets to transfer, decode and upload.
        // One per second produced a regular once-a-second hitch at 60 fps.
        // The link is reliable TCP and the sender never drops a frame
        // after encoding, so periodic IDRs only bound recovery time;
        // every new session still starts on an IDR.
        if isHighRate5K { return 4 }
        return frameRate > 30 ? 1 : 2
    }

    /// Optional hard ceiling on the encoder's output rate, applied through
    /// `kVTCompressionPropertyKey_DataRateLimits` over a one-second window.
    /// `AverageBitRate` alone lets the hardware encoder overshoot for long
    /// stretches on detailed motion (scrolling text, window drags), which at
    /// 5K60 pushes receiver decode past its frame budget exactly when the
    /// picture is busiest.
    var peakBitRate: Int? {
        isHighRate5K ? averageBitRate * 3 / 2 : nil
    }

    var prioritizeSpeed: Bool { frameRate > 30 }

    var maxPendingVideoPackets: Int {
        if let envVal = ProcessInfo.processInfo.environment["MPVP"], let parsed = Int(envVal) {
            return parsed
        }
        return 3
    }

    var maxFrameDelayCount: Int { frameRate > 30 ? 0 : 1 }

    var dropsBeforeEncodeWhenBacklogged: Bool { frameRate > 30 }

    var maxInFlightEncodeFrames: Int {
        if let envVal = ProcessInfo.processInfo.environment["MIFEF"], let parsed = Int(envVal) {
            return parsed
        }
        return 5
    }

    var captureResolution: SCCaptureResolutionType {
        width >= 3840 ? .best : .nominal
    }

    /// The virtual display refreshes at a multiple of the stream: 48 Hz for
    /// 24/48, 50 Hz for 25/50, otherwise 60 Hz.
    var virtualDisplayRefreshRate: Double {
        switch frameRate {
        case 24, 48: return 48
        case 25, 50: return 50
        default: return 60
        }
    }

    /// Virtual display mode that makes the render resolution equal the stream
    /// resolution. macOS HiDPI is strictly 2x, so a (w/2, h/2) mode backs onto a
    /// (w, h) framebuffer, which ScreenCaptureKit then captures 1:1.
    ///
    /// Costs screen real estate: the desktop reports "looks like w/2 x h/2" rather
    /// than the receiver's default 2560 x 1440.
    var renderMatchedDisplayMode: TBVirtualDisplayModeSize {
        TBVirtualDisplayModeSize(width: width / 2, height: height / 2)
    }

    /// Logical desktop size the user ends up with under render matching.
    var renderMatchedDesktopDescription: String {
        "\(width / 2) × \(height / 2)"
    }

    /// Virtual display mode for a receiver whose panel already matches the stream
    /// pixel for pixel. Rendering 1x keeps the desktop at its true size and makes
    /// capture 1:1; the HiDPI variant would halve the logical desktop and draw every
    /// control at 2x on a panel with no extra pixels to resolve it.
    var nativeScaleDisplayMode: TBVirtualDisplayModeSize {
        TBVirtualDisplayModeSize(width: width, height: height, isHiDPI: false)
    }

    /// True for Full HD, which targets a receiver panel of exactly this
    /// resolution, with no extra pixels for a HiDPI backing store.
    ///
    /// The receiver advertises a fixed 5120x2880 panel and a 2560x1440 HiDPI mode
    /// no matter what it is actually plugged into, so its profile cannot be used to
    /// detect a non-Retina panel; the stream resolution is the signal instead. A
    /// 21.5-inch non-Retina iMac at Full HD wants a 1920x1080 1x desktop: HiDPI
    /// would render the desktop at 960x540 and draw every control at 2x, and the
    /// receiver's own 1440p default would rescale twice on the way out.
    var rendersAtNativeScale: Bool { resolution == .fullHD }
}

/// A zero-buffer frame-rate ceiling for capture callbacks. Deadlines advance on
/// the ideal output timeline, allowing 75 Hz input to be sampled evenly at 60 Hz.
/// Long idle gaps reset the cadence instead of accumulating burst credit.
struct TBFrameRatePacer {
    private let frameInterval: CMTime
    private let deadlineTolerance = CMTime(value: 1, timescale: 10_000)
    private var nextDeadline: CMTime?

    init(maximumFrameRate: Int) {
        frameInterval = maximumFrameRate > 0
            ? CMTime(value: 1, timescale: CMTimeScale(maximumFrameRate))
            : .invalid
    }

    mutating func shouldEmit(presentationTime: CMTime) -> Bool {
        guard frameInterval.isValid, presentationTime.isValid,
              !presentationTime.isIndefinite else { return true }

        guard let deadline = nextDeadline else {
            nextDeadline = CMTimeAdd(presentationTime, frameInterval)
            return true
        }

        if CMTimeCompare(presentationTime, CMTimeSubtract(deadline, frameInterval)) < 0 {
            nextDeadline = CMTimeAdd(presentationTime, frameInterval)
            return true
        }

        guard CMTimeCompare(CMTimeAdd(presentationTime, deadlineTolerance), deadline) >= 0 else {
            return false
        }

        if CMTimeCompare(CMTimeSubtract(presentationTime, deadline), frameInterval) > 0 {
            nextDeadline = CMTimeAdd(presentationTime, frameInterval)
        } else {
            nextDeadline = CMTimeAdd(deadline, frameInterval)
        }
        return true
    }
}

enum TBDisplayCodecPreference: String, CaseIterable, Identifiable, Codable {
    case automatic
    case h264
    case hevc
    /// Raw NV12 frames. Falls back to automatic if the receiver lacks support.
    case uncompressed
    /// Raw NV12 frames compressed losslessly with LZ4. Sent like
    /// `uncompressed` (without LZ4) to receivers that cannot decode it.
    case uncompressedLZ4
    /// LZ4 plus 10-bit capture dithered to 8 bit on the GPU and parallel data
    /// streams. Each part falls back on its own if the receiver or the GPU
    /// cannot use it.
    case uncompressedEnhanced
    /// Full 10-bit RGB, 4 bytes per pixel, with LZ4 and parallel data streams.
    /// About 30 frames per second at 5K. Falls back to `uncompressedEnhanced`
    /// if the receiver cannot show it.
    case uncompressedFull10Bit
    /// Whole frames in 10-bit RGB, losslessly compressed with tile-DPCM on the
    /// GPU and decoded on the Receiver's GPU (upstream PR #201). Falls back to
    /// `uncompressedFull10Bit` if the receiver cannot decode it.
    case losslessDPCM
    /// 10-bit capture dithered to 8-bit NV12, without LZ4.
    case uncompressedDithered
    /// Full 10-bit RGB without LZ4.
    case uncompressedTenBit
    /// Lossless DPCM of 8-bit RGB captures.
    case losslessDPCM8Bit

    var usesRawFrames: Bool {
        switch self {
        case .uncompressed, .uncompressedLZ4, .uncompressedEnhanced, .uncompressedFull10Bit, .losslessDPCM,
             .uncompressedDithered, .uncompressedTenBit, .losslessDPCM8Bit: return true
        case .automatic, .h264, .hevc: return false
        }
    }

    var compressesRawFrames: Bool {
        self == .uncompressedLZ4 || self == .uncompressedEnhanced || self == .uncompressedFull10Bit
            || self == .losslessDPCM || self == .losslessDPCM8Bit
    }

    /// Sends whole frames as lossless DPCM (packet type 0x27).
    var usesDPCM: Bool { self == .losslessDPCM || self == .losslessDPCM8Bit }

    /// Full 10-bit RGB in the changed-rows modes.
    var sendsFullTenBit: Bool { self == .uncompressedFull10Bit || self == .uncompressedTenBit }

    /// Captured in 10-bit and dithered to 8-bit NV12 before sending.
    var dithersTenBit: Bool { self == .uncompressedEnhanced || self == .uncompressedDithered }

    /// The method and colour depth shown in the menus.
    var method: TBCompressionMethod {
        switch self {
        case .automatic: return .automatic
        case .h264: return .h264
        case .hevc: return .hevc
        case .uncompressed, .uncompressedDithered, .uncompressedTenBit: return .uncompressed
        case .uncompressedLZ4, .uncompressedEnhanced, .uncompressedFull10Bit: return .lz4
        case .losslessDPCM, .losslessDPCM8Bit: return .dpcm
        }
    }

    var colorDepth: TBColorDepth {
        switch self {
        case .uncompressedDithered, .uncompressedEnhanced: return .tenBitDithered
        case .uncompressedTenBit, .uncompressedFull10Bit, .losslessDPCM: return .tenBit
        case .automatic, .h264, .hevc, .uncompressed, .uncompressedLZ4, .losslessDPCM8Bit: return .eightBit
        }
    }

    /// The compression for a method and colour depth; nil where the method
    /// can't carry that depth (H.264/HEVC/Automatic are 8-bit; DPCM has no
    /// dithered variant).
    static func make(method: TBCompressionMethod, depth: TBColorDepth) -> TBDisplayCodecPreference? {
        switch (method, depth) {
        case (.automatic, .eightBit): return .automatic
        case (.h264, .eightBit): return .h264
        case (.hevc, .eightBit): return .hevc
        case (.uncompressed, .eightBit): return .uncompressed
        case (.uncompressed, .tenBitDithered): return .uncompressedDithered
        case (.uncompressed, .tenBit): return .uncompressedTenBit
        case (.lz4, .eightBit): return .uncompressedLZ4
        case (.lz4, .tenBitDithered): return .uncompressedEnhanced
        case (.lz4, .tenBit): return .uncompressedFull10Bit
        case (.dpcm, .eightBit): return .losslessDPCM8Bit
        case (.dpcm, .tenBit): return .losslessDPCM
        default: return nil
        }
    }

    /// All uncompressed modes can spread frames over parallel connections
    /// (session setting "Parallel connections").
    var usesParallelStreams: Bool { usesRawFrames }

    /// The 10-bit changed-rows modes need parallel connections to keep up at
    /// 5K; choosing them turns the session setting on.
    var needsParallelStreams: Bool {
        self == .uncompressedEnhanced || self == .uncompressedFull10Bit || self == .uncompressedTenBit
    }

    var id: String { rawValue }
}

/// Latency setting (experimental): what happens when a large change would
/// take long to reach the Receiver. Each compression applies it its own way.
enum TBLatencyMode: String, CaseIterable, Identifiable, Sendable {
    /// Full quality always; a large change takes as long as it takes.
    case standard
    /// Only outliers are caught: the encoder caps short bursts; changed rows
    /// that would take longer than about two frames go out at half size first.
    case balanced
    /// The delay stays as even as possible: the encoder's real-time mode;
    /// changed rows that would take longer than one frame go out at half or
    /// quarter size first.
    case low

    var id: String { rawValue }
}

/// What a latency setting acts on for a compression.
enum TBLatencyTarget: Equatable, Sendable {
    /// H.264 / HEVC: the hardware encoder's rate control.
    case encoder
    /// Uncompressed and LZ4 changed rows: large changes at reduced size first.
    case rows
    /// DPCM sends whole frames; the setting changes nothing.
    case none

    static func of(_ compression: TBDisplayCodecPreference) -> TBLatencyTarget {
        switch compression {
        case .automatic, .h264, .hevc: return .encoder
        case .losslessDPCM, .losslessDPCM8Bit: return .none
        default: return .rows
        }
    }
}

/// The compression method, shown in the menu without the colour depth.
enum TBCompressionMethod: String, CaseIterable, Identifiable {
    case automatic, h264, hevc, uncompressed, lz4, dpcm
    var id: String { rawValue }
}

/// Colour depth of the stream.
enum TBColorDepth: String, CaseIterable, Identifiable {
    case eightBit
    /// Captured in 10-bit, sent and shown in 8-bit with a fine dither pattern.
    case tenBitDithered
    case tenBit
    var id: String { rawValue }
}

struct TBDisplayCodecDecision: Equatable {
    let codecType: CMVideoCodecType
    let usedFallback: Bool
}

/// Colour space of the virtual display and the video, chosen per session
/// (experimental). Automatic follows the Receiver's panel.
enum TBVideoColorSpacePreference: String, CaseIterable, Identifiable, Codable {
    case automatic
    case sRGB
    case displayP3

    var id: String { rawValue }
}

/// The colour space a session actually uses. The virtual display gets its
/// primaries, capture converts into it, the encoder tags the video with it and
/// the session ack announces it to the Receiver, which tags its Metal layer.
enum TBVideoColorSpace: String, Equatable {
    /// Wire names: see color_space.h in the Receiver.
    case sRGB = "srgb"
    case displayP3 = "displayP3"

    struct Chromaticities: Equatable, Sendable {
        let white: CGPoint
        let red: CGPoint
        let green: CGPoint
        let blue: CGPoint
    }

    /// CIE 1931 xy chromaticities for the virtual display (D65 white point).
    var chromaticities: Chromaticities {
        switch self {
        case .sRGB:
            return Chromaticities(white: CGPoint(x: 0.3127, y: 0.3290),
                                  red: CGPoint(x: 0.64, y: 0.33),
                                  green: CGPoint(x: 0.30, y: 0.60),
                                  blue: CGPoint(x: 0.15, y: 0.06))
        case .displayP3:
            return Chromaticities(white: CGPoint(x: 0.3127, y: 0.3290),
                                  red: CGPoint(x: 0.680, y: 0.320),
                                  green: CGPoint(x: 0.265, y: 0.690),
                                  blue: CGPoint(x: 0.150, y: 0.060))
        }
    }

    /// What ScreenCaptureKit and CGDisplayStream convert the capture into.
    var cgColorSpaceName: CFString {
        switch self {
        case .sRGB: return CGColorSpace.sRGB
        case .displayP3: return CGColorSpace.displayP3
        }
    }

    /// Colour primaries tag for the H.264/HEVC stream.
    var videoColorPrimaries: CFString {
        switch self {
        case .sRGB: return kCVImageBufferColorPrimaries_ITU_R_709_2
        case .displayP3: return kCVImageBufferColorPrimaries_P3_D65
        }
    }

    var title: String {
        switch self {
        case .sRGB: return "sRGB"
        case .displayP3: return "Display P3"
        }
    }

    /// nil: the Receiver cannot colour-manage (older Receiver or an SDL
    /// renderer). The session then stays as before: a virtual display with
    /// the iMac's wide-gamut primaries and unlabelled video.
    static func resolve(preference: TBVideoColorSpacePreference,
                        receiverSupportsTags: Bool,
                        receiverPanelColorSpace: String?) -> TBVideoColorSpace? {
        guard receiverSupportsTags else { return nil }
        switch preference {
        case .automatic:
            return receiverPanelColorSpace == TBVideoColorSpace.displayP3.rawValue ? .displayP3 : .sRGB
        case .sRGB:
            return .sRGB
        case .displayP3:
            return .displayP3
        }
    }

    static func resolve(preference: TBVideoColorSpacePreference,
                        profile: TBMonitorDisplayProfile) -> TBVideoColorSpace? {
        resolve(preference: preference,
                receiverSupportsTags: profile.supportsColorSpaceTags == true,
                receiverPanelColorSpace: profile.panelColorSpace)
    }
}

enum TBDisplayCaptureSource: String, CaseIterable, Identifiable {
    case desktopMirror
    case extendedDesktop

    var id: String { rawValue }

    func title(_ language: TBDisplaySenderLanguage) -> String {
        switch self {
        case .desktopMirror:
            return TBDisplaySenderL10n.text("sender.source.desktop_mirror", language)
        case .extendedDesktop:
            return TBDisplaySenderL10n.text("sender.source.extended_desktop", language)
        }
    }

    func virtualDisplayIdentity(receiverKey: String) -> TBVirtualDisplayIdentity {
        switch self {
        case .desktopMirror:
            return .desktopMirror
        case .extendedDesktop:
            return .extendedDesktop(receiverKey: receiverKey)
        }
    }
}

enum TBInputControlRole: String, CaseIterable, Identifiable {
    case off
    case senderMaster
    case receiverMaster

    var id: String { rawValue }

    func usesLowLatencyCursorOverlay(largeCursorEnabled: Bool) -> Bool {
        // ScreenCaptureKit preserves every native macOS cursor shape, including
        // temporary system cursors such as the screenshot crosshair. The custom
        // overlay is reserved for the explicit large-cursor accessibility option.
        largeCursorEnabled
    }

    func changesCursorCaptureMode(
        from previousRole: TBInputControlRole,
        largeCursorEnabled: Bool
    ) -> Bool {
        usesLowLatencyCursorOverlay(largeCursorEnabled: largeCursorEnabled)
            != previousRole.usesLowLatencyCursorOverlay(largeCursorEnabled: largeCursorEnabled)
    }
}

enum TBInputGestureMode: String, CaseIterable, Identifiable {
    case native
    case relayToSlave

    var id: String { rawValue }
}

private final class TBDirectDisplayStreamCapture {
    // Strong reference so the pipeline (and its delivery queue) outlives every
    // frame callback — a stray frame must never deref a freed pipeline.
    private let pipeline: TBVideoPipeline
    private let queue: DispatchQueue
    private var stream: CGDisplayStream?
    // CGDisplayStreamStop is asynchronous: frames already in flight keep arriving
    // until the stream delivers a final `.stopped` frame, and releasing the
    // CGDisplayStream before then crashes inside SkyLight's
    // `_CGYDisplayStreamFrameAvailable`. This self-reference keeps the capture
    // object (and the stream) alive from stop() until that `.stopped` frame.
    private var pendingStopRetain: TBDirectDisplayStreamCapture?

    init(pipeline: TBVideoPipeline, queue: DispatchQueue) {
        self.pipeline = pipeline
        self.queue = queue
    }

    func start(displayID: CGDirectDisplayID, preset: TBDisplayCapturePreset, showCursor: Bool) -> Bool {
        let mutableProperties = NSMutableDictionary(dictionary: [
            CGDisplayStream.showCursor: showCursor,
            CGDisplayStream.queueDepth: preset.queueDepth,
            CGDisplayStream.minimumFrameTime: 1.0 / Double(preset.expectedFrameRate)
        ])
        if let colorSpace = pipeline.colorSpace,
           let space = CGColorSpace(name: colorSpace.cgColorSpaceName) {
            // Convert into the session's colour space, as ScreenCaptureKit does.
            mutableProperties[CGDisplayStream.colorSpace] = space
        }
        let properties: NSDictionary = mutableProperties

        let displayStream = CGDisplayStream(
            dispatchQueueDisplay: displayID,
            outputWidth: preset.width,
            outputHeight: preset.height,
            pixelFormat: Int32(kCVPixelFormatType_32BGRA),
            properties: properties,
            queue: queue
        ) { [weak self] status, displayTime, surface, _ in
            // Delivered on `queue` — the pipeline's own serial queue — so encode
            // runs here, off the main thread, with no extra hop.
            guard let self else { return }
            self.pipeline.observeCaptureStatus(TBCaptureHealth.State(status))
            if status == .stopped {
                // The stream has fully drained; no further frames will arrive, so
                // it is now safe to release the stream and drop the self-retain.
                self.stream = nil
                self.pendingStopRetain = nil
                return
            }
            guard status == .frameComplete, let surface else { return }
            // After pipeline.stop(), encodeDisplaySurface() no-ops on its `running`
            // guard, so a late in-flight frame here is harmless.
            self.pipeline.encodeDisplaySurface(surface, displayTime: displayTime)
        }

        guard let displayStream, displayStream.start() == .success else {
            return false
        }

        stream = displayStream
        return true
    }

    func stop() {
        guard stream != nil else { return }
        // Stay alive until the `.stopped` frame arrives (see pendingStopRetain);
        // the stream is released in the handler, never here, so it is never freed
        // with frame events still queued on `queue`.
        pendingStopRetain = self
        stream?.stop()
    }

    deinit {
        stop()
    }
}

/// Owns the capture→encode→send video pipeline and runs it entirely on a
/// dedicated serial queue, off the main thread. SwiftUI layout (or any other
/// main-thread work) therefore cannot stall frame delivery. All mutable encode
/// state is confined to `queue`; the two values the main thread polls
/// (`sentFrames`, capture health) are guarded by a small lock instead of
/// a per-frame hop back to main.
/// Starts connections and waits until each is ready (then sends `hello`) or
/// has failed, at most `timeout` seconds. Returns the indexes that are ready.
private final class TBDataStreamOpener: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Int
    private var ready: Set<Int> = []
    private var settledIndexes: Set<Int> = []
    private var finished = false
    private let continuation: CheckedContinuation<Set<Int>, Never>

    private init(count: Int, continuation: CheckedContinuation<Set<Int>, Never>) {
        self.pending = count
        self.continuation = continuation
    }

    private func settle(_ index: Int?, isReady: Bool, force: Bool = false) {
        lock.lock()
        if finished { lock.unlock(); return }
        if let index {
            guard settledIndexes.insert(index).inserted else { lock.unlock(); return }
            if isReady { ready.insert(index) }
            pending -= 1
        }
        let done = force || pending <= 0
        if done { finished = true }
        let result = ready
        lock.unlock()
        if done { continuation.resume(returning: result) }
    }

    static func open(
        _ connections: [NWConnection],
        hello: Data,
        queue: DispatchQueue,
        timeout: TimeInterval
    ) async -> Set<Int> {
        guard !connections.isEmpty else { return [] }
        return await withCheckedContinuation { continuation in
            let opener = TBDataStreamOpener(count: connections.count, continuation: continuation)
            for (index, connection) in connections.enumerated() {
                connection.stateUpdateHandler = { [weak connection] state in
                    switch state {
                    case .ready:
                        connection?.send(content: hello, completion: .contentProcessed({ _ in }))
                        opener.settle(index, isReady: true)
                    case .failed, .cancelled:
                        opener.settle(index, isReady: false)
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                opener.settle(nil, isReady: false, force: true)
            }
        }
    }
}

/// Parts of one frame still in flight; only touched on the pipeline queue.
private final class TBPendingParts: @unchecked Sendable {
    var count: Int
    init(count: Int) { self.count = count }
}

/// Lossless tile-DPCM (TBD2) encoder for packed 10-bit RGB captures, from
/// upstream pull request #201 by Aykut Alpgiray Ates and Biao. Encodes on the
/// GPU; if that fails, the CPU reference encoder produces the same format
/// (correct, but much slower). Confined to the video pipeline's queue.
final class TBDPCMFrameEncoder {
    private var gpu: OpaquePointer?
    private var cpuBuffer = Data()
    private let adaptiveColor: Bool
    /// Packed 10-bit RGB ('l10r') captures; otherwise 8-bit BGRA.
    private let tenBit: Bool
    var usesGPU: Bool { gpu != nil }

    init(useGPU: Bool = true, tenBit: Bool = true, adaptiveColor: Bool = false) {
        gpu = useGPU ? tb_dpcm_gpu_create() : nil
        self.tenBit = tenBit
        self.adaptiveColor = adaptiveColor
    }

    deinit {
        if let gpu { tb_dpcm_gpu_destroy(gpu) }
    }

    /// The encoded frame alone (for tests).
    func encode(_ pixelBuffer: CVPixelBuffer) -> Data? {
        withEncodedBytes(pixelBuffer) { Data(buffer: $0) }
    }

    /// A complete packet of type 0x27.
    func encodePacket(_ pixelBuffer: CVPixelBuffer) -> Data? {
        withEncodedBytes(pixelBuffer) {
            TBMonitorProtocol.makePacket(type: .rawDPCM, payloadBytes: $0)
        }
    }

    /// The encoded bytes are only borrowed inside `makeOwnedData`.
    private func withEncodedBytes<Owned>(_ pixelBuffer: CVPixelBuffer,
                                         makeOwnedData: (UnsafeBufferPointer<UInt8>) -> Owned) -> Owned? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let expectedFormat = tenBit ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA
        let depthFlag: Int32 = tenBit ? 1 : 0
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == expectedFormat,
              !CVPixelBufferIsPlanar(pixelBuffer),
              width > 0, height > 0, width <= 5120, height <= 2880,
              stride >= width * 4, stride <= Int(Int32.max),
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self)
        else { return nil }

        if let gpu {
            var blob: UnsafePointer<UInt8>?
            let count = adaptiveColor
                ? tb_dpcm_gpu_encode_adaptive(gpu, base, Int32(stride), Int32(width), Int32(height), depthFlag, 0, &blob)
                : tb_dpcm_gpu_encode(gpu, base, Int32(stride), Int32(width), Int32(height), depthFlag, 0, &blob)
            if count > 0, count < Int(TBMonitorProtocol.maxPacketLength), let blob {
                return makeOwnedData(UnsafeBufferPointer(start: blob, count: count))
            }
            tb_dpcm_gpu_destroy(gpu)
            self.gpu = nil
            TBLog.connection.warning("dpcm: GPU encoder failed; using the CPU encoder, the frame rate may drop")
        }
        let capacity = tb_dpcm_max_size(Int32(width), Int32(height))
        guard capacity > 0, capacity < Int(TBMonitorProtocol.maxPacketLength) else { return nil }
        if cpuBuffer.count != capacity {
            cpuBuffer = Data(count: capacity)
        }
        let count = cpuBuffer.withUnsafeMutableBytes { output in
            if adaptiveColor {
                return tb_dpcm_encode_adaptive(base, Int32(stride), Int32(width), Int32(height), depthFlag,
                                               output.bindMemory(to: UInt8.self).baseAddress, capacity)
            }
            return tb_dpcm_encode(base, Int32(stride), Int32(width), Int32(height), depthFlag,
                                  output.bindMemory(to: UInt8.self).baseAddress, capacity)
        }
        guard count > 0 else { return nil }
        return cpuBuffer.withUnsafeBytes { output in
            makeOwnedData(UnsafeBufferPointer(start: output.bindMemory(to: UInt8.self).baseAddress,
                                             count: count))
        }
    }
}

private final class TBVideoPipeline: @unchecked Sendable {
    let queue = DispatchQueue(label: "fd.tbmonitor.sender.pipeline", qos: .userInteractive)

    private let preset: TBDisplayCapturePreset
    private let codecType: CMVideoCodecType
    private let connection: NWConnection
    private let displayName: String
    private let displayID: CGDirectDisplayID
    private let usesRawNV12: Bool
    /// Send only the changed rows of raw frames (packet type 0x24).
    private let usesRawRegions: Bool
    /// Compress raw bands losslessly with LZ4.
    private let compressesRawRegions: Bool
    /// Send 10-bit captures as they are (4 bytes per pixel) instead of NV12.
    private let sendsRawRGB10: Bool
    /// Extra connections that carry raw frames in parallel parts.
    private let dataConnections: [NWConnection]
    /// Converts 10-bit captures to dithered 8-bit NV12; nil captures NV12 directly.
    private let tenBitConverter: TBTenBitConverter?
    /// Whole 10-bit frames as lossless DPCM (packet type 0x27).
    private let sendsDPCM: Bool
    private let dpcmTenBit: Bool
    private let dpcmAdaptiveColor: Bool
    private var dpcmEncoder: TBDPCMFrameEncoder?
    private var loggedDPCMProblem = false
    /// Colour space the session is labelled with; nil leaves the video
    /// unlabelled, as before (older Receiver or SDL renderer).
    let colorSpace: TBVideoColorSpace?
    /// The latency setting as asked for.
    private let latencyMode: TBLatencyMode
    /// The latency setting the pipeline really applies; set in `start()`
    /// (the encoder may refuse its part, an older Receiver can't take
    /// scaled rows). `.standard` = nothing special.
    private(set) var appliedLatency: TBLatencyMode = .standard
    /// The Receiver can enlarge rows sent at reduced size.
    private let scaledRowsAllowed: Bool
    private let onFirstFrame: @Sendable () -> Void

    // Confined to `queue`.
    private var vtEncoder: VTCompressionSession?
    private var vtEncoderRef: Unmanaged<TBVideoPipeline>?
    private var pendingVideoPackets = 0
    private var inFlightEncodeFrames = 0
    private var displayStreamFrameSequence: CMTimeValue = 0
    private var lastEncodedDisplayPTS: CMTime?
    private var frameRatePacer: TBFrameRatePacer
    private var ackSent: Bool
    private var running = false

    // Changed-rows raw frames (confined to `queue`). Rows that changed in
    // frames the pacer or backpressure skipped stay pending, so they go out
    // with the next frame that is sent.
    private var rawPendingSpans: [TBRawRowSpan] = []
    private var rawNeedsFullFrame = true
    private var rawFrameWidth = 0
    private var rawFrameHeight = 0
    private var rawLastFullFrameUptime: TimeInterval = 0
    /// Sequence of frames split over data streams; never 0 on the wire.
    private var rawFrameSequence: UInt32 = 0
    /// A whole frame now and then repairs anything a missed dirty rect left behind.
    private static let rawFullFrameInterval: TimeInterval = 5
    /// Full 10-bit colour: after a frame that LZ4 shrank by less than 20 %
    /// (video), this many frames go out raw before LZ4 is tried again.
    private static let rgb10RawFramesAfterPoorCompression = 30
    private var rgb10RawFramesLeft = 0

    // Latency setting for changed rows (confined to `queue`).
    /// Measured link speed in bytes per second; 0 until a large frame was sent.
    private var rawLinkBytesPerSecond: Double = 0
    /// Bytes on the wire per byte of rows (LZ4 shrinks them), measured.
    private var rawWireRatio: Double = 1
    /// Rows sent at reduced size that still have to go out at full size.
    private var rawOwedSpans: [TBRawRowSpan] = []
    /// The newest captured frame while rows are owed (for the refinement) or
    /// while rows of a skipped frame are still pending (for the flush).
    private var rawLatestSource: CVPixelBuffer?
    private var rawRefineWork: DispatchWorkItem?
    /// Sends pending rows of a skipped frame if no later frame does it.
    private var rawFlushWork: DispatchWorkItem?

    // Read from the main thread (fps timer / watchdog); guarded by `lock`.
    private let lock = NSLock()
    private var _sentFrames = 0
    private var capturedFrames = 0
    private var droppedByFrameRatePacer = 0
    private var droppedBeforeEncodeFrames = 0
    private var droppedAfterEncodeFrames = 0
    private var captureHealth = TBCaptureHealth(now: ProcessInfo.processInfo.systemUptime)

    init(preset: TBDisplayCapturePreset,
         codecType: CMVideoCodecType,
         connection: NWConnection,
         displayName: String,
         displayID: CGDirectDisplayID,
         usesRawNV12: Bool,
         usesRawRegions: Bool = false,
         compressesRawRegions: Bool = false,
         sendsRawRGB10: Bool = false,
         dataConnections: [NWConnection] = [],
         tenBitConverter: TBTenBitConverter? = nil,
         sendsDPCM: Bool = false,
         dpcmTenBit: Bool = true,
         dpcmAdaptiveColor: Bool = false,
         colorSpace: TBVideoColorSpace? = nil,
         latencyMode: TBLatencyMode = .standard,
         scaledRowsAllowed: Bool = false,
         ackAlreadySent: Bool,
         onFirstFrame: @escaping @Sendable () -> Void) {
        self.preset = preset
        self.codecType = codecType
        self.connection = connection
        self.displayName = displayName
        self.displayID = displayID
        self.usesRawNV12 = usesRawNV12
        self.usesRawRegions = usesRawNV12 && usesRawRegions
        self.compressesRawRegions = usesRawNV12 && usesRawRegions && compressesRawRegions
        self.sendsRawRGB10 = usesRawNV12 && usesRawRegions && sendsRawRGB10
        self.dataConnections = usesRawNV12 && usesRawRegions ? dataConnections : []
        self.tenBitConverter = usesRawNV12 && usesRawRegions ? tenBitConverter : nil
        self.sendsDPCM = usesRawNV12 && sendsDPCM
        self.dpcmTenBit = dpcmTenBit
        self.dpcmAdaptiveColor = self.sendsDPCM && dpcmAdaptiveColor
        self.colorSpace = colorSpace
        self.latencyMode = latencyMode
        self.scaledRowsAllowed = scaledRowsAllowed
        self.frameRatePacer = TBFrameRatePacer(maximumFrameRate: preset.expectedFrameRate)
        self.ackSent = ackAlreadySent
        self.onFirstFrame = onFirstFrame
    }

    // MARK: - Lifecycle (called from the main actor)

    /// Sets up the encoder on `queue`. Returns false if the hardware encoder
    /// could not be created.
    func start() -> Bool {
        queue.sync {
            if usesRawNV12 {
                // Changed rows can be sent at reduced size first; whole raw
                // frames and DPCM keep their size.
                appliedLatency = usesRawRegions && !sendsDPCM && scaledRowsAllowed ? latencyMode : .standard
                running = true
                return true
            }
            setupEncoder()
            running = vtEncoder != nil
            return running
        }
    }

    /// Tears the encoder down on `queue`. Because the queue is serial, any
    /// in-flight `encode` completes before `VTCompressionSessionInvalidate`,
    /// so a frame can never encode into an invalidated session.
    func stop() {
        queue.sync {
            running = false
            if let encoder = vtEncoder { VTCompressionSessionInvalidate(encoder) }
            vtEncoder = nil
            vtEncoderRef?.release()
            vtEncoderRef = nil
            rawRefineWork?.cancel()
            rawRefineWork = nil
            rawFlushWork?.cancel()
            rawFlushWork = nil
            rawLatestSource = nil
            rawOwedSpans = []
        }
    }

    // MARK: - Snapshots for the main thread

    var sentFramesSnapshot: Int {
        lock.lock(); defer { lock.unlock() }
        return _sentFrames
    }

    var captureHealthSnapshot: TBCaptureHealth {
        lock.lock(); defer { lock.unlock() }
        return captureHealth
    }

    func observeCaptureStatus(_ state: TBCaptureHealth.State) {
        lock.lock(); defer { lock.unlock() }
        captureHealth.observe(state, now: ProcessInfo.processInfo.systemUptime)
    }

    func diagnosticsSnapshot() -> (pending: Int, inFlight: Int, ptsSeq: CMTimeValue, captured: Int, droppedPacing: Int, droppedPre: Int, droppedPost: Int) {
        queue.sync {
            (
                pending: pendingVideoPackets,
                inFlight: inFlightEncodeFrames,
                ptsSeq: displayStreamFrameSequence,
                captured: capturedFrames,
                droppedPacing: droppedByFrameRatePacer,
                droppedPre: droppedBeforeEncodeFrames,
                droppedPost: droppedAfterEncodeFrames
            )
        }
    }

    private func markCaptureFrame() {
        capturedFrames += 1
        lock.lock()
        captureHealth.recordFrame(now: ProcessInfo.processInfo.systemUptime)
        lock.unlock()
    }

    // MARK: - Encoder setup (on `queue`)

    private func setupEncoder() {
        if let encoder = vtEncoder { VTCompressionSessionInvalidate(encoder) }
        vtEncoder = nil
        vtEncoderRef?.release()
        vtEncoderRef = nil

        let retained = Unmanaged.passRetained(self)
        vtEncoderRef = retained

        let callback: VTCompressionOutputCallback = { ref, _, status, _, sampleBuffer in
            guard let ref else { return }
            let pipeline = Unmanaged<TBVideoPipeline>.fromOpaque(ref).takeUnretainedValue()
            pipeline.queue.async {
                pipeline.inFlightEncodeFrames = max(0, pipeline.inFlightEncodeFrames - 1)
                guard status == noErr, let sampleBuffer else { return }
                pipeline.handleEncoded(sampleBuffer)
            }
        }

        func create(lowLatency: Bool) -> VTCompressionSession? {
            var spec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
            ]
            if lowLatency {
                // Real-time rate control: even frame sizes, no lookahead.
                spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            }
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil,
                width: Int32(preset.width),
                height: Int32(preset.height),
                codecType: codecType,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: callback,
                refcon: retained.toOpaque(),
                compressionSessionOut: &session
            )
            return status == noErr ? session : nil
        }

        appliedLatency = .standard
        var created: VTCompressionSession?
        if latencyMode == .low {
            created = create(lowLatency: true)
            if created != nil {
                appliedLatency = .low
            } else {
                // Not every Mac and codec offers it; the normal encoder still works.
                NSLog("[TBVideoPipeline] low-latency rate control not available; using the normal encoder")
            }
        }
        if created == nil { created = create(lowLatency: false) }
        guard let session = created else {
            retained.release()
            vtEncoderRef = nil
            return
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        if codecType == kCMVideoCodecType_HEVC {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: preset.expectedFrameRate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: preset.maxKeyFrameInterval))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: preset.maxKeyFrameIntervalDuration))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: preset.maxFrameDelayCount))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: preset.averageBitRate))
        if let peakBitRate = preset.peakBitRate {
            let limits = [NSNumber(value: peakBitRate / 8), NSNumber(value: 1.0)] as CFArray
            let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
            if status != noErr {
                // Not every encoder accepts a rate ceiling; average-only is the
                // previous behaviour, so carry on without it.
                NSLog("[TBVideoPipeline] DataRateLimits not supported (status %d); using average bitrate only", status)
            }
        }
        if latencyMode == .balanced,
           let limits = TBLatencyLimits.encoderDataRateLimits(averageBitRate: preset.averageBitRate,
                                                              peakBitRate: preset.peakBitRate,
                                                              frameRate: preset.expectedFrameRate) {
            // Caps short bursts: at most 1.5x the average over about 3 frames.
            let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                              value: limits.map { NSNumber(value: $0) } as CFArray)
            if status == noErr {
                appliedLatency = .balanced
            } else {
                NSLog("[TBVideoPipeline] short-window DataRateLimits not supported (status %d); latency stays standard", status)
            }
        }
        if preset.prioritizeSpeed {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        }
        if let colorSpace {
            // Label the stream like the capture (BT.709 matrix and transfer,
            // the session's primaries), so every decoder knows the colours.
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: colorSpace.videoColorPrimaries)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        vtEncoder = session
    }

    // MARK: - Encode paths (on `queue`)

    /// Opt-in raw passthrough: ScreenCaptureKit already captures NV12,
    /// so we can forward the planes uncompressed and skip the encoder entirely.
    /// This removes all decode cost on the receiver — useful when the receiver is
    /// an older Intel Mac whose HEVC decoder struggles at high resolutions — at
    /// the price of much higher bandwidth (~10.6 Gb/s for 5K@60 4:2:0), which a
    /// direct Thunderbolt Bridge link comfortably sustains.
    /// SCStream capture path. Must be dispatched onto `queue` by the caller.
    func encode(_ sampleBuffer: CMSampleBuffer) {
        guard running, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        markCaptureFrame()
        if usesRawRegions {
            collectRawRegions(from: sampleBuffer, pixelBuffer: pixelBuffer)
        }
        // The refinement sends the newest picture, also of a frame skipped below.
        if usesRawRegions, !rawOwedSpans.isEmpty { rawLatestSource = pixelBuffer }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard frameRatePacer.shouldEmit(presentationTime: pts) else {
            droppedByFrameRatePacer += 1
            if usesRawRegions { keepSkippedRawFrame(pixelBuffer) }
            return
        }
        if sendsDPCM {
            sendDPCMFrame(pixelBuffer)
            return
        }
        if usesRawRegions {
            sendRawRegions(pixelBuffer)
            return
        }
        if usesRawNV12 {
            sendRawFrame(sampleBuffer)
            return
        }
        guard let encoder = vtEncoder else { return }
        if !TBVideoQueueBudget.canEncode(pending: pendingVideoPackets,
                                        inFlight: inFlightEncodeFrames,
                                        packetLimit: preset.maxPendingVideoPackets,
                                        encodeLimit: preset.maxInFlightEncodeFrames) {
            droppedBeforeEncodeFrames += 1
            return
        }
        encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts, using: encoder)
    }

    /// CGDisplayStream capture path. Delivered directly on `queue` by
    /// `TBDirectDisplayStreamCapture`.
    func encodeDisplaySurface(_ surface: IOSurfaceRef, displayTime: UInt64) {
        guard running, let encoder = vtEncoder else { return }
        markCaptureFrame()

        var pts = displayTime != 0
            ? CMClockMakeHostTimeFromSystemUnits(displayTime)
            : CMClockGetTime(CMClockGetHostTimeClock())
        if let last = lastEncodedDisplayPTS, CMTimeCompare(pts, last) <= 0 {
            // VTCompressionSession requires strictly increasing PTS.
            pts = CMTimeAdd(last, CMTime(value: 1, timescale: 600))
        }
        guard frameRatePacer.shouldEmit(presentationTime: pts) else {
            droppedByFrameRatePacer += 1
            return
        }
        if !TBVideoQueueBudget.canEncode(pending: pendingVideoPackets,
                                        inFlight: inFlightEncodeFrames,
                                        packetLimit: preset.maxPendingVideoPackets,
                                        encodeLimit: preset.maxInFlightEncodeFrames) {
            droppedBeforeEncodeFrames += 1
            return
        }

        let attrs: NSDictionary = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: preset.width,
            kCVPixelBufferHeightKey: preset.height,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary()
        ]
        var unmanagedPixelBuffer: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(
            kCFAllocatorDefault,
            surface,
            attrs,
            &unmanagedPixelBuffer
        ) == kCVReturnSuccess, let unmanagedPixelBuffer else {
            return
        }
        let pixelBuffer = unmanagedPixelBuffer.takeRetainedValue()

        displayStreamFrameSequence += 1
        // Derive PTS from the frame's actual capture time. CGDisplayStream
        // delivers frames irregularly (event-driven on screen changes), so a
        // frame-counter PTS would drift away from real wall-clock time over a
        // long session and pace the receiver progressively wrong. displayTime is
        // in mach-absolute units, the same host clock the SCStream path uses.
        lastEncodedDisplayPTS = pts
        encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts, using: encoder)
    }

    private func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp pts: CMTime, using encoder: VTCompressionSession) {
        inFlightEncodeFrames += 1
        let status = VTCompressionSessionEncodeFrame(
            encoder,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: nil,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
        if status != noErr {
            inFlightEncodeFrames = max(0, inFlightEncodeFrames - 1)
        }
    }

    private func handleEncoded(_ sampleBuffer: CMSampleBuffer) {
        guard running else { return }

        if !ackSent {
            ackSent = true
            if let packet = TBMonitorProtocol.makeJSONPacket(type: .createSessionAck, value: makeSessionAck()) {
                connection.send(content: packet, completion: .contentProcessed({ _ in }))
            }
            onFirstFrame()
        }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !notSync

        // Capacity was reserved before encoding. Preserve the complete encoded
        // reference chain; dropping here corrupts HEVC/H.264 until the next IDR.

        if isKeyframe,
           let format = CMSampleBufferGetFormatDescription(sampleBuffer),
           let packet = buildParamSetsPacket(from: format, codecType: codecType) {
            connection.send(content: packet, completion: .contentProcessed({ _ in }))
        }

        if let packet = buildFramePacket(from: sampleBuffer) {
            pendingVideoPackets += 1
            connection.send(content: packet, completion: .contentProcessed({ [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    self.pendingVideoPackets = max(0, self.pendingVideoPackets - 1)
                }
            }))
            lock.lock(); _sentFrames += 1; lock.unlock()
        }
    }

    /// Raw passthrough: package the two NV12 planes of the captured pixel buffer
    /// and send them uncompressed. The receiver blits them directly (no decode).
    /// Payload: [1: format=1(NV12)][BE32 w][BE32 h][BE32 yStride][BE32 uvStride]
    ///          [Y plane: yStride*h][CbCr plane: uvStride*(h/2)]
    private func sendRawFrame(_ sampleBuffer: CMSampleBuffer) {
        guard running,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        // Backpressure: never pile frames on top of a network that can't keep up.
        if pendingVideoPackets >= preset.maxPendingVideoPackets {
            droppedBeforeEncodeFrames += 1
            return
        }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)
        else { return }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        let ySize = yStride * height
        let uvSize = uvStride * uvHeight

        // Send the session ack on the first frame, mirroring the encoded path.
        if !ackSent {
            ackSent = true
            if let packet = TBMonitorProtocol.makeJSONPacket(type: .createSessionAck, value: makeSessionAck()) {
                connection.send(content: packet, completion: .contentProcessed({ _ in }))
            }
            onFirstFrame()
        }

        var payload = Data(capacity: 17 + ySize + uvSize)
        payload.append(1) // format: NV12
        TBMonitorProtocol.appendBE32(&payload, UInt32(width))
        TBMonitorProtocol.appendBE32(&payload, UInt32(height))
        TBMonitorProtocol.appendBE32(&payload, UInt32(yStride))
        TBMonitorProtocol.appendBE32(&payload, UInt32(uvStride))
        payload.append(UnsafeBufferPointer(start: yBase.assumingMemoryBound(to: UInt8.self), count: ySize))
        payload.append(UnsafeBufferPointer(start: uvBase.assumingMemoryBound(to: UInt8.self), count: uvSize))

        let packet = TBMonitorProtocol.makePacket(type: .rawFrame, payload: payload)
        pendingVideoPackets += 1
        connection.send(content: packet, completion: .contentProcessed({ [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.pendingVideoPackets = max(0, self.pendingVideoPackets - 1)
            }
        }))
        lock.lock(); _sentFrames += 1; lock.unlock()
    }

    /// Lossless DPCM: encodes the whole 10-bit frame on the GPU and sends it
    /// as one packet. Never reinterprets another pixel format as 10-bit RGB.
    private func sendDPCMFrame(_ pixelBuffer: CVPixelBuffer) {
        guard running else { return }
        // Backpressure: never pile frames on top of a network that can't keep up.
        if pendingVideoPackets >= preset.maxPendingVideoPackets {
            droppedBeforeEncodeFrames += 1
            return
        }
        if dpcmEncoder == nil {
            dpcmEncoder = TBDPCMFrameEncoder(tenBit: dpcmTenBit, adaptiveColor: dpcmAdaptiveColor)
            TBLog.connection.info("dpcm: encoder on \(self.dpcmEncoder?.usesGPU == true ? "GPU" : "CPU", privacy: .public) adaptiveColor=\(self.dpcmAdaptiveColor, privacy: .public)")
        }
        guard let packet = dpcmEncoder?.encodePacket(pixelBuffer) else {
            droppedBeforeEncodeFrames += 1
            if !loggedDPCMProblem {
                loggedDPCMProblem = true
                TBLog.connection.error("dpcm: frame not encoded; expected packed \(self.dpcmTenBit ? "10-bit RGB (l10r)" : "8-bit BGRA", privacy: .public) up to 5120x2880, got format=\(CVPixelBufferGetPixelFormatType(pixelBuffer), privacy: .public)")
            }
            return
        }
        sendSessionAckIfNeeded()
        pendingVideoPackets += 1
        connection.send(content: packet, completion: .contentProcessed({ [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.pendingVideoPackets = max(0, self.pendingVideoPackets - 1)
            }
        }))
        lock.lock(); _sentFrames += 1; lock.unlock()
    }

    /// Adds the rows that changed in this frame to the pending rows.
    private func collectRawRegions(from sampleBuffer: CMSampleBuffer, pixelBuffer: CVPixelBuffer) {
        // Plain width/height: 10-bit captures are not planar.
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if width != rawFrameWidth || height != rawFrameHeight {
            rawFrameWidth = width
            rawFrameHeight = height
            rawNeedsFullFrame = true
            rawPendingSpans = []
        }
        guard !rawNeedsFullFrame else { return }
        guard let rects = TBRawDirtyRects.pixelRects(in: sampleBuffer, pixelWidth: width, pixelHeight: height) else {
            // No dirty-rect information: only a whole frame is safe.
            rawNeedsFullFrame = true
            rawPendingSpans = []
            return
        }
        rawPendingSpans = TBRawRegionPlanner.union(
            rawPendingSpans,
            TBRawRegionPlanner.rowSpans(for: rects, frameHeight: height)
        )
    }

    /// Changed-rows passthrough: sends only the rows that changed since the
    /// last frame that was sent, optionally LZ4-compressed, as packet 0x24.
    /// With the latency setting, a change that would take too long goes out
    /// at reduced size first (`refining` sends those rows again at full size).
    private func sendRawRegions(_ pixelBuffer: CVPixelBuffer, refining: Bool = false) {
        guard running else { return }
        if !rawOwedSpans.isEmpty { rawLatestSource = pixelBuffer }
        // Backpressure: keep the changed rows pending and send them with a
        // later frame instead of piling packets onto a saturated link.
        if pendingVideoPackets >= preset.maxPendingVideoPackets {
            droppedBeforeEncodeFrames += 1
            if refining { scheduleRawRefinement() } else { keepSkippedRawFrame(pixelBuffer) }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - rawLastFullFrameUptime >= Self.rawFullFrameInterval {
            rawNeedsFullFrame = true
        }
        let fullFrame = rawNeedsFullFrame
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        var spans = fullFrame ? TBRawRegionPlanner.fullFrame(height: height) : rawPendingSpans

        // Latency setting: decide the size before anything is converted.
        var scale = 1
        var sendsOwed = false
        if appliedLatency != .standard, !rawOwedSpans.isEmpty || !spans.isEmpty {
            let sendsRGB10 = CVPixelBufferGetPixelFormatType(pixelBuffer) == TBTenBitConverter.sourcePixelFormat
                && sendsRawRGB10
            let frameInterval = 1.0 / Double(max(1, preset.expectedFrameRate))
            func seconds(_ candidate: [TBRawRowSpan]) -> Double {
                guard rawLinkBytesPerSecond > 0 else { return 0 }
                return Double(TBLatencyLimits.rowBytes(candidate, width: width, rgb10: sendsRGB10))
                    * rawWireRatio / rawLinkBytesPerSecond
            }
            let withOwed = TBRawRegionPlanner.union(spans, rawOwedSpans)
            if refining || TBLatencyLimits.rowScale(seconds: seconds(withOwed), frameInterval: frameInterval,
                                                   mode: appliedLatency) == 1 {
                // Owed rows go along at full size while there is room (and
                // always when the picture has calmed down).
                sendsOwed = !rawOwedSpans.isEmpty
                spans = withOwed
            } else {
                scale = TBLatencyLimits.rowScale(seconds: seconds(spans), frameInterval: frameInterval,
                                                 mode: appliedLatency)
                if scale > 1 {
                    if let aligned = TBRawRegionPlanner.aligned(spans, to: 2 * scale, height: height) {
                        spans = aligned
                    } else {
                        scale = 1
                    }
                }
            }
        }
        // Nothing changed on screen: nothing to send.
        guard !spans.isEmpty else { return }

        // 10-bit captures are either sent as they are or converted (only the
        // rows to send) to dithered NV12.
        let nv12: CVPixelBuffer
        if CVPixelBufferGetPixelFormatType(pixelBuffer) == TBTenBitConverter.sourcePixelFormat, !sendsRawRGB10 {
            guard let converted = tenBitConverter?.convert(pixelBuffer, spans: spans) else {
                rawNeedsFullFrame = true
                return
            }
            nv12 = converted
        } else {
            nv12 = pixelBuffer
        }

        // Parallel data streams when at least one is up, otherwise the session connection.
        let streams = dataConnections.filter { $0.state == .ready }
        let frameSequence: UInt32?
        if streams.isEmpty {
            frameSequence = nil
        } else {
            rawFrameSequence &+= 1
            if rawFrameSequence == 0 { rawFrameSequence = 1 }
            frameSequence = rawFrameSequence
        }
        // Full 10-bit colour: LZ4 shrinks desktop content (windows, text,
        // scrolling pages) several times, which is what makes moving a window
        // fast. Video barely compresses, so after a frame that LZ4 couldn't
        // shrink, rows go out raw for a while, like DisplayBridge sends video.
        let isRGB10 = CVPixelBufferGetPixelFormatType(nv12) == TBTenBitConverter.sourcePixelFormat
        var compress = compressesRawRegions
        if compress, isRGB10, rgb10RawFramesLeft > 0 {
            rgb10RawFramesLeft -= 1
            compress = false
        }
        guard let built = TBRawRegionPacketBuilder.makePackets(
            pixelBuffer: nv12,
            spans: spans,
            fullFrame: fullFrame,
            compress: compress,
            parts: max(1, streams.count),
            frameSequence: frameSequence,
            scale: scale
        ) else { return }
        if compress, isRGB10, built.summary.rawBytes > 0,
           built.summary.wireBytes * 10 > built.summary.rawBytes * 8 {
            rgb10RawFramesLeft = Self.rgb10RawFramesAfterPoorCompression
        }

        sendSessionAckIfNeeded()
        rawPendingSpans = []
        rawFlushWork?.cancel()
        rawFlushWork = nil
        if fullFrame {
            rawNeedsFullFrame = false
            rawLastFullFrameUptime = now
        }
        if appliedLatency != .standard {
            if built.summary.rawBytes >= 256 * 1024 {
                let ratio = Double(built.summary.wireBytes) / Double(built.summary.rawBytes)
                rawWireRatio = 0.7 * rawWireRatio + 0.3 * min(1.2, max(0.02, ratio))
            }
            if built.summary.scale > 1 {
                rawOwedSpans = TBRawRegionPlanner.union(rawOwedSpans, spans)
                rawLatestSource = pixelBuffer
                scheduleRawRefinement()
            } else if sendsOwed {
                rawOwedSpans = []
                rawRefineWork?.cancel()
                rawRefineWork = nil
            }
        }
        // Everything up to this frame is on its way: nothing to keep it for.
        if rawOwedSpans.isEmpty { rawLatestSource = nil }

        // Link speed: measured on large frames sent onto an idle link, so the
        // time is the transfer itself rather than waiting behind other frames.
        let measures = appliedLatency != .standard && pendingVideoPackets == 0
            && built.summary.wireBytes >= 512 * 1024
        let sendStart = ProcessInfo.processInfo.systemUptime
        let wireBytes = built.summary.wireBytes

        // Backpressure counts frames: a frame is done when all its parts are.
        pendingVideoPackets += 1
        let remaining = TBPendingParts(count: built.packets.count)
        for (index, packet) in built.packets.enumerated() {
            let target = streams.isEmpty ? connection : streams[index % streams.count]
            target.send(content: packet, completion: .contentProcessed({ [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    remaining.count -= 1
                    if remaining.count == 0 {
                        self.pendingVideoPackets = max(0, self.pendingVideoPackets - 1)
                        if measures {
                            let elapsed = ProcessInfo.processInfo.systemUptime - sendStart
                            if elapsed > 0.0005 {
                                let sample = Double(wireBytes) / elapsed
                                self.rawLinkBytesPerSecond = self.rawLinkBytesPerSecond == 0
                                    ? sample : 0.7 * self.rawLinkBytesPerSecond + 0.3 * sample
                            }
                        }
                    }
                }
            }))
        }
        lock.lock(); _sentFrames += 1; lock.unlock()
    }

    /// A frame the pacer or backpressure skipped had changed rows. If the
    /// screen goes still now, no later frame would carry them, so they are
    /// sent from this frame one frame interval later (unless a frame that is
    /// sent before then already took them along).
    private func keepSkippedRawFrame(_ pixelBuffer: CVPixelBuffer) {
        guard !rawPendingSpans.isEmpty || rawNeedsFullFrame else { return }
        rawLatestSource = pixelBuffer
        rawFlushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.rawFlushWork = nil
            guard !self.rawPendingSpans.isEmpty || self.rawNeedsFullFrame,
                  let source = self.rawLatestSource else { return }
            // Still no room on the link: sendRawRegions keeps it and tries again.
            self.sendRawRegions(source)
        }
        rawFlushWork = work
        queue.asyncAfter(deadline: .now() + 1.0 / Double(max(1, preset.expectedFrameRate)), execute: work)
    }

    /// Sends owed rows at full size once nothing large changed for a moment.
    private func scheduleRawRefinement() {
        rawRefineWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, !self.rawOwedSpans.isEmpty,
                  let source = self.rawLatestSource else { return }
            self.rawRefineWork = nil
            self.sendRawRegions(source, refining: true)
        }
        rawRefineWork = work
        queue.asyncAfter(deadline: .now() + TBLatencyLimits.refineDelay(appliedLatency), execute: work)
    }

    /// Sent once before the first frame; announces the colour space too.
    private func makeSessionAck() -> TBMonitorCreateSessionAck {
        TBMonitorCreateSessionAck(
            accepted: true,
            displayName: displayName,
            displayID: displayID,
            colorSpace: colorSpace?.rawValue,
            latency: appliedLatency == .standard ? nil : appliedLatency.rawValue
        )
    }

    private func sendSessionAckIfNeeded() {
        guard !ackSent else { return }
        ackSent = true
        if let packet = TBMonitorProtocol.makeJSONPacket(type: .createSessionAck, value: makeSessionAck()) {
            connection.send(content: packet, completion: .contentProcessed({ _ in }))
        }
        onFirstFrame()
    }

    private func buildParamSetsPacket(from format: CMVideoFormatDescription, codecType: CMVideoCodecType) -> Data? {
        if codecType == kCMVideoCodecType_HEVC {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            guard count > 0 else { return nil }

            var payload = Data([2, UInt8(count)])
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                guard let pointer else { continue }
                TBMonitorProtocol.appendBE32(&payload, UInt32(size))
                payload.append(UnsafeBufferPointer(start: pointer, count: size))
            }
            return TBMonitorProtocol.makePacket(type: .paramSets, payload: payload)
        } else {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            guard count > 0 else { return nil }

            var payload = Data([1, UInt8(count)])
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                guard let pointer else { continue }
                TBMonitorProtocol.appendBE32(&payload, UInt32(size))
                payload.append(UnsafeBufferPointer(start: pointer, count: size))
            }
            return TBMonitorProtocol.makePacket(type: .paramSets, payload: payload)
        }
    }

    private func buildFramePacket(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0 else { return nil }

        var payload = Data(count: totalLength)
        let status = payload.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kCMBlockBufferBadCustomBlockSourceErr
            }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: totalLength,
                destination: baseAddress
            )
        }
        guard status == kCMBlockBufferNoErr else { return nil }
        return TBMonitorProtocol.makePacket(type: .frame, payload: payload)
    }
}

/// Live, frequently-updating session readouts (currently just the FPS counter),
/// split out of `TBDisplaySenderSession` so their ~1 Hz changes only invalidate
/// the small subview that displays them rather than the whole session card.
@MainActor
final class TBSessionLiveMetrics: ObservableObject {
    @Published var senderFPS = 0
}

@MainActor
final class TBDisplaySenderSession: NSObject, ObservableObject, Identifiable, @unchecked Sendable {
    private static let receiverIPDefaultsKey = "fd.tbdisplaysender.receiverIP"
    private struct SavedExtendedDisplayArrangement {
        let x: Int32
        let y: Int32
        let isRelativeToMainDisplay: Bool
    }

    private static let extendedArrangementDefaultsPrefix = "com.targetbridge.sender.extended-arrangement"

    private static func normalizedPng(for image: NSImage) -> Data? {
        let targetSize = NSSize(width: 32, height: 32)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(targetSize.width),
            pixelsHigh: Int(targetSize.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }

        let context = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context

        // Clear canvas
        NSColor.clear.set()
        NSRect(origin: .zero, size: targetSize).fill()

        // Draw the image centered
        let x = (targetSize.width - image.size.width) / 2
        let y = (targetSize.height - image.size.height) / 2
        image.draw(in: NSRect(x: x, y: y, width: image.size.width, height: image.size.height))

        NSGraphicsContext.restoreGraphicsState()

        return bitmap.representation(using: .png, properties: [:])
    }

    private static let standardCursorPngs: [Data: Int] = {
        let standardCursors: [(Int, NSCursor)] = [
            (0, NSCursor.arrow),
            (1, NSCursor.iBeam),
            (2, NSCursor.pointingHand),
            (3, NSCursor.resizeLeft),
            (3, NSCursor.resizeRight),
            (3, NSCursor.resizeLeftRight),
            (4, NSCursor.resizeUp),
            (4, NSCursor.resizeDown),
            (4, NSCursor.resizeUpDown),
            (5, NSCursor.closedHand),
            (5, NSCursor.openHand),
            (6, NSCursor.crosshair)
        ]
        var dict = [Data: Int]()
        for (type, cursor) in standardCursors {
            if let png = normalizedPng(for: cursor.image) {
                dict[png] = type
            }
        }

        // Dynamically load private system window resize cursors to support macOS window borders perfectly
        let privateCursors: [(Int, String)] = [
            (3, "_windowResizeEastWestCursor"),
            (4, "_windowResizeNorthSouthCursor"),
            (7, "_windowResizeNorthWestSouthEastCursor"),
            (8, "_windowResizeNorthEastSouthWestCursor"),
            (3, "_horizontalResizeCursor"),
            (4, "_verticalResizeCursor")
        ]
        for (type, selName) in privateCursors {
            let sel = NSSelectorFromString(selName)
            if NSCursor.responds(to: sel),
               let cursorObj = NSCursor.perform(sel)?.takeUnretainedValue() as? NSCursor,
               let png = normalizedPng(for: cursorObj.image) {
                dict[png] = type
            }
        }

        return dict
    }()

    let id = UUID()

    init(
        language: TBDisplaySenderLanguage,
        largeCursor: Bool,
        preventDisplaySleep: Bool,
        autoRestartOnWake: Bool,
        audioEnabled: Bool,
        audioSource: TBAudioSource = .systemCapture,
        verboseDisplayLogging: Bool = false
    ) {
        self.statusText = TBDisplaySenderStatusState.ready.text(language)
        self.receiverPanelText = TBDisplaySenderL10n.waitingReceiverProfile(language)
        self.virtualDisplayText = TBDisplaySenderL10n.virtualDisplayNotCreated(language)
        self.captureDisplayText = TBDisplaySenderL10n.captureDisplayNotAvailable(language)
        self.displayStateText = TBDisplaySenderL10n.displayStateNotAvailable(language)
        self.language = language
        self.largeCursor = largeCursor
        self.preventDisplaySleep = preventDisplaySleep
        self.autoRestartOnWake = autoRestartOnWake
        self.audioEnabled = audioEnabled
        self.audioSource = audioSource
        self.verboseDisplayLogging = verboseDisplayLogging
        self.streamResolutionText = TBDisplaySenderL10n.streamSummary(
            preset: .standard1440p,
            source: .desktopMirror,
            language: language
        )
        super.init()
        registerWakeObservers()
        registerDisplayReconfigurationCallback()
    }

    deinit {
        for token in wakeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            DistributedNotificationCenter.default().removeObserver(token)
        }
        if displayReconfigurationCallbackRegistered {
            CGDisplayRemoveReconfigurationCallback(
                Self.displayReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
        }
    }

    @Published var isConnected = false
    @Published var isStreaming = false
    @Published var statusText: String
    @Published var transportKind: TBTransportKind = .thunderboltBridge
    @Published var localInterfaceIP = ""
    @Published var selectedReceiverID = "" {
        didSet {
            if selectedReceiverID != oldValue {
                receiverSupportsHEVCDecodeHint = nil
                receiverSupportsHEVCSoftwareDecodeHint = nil
                receiverInputMonitoringTrustedHint = nil
                receiverAccessibilityTrustedHint = nil
            }
        }
    }
    @Published var isCableTesting = false
    @Published var cableTestResult: Double? = nil
    private var isCableTestConnection = false
    @Published var receiverIP: String = UserDefaults.standard.string(forKey: receiverIPDefaultsKey) ?? "" {
        didSet {
            UserDefaults.standard.set(receiverIP, forKey: Self.receiverIPDefaultsKey)
            if receiverIP != oldValue {
                receiverSupportsHEVCDecodeHint = nil
                receiverSupportsHEVCSoftwareDecodeHint = nil
                receiverInputMonitoringTrustedHint = nil
                receiverAccessibilityTrustedHint = nil
            }
        }
    }
    var shortHostName: String? {
        if let receiver = TBDisplaySenderService.shared.discoveredReceivers.first(where: {
            $0.matchesPersistedIdentity(selectedReceiverID) ||
            $0.preferredIP == receiverIP ||
            $0.thunderboltIP == receiverIP ||
            $0.networkIP == receiverIP
        }) {
            return receiver.shortHostName
        }
        return nil
    }

    var receiverDisplayName: String {
        if let host = shortHostName {
            return host
        }
        return receiverIP.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var receiverSubtitle: String {
        var parts: [String] = []
        let ip = receiverIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ip.isEmpty {
            parts.append("\(TBDisplaySenderL10n.receiverIP(language)) \(ip)")
        }
        if !receiverPanelText.isEmpty {
            parts.append(receiverPanelText)
        }
        return parts.joined(separator: "\n")
    }

    @Published var audioEnabled: Bool
    @Published var audioSource: TBAudioSource
    @Published var customName = ""
    @Published var customDisplayName = ""
    var audioOutputDeviceAvailable = true
    /// On for new sessions: the device only exists while a session uses it.
    @Published var selectsAudioOutputOnConnect = true
    var sessionTitleProvider: (() -> String)?
    /// What macOS shows for this session's display: its own name, or the session's.
    private var macOSDisplayName: String? {
        let name = customDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? sessionTitleProvider?() : name
    }
    /// Connects when the receiver appears (cable plugged in, receiver
    /// started, Sender launched), like plugging in a display. A session that
    /// ends while the receiver stays reachable is left alone; see `keepAlive`.
    @Published var autoConnect = false
    /// Reconnects after a connection is lost unexpectedly. Off by default.
    /// Not after Stop, and not after the receiver ended the session (for
    /// example Esc on the iMac).
    @Published var keepAlive = false {
        didSet { if !keepAlive { cancelKeepAliveReconnect() } }
    }
    /// Set by a manual Stop: keep alive does not reconnect.
    private var autoConnectSuspended = false
    /// Set when the receiver ended the session: keep alive does not reconnect.
    private var endedByReceiver = false
    private var keepAliveWorkItem: DispatchWorkItem?
    private static let keepAliveRetryDelay: TimeInterval = 3

    /// The receiver just appeared on the network.
    func connectBecauseReceiverAppeared() {
        guard autoConnect, !isConnected, !isStreaming, connection == nil else { return }
        TBLog.connection.info("auto connect: receiver appeared")
        connect()
    }

    private func cancelKeepAliveReconnect() {
        keepAliveWorkItem?.cancel()
        keepAliveWorkItem = nil
    }

    private func scheduleKeepAliveReconnect() {
        guard keepAlive, !autoConnectSuspended, !endedByReceiver else { return }
        cancelKeepAliveReconnect()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.keepAlive, !self.autoConnectSuspended, !self.endedByReceiver,
                  !self.isConnected, !self.isStreaming, self.connection == nil,
                  !self.receiverIP.isEmpty else { return }
            TBLog.connection.info("keep alive: reconnecting after a lost connection")
            self.connect()
        }
        keepAliveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepAliveRetryDelay, execute: item)
    }
    @Published var brightness: Double = 1.0 {
        didSet {
            sendBrightnessUpdate()
        }
    }
    @Published var volume: Double = 0.5 {
        didSet {
            sendVolumeUpdate()
        }
    }
    /// Night Shift / True Tone on the receiver's own panel. Only offered when
    /// the receiver reports it can honour them (both are private CoreBrightness
    /// features, and True Tone needs supporting hardware).
    @Published var nightShiftEnabled = false {
        didSet { if !adoptingReportedTweaks { sendDisplayTweaks() } }
    }
    @Published var trueToneEnabled = false {
        didSet { if !adoptingReportedTweaks { sendDisplayTweaks() } }
    }
    /// Set while adopting state the receiver reported, so the didSet observers
    /// above don't echo it back and start a loop.
    private var adoptingReportedTweaks = false
    @Published var receiverSupportsNightShift = false
    @Published var receiverSupportsTrueTone = false
    var audioAddonAvailable = true
    var receiverSupportsHEVCDecodeHint: Bool?
    var receiverSupportsHEVCSoftwareDecodeHint: Bool?
    var receiverInputMonitoringTrustedHint: Bool?
    var receiverAccessibilityTrustedHint: Bool?
    @Published var senderFPS = 0
    // Live FPS readout. Kept on a dedicated observable so its once-per-second
    // update only re-renders the small FPS subview — not the whole session card
    // or (via the manager's objectWillChange bubble-up) the entire window.
    let liveMetrics = TBSessionLiveMetrics()
    @Published var receiverPanelText: String
    @Published var virtualDisplayText: String
    @Published var captureDisplayText: String
    @Published var displayStateText: String
    @Published var language: TBDisplaySenderLanguage {
        didSet {
            refreshLocalizedText()
        }
    }
    @Published var largeCursor: Bool
    @Published var preventDisplaySleep: Bool = true
    @Published var autoRestartOnWake: Bool = true
    @Published var verboseDisplayLogging: Bool = false {
        didSet {
            if verboseDisplayLogging {
                startVerboseLoggingTimer()
            } else {
                stopVerboseLoggingTimer()
            }
        }
    }
    /// When enabled, the virtual display's backing store is sized to the capture
    /// preset instead of the receiver-advertised 5120x2880. Removes the capture-side
    /// downsample and the GPU cost of rendering pixels that get thrown away.
    @Published var matchRenderToStream: Bool = false

    /// Resolution, frame rate and bitrate of the stream.
    @Published var capturePreset: TBDisplayCapturePreset = .standard1440p {
        didSet {
            if !isStreaming {
                streamResolutionText = TBDisplaySenderL10n.streamSummary(preset: capturePreset, source: captureSource, language: language)
            }
        }
    }
    /// Set when Sender and Receiver run different versions; shown with a
    /// download button until the next connection.
    @Published var versionNotice: String?

    /// The compression actually used (the session's choice).
    var effectiveCodecPreference: TBDisplayCodecPreference { codecPreference }

    /// What Automatic picks for this resolution and frame rate, with the
    /// Receiver's last known HEVC support: H.264 or HEVC.
    var automaticCodecName: String {
        let decision = Self.chooseCodec(
            preference: .automatic,
            preset: capturePreset,
            receiverSupportsHEVC: receiverSupportsHEVCDecodeHint ?? true,
            senderSupportsH264: Self.probeHardwareEncoderSupport(
                codecType: kCMVideoCodecType_H264, width: capturePreset.width, height: capturePreset.height),
            senderSupportsHEVC: Self.probeHardwareEncoderSupport(
                codecType: kCMVideoCodecType_HEVC, width: capturePreset.width, height: capturePreset.height),
            receiverSupportsHEVCSoftware: receiverSupportsHEVCSoftwareDecodeHint ?? false
        )
        guard let decision else { return capturePreset.codecName }
        return decision.codecType == kCMVideoCodecType_HEVC ? "HEVC" : "H.264"
    }

    /// The setting as chosen; see `effectiveParallelStreams` for what applies.
    @Published var parallelStreams: Bool = true

    /// Parallel connections in use: always for the 10-bit changed-rows modes
    /// (they need them), never with Automatic (H.264/HEVC use one
    /// connection), otherwise as chosen.
    var effectiveParallelStreams: Bool {
        Self.effectiveParallelStreams(chosen: parallelStreams, compression: codecPreference)
    }

    static func effectiveParallelStreams(chosen: Bool, compression: TBDisplayCodecPreference) -> Bool {
        if compression.needsParallelStreams { return true }
        if compression == .automatic { return false }
        return chosen
    }
    /// Latency setting (experimental); see `TBLatencyMode`.
    @Published var latencyMode: TBLatencyMode = .standard
    /// What the running stream applies; nil while not streaming.
    @Published private(set) var activeLatency: TBLatencyMode?
    /// Whether the connected Receiver can show rows sent at reduced size;
    /// nil before a profile.
    @Published private(set) var receiverSupportsScaledRows: Bool?

    /// Colour space of the virtual display and video (experimental).
    @Published var colorSpacePreference: TBVideoColorSpacePreference = .automatic
    /// What the running session uses; nil while not streaming or when the
    /// Receiver cannot colour-manage (the video is then unlabelled).
    @Published private(set) var activeColorSpace: TBVideoColorSpace?
    /// Whether the connected Receiver can colour-manage; nil before a profile.
    @Published private(set) var receiverSupportsColorSpaceTags: Bool?

    @Published var codecPreference: TBDisplayCodecPreference = .automatic {
        didSet {
            if !isStreaming {
                streamResolutionText = TBDisplaySenderL10n.streamSummary(
                    preset: capturePreset,
                    source: captureSource,
                    language: language
                )
            }
        }
    }
    @Published var captureSource: TBDisplayCaptureSource = .desktopMirror {
        didSet {
            if !isStreaming {
                streamResolutionText = TBDisplaySenderL10n.streamSummary(preset: capturePreset, source: captureSource, language: language)
            }
        }
    }
    @Published var streamResolutionText: String
    var inputRelayActive = false {
        didSet {
            guard inputRelayActive != oldValue else { return }
            applyCursorOverlayMode()
        }
    }
    @Published var inputControlRole: TBInputControlRole = .off {
        didSet {
            let cursorCaptureModeChanged = inputControlRole.changesCursorCaptureMode(
                from: oldValue,
                largeCursorEnabled: largeCursor
            )
            inputRelayActive = (inputControlRole == .senderMaster)
            if inputControlRole != .receiverMaster {
                injectedRemoteMouseLocation = nil
                injectedLeftClickTracker.reset()
                releaseInjectedModifiersIfNeeded()
                remoteHeldModifierKeyCodes.removeAll()
                suppressedTriggerKeyCode = nil
            }
            if cursorCaptureModeChanged, isStreaming {
                restartCaptureNow()
            }
        }
    }
    @Published var inputGestureMode: TBInputGestureMode = .native
    /// User-defined receiver-master shortcuts for this session. See
    /// TBInputBinding.
    @Published var inputBindings: [TBInputBinding] = []

    private var connection: NWConnection?
    /// Extra connections for raw frames ("enhanced" and full 10-bit modes).
    /// Kept across capture restarts, closed with the session.
    private var dataConnections: [NWConnection] = []
    private let connectionQueue = DispatchQueue(label: "fd.tbmonitor.sender.connection", qos: .userInteractive)
    private var recvBuffer = Data()

    private var session = ReceiverBackedVirtualDisplaySession()
    private let audioConverter = SBAudioConverter()
    private var loopbackAudioSubscription: UUID? {
        didSet { isUsingOutputDevice = loopbackAudioSubscription != nil }
    }
    @Published private(set) var isUsingOutputDevice = false
    private var outputDeviceLevel: Double = 1
    private var activeProfile: TBMonitorDisplayProfile?
    private var activeCodecType: CMVideoCodecType?
    private var activeCodecName: String?

    private var captureDelegate: CaptureDelegate?
    private var scStream: SCStream?
    private var directDisplayStream: TBDirectDisplayStreamCapture?
    private var pipeline: TBVideoPipeline?

    private var sentSnapshot = 0
    private var sessionAckSent = false
    private var captureBlockedByScreenRecordingPermission = false
    private var fpsTimer: Timer?
    private var heartbeatTimer: TBHeartbeatTimer?
    private var firstFrameTimer: Timer?
    private var cursorTimer: Timer?
    private var connectTimeoutWorkItem: DispatchWorkItem?
    /// Name of the local interface the current connect attempt is bound to
    /// (e.g. "bridge0"), resolved when dialing. Diagnostic context only.
    private var connectInterfaceName: String?
    /// Last state reported by NWConnection for the current attempt (e.g.
    /// "waiting(No route to host)") — surfaced when a connect fails or times
    /// out so the real reason is not lost.
    private var lastConnectionStateDetail: String?
    private var statusState: TBDisplaySenderStatusState = .ready
    private var streamingActivity: NSObjectProtocol?
    private var displayWakeAssertionID = IOPMAssertionID(0)
    private var lastCheckedCursor: NSCursor?
    private var lastCheckedCursorType: Int = 0
    private var baselineDisplayIDs = Set<CGDirectDisplayID>()
    private var headlessMirrorUsesVirtualDisplay = false
    private var cursorDisplayID: CGDirectDisplayID = kCGNullDirectDisplay
    private var lastCursorPacket: TBMonitorCursor?
    private var injectedRemoteMouseLocation: CGPoint?
    private var cachedLocalInputEventSource: CGEventSource?
    private var injectedLeftClickTracker = TBInjectedClickStateTracker()
    private let localPointerModifierBridge = TBLocalPointerModifierBridge()
    private var injectedCommandDown = false
    private var injectedShiftDown = false
    private var injectedOptionDown = false
    private var injectedControlDown = false
    private var injectedCapsDown = false
    // Tracks the actual modifier keys still held on the receiver while a
    // System Events shortcut is running, so released keys are never restored.
    private var remoteHeldModifierKeyCodes = Set<UInt16>()
    /// While a binding trigger key is held (matched), swallow its key-up so the
    /// raw trigger key never reaches the slave.
    private var suppressedTriggerKeyCode: UInt16?
    private static var cachedHardwareEncoderSupport: [String: Bool] = [:]
    private var receivedInputEventCount: UInt64 = 0
    var onRemoteSwitchRequest: ((Int) -> Void)?
    var onRemoteDeactivateInputRequest: (() -> Void)?
    nonisolated(unsafe) private var wakeObservers: [NSObjectProtocol] = []
    private var isRestartingCaptureAfterWake = false
    private var captureRestartGeneration: UInt64 = 0
    private var lastLoggedCaptureHealthState: TBCaptureHealth.State?
    nonisolated(unsafe) private var displayReconfigurationCallbackRegistered = false
    private var verboseLoggingTimer: Timer?
    private var captureHealthWatchdog: Timer?

    nonisolated(unsafe) private static let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = { displayID, flags, userInfo in
        guard let userInfo else { return }
        let service = Unmanaged<TBDisplaySenderSession>.fromOpaque(userInfo).takeUnretainedValue()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                service.handleDisplayReconfiguration(displayID: displayID, flags: flags)
            }
        }
    }

    private final class CaptureDelegate: NSObject, SCStreamOutput, SCStreamDelegate {
        var onFrame: ((CMSampleBuffer) -> Void)?
        var onFrameStatus: ((TBCaptureHealth.State) -> Void)?
        var onAudio: ((CMSampleBuffer) -> Void)?
        var onError: ((Error) -> Void)?

        nonisolated func stream(_ stream: SCStream,
                                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                                of type: SCStreamOutputType) {
            if type == .audio {
                onAudio?(sampleBuffer)
                return
            }
            guard type == .screen else { return }
            let state = TBCaptureHealth.State(sampleBuffer: sampleBuffer)
            onFrameStatus?(state)
            guard state.canContainFrame else { return }
            onFrame?(sampleBuffer)
        }

        nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
            onError?(error)
        }
    }

    private func setStatus(_ state: TBDisplaySenderStatusState) {
        statusState = state
        statusText = state.text(language)
    }

    private static func probeHardwareEncoderSupport(
        codecType: CMVideoCodecType,
        width: Int,
        height: Int
    ) -> Bool {
        let cacheKey = "\(codecType)-\(width)x\(height)"
        if let cached = cachedHardwareEncoderSupport[cacheKey] {
            return cached
        }

        let encoderSpecification: CFDictionary = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
        ] as CFDictionary

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codecType,
            encoderSpecification: encoderSpecification,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        if let session {
            VTCompressionSessionInvalidate(session)
        }

        let supported = status == noErr
        cachedHardwareEncoderSupport[cacheKey] = supported
        return supported
    }

    static func chooseCodec(
        preference: TBDisplayCodecPreference,
        preset: TBDisplayCapturePreset,
        receiverSupportsHEVC: Bool,
        senderSupportsH264: Bool,
        senderSupportsHEVC: Bool,
        receiverSupportsHEVCSoftware: Bool = false
    ) -> TBDisplayCodecDecision? {
        let h264Available = senderSupportsH264
        let hevcAvailable = receiverSupportsHEVC && senderSupportsHEVC
        let preferredCodec: CMVideoCodecType

        switch preference {
        case .automatic, .uncompressed, .uncompressedLZ4, .uncompressedEnhanced, .uncompressedFull10Bit, .losslessDPCM,
             .uncompressedDithered, .uncompressedTenBit, .losslessDPCM8Bit:
            preferredCodec = preset.codecType == kCMVideoCodecType_HEVC || hevcAvailable
                ? kCMVideoCodecType_HEVC
                : kCMVideoCodecType_H264
        case .h264:
            preferredCodec = kCMVideoCodecType_H264
        case .hevc:
            preferredCodec = kCMVideoCodecType_HEVC
        }

        if preferredCodec == kCMVideoCodecType_HEVC, hevcAvailable {
            return TBDisplayCodecDecision(codecType: kCMVideoCodecType_HEVC, usedFallback: false)
        }
        if preferredCodec == kCMVideoCodecType_H264, h264Available {
            return TBDisplayCodecDecision(codecType: kCMVideoCodecType_H264, usedFallback: false)
        }
        if preferredCodec == kCMVideoCodecType_HEVC, h264Available {
            return TBDisplayCodecDecision(codecType: kCMVideoCodecType_H264, usedFallback: true)
        }
        if preferredCodec == kCMVideoCodecType_H264, hevcAvailable {
            return TBDisplayCodecDecision(codecType: kCMVideoCodecType_HEVC, usedFallback: true)
        }
        // Software HEVC is a last resort, and requires an explicit receiver capability.
        if receiverSupportsHEVCSoftware && senderSupportsHEVC {
            return TBDisplayCodecDecision(codecType: kCMVideoCodecType_HEVC, usedFallback: true)
        }

        return nil
    }

    private func resolvedCodecDecision(
        for preset: TBDisplayCapturePreset,
        profile: TBMonitorDisplayProfile?
    ) -> TBDisplayCodecDecision? {
        let receiverSupportsHEVC = profile?.supportsHEVCDecode
            ?? receiverSupportsHEVCDecodeHint
            ?? false
        return Self.chooseCodec(
            preference: effectiveCodecPreference,
            preset: preset,
            receiverSupportsHEVC: receiverSupportsHEVC,
            senderSupportsH264: Self.probeHardwareEncoderSupport(
                codecType: kCMVideoCodecType_H264,
                width: preset.width,
                height: preset.height
            ),
            senderSupportsHEVC: Self.probeHardwareEncoderSupport(
                codecType: kCMVideoCodecType_HEVC,
                width: preset.width,
                height: preset.height
            ),
            receiverSupportsHEVCSoftware: profile.map { $0.supportsHEVCSoftwareDecode ?? false }
                ?? receiverSupportsHEVCSoftwareDecodeHint ?? false
        )
    }

    private func resolvedCodecType(for preset: TBDisplayCapturePreset, profile: TBMonitorDisplayProfile?) -> CMVideoCodecType {
        resolvedCodecDecision(for: preset, profile: profile)?.codecType ?? preset.codecType
    }

    private func codecName(for codecType: CMVideoCodecType) -> String {
        codecType == kCMVideoCodecType_HEVC ? "HEVC" : "H.264"
    }

    private func refreshLocalizedText() {
        statusText = statusState.text(language)
        streamResolutionText = TBDisplaySenderL10n.streamSummary(
            preset: capturePreset,
            source: captureSource,
            language: language,
            codecName: activeCodecName
        )

        if let profile = activeProfile {
            receiverPanelText = TBDisplaySenderL10n.receiverSummary(profile, language: language)
        } else {
            receiverPanelText = TBDisplaySenderL10n.waitingReceiverProfile(language)
        }

        if session.displayID != kCGNullDirectDisplay, !session.displayName.isEmpty {
            virtualDisplayText = TBDisplaySenderL10n.virtualDisplaySummary(
                name: session.displayName,
                id: session.displayID,
                language: language
            )
        } else {
            virtualDisplayText = TBDisplaySenderL10n.virtualDisplayNotCreated(language)
        }

        if captureDisplayText.isEmpty
            || captureDisplayText == TBDisplaySenderL10n.captureDisplayNotAvailable(.italian)
            || captureDisplayText == TBDisplaySenderL10n.captureDisplayNotAvailable(.english)
            || captureDisplayText == TBDisplaySenderL10n.captureDisplayNotAvailable(.german)
            || captureDisplayText == TBDisplaySenderL10n.captureDisplayNotAvailable(.french)
            || captureDisplayText == TBDisplaySenderL10n.captureDisplayNotAvailable(.chinese) {
            captureDisplayText = TBDisplaySenderL10n.captureDisplayNotAvailable(language)
        }

        if displayStateText.isEmpty
            || displayStateText == TBDisplaySenderL10n.displayStateNotAvailable(.italian)
            || displayStateText == TBDisplaySenderL10n.displayStateNotAvailable(.english)
            || displayStateText == TBDisplaySenderL10n.displayStateNotAvailable(.german)
            || displayStateText == TBDisplaySenderL10n.displayStateNotAvailable(.french)
            || displayStateText == TBDisplaySenderL10n.displayStateNotAvailable(.chinese) {
            displayStateText = TBDisplaySenderL10n.displayStateNotAvailable(language)
        }
    }

    private func formattedCaptureErrorMessage(for error: Error) -> String {
        let nsError = error as NSError
        let details = "\(nsError.localizedDescription) [\(nsError.domain) \(nsError.code)]"
        let permissionGranted = CGPreflightScreenCaptureAccess()
        let lowered = nsError.localizedDescription.lowercased()

        if !permissionGranted {
            return TBDisplaySenderL10n.missingScreenRecordingPermission(language: language)
        }

        if lowered.contains("denied")
            || lowered.contains("not authorized")
            || lowered.contains("permission")
            || lowered.contains("tcc") {
            return TBDisplaySenderL10n.screenCaptureKitPermissionMismatch(details: details, language: language)
        }

        return details
    }

    func connect() {
        guard connection == nil, !receiverIP.isEmpty, !localInterfaceIP.isEmpty else { return }
        autoConnectSuspended = false
        endedByReceiver = false
        cancelKeepAliveReconnect()
        versionNotice = nil
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        recvBuffer.removeAll(keepingCapacity: false)
        activeProfile = nil
        activeCodecType = nil
        activeCodecName = nil
        lastConnectionStateDetail = nil
        setStatus(.connecting(receiverDisplayName))

        let params = makeConnectionParameters()

        // Scope link-local dials to the interface that owns the local IP.
        // requiredLocalEndpoint pins the source address but NOT the egress
        // interface — the routing table keeps 169.254/16 on the primary
        // interface (usually Wi-Fi), so an unscoped dial to a Thunderbolt
        // Bridge peer leaves via the wrong link and times out.
        let interfaces = TBConnectionDiagnostics.currentIPv4Interfaces()
        connectInterfaceName = TBConnectionDiagnostics.interfaceName(forLocalIP: localInterfaceIP, in: interfaces)
        let scopedHost = TBConnectionDiagnostics.scopedReceiverHost(
            receiverIP: receiverIP,
            localIP: localInterfaceIP,
            interfaces: interfaces
        )
        let dialHost: NWEndpoint.Host
        if scopedHost != receiverIP, let scopedAddress = IPv4Address(scopedHost) {
            dialHost = .ipv4(scopedAddress)
        } else {
            dialHost = NWEndpoint.Host(receiverIP)
        }
        TBLog.connection.info("connect: dialing \(scopedHost, privacy: .public):\(TBMonitorProtocol.port) from \(self.localInterfaceIP, privacy: .public) (\(self.connectInterfaceName ?? "unknown interface", privacy: .public)) transport=\(self.transportKind.rawValue, privacy: .public)")
        let conn = NWConnection(
            host: dialHost,
            port: NWEndpoint.Port(integerLiteral: TBMonitorProtocol.port),
            using: params
        )
        connection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            Task { @MainActor [weak self, weak conn] in
                guard let self, let conn, self.connection === conn else { return }
                switch state {
                case .ready:
                    self.connectTimeoutWorkItem?.cancel()
                    self.connectTimeoutWorkItem = nil
                    self.isConnected = true
                    TBLog.connection.info("connect: ready — \(self.receiverIP, privacy: .public) via \(self.connectInterfaceName ?? "?", privacy: .public)")
                    self.setStatus(.waitingDisplayProfile)
                    self.startHeartbeat()
                    self.sendHello()
                    self.sendInputControlModeUpdate()
                    self.sendBrightnessUpdate()
                    self.sendVolumeUpdate()
                    self.receiveLoop(on: conn)
                case .waiting(let error):
                    // The dial cannot proceed yet (no route, host down, cable
                    // unplugged, firewall drop, …). Record and log the real
                    // reason so a later timeout can report it instead of a
                    // bare "Connection timed out".
                    self.lastConnectionStateDetail = "waiting(\(error.localizedDescription))"
                    TBLog.connection.warning("connect: waiting — \(error.localizedDescription, privacy: .public)")
                case .failed(let error):
                    self.lastConnectionStateDetail = "failed(\(error.localizedDescription))"
                    let detail = TBConnectionDiagnostics.failureDetail(
                        receiverHost: self.receiverIP,
                        port: TBMonitorProtocol.port,
                        localIP: self.localInterfaceIP,
                        interfaceName: self.connectInterfaceName,
                        transport: self.transportKind.rawValue,
                        lastNetworkState: nil
                    )
                    TBLog.connection.error("connect: failed — \(error.localizedDescription, privacy: .public); \(detail, privacy: .public)")
                    self.setStatus(.connectionFailed("\(error.localizedDescription) — \(detail)"))
                    self.stop(resetStatusTo: nil)
                case .cancelled:
                    self.isConnected = false
                default:
                    break
                }
            }
        }

        startConnectWatchdog()
        conn.start(queue: connectionQueue)
    }

    func startCableTest() {
        guard !isCableTesting, !isConnected, !receiverIP.isEmpty else { return }
        isCableTesting = true
        cableTestResult = nil
        isCableTestConnection = true
        connect()
    }

    private func performCableTest() async throws -> Double {
        guard let conn = connection else {
            throw NSError(domain: "TBDisplaySenderService", code: -1, userInfo: [NSLocalizedDescriptionKey: TBDisplaySenderL10n.text("sender.error.no_connection", language)])
        }

        let totalBytes: Int64 = 20 * 1000 * 1000 * 1000
        let chunkSize = 4 * 1000 * 1000
        let totalChunks = Int(totalBytes / Int64(chunkSize))

        // Pre-allocate the single test packet to avoid memory overhead
        var packet = Data()
        TBMonitorProtocol.appendBE32(&packet, UInt32(1 + chunkSize))
        packet.append(TBMonitorPacketType.testData.rawValue)
        packet.append(Data(repeating: 0, count: chunkSize))

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let startTime = DispatchTime.now()
                let condition = NSCondition()

                let lock = NSLock()
                var sendError: Error?
                var resumed = false
                var inFlightCount = 0

                func finish(with error: Error?) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    if let error = error {
                        continuation.resume(throwing: error)
                    } else {
                        let endTime = DispatchTime.now()
                        let nanoTime = endTime.uptimeNanoseconds - startTime.uptimeNanoseconds
                        let timeInSeconds = Double(nanoTime) / 1_000_000_000.0

                        // 20 GB = 20,000,000,000 bytes = 160,000,000,000 bits
                        // Decimal Gigabits = bits / 1,000,000,000
                        let totalBits = Double(totalBytes) * 8.0
                        let rate = totalBits / 1_000_000_000.0 / timeInSeconds
                        continuation.resume(returning: rate)
                    }
                }

                for _ in 0..<totalChunks {
                    lock.lock()
                    let err = sendError
                    lock.unlock()
                    if err != nil {
                        break
                    }

                    condition.lock()
                    while inFlightCount >= 8 {
                        lock.lock()
                        let errCheck = sendError
                        lock.unlock()
                        if errCheck != nil {
                            break
                        }
                        condition.wait()
                    }

                    lock.lock()
                    let errCheck2 = sendError
                    lock.unlock()
                    if errCheck2 != nil {
                        condition.unlock()
                        break
                    }

                    inFlightCount += 1
                    condition.unlock()

                    conn.send(content: packet, completion: .contentProcessed({ error in
                        if let error = error {
                            lock.lock()
                            if sendError == nil {
                                sendError = error
                            }
                            lock.unlock()
                        }

                        condition.lock()
                        inFlightCount -= 1
                        condition.broadcast()
                        condition.unlock()
                    }))
                }

                // Wait for all outstanding packets to complete (up to 3 seconds)
                let limitDate = Date().addingTimeInterval(3.0)
                condition.lock()
                while inFlightCount > 0 {
                    if !condition.wait(until: limitDate) {
                        break // Timed out
                    }
                }
                condition.unlock()

                lock.lock()
                let err = sendError
                lock.unlock()

                finish(with: err)
            }
        }
    }

    func stop(
        persistArrangement: Bool = true,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        TBSenderAutomation.suspendAutomaticReconnectAfterUserStop()
        autoConnectSuspended = true
        cancelKeepAliveReconnect()
        stop(
            resetStatusTo: .stopped,
            persistArrangement: persistArrangement,
            teardownReason: "sender_user_stop",
            teardownCompletion: completion
        )
    }

    /// Internal retry stop. Unlike a GUI Stop, this must not disable the
    /// LaunchAgent marker that represents the user's monitor-mode choice.
    func stopForAutomaticReconnect() {
        stop(
            resetStatusTo: .stopped,
            persistArrangement: false,
            teardownReason: "sender_internal_stop"
        )
    }

    func persistExtendedDisplayArrangementSnapshot() {
        persistExtendedDisplayArrangementIfNeeded()
    }

    private func stop(
        resetStatusTo status: TBDisplaySenderStatusState?,
        persistArrangement: Bool = true,
        teardownReason: String = "sender_internal_stop",
        allowKeepAlive: Bool = true,
        teardownCompletion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        // Keep alive applies to sessions that were connected or connecting
        // and ended without Stop; never to a cable test.
        let keepAliveCandidate = allowKeepAlive && !isCableTesting && !isCableTestConnection
            && teardownReason != "sender_user_stop"
            && (connection != nil || isConnected || isStreaming)
        let connectionToClose = connection
        TBLog.connection.notice("stop: reason=\(teardownReason, privacy: .public) connected=\(self.isConnected, privacy: .public) streaming=\(self.isStreaming, privacy: .public)")
        stopLoopbackAudio()
        captureRestartGeneration &+= 1
        isRestartingCaptureAfterWake = false
        if persistArrangement {
            persistExtendedDisplayArrangementIfNeeded()
        }
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        firstFrameTimer?.invalidate()
        firstFrameTimer = nil
        cursorTimer?.invalidate()
        cursorTimer = nil
        fpsTimer?.invalidate()
        fpsTimer = nil
        stopCaptureWatchdog()
        if let directDisplayStream {
            directDisplayStream.stop()
            self.directDisplayStream = nil
        }
        if let stream = scStream {
            if let delegate = captureDelegate {
                try? stream.removeStreamOutput(delegate, type: .screen)
                try? stream.removeStreamOutput(delegate, type: .audio)
            }
            stream.stopCapture(completionHandler: nil)
            scStream = nil
        }
        captureDelegate = nil
        endCaptureActivity()
        pipeline?.stop()
        pipeline = nil
        activeColorSpace = nil
        activeLatency = nil
        for dataConnection in dataConnections {
            dataConnection.stateUpdateHandler = nil
            dataConnection.cancel()
        }
        dataConnections = []
        releaseInjectedModifiersIfNeeded()
        remoteHeldModifierKeyCodes.removeAll()
        injectedLeftClickTracker.reset()
        suppressedTriggerKeyCode = nil
        connectionToClose?.stateUpdateHandler = nil
        connection = nil
        sendTeardownAndClose(
            reason: teardownReason,
            over: connectionToClose,
            completion: teardownCompletion
        )
        let currentSession = session
        Task { @MainActor in
            currentSession.destroy()
        }
        activeProfile = nil
        activeCodecType = nil
        activeCodecName = nil
        isConnected = false
        isStreaming = false
        isCableTesting = false
        isCableTestConnection = false
        if let status {
            setStatus(status)
        }
        refreshLocalizedText()
        liveMetrics.senderFPS = 0
        sentSnapshot = 0
        sessionAckSent = false
        baselineDisplayIDs = []
        headlessMirrorUsesVirtualDisplay = false
        cursorDisplayID = kCGNullDirectDisplay
        lastCursorPacket = nil
        captureDisplayText = TBDisplaySenderL10n.captureDisplayNotAvailable(language)
        displayStateText = TBDisplaySenderL10n.displayStateNotAvailable(language)
        if keepAliveCandidate { scheduleKeepAliveReconnect() }
    }

    /// Stable per-receiver discriminator: the connection address when known
    /// (distinct per machine even when two identical iMacs report the same SDL
    /// display name), falling back to the receiver-reported name.
    private func receiverIdentityDiscriminator(for profile: TBMonitorDisplayProfile) -> String {
        // Bonjour keeps the service name stable across Thunderbolt link-local IP
        // changes. Using the address here made macOS forget a receiver's virtual
        // display identity and saved placement after a wake or reconnect.
        if let receiver = TBDisplaySenderService.shared.discoveredReceivers.first(where: {
            $0.matchesPersistedIdentity(selectedReceiverID) ||
            $0.preferredIP == receiverIP ||
            $0.thunderboltIP == receiverIP ||
            $0.networkIP == receiverIP
        }) {
            return receiver.stableIdentity
        }

        let selectedID = selectedReceiverID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selectedID.isEmpty {
            if selectedID.hasPrefix("receiver:") || selectedID.hasPrefix("service:") {
                return selectedID
            }
            if let serviceName = selectedID.split(separator: "|", maxSplits: 1).first,
               !serviceName.isEmpty {
                return "service:\(serviceName)"
            }
        }

        if let host = shortHostName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty {
            return "host:\(host)"
        }

        let receiverName = profile.receiverName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !receiverName.isEmpty {
            return "receiver:\(receiverName)"
        }

        return "address:\(receiverIP.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// Key used to derive the extended-desktop virtual display identity. Shares
    /// the same receiver discriminator as the saved-arrangement key so a given
    /// receiver maps to one stable virtual display identity across reconnects.
    private func extendedDisplayIdentityKey(for profile: TBMonitorDisplayProfile) -> String {
        "\(receiverIdentityDiscriminator(for: profile))|\(profile.panelWidth)x\(profile.panelHeight)"
    }

    private func extendedArrangementDefaultsKey(for profile: TBMonitorDisplayProfile) -> String {
        TBExtendedArrangementMigration.key(
            prefix: Self.extendedArrangementDefaultsPrefix,
            identity: receiverIdentityDiscriminator(for: profile),
            width: profile.panelWidth, height: profile.panelHeight
        )
    }

    private func loadSavedExtendedDisplayArrangement(for profile: TBMonitorDisplayProfile) -> SavedExtendedDisplayArrangement? {
        let receiver = TBDisplaySenderService.shared.discoveredReceivers.first {
            $0.matchesPersistedIdentity(selectedReceiverID) ||
                $0.preferredIP == receiverIP || $0.thunderboltIP == receiverIP ||
                $0.networkIP == receiverIP
        }
        var aliases: [String] = []
        if let receiver { aliases.append("service:\(receiver.serviceName)") }
        if selectedReceiverID.contains("|"),
           let oldService = selectedReceiverID.split(separator: "|", maxSplits: 1).first {
            aliases.append("service:\(oldService)")
        }
        guard let stored = TBExtendedArrangementMigration.load(
            defaults: .standard, prefix: Self.extendedArrangementDefaultsPrefix,
            identity: receiverIdentityDiscriminator(for: profile), legacyIdentities: aliases,
            width: profile.panelWidth, height: profile.panelHeight
        ) else {
            return nil
        }

        if let dx = stored["dx"] as? Int,
           let dy = stored["dy"] as? Int {
            return SavedExtendedDisplayArrangement(
                x: Int32(dx),
                y: Int32(dy),
                isRelativeToMainDisplay: true
            )
        }

        guard let x = stored["x"] as? Int,
              let y = stored["y"] as? Int
        else {
            return nil
        }
        return SavedExtendedDisplayArrangement(
            x: Int32(x),
            y: Int32(y),
            isRelativeToMainDisplay: false
        )
    }

    private func persistExtendedDisplayArrangementIfNeeded() {
        guard captureSource == .extendedDesktop,
              let profile = activeProfile,
              session.displayID != kCGNullDirectDisplay,
              CGDisplayIsInMirrorSet(session.displayID) == 0
        else { return }

        let bounds = CGDisplayBounds(session.displayID)
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let key = extendedArrangementDefaultsKey(for: profile)
        let payload: [String: Int] = [
            "dx": Int((bounds.origin.x - mainBounds.origin.x).rounded()),
            "dy": Int((bounds.origin.y - mainBounds.origin.y).rounded()),
            "x": Int(bounds.origin.x.rounded()),
            "y": Int(bounds.origin.y.rounded())
        ]
        UserDefaults.standard.set(payload, forKey: key)
    }

    private func sendHello() {
        let name = Host.current().localizedName ?? "MacBook"
        let preset = capturePreset
        let helloCodecType = resolvedCodecType(for: preset, profile: activeProfile)
        guard let packet = TBMonitorProtocol.makeJSONPacket(
            type: .helloReceiver,
            value: TBMonitorHelloReceiver(
                senderName: name,
                uiLanguage: language.fileStem,
                capturePreset: preset.title,
                captureSource: captureSource.title(language),
                captureWidth: preset.width,
                captureHeight: preset.height,
                codec: codecName(for: helloCodecType),
                appVersion: TBDisplaySenderBuildInfo.marketingVersion
            )
        ) else { return }
        send(packet)
    }

    private func sendInputControlModeUpdate() {
        guard let packet = TBMonitorProtocol.makeJSONPacket(
            type: .inputControlMode,
            value: TBMonitorInputControlMode(mode: inputControlRole.rawValue)
        ) else { return }
        TBInputDebugLog.log("sender send control mode update \(inputControlRole.rawValue) to \(receiverIP)")
        send(packet)
    }

    nonisolated static let brightnessStep = 1.0 / 16.0

    func isShowing(displayID: CGDirectDisplayID) -> Bool {
        isConnected && displayID != kCGNullDirectDisplay && session.displayID == displayID
    }

    func stepBrightness(increase: Bool) {
        brightness = Self.steppedBrightness(from: brightness, increase: increase)
    }

    nonisolated static func steppedBrightness(from level: Double, increase: Bool) -> Double {
        min(1, max(0, level + (increase ? brightnessStep : -brightnessStep)))
    }

    private func sendBrightnessUpdate() {
        guard let packet = TBMonitorProtocol.makeJSONPacket(
            type: .brightness,
            value: TBMonitorBrightness(level: brightness)
        ) else { return }
        send(packet)
    }

    private func applyReportedDisplayTweaks(_ tweaks: TBMonitorDisplayTweaks) {
        guard nightShiftEnabled != tweaks.nightShift || trueToneEnabled != tweaks.trueTone else { return }
        adoptingReportedTweaks = true
        nightShiftEnabled = tweaks.nightShift
        trueToneEnabled = tweaks.trueTone
        adoptingReportedTweaks = false
    }

    private func sendDisplayTweaks() {
        guard let packet = TBMonitorProtocol.makeJSONPacket(
            type: .displayTweaks,
            value: TBMonitorDisplayTweaks(nightShift: nightShiftEnabled, trueTone: trueToneEnabled)
        ) else { return }
        send(packet)
    }

    private func sendVolumeUpdate() {
        guard let packet = TBMonitorProtocol.makeJSONPacket(
            type: .volume,
            value: TBMonitorVolume(level: isUsingOutputDevice ? outputDeviceLevel : volume)
        ) else { return }
        send(packet)
    }

    func sendClipboardText(_ text: String) {
        guard let packet = TBMonitorProtocol.makeJSONPacket(
            type: .clipboard,
            value: TBMonitorClipboard(text: text)
        ) else { return }
        send(packet)
    }

    private func sendTeardownAndClose(
        reason: String,
        over connection: NWConnection?,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard let connection else {
            completion?()
            return
        }
        guard let packet = TBMonitorProtocol.makeJSONPacket(
            type: .teardown,
            value: TBMonitorTeardown(reason: reason)
        ) else {
            connection.cancel()
            completion?()
            return
        }

        // Preserve the explicit user/internal reason before closing the socket.
        // Otherwise the Receiver cannot distinguish Stop from a dropped cable.
        connection.send(
            content: packet,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { _ in
                connection.cancel()
                guard let completion else { return }
                Task { @MainActor in completion() }
            }
        )
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
            connection.cancel()
        }
    }

    private func receiveLoop(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isDone, error in
            Task { @MainActor [weak self] in
                guard let self, self.connection === connection else { return }
                if let data, !data.isEmpty {
                    self.recvBuffer.append(data)
                    self.drainPackets()
                }
                if error != nil || isDone {
                    let failure = error.map { $0 as NSError }
                    TBLog.connection.notice("receive: ended eof=\(isDone, privacy: .public) domain=\(failure?.domain ?? "none", privacy: .public) code=\(failure?.code ?? 0, privacy: .public)")
                    if let error {
                        self.setStatus(.connectionClosed(error.localizedDescription))
                    } else if case .startingCapture = self.statusState {
                        self.setStatus(.receiverClosedDuringCapture)
                    } else if case .captureActive = self.statusState {
                        self.setStatus(.receiverClosedConnection)
                    }
                    self.stop(resetStatusTo: nil)
                    return
                }
                self.receiveLoop(on: connection)
            }
        }
    }

    private func drainPackets() {
        do {
            try drainPacketsOrThrow()
        } catch {
            // Corrupt length prefix: the framing is unrecoverable, so tear the
            // connection down instead of buffering inbound data forever.
            TBLog.connection.error("corrupt inbound stream (\(String(describing: error), privacy: .public)); closing connection")
            recvBuffer.removeAll(keepingCapacity: false)
            setStatus(.connectionClosed(String(describing: error)))
            stop(resetStatusTo: nil)
        }
    }

    private func drainPacketsOrThrow() throws {
        while let (type, payload) = try TBMonitorProtocol.drainPacket(from: &recvBuffer) {
            switch type {
            case .displayProfile:
                handleDisplayProfile(payload)
            case .inputEvent:
                if inputControlRole == .receiverMaster,
                   let event = TBMonitorProtocol.decodeJSON(TBMonitorInputEvent.self, from: payload) {
                    receivedInputEventCount += 1
                    if receivedInputEventCount <= 20 || receivedInputEventCount.isMultiple(of: 100) {
                        TBInputDebugLog.log("sender received #\(receivedInputEventCount) kind=\(event.kind) dx=\(event.dx ?? 0) dy=\(event.dy ?? 0) sx=\(event.scrollX ?? 0) sy=\(event.scrollY ?? 0) key=\(event.keyCode ?? 0)")
                    }
                    if event.kind == "switchPrevTarget" {
                        releaseInjectedModifiersIfNeeded()
                        onRemoteSwitchRequest?(-1)
                    } else if event.kind == "switchNextTarget" {
                        releaseInjectedModifiersIfNeeded()
                        onRemoteSwitchRequest?(1)
                    } else if event.kind == "switchPrevSpace" {
                        releaseInjectedModifiersIfNeeded()
                        postLocalSpaceSwitch(direction: -1)
                    } else if event.kind == "switchNextSpace" {
                        releaseInjectedModifiersIfNeeded()
                        postLocalSpaceSwitch(direction: 1)
                    } else if event.kind == "deactivateInputControl" {
                        releaseInjectedModifiersIfNeeded()
                        onRemoteDeactivateInputRequest?()
                    } else {
                        applyIncomingInputEvent(event, payload: payload)
                    }
                }
            case .heartbeat:
                break
            case .teardown:
                TBLog.connection.notice("receive: Receiver requested teardown")
                // Ended on purpose on the receiver (Esc or double-click on
                // the iMac): keep alive must not bring the picture back.
                endedByReceiver = true
                cancelKeepAliveReconnect()
                setStatus(.receiverTerminatedSession)
                stop(resetStatusTo: nil)
                return
            case .displayTweaks:
                // Receiver reporting its real state (it may have been changed on
                // that Mac directly). Adopt it without sending anything back —
                // the didSet observers would otherwise bounce it straight to the
                // receiver and the two could ping-pong.
                if let tweaks = TBMonitorProtocol.decodeJSON(TBMonitorDisplayTweaks.self, from: payload) {
                    applyReportedDisplayTweaks(tweaks)
                }
            case .clipboard:
                if let clipboard = TBMonitorProtocol.decodeJSON(TBMonitorClipboard.self, from: payload) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(clipboard.text, forType: .string)
                }
            default:
                break
            }
        }
    }

    private func currentLocalMouseLocation() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    // Bounds of every active display, in the Quartz global coordinate space
    // (top-left origin) — matching CGEvent locations and CGWarpMouseCursorPosition.
    // NSScreen.frame uses AppKit's bottom-left origin and must not be mixed in here.
    private func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    private func screenFrame(containing point: CGPoint) -> CGRect? {
        activeDisplayBounds().first(where: { $0.contains(point) })
    }

    private func clampedMouseTarget(from current: CGPoint, dx: Int, dy: Int) -> CGPoint {
        let rawTarget = CGPoint(x: current.x + CGFloat(dx), y: current.y + CGFloat(dy))
        let displays = activeDisplayBounds()
        guard !displays.isEmpty else { return rawTarget }

        // If the target lands on any display, allow it unchanged. This lets the
        // relayed cursor cross from one screen onto an adjacent one (e.g. the
        // receiver-backed virtual extended display), matching how the pointer
        // behaves with the local touchpad. Clamping to a single screen's bounds
        // previously trapped the pointer on the sender's main display (issue #97).
        if displays.contains(where: { $0.contains(rawTarget) }) {
            return rawTarget
        }

        // Off every display: keep the pointer on the display it is currently on so
        // the injected cursor can never get lost in a gap between displays.
        let frame = displays.first(where: { $0.contains(current) }) ?? displays[0]
        let minX = frame.minX
        let maxX = frame.maxX - 1
        let minY = frame.minY
        let maxY = frame.maxY - 1

        return CGPoint(
            x: min(max(rawTarget.x, minX), maxX),
            y: min(max(rawTarget.y, minY), maxY)
        )
    }

    private func localInputEventSource() -> CGEventSource? {
        if let cachedLocalInputEventSource {
            return cachedLocalInputEventSource
        }
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        cachedLocalInputEventSource = source
        return source
    }

    private func logLocalInputInjectionStateIfNeeded(context: String) {
        if context == "mouseMove" {
            TBInputDebugLog.logInputEvent("sender input injection state trusted=\(AXIsProcessTrusted()) context=\(context)")
        } else {
            TBInputDebugLog.log("sender input injection state trusted=\(AXIsProcessTrusted()) context=\(context)")
        }
    }

    private func postLocalMouseMove(dx: Int, dy: Int, type: CGEventType = .mouseMoved, button: CGMouseButton = .left) {
        logLocalInputInjectionStateIfNeeded(context: "mouseMove")
        guard let current = injectedRemoteMouseLocation ?? currentLocalMouseLocation() else { return }
        let target = clampedMouseTarget(from: current, dx: dx, dy: dy)
        injectedRemoteMouseLocation = target
        let shouldWarp = (type == .mouseMoved)
        if shouldWarp {
            CGWarpMouseCursorPosition(target)
        }
        guard let event = TBInjectedPointerEvent.mouse(source: localInputEventSource(), type: type,
            position: target, button: button, modifiers: currentInjectedModifierFlags()) else { return }
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
        event.post(tap: .cghidEventTap)

        // Auto-hidden menu bar / Dock reveal on macOS depends on the pointer
        // really landing on a screen edge. A second edge-pinned move helps the
        // system treat relayed motion like a native "push against the border".
        if type == .mouseMoved,
           let frame = screenFrame(containing: target),
           target.x <= frame.minX || target.x >= frame.maxX - 1 ||
           target.y <= frame.minY || target.y >= frame.maxY - 1,
           let edgeEvent = TBInjectedPointerEvent.mouse(source: localInputEventSource(), type: .mouseMoved,
               position: target, button: button, modifiers: currentInjectedModifierFlags()) {
            edgeEvent.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
            edgeEvent.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
            edgeEvent.post(tap: .cghidEventTap)
        }
    }

    private func postLocalMouseButton(type: CGEventType, button: CGMouseButton, clickCount: Int? = nil) {
        logLocalInputInjectionStateIfNeeded(context: "mouseButton")
        guard let current = injectedRemoteMouseLocation ?? currentLocalMouseLocation() else { return }
        guard let event = TBInjectedPointerEvent.mouse(source: localInputEventSource(), type: type,
            position: current, button: button, modifiers: currentInjectedModifierFlags()) else { return }
        if let clickCount {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(min(max(clickCount, 1), 3)))
        } else if button == .left {
            let clickState: Int
            if type == .leftMouseDown {
                clickState = injectedLeftClickTracker.registerClick(
                    at: current,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    doubleClickInterval: NSEvent.doubleClickInterval
                )
            } else {
                clickState = max(injectedLeftClickTracker.currentClickState, 1)
            }
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        }
        event.post(tap: .cghidEventTap)
    }

    private func postLocalScroll(scrollX: Int, scrollY: Int) {
        logLocalInputInjectionStateIfNeeded(context: "scroll")
        guard let event = TBInjectedPointerEvent.scroll(source: localInputEventSource(),
            x: Int32(scrollX), y: Int32(scrollY), modifiers: currentInjectedModifierFlags()) else { return }
        event.post(tap: .cghidEventTap)
    }

    private func postLocalKey(keyCode: UInt16, isDown: Bool) {
        logLocalInputInjectionStateIfNeeded(context: "key")
        switch keyCode {
        case 54, 55: injectedCommandDown = isDown
        case 56, 60: injectedShiftDown = isDown
        case 58, 61: injectedOptionDown = isDown
        case 59, 62: injectedControlDown = isDown
        case 57: injectedCapsDown = isDown
        default: break
        }
        if TBInputBindingEngine.modifierBit(for: keyCode) != nil {
            let flags = currentInjectedModifierFlags()
            localPointerModifierBridge.update(inputControlRole == .receiverMaster ? flags : [])
            TBInputDebugLog.log("sender remote modifier key=\(keyCode) down=\(isDown) flags=\(flags.rawValue)")
        }
        guard let event = CGEvent(keyboardEventSource: localInputEventSource(), virtualKey: CGKeyCode(keyCode), keyDown: isDown) else { return }
        event.flags = currentInjectedModifierFlags()
        event.post(tap: .cghidEventTap)
    }

    private func currentInjectedModifierFlags() -> CGEventFlags {
        var flags: CGEventFlags = []
        if injectedCommandDown {
            flags.insert(.maskCommand)
        }
        if injectedShiftDown {
            flags.insert(.maskShift)
        }
        if injectedOptionDown {
            flags.insert(.maskAlternate)
        }
        if injectedControlDown {
            flags.insert(.maskControl)
        }
        if injectedCapsDown {
            flags.insert(.maskAlphaShift)
        }
        return flags
    }

    private func releaseInjectedModifiersIfNeeded() {
        if injectedCommandDown {
            postLocalKey(keyCode: 55, isDown: false)
            injectedCommandDown = false
        }
        if injectedShiftDown {
            postLocalKey(keyCode: 56, isDown: false)
            injectedShiftDown = false
        }
        if injectedOptionDown {
            postLocalKey(keyCode: 58, isDown: false)
            injectedOptionDown = false
        }
        if injectedControlDown {
            postLocalKey(keyCode: 59, isDown: false)
            injectedControlDown = false
        }
        if injectedCapsDown {
            postLocalKey(keyCode: 57, isDown: false)
            injectedCapsDown = false
        }
        localPointerModifierBridge.stop()
    }

    private func postLocalSpaceSwitch(direction: Int) {
        logLocalInputInjectionStateIfNeeded(context: "spaceSwitch")

        let controlKeyCode: UInt16 = 59
        let arrowKeyCode: UInt16 = direction < 0 ? 123 : 124

        guard let controlDown = CGEvent(keyboardEventSource: localInputEventSource(), virtualKey: CGKeyCode(controlKeyCode), keyDown: true),
              let arrowDown = CGEvent(keyboardEventSource: localInputEventSource(), virtualKey: CGKeyCode(arrowKeyCode), keyDown: true),
              let arrowUp = CGEvent(keyboardEventSource: localInputEventSource(), virtualKey: CGKeyCode(arrowKeyCode), keyDown: false),
              let controlUp = CGEvent(keyboardEventSource: localInputEventSource(), virtualKey: CGKeyCode(controlKeyCode), keyDown: false)
        else {
            return
        }

        controlDown.flags = .maskControl
        arrowDown.flags = .maskControl
        arrowUp.flags = .maskControl
        controlUp.flags = []

        controlDown.post(tap: .cghidEventTap)
        arrowDown.post(tap: .cghidEventTap)
        arrowUp.post(tap: .cghidEventTap)
        controlUp.post(tap: .cghidEventTap)
    }

    private func applyIncomingInputEvent(_ event: TBMonitorInputEvent, payload: Data) {
        if event.kind == "move" || event.kind.hasSuffix("Drag") || event.kind == "scroll" {
            TBInputDebugLog.logInputEvent("sender applying incoming event kind=\(event.kind)")
        } else {
            TBInputDebugLog.log("sender applying incoming event kind=\(event.kind)")
        }
        switch event.kind {
        case "move":
            postLocalMouseMove(dx: event.dx ?? 0, dy: event.dy ?? 0)
        case "leftDrag":
            postLocalMouseMove(dx: event.dx ?? 0, dy: event.dy ?? 0, type: .leftMouseDragged, button: .left)
        case "rightDrag":
            postLocalMouseMove(dx: event.dx ?? 0, dy: event.dy ?? 0, type: .rightMouseDragged, button: .right)
        case "otherDrag":
            postLocalMouseMove(dx: event.dx ?? 0, dy: event.dy ?? 0, type: .otherMouseDragged, button: .center)
        case "leftDown":
            let buttonEvent = TBMonitorProtocol.decodeJSON(TBMonitorInputButtonEvent.self, from: payload)
            postLocalMouseButton(type: .leftMouseDown, button: .left, clickCount: buttonEvent?.clickCount)
        case "leftUp":
            let buttonEvent = TBMonitorProtocol.decodeJSON(TBMonitorInputButtonEvent.self, from: payload)
            postLocalMouseButton(type: .leftMouseUp, button: .left, clickCount: buttonEvent?.clickCount)
        case "rightDown":
            let buttonEvent = TBMonitorProtocol.decodeJSON(TBMonitorInputButtonEvent.self, from: payload)
            postLocalMouseButton(type: .rightMouseDown, button: .right, clickCount: buttonEvent?.clickCount)
        case "rightUp":
            let buttonEvent = TBMonitorProtocol.decodeJSON(TBMonitorInputButtonEvent.self, from: payload)
            postLocalMouseButton(type: .rightMouseUp, button: .right, clickCount: buttonEvent?.clickCount)
        case "otherDown":
            let buttonEvent = TBMonitorProtocol.decodeJSON(TBMonitorInputButtonEvent.self, from: payload)
            postLocalMouseButton(type: .otherMouseDown, button: .center, clickCount: buttonEvent?.clickCount)
        case "otherUp":
            let buttonEvent = TBMonitorProtocol.decodeJSON(TBMonitorInputButtonEvent.self, from: payload)
            postLocalMouseButton(type: .otherMouseUp, button: .center, clickCount: buttonEvent?.clickCount)
        case "scroll":
            postLocalScroll(scrollX: event.scrollX ?? 0, scrollY: event.scrollY ?? 0)
        case "keyDown":
            if let keyCode = event.keyCode {
                updateRemoteModifierState(keyCode: keyCode, isDown: true)
                if handleIncomingTriggerKeyDown(keyCode) { return }
                postLocalKey(keyCode: keyCode, isDown: true)
            }
        case "keyUp":
            if let keyCode = event.keyCode {
                updateRemoteModifierState(keyCode: keyCode, isDown: false)
                if keyCode == suppressedTriggerKeyCode {
                    suppressedTriggerKeyCode = nil
                    return
                }
                postLocalKey(keyCode: keyCode, isDown: false)
            }
        default:
            break
        }
    }

    /// receiverMaster: if the incoming key-down completes a binding trigger,
    /// inject the action locally and swallow the trigger. Returns true if handled.
    private func handleIncomingTriggerKeyDown(_ keyCode: UInt16) -> Bool {
        guard !TBInputBindingEngine.isModifierKeyCode(keyCode), !inputBindings.isEmpty else { return false }
        // Debounce key-repeat: ignore repeats while the trigger is still held.
        if keyCode == suppressedTriggerKeyCode { return true }
        let held = currentHeldModifierBits()
        guard let binding = TBInputBindingEngine.match(keyCode: keyCode, modifiers: held, in: inputBindings) else {
            return false
        }
        suppressedTriggerKeyCode = keyCode
        TBInputDebugLog.log("binding MATCH: trigger=\(binding.trigger.displayString) -> inject \(binding.action.displayString)")
        injectActionViaSystemEvents(binding.action)
        return true
    }

    /// Inject a binding action through System Events (AppleScript) rather than a
    /// raw CGEvent. The WindowServer ignores synthetic CGEvent presses for
    /// protected symbolic hotkeys (e.g. ⌃← to switch Spaces), but honors the same
    /// shortcut when it comes from the trusted System Events process.
    ///
    /// The user may be holding the trigger's modifiers, which we inject as held
    /// CGEvent state — that would contaminate the action (e.g. a stray ⌥). So we
    /// release the held modifiers first so System Events sees a clean combo. On
    /// completion, restore only modifiers that the receiver still holds.
    private func injectActionViaSystemEvents(_ action: TBInputShortcut) {
        let heldKeyCodes = currentlyHeldRemoteModifierKeyCodes()
        for keyCode in heldKeyCodes { postLocalKey(keyCode: keyCode, isDown: false) }

        // Run the AppleScript in-process (NSAppleScript), NOT via /usr/bin/osascript:
        // when spawned, osascript is the keystroke-sending client and lacks
        // Accessibility (error 1002). In-process, this app is the client and it
        // already holds Accessibility + Automation, so System Events is allowed
        // to post the shortcut.
        let source = "tell application \"System Events\" to key code \(action.keyCode)\(Self.appleScriptModifierClause(action.modifiers))"
        DispatchQueue.global(qos: .userInitiated).async {
            var errorInfo: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
            let failure: String? = errorInfo.map { "\($0)" }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let failure { TBInputDebugLog.log("system-events inject error: \(failure)") }
                guard self.inputControlRole == .receiverMaster else { return }
                for keyCode in self.currentlyHeldRemoteModifierKeyCodes() {
                    self.postLocalKey(keyCode: keyCode, isDown: true)
                }
            }
        }
    }

    private func updateRemoteModifierState(keyCode: UInt16, isDown: Bool) {
        guard TBInputBindingEngine.modifierBit(for: keyCode) != nil else { return }
        if isDown {
            remoteHeldModifierKeyCodes.insert(keyCode)
        } else {
            remoteHeldModifierKeyCodes.remove(keyCode)
        }
    }

    private func currentlyHeldRemoteModifierKeyCodes() -> [UInt16] {
        TBInputShortcut.modifierTable.compactMap { modifier in
            remoteHeldModifierKeyCodes.first {
                TBInputBindingEngine.modifierBit(for: $0) == modifier.bit
            }
        }
    }

    private static func appleScriptModifierClause(_ modifiers: UInt32) -> String {
        var parts: [String] = []
        if modifiers & TBInputShortcut.control != 0 { parts.append("control down") }
        if modifiers & TBInputShortcut.option  != 0 { parts.append("option down") }
        if modifiers & TBInputShortcut.shift   != 0 { parts.append("shift down") }
        if modifiers & TBInputShortcut.command != 0 { parts.append("command down") }
        guard !parts.isEmpty else { return "" }
        return " using {" + parts.joined(separator: ", ") + "}"
    }

    /// Current held modifier state (our bitmask) reconstructed from injected keys.
    private func currentHeldModifierBits() -> UInt32 {
        var m: UInt32 = 0
        if injectedControlDown { m |= TBInputShortcut.control }
        if injectedOptionDown  { m |= TBInputShortcut.option }
        if injectedShiftDown   { m |= TBInputShortcut.shift }
        if injectedCommandDown { m |= TBInputShortcut.command }
        return m
    }

    private func handleDisplayProfile(_ payload: Data) {
        guard activeProfile == nil,
              let profile = TBMonitorProtocol.decodeJSON(TBMonitorDisplayProfile.self, from: payload)
        else { return }

        activeProfile = profile
        // The connected peer is authoritative, including legacy profiles without this field.
        receiverSupportsHEVCSoftwareDecodeHint = profile.supportsHEVCSoftwareDecode
        if let supportsHEVCDecode = profile.supportsHEVCDecode {
            receiverSupportsHEVCDecodeHint = supportsHEVCDecode
        }
        if let inputMonitoringTrusted = profile.inputMonitoringTrusted {
            receiverInputMonitoringTrustedHint = inputMonitoringTrusted
        }
        if let accessibilityTrusted = profile.accessibilityTrusted {
            receiverAccessibilityTrustedHint = accessibilityTrusted
        }
        receiverSupportsNightShift = profile.supportsNightShift ?? false
        receiverSupportsTrueTone = profile.supportsTrueTone ?? false
        receiverPanelText = TBDisplaySenderL10n.receiverSummary(profile, language: language)
        versionNotice = TBVersionCheck.mismatch(
            sender: TBDisplaySenderBuildInfo.marketingVersion,
            receiver: profile.appVersion
        ).map {
            TBDisplaySenderL10n.versionNotice(
                $0,
                senderVersion: TBDisplaySenderBuildInfo.marketingVersion,
                language: language
            )
        }
        if let versionNotice {
            TBLog.connection.notice("version mismatch: \(versionNotice, privacy: .public)")
        }
        sendHello()
        sendInputControlModeUpdate()
        sendBrightnessUpdate()
        sendVolumeUpdate()

        Task { @MainActor in
            if self.isCableTestConnection {
                self.setStatus(.testingCable)
                do {
                    let rate = try await self.performCableTest()
                    self.cableTestResult = rate
                } catch {
                    NSLog("TargetBridge: cable test failed: \(error)")
                    self.stop(resetStatusTo: .connectionFailed(error.localizedDescription))
                    return
                }
                self.isCableTestConnection = false
                self.isCableTesting = false
                self.stop(resetStatusTo: .stopped, allowKeepAlive: false)
                return
            }

            // A headless Sender may still expose a sleeping physical display.
            // Wake and hold the graphical session before virtual display setup.
            self.beginCaptureActivity()
            self.setStatus(.creatingVirtualDisplay)
            self.headlessMirrorUsesVirtualDisplay = false
            self.baselineDisplayIDs = self.captureSource == .extendedDesktop
                ? await self.fetchShareableDisplayIDs()
                : []
            let receiverKey = self.extendedDisplayIdentityKey(for: profile)
            // A native-scale profile targets a panel with exactly this many pixels, so
            // render the desktop 1x at the stream size: capture is 1:1 and the panel
            // shows it at its true size. This takes priority over render matching,
            // whose 2x mode would halve the logical desktop for no gain on a panel with
            // no extra pixels to resolve it.
            let modeOverride: TBVirtualDisplayModeSize?
            if self.capturePreset.rendersAtNativeScale {
                modeOverride = self.capturePreset.nativeScaleDisplayMode
            } else if self.matchRenderToStream && self.captureSource == .extendedDesktop {
                modeOverride = self.capturePreset.renderMatchedDisplayMode
            } else {
                modeOverride = nil
            }
            if let modeOverride {
                NSLog(
                    "TargetBridge: virtual display mode %dx%d %@ (backing %dx%d) for %dx%d stream, panel %dx%d",
                    modeOverride.width, modeOverride.height,
                    modeOverride.isHiDPI ? "HiDPI" : "1x",
                    modeOverride.backingWidth, modeOverride.backingHeight,
                    self.capturePreset.width, self.capturePreset.height,
                    profile.panelWidth, profile.panelHeight
                )
            }
            let colorSpace = TBVideoColorSpace.resolve(preference: self.colorSpacePreference, profile: profile)
            self.activeColorSpace = colorSpace
            self.receiverSupportsColorSpaceTags = profile.supportsColorSpaceTags == true
            self.receiverSupportsScaledRows = profile.supportsScaledRows == true
            TBLog.connection.info(
                "colour: preference=\(self.colorSpacePreference.rawValue, privacy: .public) receiverTags=\(profile.supportsColorSpaceTags == true, privacy: .public) panel=\(profile.panelColorSpace ?? "unknown", privacy: .public) active=\(colorSpace?.rawValue ?? "unlabelled", privacy: .public)"
            )
            guard self.session.create(
                from: profile,
                refreshRate: self.capturePreset.virtualDisplayRefreshRate,
                modeOverride: modeOverride,
                identity: self.captureSource.virtualDisplayIdentity(receiverKey: receiverKey),
                displayName: self.macOSDisplayName,
                receiverKey: receiverKey,
                colorSpace: colorSpace
            ) else {
                self.setStatus(.virtualDisplayCreationFailed)
                self.stop(resetStatusTo: nil)
                return
            }
            if self.captureSource == .desktopMirror {
                let displayReady = await self.waitForOnlineDisplay(self.session.displayID)
                self.headlessMirrorUsesVirtualDisplay = displayReady && Self.shouldUseHeadlessVirtualDisplay(
                    virtualDisplayID: self.session.displayID,
                    mainDisplayID: CGMainDisplayID(),
                    onlineDisplayIDs: self.onlineDisplayIDs()
                )
                if self.headlessMirrorUsesVirtualDisplay {
                    NSLog(
                        "TargetBridge: headless mirror mode uses virtual display %u directly",
                        self.session.displayID
                    )
                } else if CGDisplayIsInMirrorSet(self.session.displayID) == 0 {
                    let mirrorConfigured = displayReady && self.configureDesktopMirror(for: self.session.displayID)
                    if !mirrorConfigured {
                        NSLog(
                            "TargetBridge: unable to enable mirror mode for virtual display %u on first attempt; scheduling retry",
                            self.session.displayID
                        )
                    }
                }
            }
            self.virtualDisplayText = TBDisplaySenderL10n.virtualDisplaySummary(
                name: self.session.displayName,
                id: self.session.displayID,
                language: self.language
            )
            self.displayStateText = self.describeDisplayState(for: self.session.displayID)

            // Reset the first-frame flag BEFORE capture starts. startCapture() is
            // async and frames can begin flowing (firing handleFirstEncodedFrame,
            // which sets sessionAckSent = true) during its suspension. Resetting
            // afterward would clobber that true back to false, leaving the watchdog
            // armed against a session that has already delivered frames — it then
            // tears down a healthy stream ~4s in. See onFirstFrame wiring below.
            self.sessionAckSent = false
            self.captureBlockedByScreenRecordingPermission = false
            self.setStatus(.startingCapture(self.capturePreset.description, self.captureSource))
            let started = await self.startCapture(for: profile)
            guard started else {
                if self.captureBlockedByScreenRecordingPermission {
                    self.captureBlockedByScreenRecordingPermission = false
                    TBSenderAutomation.suspendAutomaticReconnectForRequiredPermission()
                    self.stop(
                        resetStatusTo: nil,
                        persistArrangement: false,
                        teardownReason: "sender_user_stop"
                    )
                } else {
                    self.stop(resetStatusTo: nil)
                }
                return
            }

            if self.captureSource == .extendedDesktop {
                self.scheduleExtendedDesktopRecovery(for: self.session.displayID)
            } else if self.captureSource == .desktopMirror && !self.headlessMirrorUsesVirtualDisplay {
                self.scheduleDesktopMirrorRecovery(for: self.session.displayID)
            }

            // The first frame may already have arrived while startCapture() was
            // suspended (see the sessionAckSent reset above), so the status is
            // already captureActive. Writing "waiting for the first frame" over it
            // would stick for the whole stream: handleFirstEncodedFrame runs once.
            if !self.sessionAckSent {
                self.setStatus(.captureStartedWaitingFirstFrame)
            }
            self.startFirstFrameWatchdog()
        }
    }

    private func startCapture(for profile: TBMonitorDisplayProfile) async -> Bool {
        await startLoopbackAudioIfAvailable()
        do {
            guard CGPreflightScreenCaptureAccess() else {
                captureBlockedByScreenRecordingPermission = true
                _ = CGRequestScreenCaptureAccess()
                setStatus(.captureDesktopError(
                    TBDisplaySenderL10n.missingScreenRecordingPermission(language: language)
                ))
                TBLog.connection.error("capture: screen recording permission missing; automatic reconnect suspended")
                return false
            }

            let preset = capturePreset
            let usesRawNV12 = rawNV12Enabled(for: profile)
            let codecDecision: TBDisplayCodecDecision
            if usesRawNV12 {
                codecDecision = TBDisplayCodecDecision(codecType: preset.codecType, usedFallback: false)
            } else {
                guard let resolvedDecision = resolvedCodecDecision(for: preset, profile: profile) else {
                    setStatus(.captureError(TBDisplaySenderL10n.codecUnavailable(language)))
                    TBLog.connection.error(
                        "capture: no compatible hardware codec preset=\(preset.rawValue, privacy: .public) preference=\(self.effectiveCodecPreference.rawValue, privacy: .public)"
                    )
                    return false
                }
                codecDecision = resolvedDecision
            }
            let codecType = codecDecision.codecType
            // Lossless DPCM: whole 8- or 10-bit frames, encoded and decoded on
            // the GPUs (upstream PR #201). A receiver that cannot decode it
            // gets the changed-rows LZ4 mode of the same depth instead.
            let sendsDPCM = usesRawNV12
                && effectiveCodecPreference.usesDPCM
                && profile.supportsDPCM == true
            let dpcmTenBit = sendsDPCM && effectiveCodecPreference == .losslessDPCM
            let rowsPreference: TBDisplayCodecPreference
            switch effectiveCodecPreference {
            case .losslessDPCM: rowsPreference = .uncompressedFull10Bit
            case .losslessDPCM8Bit: rowsPreference = .uncompressedLZ4
            default: rowsPreference = effectiveCodecPreference
            }
            // Changed rows only, when the receiver understands it. RAW_REGIONS=0
            // turns it off for comparisons on real hardware.
            let usesRawRegions = usesRawNV12 && !sendsDPCM
                && profile.supportsRawRegions == true
                && ProcessInfo.processInfo.environment["RAW_REGIONS"] != "0"
            let compressesRawRegions = usesRawRegions
                && rowsPreference.compressesRawFrames
                && profile.supportsRawLZ4 == true
            // Full 10-bit RGB needs a receiver that can show it; otherwise the
            // 10-bit capture is dithered to 8-bit NV12 like "enhanced".
            let sendsRawRGB10 = usesRawRegions
                && rowsPreference.sendsFullTenBit
                && profile.supportsRawRGB10 == true
            let tenBitConverter: TBTenBitConverter? =
                usesRawRegions && !sendsRawRGB10
                && (rowsPreference.dithersTenBit || rowsPreference.sendsFullTenBit)
                ? TBTenBitConverter() : nil
            let capturesTenBit = dpcmTenBit || sendsRawRGB10 || tenBitConverter != nil
            let capturesBGRA = sendsDPCM && !dpcmTenBit
            let dataStreams = usesRawRegions && rowsPreference.usesParallelStreams && effectiveParallelStreams
                ? await openDataStreams(for: profile)
                : []
            let codecName: String
            if sendsDPCM {
                codecName = "DPCM RGB \(dpcmTenBit ? 10 : 8)-bit, lossless"
                    + (profile.supportsDPCMAdaptiveColor == true ? ", adaptive colour" : "")
            } else if usesRawNV12 {
                var parts = [sendsRawRGB10 ? "RGB 10-bit RAW" : "NV12 RAW"]
                if compressesRawRegions { parts.append("LZ4") }
                if tenBitConverter != nil { parts.append("10-bit dithered") }
                if !dataStreams.isEmpty { parts.append("\(dataStreams.count) streams") }
                codecName = parts.joined(separator: ", ")
            } else {
                codecName = self.codecName(for: codecType)
            }
            activeCodecType = usesRawNV12 ? nil : codecType
            activeCodecName = codecName
            if codecDecision.usedFallback {
                TBLog.connection.notice(
                    "capture: codec fallback preference=\(self.effectiveCodecPreference.rawValue, privacy: .public) selected=\(codecName, privacy: .public)"
                )
            }
            guard let connection else { return false }

            // The encode/send pipeline runs entirely on its own serial queue,
            // off the main thread, so SwiftUI layout can never stall frame
            // delivery. Preset/dimensions/codec are immutable for a session
            // (the pickers are disabled while streaming), so we capture them once.
            let pipeline = TBVideoPipeline(
                preset: preset,
                codecType: codecType,
                connection: connection,
                displayName: session.displayName,
                displayID: session.displayID,
                usesRawNV12: usesRawNV12,
                usesRawRegions: usesRawRegions,
                compressesRawRegions: compressesRawRegions,
                sendsRawRGB10: sendsRawRGB10,
                dataConnections: dataStreams,
                tenBitConverter: tenBitConverter,
                sendsDPCM: sendsDPCM,
                dpcmTenBit: dpcmTenBit,
                dpcmAdaptiveColor: sendsDPCM && profile.supportsDPCMAdaptiveColor == true,
                colorSpace: activeColorSpace,
                latencyMode: latencyMode,
                scaledRowsAllowed: profile.supportsScaledRows == true,
                ackAlreadySent: sessionAckSent,
                onFirstFrame: { [weak self] in
                    Task { @MainActor in self?.handleFirstEncodedFrame() }
                }
            )
            guard pipeline.start() else { return false }
            self.pipeline = pipeline
            activeLatency = pipeline.appliedLatency
            TBLog.connection.info("capture: pipeline started preset=\(preset.rawValue, privacy: .public) source=\(String(describing: self.captureSource), privacy: .public) codec=\(codecName, privacy: .public) rawNV12=\(usesRawNV12, privacy: .public) rawRegions=\(usesRawRegions, privacy: .public)")

            let display: SCDisplay
            if captureSource == .desktopMirror {
                if headlessMirrorUsesVirtualDisplay {
                    TBLog.connection.info("capture: headless virtual display uses direct stream id=\(self.session.displayID, privacy: .public)")
                    return await startDirectDisplayStream(displayID: session.displayID, preset: preset)
                } else if let mirrorDisplay = try await resolveMirrorCaptureDisplay() {
                    display = mirrorDisplay
                } else if !usesRawNV12, let fallbackDisplayID = directMirrorFallbackDisplayID() {
                    TBLog.connection.warning("capture: no virtual ScreenCaptureKit display; using direct fallback id=\(fallbackDisplayID, privacy: .public)")
                    return await startDirectDisplayStream(displayID: fallbackDisplayID, preset: preset)
                } else {
                    return false
                }
            } else {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                if session.displayID != kCGNullDirectDisplay,
                   let targetDisplay = content.displays.first(where: { $0.displayID == session.displayID }) {
                    display = targetDisplay
                } else {
                    display = try await waitForCaptureDisplay()
                }
            }

            let usesCursorOverlay = inputControlRole.usesLowLatencyCursorOverlay(
                largeCursorEnabled: largeCursor
            )
            let configuration = SCStreamConfiguration()
            configuration.width = preset.width
            configuration.height = preset.height
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(preset.captureRequestFrameRate))
            configuration.queueDepth = preset.queueDepth
            configuration.pixelFormat = capturesTenBit
                ? TBTenBitConverter.sourcePixelFormat
                : capturesBGRA ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.shouldBeOpaque = true
            if let colorSpace = activeColorSpace {
                // Capture in the session's colour space with the BT.709 matrix
                // the Receiver's shader uses.
                configuration.colorSpaceName = colorSpace.cgColorSpaceName
                configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            }
            configuration.showsCursor = !usesCursorOverlay
            configuration.scalesToFit = true
            configuration.captureResolution = preset.captureResolution
            configuration.capturesAudio = shouldCaptureSystemAudio
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48000
            configuration.channelCount = 2

            streamResolutionText = TBDisplaySenderL10n.streamSummary(
                preset: preset,
                source: captureSource,
                language: language,
                codecName: codecName
            )

            let delegate = CaptureDelegate()
            delegate.onFrameStatus = { state in
                pipeline.observeCaptureStatus(state)
            }
            delegate.onFrame = { sampleBuffer in
                // ScreenCaptureKit already invokes this closure on pipeline.queue.
                // Encode immediately so its IOSurface returns to WindowServer
                // without an extra dispatch hop.
                pipeline.encode(sampleBuffer)
            }
            delegate.onAudio = { [weak self] sampleBuffer in
                self?.processAudio(sampleBuffer)
            }
            delegate.onError = { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.pipeline === pipeline else { return }
                    let failure = error as NSError
                    TBLog.connection.error("capture: delegate stopped domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)")
                    self.setStatus(.captureError(self.formattedCaptureErrorMessage(for: error)))
                    self.stop(resetStatusTo: nil)
                }
            }
            captureDelegate = delegate

            let filter = SCContentFilter(display: display, excludingWindows: [])
            captureDisplayText = TBDisplaySenderL10n.captureDisplaySCDisplay(language, id: display.displayID)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: delegate)
            try stream.addStreamOutput(
                delegate,
                type: .screen,
                sampleHandlerQueue: pipeline.queue
            )
            if shouldCaptureSystemAudio {
                try stream.addStreamOutput(
                    delegate,
                    type: .audio,
                    sampleHandlerQueue: DispatchQueue(label: "fd.tbmonitor.sender.audio", qos: .userInteractive)
                )
            }
            try await stream.startCapture()
            scStream = stream
            isStreaming = true
            if usesCursorOverlay { startCursorUpdates(displayID: display.displayID) }
            beginCaptureActivity(wakeDisplay: false)
            startFPSTimer()
            startCaptureWatchdog()
            return true
        } catch {
            if error.localizedDescription.hasPrefix("no virtual SCDisplay available") {
                setStatus(.noShareableDisplay(error.localizedDescription))
            } else {
                setStatus(.captureDesktopError(formattedCaptureErrorMessage(for: error)))
            }
            return false
        }
    }

    /// Waking a headless graphical session is asynchronous. Poll briefly for a
    /// receiver-native ScreenCaptureKit surface before using the direct fallback.
    /// Opens extra connections to the receiver for raw frames, each starting
    /// with the receiver's stream token. Returns the ones that came up within
    /// two seconds; an empty list means raw frames use the session connection.
    private func openDataStreams(for profile: TBMonitorDisplayProfile) async -> [NWConnection] {
        let alive = dataConnections.filter { $0.state == .ready }
        if !alive.isEmpty { return alive }
        for dataConnection in dataConnections { dataConnection.cancel() }
        dataConnections = []

        guard let token = profile.streamToken, !token.isEmpty,
              let available = profile.rawDataStreams, available > 0,
              let endpoint = connection?.endpoint,
              let hello = TBMonitorProtocol.makeJSONPacket(
                type: .dataStreamHello,
                value: TBMonitorDataStreamHello(token: token)
              ) else { return [] }

        let count = min(4, available)
        let candidates = (0..<count).map { _ in
            NWConnection(to: endpoint, using: makeConnectionParameters())
        }
        let ready = await TBDataStreamOpener.open(candidates, hello: hello, queue: connectionQueue, timeout: 2)
        for (index, candidate) in candidates.enumerated() where !ready.contains(index) {
            candidate.stateUpdateHandler = nil
            candidate.cancel()
        }
        let opened = ready.sorted().map { candidates[$0] }
        TBLog.connection.info("capture: \(opened.count, privacy: .public) of \(count, privacy: .public) data streams ready")
        dataConnections = opened
        return opened
    }

    private func makeConnectionParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        params.serviceClass = .interactiveVideo
        if let localPort = NWEndpoint.Port(rawValue: 0) {
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(localInterfaceIP), port: localPort)
        }
        return params
    }

    private func resolveMirrorCaptureDisplay() async throws -> SCDisplay? {
        for attempt in 0..<30 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if session.displayID != kCGNullDirectDisplay,
               let virtualDisplay = content.displays.first(where: { $0.displayID == session.displayID }) {
                TBLog.connection.info("capture: using receiver-native mirrored display id=\(virtualDisplay.displayID, privacy: .public)")
                return virtualDisplay
            }
            if let mainDisplay = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
                TBLog.connection.info("capture: using main display id=\(mainDisplay.displayID, privacy: .public)")
                return mainDisplay
            }
            if attempt == 0 {
                TBLog.connection.info("capture: graphical session is waking; waiting for a shareable display")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    private func directMirrorFallbackDisplayID() -> CGDirectDisplayID? {
        if session.displayID != kCGNullDirectDisplay, CGDisplayIsOnline(session.displayID) != 0 {
            return session.displayID
        }
        let mainDisplayID = CGMainDisplayID()
        if mainDisplayID != kCGNullDirectDisplay, CGDisplayIsOnline(mainDisplayID) != 0 {
            return mainDisplayID
        }
        return nil
    }

    private func startDirectDisplayStream(displayID: CGDirectDisplayID, preset: TBDisplayCapturePreset) async -> Bool {
        guard let pipeline else { return false }
        let usesCursorOverlay = inputControlRole.usesLowLatencyCursorOverlay(
            largeCursorEnabled: largeCursor
        )
        let codecName = activeCodecName ?? codecName(for: activeCodecType ?? preset.codecType)
        streamResolutionText = TBDisplaySenderL10n.streamSummary(
            preset: preset,
            source: captureSource,
            language: language,
            codecName: codecName
        )

        // Deliver frames straight onto the pipeline's own queue — the handler
        // runs there, so encode happens off the main thread with no extra hop.
        let directCapture = TBDirectDisplayStreamCapture(pipeline: pipeline, queue: pipeline.queue)
        guard directCapture.start(displayID: displayID, preset: preset, showCursor: !usesCursorOverlay) else {
            return false
        }

        directDisplayStream = directCapture
        await startAuxiliaryAudioCapture(preferredDisplayID: displayID)
        captureDisplayText = TBDisplaySenderL10n.captureDisplayCGDisplayStream(language, id: displayID)
        isStreaming = true
        if usesCursorOverlay { startCursorUpdates(displayID: displayID) }
        beginCaptureActivity(wakeDisplay: false)
        startFPSTimer()
        startCaptureWatchdog()
        return true
    }

    /// CGDisplayStream is the most reliable video source when the virtual
    /// display is the headless Mac's only online display, but it has no audio
    /// output. Keep that low-latency video path and run an audio-only
    /// ScreenCaptureKit stream beside it when audio relay is enabled.
    private func startAuxiliaryAudioCapture(preferredDisplayID: CGDirectDisplayID) async {
        guard Self.needsAuxiliaryAudioCapture(
            usingDirectDisplayStream: true,
            shouldRelayAudio: shouldCaptureSystemAudio
        ) else { return }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            guard let display = content.displays.first(where: { $0.displayID == preferredDisplayID })
                    ?? content.displays.first else {
                TBLog.connection.warning("capture: auxiliary audio unavailable because ScreenCaptureKit exposed no display")
                return
            }

            let configuration = SCStreamConfiguration()
            configuration.width = 2
            configuration.height = 2
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            configuration.queueDepth = 1
            configuration.showsCursor = false
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48000
            configuration.channelCount = 2

            let delegate = CaptureDelegate()
            delegate.onAudio = { [weak self] sampleBuffer in
                self?.processAudio(sampleBuffer)
            }
            delegate.onError = { error in
                NSLog("TargetBridge: auxiliary audio stream stopped: %@", error.localizedDescription)
            }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let stream = SCStream(filter: filter, configuration: configuration, delegate: delegate)
            try stream.addStreamOutput(
                delegate,
                type: .audio,
                sampleHandlerQueue: DispatchQueue(
                    label: "fd.tbmonitor.sender.direct-audio",
                    qos: .userInteractive
                )
            )
            try await stream.startCapture()
            captureDelegate = delegate
            scStream = stream
            TBLog.connection.info("capture: auxiliary audio stream active beside direct video")
        } catch {
            TBLog.connection.warning("capture: auxiliary audio unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func activityOptions() -> ProcessInfo.ActivityOptions {
        var options: ProcessInfo.ActivityOptions = [.userInitiated, .idleSystemSleepDisabled]
        if preventDisplaySleep {
            options.insert(.idleDisplaySleepDisabled)
        }
        return options
    }

    private func beginCaptureActivity(wakeDisplay: Bool = true) {
        if streamingActivity == nil {
            streamingActivity = ProcessInfo.processInfo.beginActivity(
                options: activityOptions(),
                reason: "TargetBridge streaming active"
            )
        }
        guard wakeDisplay, preventDisplaySleep else { return }

        let result = IOPMAssertionDeclareUserActivity(
            "TargetBridge capture requested" as CFString,
            kIOPMUserActiveLocal,
            &displayWakeAssertionID
        )
        if result == kIOReturnSuccess {
            TBLog.connection.info("capture: requested graphical-session wake")
        } else {
            TBLog.connection.error("capture: unable to wake graphical session result=\(result, privacy: .public)")
        }
    }

    private func endCaptureActivity() {
        if displayWakeAssertionID != 0 {
            IOPMAssertionRelease(displayWakeAssertionID)
            displayWakeAssertionID = 0
        }
        if let activity = streamingActivity {
            ProcessInfo.processInfo.endActivity(activity)
            streamingActivity = nil
        }
    }

    private func waitForCaptureDisplay() async throws -> SCDisplay {
        let targetDisplayID = session.displayID != kCGNullDirectDisplay
            ? session.displayID
            : CGMainDisplayID()
        return try await waitForVirtualDisplay(
            matching: targetDisplayID,
            baselineDisplayIDs: baselineDisplayIDs
        )
    }

    private func waitForVirtualDisplay(
        matching targetDisplayID: CGDirectDisplayID,
        baselineDisplayIDs: Set<CGDirectDisplayID>
    ) async throws -> SCDisplay {
        enum DisplayLookupError: LocalizedError {
            case notFound(details: String)

            var errorDescription: String? {
                switch self {
                case .notFound(let details):
                    return details
                }
            }
        }

        var lastContent: SCShareableContent?
        for _ in 0..<80 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            lastContent = content
            if let display = content.displays.first(where: { $0.displayID == targetDisplayID }) {
                return display
            }
            if let display = content.displays.first(where: { !baselineDisplayIDs.contains($0.displayID) }) {
                return display
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }

        let content: SCShareableContent
        if let lastContent {
            content = lastContent
        } else {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }
        let availableIDs = content.displays.map { String($0.displayID) }.sorted().joined(separator: ", ")
        let baselineIDs = baselineDisplayIDs.map(String.init).sorted().joined(separator: ", ")
        let onlineIDs = onlineDisplayIDs().map(String.init).sorted().joined(separator: ", ")
        throw DisplayLookupError.notFound(
            details: "no virtual SCDisplay available (target=\(targetDisplayID), baseline=[\(baselineIDs)], available=[\(availableIDs)], online=[\(onlineIDs)])"
        )
    }

    private func fetchShareableDisplayIDs() async -> Set<CGDirectDisplayID> {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            return Set(content.displays.map(\.displayID))
        } catch {
            return []
        }
    }

    /// A freshly created virtual display can be reported by CoreGraphics before
    /// it is usable in a display configuration. Waiting briefly avoids racing
    /// `CGConfigureDisplayMirrorOfDisplay` on first connect.
    private func waitForOnlineDisplay(_ displayID: CGDirectDisplayID) async -> Bool {
        for _ in 0..<20 {
            if onlineDisplayIDs().contains(displayID) {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return onlineDisplayIDs().contains(displayID)
    }

    /// RAW remains an explicit diagnostic-only transport until a selectable
    /// profile and sustained hardware tests prove it safe for normal sessions.
    /// A Receiver must explicitly advertise support before the environment
    /// override can enable it, so older builds never receive unknown frames.
    private func rawNV12Enabled(for profile: TBMonitorDisplayProfile) -> Bool {
        guard profile.supportsRawNV12 == true else { return false }
        // The headless path captures BGRA through CGDisplayStream, not NV12.
        guard !headlessMirrorUsesVirtualDisplay else { return false }
        if effectiveCodecPreference.usesRawFrames { return true }
        guard let value = ProcessInfo.processInfo.environment["RAW"]?.lowercased() else { return false }
        return value == "1" || value == "true"
    }

    private func configureDesktopMirror(for virtualDisplayID: CGDirectDisplayID) -> Bool {
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            var displayConfig: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&displayConfig) == .success, let cfg = displayConfig else {
                return false
            }

            var completed = false
            defer {
                if !completed {
                    CGCancelDisplayConfiguration(cfg)
                }
            }

            let result = CGConfigureDisplayMirrorOfDisplay(cfg, virtualDisplayID, CGMainDisplayID())
            if result == .success {
                let complete = CGCompleteDisplayConfiguration(cfg, .forSession)
                if complete == .success {
                    completed = true
                    return true
                }
            }

            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        return false
    }

    static func shouldUseHeadlessVirtualDisplay(
        virtualDisplayID: CGDirectDisplayID,
        mainDisplayID: CGDirectDisplayID,
        onlineDisplayIDs: [CGDirectDisplayID]
    ) -> Bool {
        guard virtualDisplayID != kCGNullDirectDisplay,
              mainDisplayID == virtualDisplayID,
              onlineDisplayIDs.contains(virtualDisplayID)
        else { return false }

        return onlineDisplayIDs.allSatisfy {
            $0 == kCGNullDirectDisplay || $0 == virtualDisplayID
        }
    }

    static func needsAuxiliaryAudioCapture(
        usingDirectDisplayStream: Bool,
        shouldRelayAudio: Bool
    ) -> Bool {
        usingDirectDisplayStream && shouldRelayAudio
    }

    private func scheduleExtendedDesktopRecovery(for virtualDisplayID: CGDirectDisplayID) {
        Task { @MainActor [weak self] in
            guard let self else { return }

            var hasAppliedArrangement = false

            for attempt in 1...12 {
                try? await Task.sleep(nanoseconds: 500_000_000)

                guard self.captureSource == .extendedDesktop,
                      self.session.displayID == virtualDisplayID,
                      self.activeProfile != nil
                else { return }

                // A newly recreated virtual display can already be outside a mirror set
                // while still sitting at macOS's default placement on the right.
                // Force at least one explicit extended-desktop configuration pass so
                // we can reapply the saved arrangement for this receiver.
                if CGDisplayIsInMirrorSet(virtualDisplayID) == 0 && hasAppliedArrangement {
                    self.displayStateText = self.describeDisplayState(for: virtualDisplayID)
                    return
                }

                let configured = self.configureExtendedDesktop(for: virtualDisplayID)
                if configured {
                    hasAppliedArrangement = true
                }
                self.displayStateText = self.describeDisplayState(for: virtualDisplayID)
                NSLog(
                    "TargetBridge: extended desktop recovery attempt %d for %u configured=%d state=%@",
                    attempt,
                    virtualDisplayID,
                    configured,
                    self.displayStateText
                )

                if configured || (CGDisplayIsInMirrorSet(virtualDisplayID) == 0 && hasAppliedArrangement) {
                    return
                }
            }
        }
    }

    private func scheduleDesktopMirrorRecovery(for virtualDisplayID: CGDirectDisplayID) {
        Task { @MainActor [weak self] in
            guard let self else { return }

            for attempt in 1...12 {
                try? await Task.sleep(nanoseconds: 500_000_000)

                guard self.captureSource == .desktopMirror,
                      self.session.displayID == virtualDisplayID,
                      self.activeProfile != nil
                else { return }

                if CGDisplayIsInMirrorSet(virtualDisplayID) != 0 {
                    self.displayStateText = self.describeDisplayState(for: virtualDisplayID)
                    return
                }

                let configured = self.configureDesktopMirror(for: virtualDisplayID)
                self.displayStateText = self.describeDisplayState(for: virtualDisplayID)
                NSLog(
                    "TargetBridge: desktop mirror recovery attempt %d for %u configured=%d state=%@",
                    attempt,
                    virtualDisplayID,
                    configured,
                    self.displayStateText
                )

                if configured || CGDisplayIsInMirrorSet(virtualDisplayID) != 0 {
                    return
                }
            }
        }
    }

    private func configureExtendedDesktop(for virtualDisplayID: CGDirectDisplayID) -> Bool {
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            var displayConfig: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&displayConfig) == .success, let cfg = displayConfig else {
                return false
            }

            var completed = false
            defer {
                if !completed {
                    CGCancelDisplayConfiguration(cfg)
                }
            }

            let mainDisplayID = CGMainDisplayID()
            let mainBounds = CGDisplayBounds(mainDisplayID)
            let mainMirrorResult = CGConfigureDisplayMirrorOfDisplay(cfg, mainDisplayID, kCGNullDirectDisplay)
            let virtualMirrorResult = CGConfigureDisplayMirrorOfDisplay(cfg, virtualDisplayID, kCGNullDirectDisplay)
            if mainMirrorResult != .success || virtualMirrorResult != .success {
                NSLog(
                    "TargetBridge: failed to detach mirror set for extended desktop (main=%d virtual=%d)",
                    mainMirrorResult.rawValue,
                    virtualMirrorResult.rawValue
                )
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
                continue
            }

            let mainOriginResult = CGConfigureDisplayOrigin(cfg, mainDisplayID, 0, 0)
            let savedArrangement = activeProfile.flatMap { loadSavedExtendedDisplayArrangement(for: $0) }
            let defaultTargetX = Int32((mainBounds.maxX - mainBounds.origin.x).rounded())
            let targetX: Int32
            let targetY: Int32
            if let savedArrangement {
                if savedArrangement.isRelativeToMainDisplay {
                    targetX = Int32(mainBounds.origin.x.rounded()) + savedArrangement.x
                    targetY = Int32(mainBounds.origin.y.rounded()) + savedArrangement.y
                } else {
                    targetX = savedArrangement.x
                    targetY = savedArrangement.y
                }
            } else {
                targetX = defaultTargetX
                targetY = 0
            }
            let originResult = CGConfigureDisplayOrigin(cfg, virtualDisplayID, targetX, targetY)
            if mainOriginResult != .success || originResult != .success {
                NSLog(
                    "TargetBridge: failed to position displays for extended desktop (main=%d virtual=%u targetX=%d targetY=%d result=%d)",
                    mainOriginResult.rawValue,
                    virtualDisplayID,
                    targetX,
                    targetY,
                    originResult.rawValue
                )
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
                continue
            }

            let complete = CGCompleteDisplayConfiguration(cfg, .forSession)
            if complete == .success {
                completed = true
                return true
            }
            NSLog(
                "TargetBridge: CGCompleteDisplayConfiguration failed while forcing extended desktop for %u (result=%d)",
                virtualDisplayID,
                complete.rawValue
            )

            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        return CGDisplayIsInMirrorSet(virtualDisplayID) == 0
    }

    private func describeDisplayState(for virtualDisplayID: CGDirectDisplayID) -> String {
        let mainDisplayID = CGMainDisplayID()
        let virtualMirror = CGDisplayIsInMirrorSet(virtualDisplayID) != 0
        let mainMirror = CGDisplayIsInMirrorSet(mainDisplayID) != 0
        let virtualMirrors = CGDisplayMirrorsDisplay(virtualDisplayID)
        let mainMirrors = CGDisplayMirrorsDisplay(mainDisplayID)
        let identity = session.identityDescription.isEmpty ? "identity=n/a" : session.identityDescription
        return TBDisplaySenderL10n.displayStateSummary(
            language: language,
            identity: identity,
            virtual: virtualDisplayID,
            virtualMirror: virtualMirror,
            virtualMirrors: virtualMirrors,
            main: mainDisplayID,
            mainMirror: mainMirror,
            mainMirrors: mainMirrors
        )
    }

    private func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return [] }
        return Array(displays.prefix(Int(count)))
    }
    private func startCursorUpdates(displayID: CGDirectDisplayID) {
        cursorTimer?.invalidate()
        cursorDisplayID = displayID
        lastCursorPacket = nil

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                sendCursorUpdateIfNeeded()
            }
        }
        cursorTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        sendCursorUpdateIfNeeded(force: true)
    }

    private func sendHiddenCursorPacketIfNeeded() {
        guard isConnected else { return }

        let cursor = TBMonitorCursor(
            x: 0,
            y: 0,
            width: capturePreset.width,
            height: capturePreset.height,
            visible: false,
            type: 0,
            large: false
        )
        lastCursorPacket = cursor
        if let packet = TBMonitorProtocol.makeJSONPacket(type: .cursor, value: cursor) {
            send(packet)
        }
    }

    private func applyCursorOverlayMode() {
        if inputRelayActive {
            cursorTimer?.invalidate()
            cursorTimer = nil
            sendHiddenCursorPacketIfNeeded()
            return
        }

        let usesCursorOverlay = inputControlRole.usesLowLatencyCursorOverlay(
            largeCursorEnabled: largeCursor
        )
        guard usesCursorOverlay, isStreaming, cursorDisplayID != kCGNullDirectDisplay else { return }
        startCursorUpdates(displayID: cursorDisplayID)
    }

    private func getCurrentCursorType() -> Int {
        guard let current = NSCursor.currentSystem else { return 0 }
        if let last = lastCheckedCursor, last == current {
            return lastCheckedCursorType
        }

        lastCheckedCursor = current

        if let currentPng = Self.normalizedPng(for: current.image),
           let matchedType = Self.standardCursorPngs[currentPng] {
            lastCheckedCursorType = matchedType
            return matchedType
        }

        let size = current.image.size
        let hotSpot = current.hotSpot
        let type: Int
        if size.width > 0 && size.height > 0 {
            if hotSpot.x > 0 && hotSpot.x < 10 && hotSpot.y == 0 {
                type = 2 // Pointing Hand
            } else if size.width < size.height && abs(hotSpot.x - size.width / 2) < 2 && abs(hotSpot.y - size.height / 2) < 2 {
                type = 1 // I-Beam
            } else if abs(hotSpot.x - size.width / 2) < 2 && abs(hotSpot.y - size.height / 2) < 2 {
                if size.width > size.height {
                    type = 3 // Resize Horizontal
                } else if size.height > size.width {
                    type = 4 // Resize Vertical
                } else {
                    type = 3 // Default fallback for square symmetric cursors: Resize Horizontal
                }
            } else {
                type = 0 // Arrow
            }
        } else {
            type = 0 // Arrow
        }

        lastCheckedCursorType = type
        return type
    }

    private func sendCursorUpdateIfNeeded(force: Bool = false) {
        guard !inputRelayActive else { return }
        guard isConnected, isStreaming, cursorDisplayID != kCGNullDirectDisplay else { return }
        guard let point = CGEvent(source: nil)?.location else { return }

        let bounds = CGDisplayBounds(cursorDisplayID)
        guard bounds.width > 0, bounds.height > 0 else { return }

        let localX = point.x - bounds.origin.x
        let localY = point.y - bounds.origin.y
        let visible = localX >= 0 && localY >= 0 && localX <= bounds.width && localY <= bounds.height

        let scaledX = Int((max(0, min(bounds.width, localX)) / bounds.width) * Double(capturePreset.width))
        let scaledY = Int((max(0, min(bounds.height, localY)) / bounds.height) * Double(capturePreset.height))
        let cursor = TBMonitorCursor(
            x: scaledX,
            y: scaledY,
            width: capturePreset.width,
            height: capturePreset.height,
            visible: visible,
            type: getCurrentCursorType(),
            large: largeCursor
        )

        if !force, let previous = lastCursorPacket {
            let movement = abs(previous.x - cursor.x) + abs(previous.y - cursor.y)
            if movement < 2,
               previous.visible == cursor.visible,
               previous.width == cursor.width,
               previous.height == cursor.height,
               previous.type == cursor.type,
               previous.large == cursor.large {
                return
            }
        }

        lastCursorPacket = cursor
        if let packet = TBMonitorProtocol.makeJSONPacket(type: .cursor, value: cursor) {
            send(packet)
        }
    }

    private func registerWakeObservers() {
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }

        wakeObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: nil,
                using: handler
            )
        )
        wakeObservers.append(
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: nil,
                using: handler
            )
        )
        wakeObservers.append(
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screensaver.didstop"),
                object: nil,
                queue: nil,
                using: handler
            )
        )
    }

    private func registerDisplayReconfigurationCallback() {
        guard !displayReconfigurationCallbackRegistered else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let result = CGDisplayRegisterReconfigurationCallback(Self.displayReconfigurationCallback, context)
        displayReconfigurationCallbackRegistered = (result == .success)
        if verboseDisplayLogging {
            startVerboseLoggingTimer()
        }
    }

    private func handleDisplayReconfiguration(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        let isOurs = session.displayID != kCGNullDirectDisplay && displayID == session.displayID
        guard verboseDisplayLogging || isOurs else { return }
        var parts: [String] = []
        if flags.contains(.addFlag) { parts.append("add") }
        if flags.contains(.removeFlag) { parts.append("remove") }
        if flags.contains(.enabledFlag) { parts.append("enabled") }
        if flags.contains(.disabledFlag) { parts.append("disabled") }
        if flags.contains(.mirrorFlag) { parts.append("mirror") }
        if flags.contains(.unMirrorFlag) { parts.append("unMirror") }
        if flags.contains(.movedFlag) { parts.append("moved") }
        if flags.contains(.setMainFlag) { parts.append("setMain") }
        if flags.contains(.setModeFlag) { parts.append("setMode") }
        if flags.contains(.beginConfigurationFlag) { parts.append("beginConfiguration") }
        if flags.contains(.desktopShapeChangedFlag) { parts.append("desktopShapeChanged") }
        let flagText = parts.isEmpty ? "none" : parts.joined(separator: "|")
        NSLog(
            "TargetBridge: display reconfiguration displayID=%u ours=%@ flags=%@ online=[%@]",
            displayID,
            isOurs ? "yes" : "no",
            flagText,
            onlineDisplayIDs().map(String.init).joined(separator: ",")
        )
        if isOurs, session.displayID != kCGNullDirectDisplay {
            displayStateText = describeDisplayState(for: session.displayID)
        }
    }

    private func startVerboseLoggingTimer() {
        stopVerboseLoggingTimer()
        guard verboseDisplayLogging else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.logStreamSnapshot()
            }
        }
        verboseLoggingTimer = timer
        logStreamSnapshot()
    }

    private func stopVerboseLoggingTimer() {
        verboseLoggingTimer?.invalidate()
        verboseLoggingTimer = nil
    }

    private func startCaptureWatchdog() {
        captureHealthWatchdog?.invalidate()
        lastLoggedCaptureHealthState = nil
        captureHealthWatchdog = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkCaptureHealth()
            }
        }
    }

    private func stopCaptureWatchdog() {
        captureHealthWatchdog?.invalidate()
        captureHealthWatchdog = nil
    }

    private func checkCaptureHealth() {
        guard isStreaming, activeProfile != nil, !isRestartingCaptureAfterWake, let pipeline else { return }
        let health = pipeline.captureHealthSnapshot
        let now = ProcessInfo.processInfo.systemUptime
        if health.state != lastLoggedCaptureHealthState {
            lastLoggedCaptureHealthState = health.state
            NSLog("TargetBridge: capture health state=%@ frames=%llu idleEvents=%llu", health.state.rawValue, health.frameCount, health.idleCount)
        }
        guard health.shouldRestart(now: now) else { return }
        NSLog("TargetBridge: capture watchdog tripped — state=%@ frames=%llu idleEvents=%llu", health.state.rawValue, health.frameCount, health.idleCount)
        scheduleCaptureRestart(reason: "watchdog (\(health.state.rawValue))", delaySeconds: 0.5, onlyIfUnhealthy: true)
    }

    private func logStreamSnapshot() {
        guard verboseDisplayLogging else { return }
        let online = onlineDisplayIDs()
        let virtualOnline = online.contains(session.displayID)
        let diag = pipeline?.diagnosticsSnapshot() ?? (
            pending: 0,
            inFlight: 0,
            ptsSeq: 0,
            captured: 0,
            droppedPacing: 0,
            droppedPre: 0,
            droppedPost: 0
        )
        NSLog(
            "TargetBridge: stream snapshot streaming=%@ fps=%d virtualID=%u online=%@ pendingPackets=%d inFlightEncode=%d ptsSeq=%lld captured=%d droppedPacing=%d droppedPre=%d droppedPost=%d",
            isStreaming ? "yes" : "no",
            liveMetrics.senderFPS,
            session.displayID,
            virtualOnline ? "yes" : "no",
            diag.pending,
            diag.inFlight,
            diag.ptsSeq,
            diag.captured,
            diag.droppedPacing,
            diag.droppedPre,
            diag.droppedPost
        )
    }

    private func handleSystemWake() {
        guard autoRestartOnWake else { return }
        scheduleCaptureRestart(reason: "system wake", delaySeconds: 1.0)
    }

    func restartCaptureNow() {
        scheduleCaptureRestart(reason: "manual restart", delaySeconds: 0.0)
    }

    var canRestartCapture: Bool {
        isStreaming && activeProfile != nil && !isRestartingCaptureAfterWake
    }

    private func scheduleCaptureRestart(reason: String, delaySeconds: Double, onlyIfUnhealthy: Bool = false) {
        guard isStreaming, !isRestartingCaptureAfterWake, let profile = activeProfile, let scheduledPipeline = pipeline else { return }
        isRestartingCaptureAfterWake = true
        captureRestartGeneration &+= 1
        let generation = captureRestartGeneration
        Task { @MainActor [weak self] in
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            guard let self, self.captureRestartGeneration == generation else { return }
            defer {
                if self.captureRestartGeneration == generation {
                    self.isRestartingCaptureAfterWake = false
                }
            }
            // A delayed recovery must never restart a replacement connection,
            // or interrupt a stream that recovered during the grace period.
            guard self.isStreaming, self.pipeline === scheduledPipeline else { return }
            if onlyIfUnhealthy && !scheduledPipeline.captureHealthSnapshot.shouldRestart(now: ProcessInfo.processInfo.systemUptime) {
                NSLog("TargetBridge: capture watchdog recovery cancelled — capture is healthy")
                return
            }
            NSLog("TargetBridge: \(reason) — soft restart of capture pipeline")
            await self.softRestartCapture(for: profile)
        }
    }

    private func softRestartCapture(for profile: TBMonitorDisplayProfile) async {
        // Tear down only the capture pipeline — keep the network connection and virtual display.
        cursorTimer?.invalidate()
        cursorTimer = nil
        fpsTimer?.invalidate()
        fpsTimer = nil
        firstFrameTimer?.invalidate()
        firstFrameTimer = nil
        stopCaptureWatchdog()
        if let directDisplayStream {
            directDisplayStream.stop()
            self.directDisplayStream = nil
        }
        if let stream = scStream {
            if let delegate = captureDelegate {
                try? stream.removeStreamOutput(delegate, type: .screen)
                try? stream.removeStreamOutput(delegate, type: .audio)
            }
            stream.stopCapture(completionHandler: nil)
            scStream = nil
        }
        captureDelegate = nil
        endCaptureActivity()
        pipeline?.stop()
        pipeline = nil
        isStreaming = false
        liveMetrics.senderFPS = 0
        senderFPS = 0
        sentSnapshot = 0
        cursorDisplayID = kCGNullDirectDisplay
        lastCursorPacket = nil

        beginCaptureActivity()
        let started = await startCapture(for: profile)
        if !started {
            NSLog("TargetBridge: soft restart after wake failed — falling back to full stop")
            stop(resetStatusTo: .captureError("capture restart after wake failed"))
        }
    }

    private func handleFirstEncodedFrame() {
        guard !sessionAckSent else { return }
        sessionAckSent = true
        firstFrameTimer?.invalidate()
        firstFrameTimer = nil
        TBLog.connection.info("capture: first encoded frame received")
        setStatus(.captureActive(capturePreset.description, activeCodecName ?? capturePreset.codecName, captureSource))
    }

    private func startFPSTimer() {
        fpsTimer?.invalidate()
        sentSnapshot = pipeline?.sentFramesSnapshot ?? 0
        fpsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                let total = pipeline?.sentFramesSnapshot ?? 0
                let fps = total - sentSnapshot
                liveMetrics.senderFPS = fps
                senderFPS = fps
                sentSnapshot = total
            }
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        guard let connection else { return }
        // Capture this connection, not mutable session state or the main actor.
        heartbeatTimer = TBHeartbeatTimer.scheduled { [weak connection] sequence in
            guard let connection, let packet = TBMonitorProtocol.makeJSONPacket(
                type: .heartbeat, value: TBMonitorHeartbeat(sequence: sequence)
            ) else { return }
            connection.send(content: packet, completion: .contentProcessed { _ in })
        }
    }

    private func startFirstFrameWatchdog() {
        // If the first encoded frame already arrived (handleFirstEncodedFrame ran
        // while startCapture was still suspended), there is nothing to watch for —
        // arming would only leave a no-op timer dangling for 4s.
        guard !sessionAckSent else { return }
        firstFrameTimer?.invalidate()
        firstFrameTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard isStreaming, !sessionAckSent else { return }
                let sentFrames = self.pipeline?.sentFramesSnapshot ?? 0
                TBLog.connection.error("capture: first-frame timeout preset=\(self.capturePreset.rawValue, privacy: .public) source=\(String(describing: self.captureSource), privacy: .public) connected=\(self.isConnected, privacy: .public) sentFrames=\(sentFrames, privacy: .public)")
                if self.capturePreset.width >= 4096 && self.capturePreset.codecType == kCMVideoCodecType_HEVC {
                    setStatus(.hevcNoFrames)
                } else {
                    setStatus(.noFirstFrame)
                }
                TBSenderAutomation.suspendAutomaticReconnectAfterCaptureFailure()
                stop(
                    resetStatusTo: nil,
                    persistArrangement: false,
                    teardownReason: "sender_user_stop"
                )
            }
        }
    }

    private func startConnectWatchdog() {
        connectTimeoutWorkItem?.cancel()
        
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.isConnected else { return }

                let timeoutMessage: String
                switch self.language {
                case .italian: timeoutMessage = "Connessione scaduta"
                case .english: timeoutMessage = "Connection timed out"
                case .german: timeoutMessage = "Verbindungs-Zeitüberschreitung"
                case .french: timeoutMessage = "Délai de connexion dépassé"
                case .chinese: timeoutMessage = "连接超时"
                }

                // Attach where we dialed, from which interface, and the last
                // state the network stack reported — previously all of this
                // was discarded and the user saw only the bare timeout.
                let detail = TBConnectionDiagnostics.failureDetail(
                    receiverHost: self.receiverIP,
                    port: TBMonitorProtocol.port,
                    localIP: self.localInterfaceIP,
                    interfaceName: self.connectInterfaceName,
                    transport: self.transportKind.rawValue,
                    lastNetworkState: self.lastConnectionStateDetail
                )
                TBLog.connection.error("connect: timed out — \(detail, privacy: .public)")
                self.setStatus(.connectionFailed("\(timeoutMessage) — \(detail)"))
                self.stop(resetStatusTo: nil)
            }
        }
        
        connectTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: workItem)
    }

    private func processAudio(_ sampleBuffer: CMSampleBuffer) {
        guard shouldCaptureSystemAudio else { return }
        guard let data = audioConverter.convert(sampleBuffer: sampleBuffer) else { return }
        let packet = TBMonitorProtocol.makePacket(type: .audioFrame, payload: data)
        send(packet)
    }

    private var shouldRelayAudio: Bool {
        audioEnabled && audioAddonAvailable
    }

    /// System capture stays off while this session reads the output device. It
    /// remains the fallback if the driver is missing or access is denied.
    private var shouldCaptureSystemAudio: Bool {
        shouldRelayAudio && loopbackAudioSubscription == nil
    }

    private func startLoopbackAudioIfAvailable() async {
        guard shouldRelayAudio,
              audioOutputDeviceAvailable,
              audioSource == .outputDevice,
              loopbackAudioSubscription == nil else { return }

        guard TBAudioLoopbackCapture.isDriverInstalled else {
            TBLog.connection.warning("audio: output device missing; using system audio capture")
            return
        }

        guard await TBAudioLoopbackCapture.requestMicrophoneAccess() else {
            TBLog.connection.warning("audio: microphone access denied; using system audio capture")
            return
        }
        guard connection != nil, loopbackAudioSubscription == nil else { return }

        loopbackAudioSubscription = TBAudioLoopbackCapture.shared.subscribe(
            audio: { [weak self] data in
                guard let self else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.sendLoopbackAudio(data)
                    }
                }
            },
            volume: { [weak self] level in
                guard let self else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.outputDeviceLevel = level
                        self.sendVolumeUpdate()
                    }
                }
            }
        )
        // The Mac's volume for this device now drives the receiver's speaker volume.
        outputDeviceLevel = TBAudioLoopbackCapture.currentOutputLevel() ?? 1
        sendVolumeUpdate()
        if selectsAudioOutputOnConnect, loopbackAudioSubscription != nil {
            TBAudioLoopbackCapture.selectAsDefaultOutput()
        }
    }

    private func stopLoopbackAudio() {
        guard let subscription = loopbackAudioSubscription else { return }
        loopbackAudioSubscription = nil
        TBAudioLoopbackCapture.shared.unsubscribe(subscription)
    }

    private func sendLoopbackAudio(_ data: Data) {
        guard shouldRelayAudio else { return }
        send(TBMonitorProtocol.makePacket(type: .audioFrame, payload: data))
    }

    private func send(_ packet: Data) {
        connection?.send(content: packet, completion: .contentProcessed({ _ in }))
    }

    func sendInputEvent(_ event: TBMonitorInputEvent) {
        guard isConnected else { return }
        send(TBMonitorProtocol.makeInputEventPacket(event))
    }

    func updateInputControlMode() {
        guard isConnected else { return }
        sendInputControlModeUpdate()
    }

}

private final class SBAudioConverter: Sendable {
    private let converterState: LockedConverterState = LockedConverterState()

    private final class LockedConverterState: @unchecked Sendable {
        private let lock = NSLock()
        var converter: AVAudioConverter?
        var inputFormat: AVAudioFormat?
        let outputFormat: AVAudioFormat

        init() {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 48000.0,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            self.outputFormat = AVAudioFormat(streamDescription: &asbd)!
        }

        func convert(sampleBuffer: CMSampleBuffer) -> Data? {
            lock.lock()
            defer { lock.unlock() }

            guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
            guard let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return nil }
            let inputASBD = asbdPointer.pointee

            // Recreate converter if input format changes
            if inputFormat == nil ||
               inputFormat!.streamDescription.pointee.mFormatFlags != inputASBD.mFormatFlags ||
               inputFormat!.streamDescription.pointee.mSampleRate != inputASBD.mSampleRate ||
               inputFormat!.streamDescription.pointee.mChannelsPerFrame != inputASBD.mChannelsPerFrame {
                var mutableASBD = inputASBD
                guard let inFormat = AVAudioFormat(streamDescription: &mutableASBD) else { return nil }
                self.inputFormat = inFormat
                self.converter = AVAudioConverter(from: inFormat, to: outputFormat)
            }

            guard let converter = self.converter, let inFormat = self.inputFormat else { return nil }

            let frameCount = sampleBuffer.numSamples
            guard frameCount > 0 else { return nil }
            let audioFrameCount = AVAudioFrameCount(frameCount)

            // Create input buffer
            guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: audioFrameCount) else { return nil }
            inputBuffer.frameLength = audioFrameCount

            // Extract audio data from sampleBuffer into inputBuffer
            let channelCount = Int(inFormat.channelCount)
            let bufferListSize = MemoryLayout<AudioBufferList>.size + (channelCount - 1) * MemoryLayout<AudioBuffer>.size
            let bufferListRaw = UnsafeMutableRawPointer.allocate(byteCount: bufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { bufferListRaw.deallocate() }

            let ablPointer = bufferListRaw.assumingMemoryBound(to: AudioBufferList.self)
            var blockBuffer: CMBlockBuffer?

            let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: ablPointer,
                bufferListSize: bufferListSize,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                blockBufferOut: &blockBuffer
            )

            guard status == noErr else { return nil }

            let sourceBuffers = UnsafeMutableAudioBufferListPointer(ablPointer)
            let destinationBuffers = UnsafeMutableAudioBufferListPointer(inputBuffer.mutableAudioBufferList)
            guard sourceBuffers.count == destinationBuffers.count else { return nil }

            // ScreenCaptureKit may supply either one interleaved buffer or one
            // buffer per channel. Copy the actual AudioBufferList layout rather
            // than assuming a non-interleaved Float32 input.
            for index in 0..<sourceBuffers.count {
                let source = sourceBuffers[index]
                let destination = destinationBuffers[index]
                guard let sourceData = source.mData, let destinationData = destination.mData else {
                    return nil
                }

                let destinationByteCount = Int(destination.mDataByteSize)
                let byteCount = min(Int(source.mDataByteSize), destinationByteCount)
                guard byteCount > 0 else { return nil }
                memcpy(destinationData, sourceData, byteCount)
                if byteCount < destinationByteCount {
                    memset(destinationData.advanced(by: byteCount), 0, destinationByteCount - byteCount)
                }
            }

            // Perform conversion to outputFormat
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: audioFrameCount) else { return nil }

            var error: NSError?
            var inputConsumed = false
            let convertStatus = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                if inputConsumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                inputConsumed = true
                outStatus.pointee = .haveData
                return inputBuffer
            }

            if convertStatus == .error || error != nil {
                return nil
            }

            guard let channels = outputBuffer.int16ChannelData else { return nil }
            let dataSize = Int(outputBuffer.frameLength) * 4 // 2 channels * 2 bytes = 4 bytes per frame
            let rawPointer = UnsafeRawPointer(channels.pointee)
            return Data(bytes: rawPointer, count: dataSize)
        }
    }

    func convert(sampleBuffer: CMSampleBuffer) -> Data? {
        return converterState.convert(sampleBuffer: sampleBuffer)
    }
}

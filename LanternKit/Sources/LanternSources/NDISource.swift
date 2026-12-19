import CNDI
import CoreVideo
import Foundation
import LanternCore
import Synchronization

/// The camera: an NDI receiver (plan §4.3). Runs its own capture thread, hands
/// the latest frame to the compositor through a lock-free mailbox, and never
/// blocks the program clock.
///
/// Watchdog: no frame for 1 s → hold the last frame (badge in preview only),
/// no frame for 10 s → `lost`, the compositor shows the slate on the camera
/// layer. The receiver is recreated with backoff by the supervisor when the
/// source disappears.
///
/// Lantern normally runs this inside the camera helper process
/// (`NDIRemoteSource`), so a crash in the C library only kills the helper.
/// In the helper, `onFrame` forwards each frame and `crossProcess` keeps
/// recently sent buffers out of reuse while Lantern may still be reading them.
public final class NDISource: NDICamera, CameraWatchdogHost, @unchecked Sendable {
    public let id: ComponentID = .camera
    public let displayName = "Camera (NDI)"

    public let mailbox = FrameMailbox()
    private let config: Mutex<Config>
    /// The receiver PTZ commands use. Only the capture session that created
    /// it ever destroys it, under this lock, so PTZ can't race a destroy.
    private let recv = Mutex<RecvHandle?>(nil)
    private var session: CaptureSession?
    private var watchdog: Task<Void, Never>?
    private let stats = Mutex<Stats>(Stats())
    private let log = Log.logger("NDI")

    public struct Config: Sendable, Equatable {
        public var sourceName: String
        public var extraIPs: String
        public init(sourceName: String, extraIPs: String = "") {
            self.sourceName = sourceName
            self.extraIPs = extraIPs
        }
    }

    public struct Stats: Sendable, Equatable {
        public var width = 0
        public var height = 0
        public var fps: Double = 0
        public var framesReceived: Int = 0
    }

    private let onFrame: (@Sendable (VideoFrame) -> Void)?
    private let crossProcess: Bool

    public init(config: Config, crossProcess: Bool = false, onFrame: (@Sendable (VideoFrame) -> Void)? = nil) {
        self.config = Mutex(config)
        self.crossProcess = crossProcess
        self.onFrame = onFrame
    }

    public var ptzCommands: any NDIPTZCommands { NDIPTZTransport(source: self) }

    public func update(config new: Config) { config.withLock { $0 = new } }
    public var currentStats: Stats { stats.withLock { $0 } }
    func recordFPS(_ fps: Double) { stats.withLock { $0.fps = fps } }

    // MARK: VideoSource

    public func latestFrame() -> VideoFrame? { mailbox.latestFrame() }
    public var signal: SourceSignal { mailbox.signal }

    // MARK: SupervisedComponent

    public func start(reporter: HealthReporter) async throws {
        let cfg = config.withLock { $0 }
        guard !cfg.sourceName.isEmpty else { throw NDIError.noSourceConfigured }
        let runtime = try NDIRuntime.load()

        // Confirm the source exists before connecting; NDI would otherwise
        // wait forever for it.
        let names = try await NDIFinder.discover(extraIPs: cfg.extraIPs, seconds: 2)
        guard names.contains(cfg.sourceName) else { throw NDIError.sourceNotFound(cfg.sourceName) }

        let instance: LNDI_recv_instance_t? = cfg.sourceName.withCString { name in
            "Lantern".withCString { recvName in
                var create = LNDI_recv_create_v3_t(
                    source_to_connect_to: LNDI_source_t(p_ndi_name: name, p_url_address: nil),
                    color_format: Int32(LNDI_recv_color_format_fastest),
                    bandwidth: Int32(LNDI_recv_bandwidth_highest),
                    allow_video_fields: false,
                    p_ndi_recv_name: recvName)
                return runtime.recvCreate(&create)
            }
        }
        guard let instance else { throw NDIError.receiverCreateFailed(cfg.sourceName) }
        let handle = RecvHandle(pointer: instance)
        recv.withLock { $0 = handle }

        let session = CaptureSession(handle: handle)
        self.session = session
        let t = Thread { [weak self] in
            self?.captureLoop(runtime: runtime, session: session)
            // This session's receiver is destroyed here, on its own thread,
            // once it has left recvCapture: never from under it.
            self?.recv.withLock { current in
                if current?.pointer == handle.pointer { current = nil }
                runtime.recvDestroy(handle.pointer)
            }
            session.finished.store(true, ordering: .releasing)
        }
        t.name = "Lantern.NDI.capture"
        t.qualityOfService = .userInteractive
        t.start()

        watchdog = startCameraWatchdog(reporter: reporter)
        reporter.degraded("Waiting for first frame")
        log.info("Receiving from \(cfg.sourceName, privacy: .public) via \(runtime.path, privacy: .public)")
    }

    public func stop() async {
        watchdog?.cancel()
        watchdog = nil
        guard let session else { return }
        self.session = nil
        // PTZ stops using this receiver now; the capture thread destroys it
        // when it leaves recvCapture (100 ms timeout). Wait a little for that
        // so a quick restart doesn't run two receivers, but never destroy it
        // from here.
        session.running.store(false, ordering: .relaxed)
        recv.withLock { current in
            if current?.pointer == session.handle.pointer { current = nil }
        }
        for _ in 0..<40 where !session.finished.load(ordering: .acquiring) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        if !session.finished.load(ordering: .acquiring) {
            log.error("NDI capture thread is slow to stop; it will clean up when it returns")
        }
        // Keep the last frame in the mailbox: the compositor holds it while
        // we reconnect, and the watchdog decides when to give up.
    }

    // MARK: Capture

    private func captureLoop(runtime: NDIRuntime, session: CaptureSession) {
        var pool: PixelBufferPool?
        var sequence: UInt64 = 0
        var frame = LNDI_video_frame_v2_t()
        // Cross-process: hold the last few frames sent so the pool can't hand
        // their surfaces back out while Lantern is still compositing them.
        var recent: [CVPixelBuffer] = []
        recent.reserveCapacity(8)
        let r = session.handle.pointer
        while session.running.load(ordering: .relaxed) {
            let type = runtime.recvCapture(r, &frame, nil, nil, 100)
            switch type {
            case Int32(LNDI_frame_type_video):
                defer { runtime.recvFreeVideo(r, &frame) }
                guard let out = copy(frame, pool: &pool) else { continue }
                sequence &+= 1
                let vf = VideoFrame(pixelBuffer: out.buffer, layout: out.layout,
                                    width: Int(frame.xres), height: Int(frame.yres), sequence: sequence)
                mailbox.post(vf)
                if crossProcess {
                    if recent.count == 8 { recent.removeFirst() }
                    recent.append(out.buffer)
                }
                onFrame?(vf)
                stats.withLock {
                    $0.width = Int(frame.xres)
                    $0.height = Int(frame.yres)
                    $0.framesReceived += 1
                }
            case Int32(LNDI_frame_type_error):
                // Connection lost; the watchdog notices the missing frames.
                Thread.sleep(forTimeInterval: 0.1)
            default:
                continue
            }
        }
    }

    /// Validates the frame and copies it into a pooled IOSurface buffer.
    /// Unexpected sizes are accepted (the compositor scales), but absurd ones
    /// are dropped (plan §7.1: validate frame sizes before use).
    private func copy(_ f: LNDI_video_frame_v2_t, pool: inout PixelBufferPool?) -> (buffer: CVPixelBuffer, layout: VideoFrame.Layout)? {
        let w = Int(f.xres), h = Int(f.yres), stride = Int(f.line_stride_in_bytes)
        guard w > 0, h > 0, w <= 7680, h <= 4320, let src = f.p_data else { return nil }
        let layout: VideoFrame.Layout
        let bufferWidth: Int
        let bytesPerRow: Int
        switch f.FourCC {
        case LNDI_FourCC_UYVY, LNDI_FourCC_UYVA:
            guard w % 2 == 0 else { return nil }
            layout = .uyvyPacked
            bufferWidth = w / 2
            bytesPerRow = w * 2
        case LNDI_FourCC_BGRA, LNDI_FourCC_BGRX:
            layout = .bgra
            bufferWidth = w
            bytesPerRow = w * 4
        default:
            return nil
        }
        guard stride >= bytesPerRow else { return nil }
        if pool?.width != bufferWidth || pool?.height != h {
            pool = PixelBufferPool(width: bufferWidth, height: h, maxBuffers: crossProcess ? 14 : 6)
        }
        guard let pb = pool?.make() else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let dst = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let dstStride = CVPixelBufferGetBytesPerRow(pb)
        guard dstStride >= bytesPerRow else { return nil }
        if dstStride == stride {
            memcpy(dst, src, stride * h)
        } else {
            for y in 0..<h {
                memcpy(dst + y * dstStride, src + y * stride, bytesPerRow)
            }
        }
        return (pb, layout)
    }

    // MARK: PTZ over NDI

    /// Runs `body` with the live receiver, or returns false if there isn't one.
    func withReceiver(_ body: (NDIRuntime, LNDI_recv_instance_t) -> Bool) -> Bool {
        guard let runtime = try? NDIRuntime.load() else { return false }
        return recv.withLock { r in
            guard let r else { return false }
            return body(runtime, r.pointer)
        }
    }
}

/// The raw receiver pointer. NDI receivers are safe to use from several
/// threads (capture on one, PTZ on another), per the SDK documentation.
struct RecvHandle: @unchecked Sendable {
    let pointer: LNDI_recv_instance_t
}

/// One connection's capture thread: its own receiver and its own flags, so
/// an old thread that is slow to stop can never touch a newer receiver.
final class CaptureSession: Sendable {
    let handle: RecvHandle
    let running = Atomic<Bool>(true)
    let finished = Atomic<Bool>(false)
    init(handle: RecvHandle) { self.handle = handle }
}

/// PTZ commands sent through the NDI receiver (`NDIlib_recv_ptz_*`).
public struct NDIPTZTransport: NDIPTZCommands {
    let source: NDISource
    public init(source: NDISource) { self.source = source }

    public var isSupported: Bool {
        source.withReceiver { rt, r in rt.ptzIsSupported?(r) ?? false }
    }
    public func panTilt(pan: Float, tilt: Float) {
        _ = source.withReceiver { rt, r in rt.ptzPanTiltSpeed?(r, pan, tilt) ?? false }
    }
    public func zoom(speed: Float) {
        _ = source.withReceiver { rt, r in rt.ptzZoomSpeed?(r, speed) ?? false }
    }
    public func autoFocus() {
        _ = source.withReceiver { rt, r in rt.ptzAutoFocus?(r) ?? false }
    }
    public func focus(_ value: Float) {
        _ = source.withReceiver { rt, r in rt.ptzFocus?(r, value) ?? false }
    }
    public func store(preset: Int) {
        _ = source.withReceiver { rt, r in rt.ptzStorePreset?(r, Int32(preset)) ?? false }
    }
    public func recall(preset: Int, speed: Float) {
        _ = source.withReceiver { rt, r in rt.ptzRecallPreset?(r, Int32(preset), speed) ?? false }
    }
    public func whiteBalance(mode: Int, red: Float, blue: Float) {
        _ = source.withReceiver { rt, r in
            switch CameraWhiteBalanceMode(rawValue: mode) ?? .auto {
            case .auto: rt.ptzWhiteBalanceAuto?(r) ?? false
            case .indoor: rt.ptzWhiteBalanceIndoor?(r) ?? false
            case .outdoor: rt.ptzWhiteBalanceOutdoor?(r) ?? false
            case .oneShot: rt.ptzWhiteBalanceOneShot?(r) ?? false
            case .manual: rt.ptzWhiteBalanceManual?(r, red, blue) ?? false
            }
        }
    }
    public func exposure(auto: Bool, level: Float) {
        _ = source.withReceiver { rt, r in auto ? (rt.ptzExposureAuto?(r) ?? false) : (rt.ptzExposureManual?(r, level) ?? false) }
    }
}

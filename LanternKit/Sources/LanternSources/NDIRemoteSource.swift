import CoreVideo
import Foundation
import IOSurface
import LanternCore
import Synchronization

/// The camera, received by the NDI helper process (plan §7.4).
///
/// Frames arrive as IOSurfaces and go into the same lock-free mailbox the
/// in-process receiver uses, so the compositor can't tell the difference.
/// If the helper dies, the mailbox keeps the last frame (held, then the
/// slate after 10 s) and the supervisor restarts us, which relaunches it.
public final class NDIRemoteSource: NSObject, NDICamera, CameraWatchdogHost, NDIHelperClient, @unchecked Sendable {
    public let id: ComponentID = .camera
    public let displayName = "Camera (NDI)"

    public let mailbox = FrameMailbox()
    private let config: Mutex<NDISource.Config>
    private let stats = Mutex<NDISource.Stats>(NDISource.Stats())
    private let connection = Mutex<UnsafeSendable<NSXPCConnection>?>(nil)
    private let reporter = Mutex<HealthReporter>(.none)
    /// Bumped per connection so callbacks from an old one are ignored.
    private let generation = Atomic<Int>(0)
    private let stopping = Atomic<Bool>(false)
    private var watchdog: Task<Void, Never>?
    private let serviceNames: [String]
    /// Which copy of the helper to use; moves on after a crash.
    private let serviceIndex = Atomic<Int>(0)
    /// Set when the current connection dies, so `stop` doesn't relaunch a
    /// dead helper just to tell it to stop.
    private let connectionLost = Atomic<Bool>(false)

    public init(config: NDISource.Config, serviceNames: [String] = NDIHelper.serviceNames) {
        self.config = Mutex(config)
        self.serviceNames = serviceNames.isEmpty ? [NDIHelper.serviceName] : serviceNames
    }

    private var serviceName: String {
        serviceNames[serviceIndex.load(ordering: .relaxed) % serviceNames.count]
    }

    public func update(config new: NDISource.Config) { config.withLock { $0 = new } }
    public var currentStats: NDISource.Stats { stats.withLock { $0 } }
    func recordFPS(_ fps: Double) { stats.withLock { $0.fps = fps } }
    public func latestFrame() -> VideoFrame? { mailbox.latestFrame() }
    public var signal: SourceSignal { mailbox.signal }
    public var ptzCommands: any NDIPTZCommands { RemotePTZ(source: self) }

    // MARK: SupervisedComponent

    public func start(reporter: HealthReporter) async throws {
        let cfg = config.withLock { $0 }
        guard !cfg.sourceName.isEmpty else { throw NDIError.noSourceConfigured }
        self.reporter.withLock { $0 = reporter }
        stopping.store(false, ordering: .relaxed)
        let conn = makeConnection(reporter: reporter)
        connection.withLock { $0 = UnsafeSendable(conn) }

        let error: String? = await Self.call(conn, timeout: .seconds(12), ifLost: "The camera helper didn't start.") { proxy, done in
            proxy.start(sourceName: cfg.sourceName, extraIPs: cfg.extraIPs) { done($0) }
        }
        if let error {
            throw NDIError.helper(error)
        }
        // Keep the helper at our priority while it's receiving (see
        // `holdPriority`). The reply only comes when the camera stops.
        (conn.remoteObjectProxy as? any NDIHelperService)?.holdPriority {}
        startWatchdog()
        reporter.degraded("Waiting for first frame")
        Log.event("NDI", "Camera helper receiving from \(cfg.sourceName)")
    }

    public func stop() async {
        watchdog?.cancel()
        watchdog = nil
        stopping.store(true, ordering: .relaxed)
        guard let conn = connection.withLock({ c -> UnsafeSendable<NSXPCConnection>? in
            let old = c
            c = nil
            return old
        })?.value else { return }
        // Ask nicely (so the receiver is destroyed cleanly), then drop the
        // connection either way. Keep the last frame in the mailbox.
        if !connectionLost.load(ordering: .relaxed) {
            _ = await Self.call(conn, timeout: .seconds(2), ifLost: ()) { proxy, done in
                proxy.stop { done(()) }
            }
        }
        conn.invalidate()
    }

    /// Fault injection: make the helper exit as if the NDI library crashed.
    public func crashHelperForTesting() {
        proxy()?.crashForTesting()
    }

    // MARK: Discovery

    /// Lists NDI sources via the copy of the helper the camera is using (so
    /// discovery never spends a launch of the spare copy, which a crash
    /// recovery might need), keeping the NDI library out of Lantern itself.
    public func discover(extraIPs: String, seconds: Double) async throws -> [String] {
        try await Self.discover(extraIPs: extraIPs, seconds: seconds, serviceName: serviceName)
    }

    public static func discover(extraIPs: String, seconds: Double, serviceName: String = NDIHelper.serviceName) async throws -> [String] {
        let conn = NSXPCConnection(serviceName: serviceName)
        conn.remoteObjectInterface = NDIHelper.serviceInterface()
        conn.resume()
        defer { conn.invalidate() }
        let result: (String, String?) = await call(conn, timeout: .seconds(seconds + 8), ifLost: ("", "The camera helper isn't responding.")) { proxy, done in
            proxy.discover(extraIPs: extraIPs, seconds: seconds) { names, error in done((names, error)) }
        }
        if let error = result.1 { throw NDIError.helper(error) }
        return result.0.split(separator: "\n").map(String.init)
    }

    // MARK: NDIHelperClient (called on the connection's queue)

    public func frame(_ surface: IOSurface, layout: Int, width: Int, height: Int, sequence: UInt64) {
        guard let pb = Self.pixelBuffer(wrapping: surface) else { return }
        let l: VideoFrame.Layout = layout == 1 ? .uyvyPacked : .bgra
        mailbox.post(VideoFrame(pixelBuffer: pb, layout: l, width: width, height: height, sequence: sequence))
        stats.withLock {
            $0.width = width
            $0.height = height
            $0.framesReceived += 1
        }
    }

    public func health(state: Int, message: String?, detail: String?) {
        // Live/holding/lost come from our own watchdog (it sees exactly what
        // the compositor sees). From the helper we only need failures, e.g.
        // its receiver giving up, which make the supervisor restart us.
        guard NDIHelper.State(rawValue: state) == .failed else { return }
        reporter.withLock { $0 }.failed(message ?? "Camera failed")
    }

    // MARK: Internals

    private func makeConnection(reporter: HealthReporter) -> NSXPCConnection {
        let gen = generation.add(1, ordering: .relaxed).newValue
        connectionLost.store(false, ordering: .relaxed)
        let conn = NSXPCConnection(serviceName: serviceName)
        conn.remoteObjectInterface = NDIHelper.serviceInterface()
        conn.exportedInterface = NDIHelper.clientInterface()
        conn.exportedObject = self
        let lost: @Sendable () -> Void = { [weak self] in
            guard let self, self.generation.load(ordering: .relaxed) == gen, !self.stopping.load(ordering: .relaxed) else { return }
            self.connectionLost.store(true, ordering: .relaxed)
            // Use the other copy of the helper next time (no launch throttle).
            self.serviceIndex.add(1, ordering: .relaxed)
            Log.event("NDI", "Camera helper stopped unexpectedly")
            // The mailbox holds the last frame; the supervisor restarts us.
            reporter.failed("The camera helper stopped unexpectedly")
        }
        conn.interruptionHandler = lost
        conn.invalidationHandler = lost
        conn.resume()
        return conn
    }

    func proxy() -> (any NDIHelperService)? {
        connection.withLock { $0 }?.value.remoteObjectProxy as? any NDIHelperService
    }

    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = startCameraWatchdog(reporter: reporter.withLock { $0 })
    }

    /// Calls the helper and waits for exactly one answer: the reply, the
    /// connection failing (`ifLost`), or the timeout.
    static func call<T: Sendable>(_ conn: NSXPCConnection, timeout: Duration, ifLost: T,
                                  _ body: @escaping @Sendable (any NDIHelperService, @escaping @Sendable (T) -> Void) -> Void) async -> T {
        await firstAnswer(within: timeout, orElse: ifLost) { answer in
            let proxy = conn.remoteObjectProxyWithErrorHandler { _ in answer(ifLost) }
            guard let service = proxy as? any NDIHelperService else {
                answer(ifLost)
                return
            }
            body(service, answer)
        }
    }

    /// Wraps a surface from the helper. The pixel buffer keeps the surface
    /// alive even if the helper dies, so the last frame can be held.
    static func pixelBuffer(wrapping surface: IOSurface) -> CVPixelBuffer? {
        var out: Unmanaged<CVPixelBuffer>?
        let attrs = [kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary
        let ref = unsafeBitCast(surface, to: IOSurfaceRef.self)
        guard CVPixelBufferCreateWithIOSurface(nil, ref, attrs, &out) == kCVReturnSuccess, let out else { return nil }
        return out.takeRetainedValue()
    }
}

struct RemotePTZ: NDIPTZCommands {
    let source: NDIRemoteSource
    func panTilt(pan: Float, tilt: Float) { source.proxy()?.ptzPanTilt(pan: pan, tilt: tilt) }
    func zoom(speed: Float) { source.proxy()?.ptzZoom(speed: speed) }
    func autoFocus() { source.proxy()?.ptzAutoFocus() }
    func focus(_ value: Float) { source.proxy()?.ptzFocus(value) }
    func store(preset: Int) { source.proxy()?.ptzStore(preset: preset) }
    func recall(preset: Int, speed: Float) { source.proxy()?.ptzRecall(preset: preset, speed: speed) }
    func whiteBalance(mode: Int, red: Float, blue: Float) { source.proxy()?.ptzWhiteBalance(mode: mode, red: red, blue: blue) }
    func exposure(auto: Bool, level: Float) { source.proxy()?.ptzExposure(auto: auto, level: level) }
}

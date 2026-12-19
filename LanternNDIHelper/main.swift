import CoreVideo
import Foundation
import IOSurface
import LanternCore
import LanternSources
import Synchronization

// Lantern's camera helper (plan §7.4). Runs the NDI receiver and PTZ in its
// own process so a crash in the NDI library can't take the stream down.
// Frames go back to Lantern as IOSurfaces (shared memory, no copies).
// launchd starts it on demand and restarts it after a crash.

/// One per connection from Lantern (there's normally only one).
final class CameraService: NSObject, NDIHelperService, @unchecked Sendable {
    private let client: Mutex<UnsafeSendable<any NDIHelperClient>?>
    private let source = Mutex<NDISource?>(nil)
    #if DEBUG
    private let testPattern = Mutex<TestPattern?>(nil)
    #endif

    init(client: (any NDIHelperClient)?) {
        self.client = Mutex(client.map(UnsafeSendable.init))
    }

    /// While receiving, tell macOS this is live, latency-critical work, or
    /// it throttles the helper between messages (frames stall after ~1 s).
    private let activity = Mutex<UnsafeSendable<any NSObjectProtocol>?>(nil)
    private let held = Mutex<[@Sendable () -> Void]>([])

    func holdPriority(reply: @escaping @Sendable () -> Void) {
        held.withLock { $0.append(reply) }
    }

    private func releasePriority() {
        let replies = held.withLock { h -> [@Sendable () -> Void] in
            let r = h
            h = []
            return r
        }
        for r in replies { r() }
    }

    private func beginLiveActivity() {
        activity.withLock { a in
            guard a == nil else { return }
            a = UnsafeSendable(ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
                reason: "Receiving the live camera"))
        }
    }

    private func endLiveActivity() {
        releasePriority()
        activity.withLock { a in
            if let a { ProcessInfo.processInfo.endActivity(a.value) }
            a = nil
        }
    }

    func start(sourceName: String, extraIPs: String, reply: @escaping @Sendable (String?) -> Void) {
        beginLiveActivity()
        let clientBox = client.withLock { $0 }
        let forwarder = Forwarder(client: clientBox)
        let cam = NDISource(config: .init(sourceName: sourceName, extraIPs: extraIPs), crossProcess: true) { frame in
            forwarder.forward(frame)
        }
        let reporter = HealthReporter { state, detail in
            guard let client = clientBox?.value else { return }
            switch state {
            case .running: client.health(state: NDIHelper.State.running.rawValue, message: nil, detail: detail)
            case .degraded(let why): client.health(state: NDIHelper.State.degraded.rawValue, message: why, detail: detail)
            case .failed(let why): client.health(state: NDIHelper.State.failed.rawValue, message: why, detail: detail)
            default: break
            }
        }
        #if DEBUG
        if sourceName == TestPattern.sourceName {
            testPattern.withLock { $0?.stop() }
            let pattern = TestPattern { frame in forwarder.forward(frame) }
            testPattern.withLock { $0 = pattern }
            pattern.start()
            reporter.running(detail: "Test pattern 1920×1080")
            reply(nil)
            return
        }
        #endif
        let old = source.withLock { s -> NDISource? in
            let o = s
            s = cam
            return o
        }
        Task {
            if let old { await old.stop() }
            do {
                try await cam.start(reporter: reporter)
                reply(nil)
            } catch {
                reply(error.localizedDescription)
            }
        }
    }

    func stop(reply: @escaping @Sendable () -> Void) {
        endLiveActivity()
        #if DEBUG
        testPattern.withLock { p in
            p?.stop()
            p = nil
        }
        #endif
        let old = source.withLock { s -> NDISource? in
            let o = s
            s = nil
            return o
        }
        Task {
            await old?.stop()
            reply()
        }
    }

    func discover(extraIPs: String, seconds: Double, reply: @escaping @Sendable (String, String?) -> Void) {
        Task {
            do {
                let names = try await NDIFinder.discover(extraIPs: extraIPs, seconds: seconds)
                reply(names.joined(separator: "\n"), nil)
            } catch {
                reply("", error.localizedDescription)
            }
        }
    }

    private var ptz: (any NDIPTZCommands)? { source.withLock { $0 }?.ptzCommands }
    func ptzPanTilt(pan: Float, tilt: Float) { ptz?.panTilt(pan: pan, tilt: tilt) }
    func ptzZoom(speed: Float) { ptz?.zoom(speed: speed) }
    func ptzFocus(_ value: Float) { ptz?.focus(value) }
    func ptzAutoFocus() { ptz?.autoFocus() }
    func ptzStore(preset: Int) { ptz?.store(preset: preset) }
    func ptzRecall(preset: Int, speed: Float) { ptz?.recall(preset: preset, speed: speed) }
    func ptzWhiteBalance(mode: Int, red: Float, blue: Float) { ptz?.whiteBalance(mode: mode, red: red, blue: blue) }
    func ptzExposure(auto: Bool, level: Float) { ptz?.exposure(auto: auto, level: level) }

    func crashForTesting() {
        Log.event("NDIHelper", "Exiting on request (fault injection)")
        exit(70)
    }

    /// Lantern went away: release the receiver.
    func connectionEnded() {
        endLiveActivity()
        let old = source.withLock { s -> NDISource? in
            let o = s
            s = nil
            return o
        }
        Task { await old?.stop() }
    }
}

/// Sends frames to Lantern as shared IOSurfaces.
struct Forwarder: Sendable {
    let client: UnsafeSendable<any NDIHelperClient>?
    func forward(_ frame: VideoFrame) {
        guard let client = client?.value,
              let ref = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() else { return }
        let surface = unsafeBitCast(ref, to: IOSurface.self)
        client.frame(surface, layout: frame.layout == .uyvyPacked ? 1 : 0,
                     width: frame.width, height: frame.height, sequence: frame.sequence)
    }
}

#if DEBUG
/// Debug builds: a moving test pattern under the source name below, so the
/// helper (frames over IOSurface, crash and relaunch) can be tested with no
/// camera or NDI runtime. `Lantern --camera-helper-test` drives it.
final class TestPattern: @unchecked Sendable {
    static let sourceName = "Lantern Test Pattern"
    private let send: @Sendable (VideoFrame) -> Void
    private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "testpattern", qos: .userInteractive))
    private let pool = PixelBufferPool(width: 1920, height: 1080, maxBuffers: 14)
    private var recent: [CVPixelBuffer] = []
    private var sequence: UInt64 = 0

    init(send: @escaping @Sendable (VideoFrame) -> Void) { self.send = send }

    func start() {
        timer.schedule(deadline: .now(), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
    }

    func stop() { timer.cancel() }

    private func tick() {
        guard let pb = pool.make() else { return }
        sequence += 1
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let stride = CVPixelBufferGetBytesPerRow(pb)
            // Grey background; the first pixel's blue byte carries the frame
            // number so the receiver can check it's reading shared memory.
            memset(base, 0x40, stride * 1080)
            let bar = Int(sequence % 96) * 20
            for y in 0..<1080 { memset(base + y * stride + bar * 4, 0xFF, 80) }
            base.storeBytes(of: UInt8(truncatingIfNeeded: sequence), as: UInt8.self)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        if recent.count == 8 { recent.removeFirst() }
        recent.append(pb)
        send(VideoFrame(pixelBuffer: pb, layout: .bgra, width: 1920, height: 1080, sequence: sequence))
    }
}
#endif

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NDIHelper.serviceInterface()
        connection.remoteObjectInterface = NDIHelper.clientInterface()
        let service = CameraService(client: connection.remoteObjectProxy as? any NDIHelperClient)
        connection.exportedObject = service
        connection.invalidationHandler = { service.connectionEnded() }
        connection.interruptionHandler = { service.connectionEnded() }
        connection.resume()
        return true
    }
}

let delegate = ListenerDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()

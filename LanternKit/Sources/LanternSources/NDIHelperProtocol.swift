import Foundation
import IOSurface

/// The camera helper (plan §7.4): an XPC service inside Lantern.app that
/// owns the NDI library, so a crash in that C code only kills the helper.
/// Lantern holds the last frame and the supervisor relaunches it.
public enum NDIHelper {
    public static let serviceName = "nz.co.cityonahill.Lantern.NDIHelper"
    /// Two identical copies of the helper. launchd won't relaunch a service
    /// within 10 s of its last launch, so after a crash Lantern switches to
    /// the other copy, which can start straight away.
    public static let serviceNames = [serviceName, "nz.co.cityonahill.Lantern.NDIHelperB"]

    public static func serviceInterface() -> NSXPCInterface { NSXPCInterface(with: (any NDIHelperService).self) }
    public static func clientInterface() -> NSXPCInterface { NSXPCInterface(with: (any NDIHelperClient).self) }

    /// Health states sent from the helper.
    public enum State: Int, Sendable {
        case running = 0, degraded = 1, failed = 2
    }
}

/// Lantern → helper.
@objc public protocol NDIHelperService {
    /// Connect to `sourceName`. Replies nil on success or a plain-language error.
    func start(sourceName: String, extraIPs: String, reply: @escaping @Sendable (String?) -> Void)
    func stop(reply: @escaping @Sendable () -> Void)
    /// Left unanswered while the camera runs. An XPC service only runs at
    /// its caller's priority while it has a request in hand; without this
    /// macOS treats the helper as background work and frames drop to a few
    /// per second. The helper replies when the camera stops.
    func holdPriority(reply: @escaping @Sendable () -> Void)
    /// Source names, one per line, or an error.
    func discover(extraIPs: String, seconds: Double, reply: @escaping @Sendable (String, String?) -> Void)
    func ptzPanTilt(pan: Float, tilt: Float)
    func ptzZoom(speed: Float)
    func ptzFocus(_ value: Float)
    func ptzAutoFocus()
    func ptzStore(preset: Int)
    func ptzRecall(preset: Int, speed: Float)
    func ptzWhiteBalance(mode: Int, red: Float, blue: Float)
    func ptzExposure(auto: Bool, level: Float)
    /// Fault injection (plan §7.7): the helper exits immediately.
    func crashForTesting()
}

/// Helper → Lantern.
@objc public protocol NDIHelperClient {
    /// A camera frame in a shared IOSurface. `layout` 0 = BGRA, 1 = packed UYVY.
    func frame(_ surface: IOSurface, layout: Int, width: Int, height: Int, sequence: UInt64)
    func health(state: Int, message: String?, detail: String?)
}

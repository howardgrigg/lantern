import CNDI
import Darwin
import Foundation
import LanternCore
import Synchronization

public enum NDIError: Error, LocalizedError, Equatable {
    case runtimeNotFound([String])
    case missingSymbol(String)
    case initializeFailed
    case findCreateFailed
    case receiverCreateFailed(String)
    case sourceNotFound(String)
    case noSourceConfigured
    case helper(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeNotFound: "The NDI runtime isn't installed. Install NDI Tools from ndi.video."
        case .missingSymbol(let s): "The NDI runtime is missing \(s). Update NDI Tools."
        case .initializeFailed: "NDI couldn't start on this Mac."
        case .findCreateFailed: "NDI discovery couldn't start."
        case .receiverCreateFailed(let name): "Couldn't connect to \(name)."
        case .sourceNotFound(let name): "\(name) isn't on the network."
        case .noSourceConfigured: "No camera chosen. Pick one in Settings › Camera."
        case .helper(let why): why
        }
    }
}

/// The NDI library, loaded at run time. Each function is looked up by its
/// exported name and checked, so a missing or mismatched runtime becomes a
/// typed error instead of a crash (plan §7.1).
public final class NDIRuntime: Sendable {
    let initialize: LNDI_initialize_fn
    let version: LNDI_version_fn?
    let findCreate: LNDI_find_create_v2_fn
    let findDestroy: LNDI_find_destroy_fn
    let findGetCurrentSources: LNDI_find_get_current_sources_fn
    let findWaitForSources: LNDI_find_wait_for_sources_fn
    let recvCreate: LNDI_recv_create_v3_fn
    let recvDestroy: LNDI_recv_destroy_fn
    let recvCapture: LNDI_recv_capture_v3_fn
    let recvFreeVideo: LNDI_recv_free_video_v2_fn
    let ptzIsSupported: LNDI_recv_ptz_is_supported_fn?
    let ptzPanTiltSpeed: LNDI_recv_ptz_pan_tilt_speed_fn?
    let ptzZoomSpeed: LNDI_recv_ptz_zoom_speed_fn?
    let ptzFocus: LNDI_recv_ptz_focus_fn?
    let ptzAutoFocus: LNDI_recv_ptz_auto_focus_fn?
    let ptzStorePreset: LNDI_recv_ptz_store_preset_fn?
    let ptzRecallPreset: LNDI_recv_ptz_recall_preset_fn?
    let ptzWhiteBalanceAuto: LNDI_recv_ptz_simple_fn?
    let ptzWhiteBalanceIndoor: LNDI_recv_ptz_simple_fn?
    let ptzWhiteBalanceOutdoor: LNDI_recv_ptz_simple_fn?
    let ptzWhiteBalanceOneShot: LNDI_recv_ptz_simple_fn?
    let ptzWhiteBalanceManual: LNDI_recv_ptz_white_balance_manual_fn?
    let ptzExposureAuto: LNDI_recv_ptz_simple_fn?
    let ptzExposureManual: LNDI_recv_ptz_exposure_manual_fn?
    public let path: String

    /// Where NDI Tools and the SDK put the library on macOS.
    public static var searchPaths: [String] {
        var paths: [String] = []
        for key in ["NDI_RUNTIME_DIR_V6", "NDI_RUNTIME_DIR_V5"] {
            if let dir = ProcessInfo.processInfo.environment[key] { paths.append(dir + "/libndi.dylib") }
        }
        paths += [
            Bundle.main.privateFrameworksPath.map { $0 + "/libndi.dylib" },
            // In the camera helper, Bundle.main is the .xpc inside the app.
            Bundle.main.bundleURL.pathExtension == "xpc"
                ? Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Frameworks/libndi.dylib").path
                : nil,
            "/usr/local/lib/libndi.dylib",
            "/opt/homebrew/lib/libndi.dylib",
            "/Library/NDI SDK for Apple/lib/macOS/libndi_advanced.dylib",
            "/Library/NDI SDK for Apple/lib/macOS/libndi.dylib",
            "/Library/NDI Advanced SDK for Apple/lib/macOS/libndi_advanced.dylib",
            "/Applications/NDI Video Monitor.app/Contents/Frameworks/libndi_advanced.dylib",
        ].compactMap { $0 }
        return paths
    }

    private static let shared = Mutex<Result<NDIRuntime, NDIError>?>(nil)

    /// Loads once per process; later calls return the same result.
    public static func load() throws(NDIError) -> NDIRuntime {
        let result = shared.withLock { cached -> Result<NDIRuntime, NDIError> in
            if let cached { return cached }
            let r = Result { () throws(NDIError) -> NDIRuntime in try NDIRuntime(paths: searchPaths) }
            cached = r
            return r
        }
        return try result.get()
    }

    private init(paths: [String]) throws(NDIError) {
        var handle: UnsafeMutableRawPointer?
        var found = ""
        for p in paths where FileManager.default.fileExists(atPath: p) {
            if let h = dlopen(p, RTLD_NOW | RTLD_LOCAL) {
                handle = h
                found = p
                break
            }
        }
        guard let handle else { throw .runtimeNotFound(paths) }
        path = found

        let h = handle
        func sym<T>(_ name: String, as: T.Type) throws(NDIError) -> T {
            guard let p = dlsym(h, name) else { throw .missingSymbol(name) }
            return unsafeBitCast(p, to: T.self)
        }
        func optionalSym<T>(_ name: String, as: T.Type) -> T? {
            dlsym(h, name).map { unsafeBitCast($0, to: T.self) }
        }

        initialize = try sym("NDIlib_initialize", as: LNDI_initialize_fn.self)
        version = optionalSym("NDIlib_version", as: LNDI_version_fn.self)
        findCreate = try sym("NDIlib_find_create_v2", as: LNDI_find_create_v2_fn.self)
        findDestroy = try sym("NDIlib_find_destroy", as: LNDI_find_destroy_fn.self)
        findGetCurrentSources = try sym("NDIlib_find_get_current_sources", as: LNDI_find_get_current_sources_fn.self)
        findWaitForSources = try sym("NDIlib_find_wait_for_sources", as: LNDI_find_wait_for_sources_fn.self)
        recvCreate = try sym("NDIlib_recv_create_v3", as: LNDI_recv_create_v3_fn.self)
        recvDestroy = try sym("NDIlib_recv_destroy", as: LNDI_recv_destroy_fn.self)
        recvCapture = try sym("NDIlib_recv_capture_v3", as: LNDI_recv_capture_v3_fn.self)
        recvFreeVideo = try sym("NDIlib_recv_free_video_v2", as: LNDI_recv_free_video_v2_fn.self)
        ptzIsSupported = optionalSym("NDIlib_recv_ptz_is_supported", as: LNDI_recv_ptz_is_supported_fn.self)
        ptzPanTiltSpeed = optionalSym("NDIlib_recv_ptz_pan_tilt_speed", as: LNDI_recv_ptz_pan_tilt_speed_fn.self)
        ptzZoomSpeed = optionalSym("NDIlib_recv_ptz_zoom_speed", as: LNDI_recv_ptz_zoom_speed_fn.self)
        ptzFocus = optionalSym("NDIlib_recv_ptz_focus", as: LNDI_recv_ptz_focus_fn.self)
        ptzAutoFocus = optionalSym("NDIlib_recv_ptz_auto_focus", as: LNDI_recv_ptz_auto_focus_fn.self)
        ptzStorePreset = optionalSym("NDIlib_recv_ptz_store_preset", as: LNDI_recv_ptz_store_preset_fn.self)
        ptzRecallPreset = optionalSym("NDIlib_recv_ptz_recall_preset", as: LNDI_recv_ptz_recall_preset_fn.self)
        ptzWhiteBalanceAuto = optionalSym("NDIlib_recv_ptz_white_balance_auto", as: LNDI_recv_ptz_simple_fn.self)
        ptzWhiteBalanceIndoor = optionalSym("NDIlib_recv_ptz_white_balance_indoor", as: LNDI_recv_ptz_simple_fn.self)
        ptzWhiteBalanceOutdoor = optionalSym("NDIlib_recv_ptz_white_balance_outdoor", as: LNDI_recv_ptz_simple_fn.self)
        ptzWhiteBalanceOneShot = optionalSym("NDIlib_recv_ptz_white_balance_oneshot", as: LNDI_recv_ptz_simple_fn.self)
        ptzWhiteBalanceManual = optionalSym("NDIlib_recv_ptz_white_balance_manual", as: LNDI_recv_ptz_white_balance_manual_fn.self)
        ptzExposureAuto = optionalSym("NDIlib_recv_ptz_exposure_auto", as: LNDI_recv_ptz_simple_fn.self)
        ptzExposureManual = optionalSym("NDIlib_recv_ptz_exposure_manual", as: LNDI_recv_ptz_exposure_manual_fn.self)

        guard initialize() else { throw .initializeFailed }
    }

    public var versionString: String {
        guard let version, let c = version() else { return "unknown" }
        return String(cString: c)
    }
}

/// Finds NDI sources on the network.
public final class NDIFinder: @unchecked Sendable {
    private let runtime: NDIRuntime
    private let instance: LNDI_find_instance_t
    private let lock = NSLock()

    public init(extraIPs: String = "") throws(NDIError) {
        let rt = try NDIRuntime.load()
        runtime = rt
        let created: LNDI_find_instance_t? = extraIPs.withCString { ips in
            var settings = LNDI_find_create_t(show_local_sources: true, p_groups: nil,
                                              p_extra_ips: extraIPs.isEmpty ? nil : ips)
            return rt.findCreate(&settings)
        }
        guard let created else { throw .findCreateFailed }
        instance = created
    }

    deinit { runtime.findDestroy(instance) }

    /// The names of sources seen so far, waiting up to `timeoutMs` for changes.
    public func sources(waitMs: UInt32 = 0) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if waitMs > 0 { _ = runtime.findWaitForSources(instance, waitMs) }
        var count: UInt32 = 0
        guard let list = runtime.findGetCurrentSources(instance, &count) else { return [] }
        return (0..<Int(count)).compactMap { i in list[i].p_ndi_name.map { String(cString: $0) } }
    }

    /// Discover for a few seconds and return what was found. Runs off the
    /// caller's actor.
    public static func discover(extraIPs: String = "", seconds: Double = 3) async throws -> [String] {
        try await Task.detached(priority: .utility) {
            let finder = try NDIFinder(extraIPs: extraIPs)
            let deadline = Date.now.addingTimeInterval(seconds)
            var names: [String] = []
            while Date.now < deadline {
                names = finder.sources(waitMs: 500)
            }
            return names.sorted()
        }.value
    }
}

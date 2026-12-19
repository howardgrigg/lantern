import Foundation
import LanternCore
import LanternSources
import Network
import Synchronization

/// How commands reach the camera.
public protocol PTZTransport: Sendable {
    /// −1…1 each; positive pans right / tilts up.
    func move(pan: Double, tilt: Double)
    /// −1…1; positive zooms in.
    func zoom(_ speed: Double)
    /// Stop pan/tilt and zoom. Returns when sent; `confirmStop` re-sends.
    func stop()
    func recall(preset: Int, speed: Double)
    func store(preset: Int)
    func autoFocus()
    /// Camera picture: auto exposure, or a fixed level 0…1.
    func exposure(auto: Bool, level: Double)
    func whiteBalance(_ mode: CameraWhiteBalanceMode, red: Double, blue: Double)
    /// Continuous autofocus on, or focus fixed at `position` (0 infinity … 1 close).
    func focus(auto: Bool, position: Double)
    /// True if a stop sent at `since` (uptime ns) has been acknowledged.
    /// Transports without acknowledgements return false, so stops are always
    /// repeated a couple of times.
    func stopAcknowledged(since: UInt64) -> Bool
}

public struct NDIPTZ: PTZTransport {
    let ndi: any NDIPTZCommands
    public init(source: any NDICamera) { ndi = source.ptzCommands }
    // NDI's pan sign is the opposite of ours (positive = left).
    public func move(pan: Double, tilt: Double) { ndi.panTilt(pan: Float(-pan), tilt: Float(tilt)) }
    public func zoom(_ speed: Double) { ndi.zoom(speed: Float(speed)) }
    public func stop() {
        ndi.panTilt(pan: 0, tilt: 0)
        ndi.zoom(speed: 0)
    }
    public func recall(preset: Int, speed: Double) { ndi.recall(preset: preset, speed: Float(speed)) }
    public func store(preset: Int) { ndi.store(preset: preset) }
    public func autoFocus() { ndi.autoFocus() }
    public func exposure(auto: Bool, level: Double) { ndi.exposure(auto: auto, level: Float(level)) }
    public func whiteBalance(_ mode: CameraWhiteBalanceMode, red: Double, blue: Double) {
        ndi.whiteBalance(mode: mode.rawValue, red: Float(red), blue: Float(blue))
    }
    public func focus(auto: Bool, position: Double) {
        if auto { ndi.autoFocus() } else { ndi.focus(Float(position)) }
    }
    public func stopAcknowledged(since: UInt64) -> Bool { false }
}

public struct VISCAPTZ: PTZTransport {
    let client: VISCAClient
    public init(client: VISCAClient) { self.client = client }
    public func move(pan: Double, tilt: Double) { client.send(VISCA.panTilt(pan: pan, tilt: tilt)) }
    public func zoom(_ speed: Double) { client.send(VISCA.zoom(speed)) }
    public func stop() {
        client.send(VISCA.stop)
        client.send(VISCA.zoomStop)
    }
    public func recall(preset: Int, speed: Double) {
        client.send(VISCA.presetSpeed(speed))
        client.send(VISCA.recallPreset(preset))
    }
    public func store(preset: Int) { client.send(VISCA.storePreset(preset)) }
    public func autoFocus() { client.send(VISCA.onePushFocus) }
    public func exposure(auto: Bool, level: Double) {
        if auto {
            client.send(VISCA.exposureAuto)
        } else {
            client.send(VISCA.exposureBright)
            client.send(VISCA.brightness(level))
        }
    }
    public func whiteBalance(_ mode: CameraWhiteBalanceMode, red: Double, blue: Double) {
        client.send(VISCA.whiteBalanceMode(mode))
        switch mode {
        case .oneShot: client.send(VISCA.whiteBalanceTrigger)
        case .manual:
            client.send(VISCA.redGain(red))
            client.send(VISCA.blueGain(blue))
        default: break
        }
    }
    public func focus(auto: Bool, position: Double) {
        if auto {
            client.send(VISCA.autoFocus)
        } else {
            client.send(VISCA.manualFocus)
            client.send(VISCA.focusPosition(position))
        }
    }
    public func stopAcknowledged(since: UInt64) -> Bool { client.lastAcknowledged > since }
}

/// Every PTZ command goes through here (plan §4.7 Safety): on-air speed cap,
/// a speed curve with eased starts and stops, rate limiting, explicit stops
/// that are re-sent until acknowledged, and the "Adjusted" state.
public actor PTZControl: SupervisedComponent {
    public nonisolated let id: ComponentID = .ptz
    public nonisolated let displayName = "Camera control"

    public struct Status: Sendable, Equatable {
        public var connected = false
        public var activePreset: String?
        /// Moved by hand since the last preset recall.
        public var adjusted = false
        public var onAir = false
        public var method = ""
        public init() {}
    }

    public struct Config: Sendable, Equatable {
        public var method: PTZMethod
        public var host: String
        public var port: Int
        public var presets: [CameraPreset]
        public var recallSpeed: Double
        public var onAirMaxSpeed: Double
        public var image = CameraImageSettings()
        public init(method: PTZMethod, host: String, port: Int, presets: [CameraPreset], recallSpeed: Double, onAirMaxSpeed: Double) {
            self.method = method
            self.host = host
            self.port = port
            self.presets = presets
            self.recallSpeed = recallSpeed
            self.onAirMaxSpeed = onAirMaxSpeed
        }

        public init(_ s: CameraSettings) {
            self.init(method: s.ptzMethod, host: s.ipAddress, port: s.viscaPort, presets: s.presets,
                      recallSpeed: s.recallSpeed, onAirMaxSpeed: s.onAirMaxSpeed)
            image = s.image
        }
    }

    private var config: Config
    private let ndiSource: (any NDICamera)?
    private var transport: (any PTZTransport)?
    private var visca: VISCAClient?
    private var reporter: HealthReporter = .none
    public private(set) var status = Status()
    private var statusContinuations: [UUID: AsyncStream<Status>.Continuation] = [:]

    // Joystick state.
    private var target = SIMD3<Double>(0, 0, 0)    // pan, tilt, zoom wanted
    private var current = SIMD3<Double>(0, 0, 0)   // what we last sent
    private var loop: Task<Void, Never>?
    private var lastSend: ContinuousClock.Instant = .now
    private var stopSent = true

    /// Ticks per second of the easing loop; also the command rate cap.
    static let rate = 20.0
    /// Largest change in speed per tick (eases starts and stops).
    static let maxStep = 0.12

    public init(config: Config, ndiSource: (any NDICamera)?) {
        self.config = config
        self.ndiSource = ndiSource
    }

    public func update(config new: Config) {
        let reconnect = new.method != config.method || new.host != config.host || new.port != config.port
        let old = config.image
        config = new
        if reconnect, transport != nil {
            disconnect()
            try? connect()
        } else if old != new.image {
            applyImage(changedFrom: old)
        }
    }

    // MARK: Picture

    /// Sends the camera's picture settings: everything on connect, or just
    /// what changed.
    private func applyImage(changedFrom old: CameraImageSettings? = nil) {
        guard let transport else { return }
        let i = config.image
        if old == nil || old?.manualExposure != i.manualExposure || old?.exposureLevel != i.exposureLevel {
            transport.exposure(auto: !i.manualExposure, level: i.exposureLevel)
        }
        if old == nil || old?.whiteBalance != i.whiteBalance || old?.red != i.red || old?.blue != i.blue {
            // One-shot is an action, not a state: only when it's newly chosen.
            if i.whiteBalance != .oneShot || old?.whiteBalance != .oneShot {
                transport.whiteBalance(i.whiteBalance, red: i.red, blue: i.blue)
            }
        }
        if old == nil || old?.focusLocked != i.focusLocked || old?.focus != i.focus {
            transport.focus(auto: !i.focusLocked, position: lockedFocus)
        }
    }

    /// The focus to hold: the active preset's own, else the general one.
    private var lockedFocus: Double {
        status.activePreset.flatMap { id in config.presets.first { $0.id == id }?.focus } ?? config.image.focus
    }

    /// Runtime exposure (Lantern's face exposure steering), without saving.
    public func setExposureLevel(_ level: Double) {
        config.image.manualExposure = true
        config.image.exposureLevel = min(1, max(0, level))
        transport?.exposure(auto: false, level: config.image.exposureLevel)
    }

    /// Runtime white balance (the white-sheet calibration), without saving.
    public func setWhiteBalance(red: Double, blue: Double) {
        config.image.whiteBalance = .manual
        config.image.red = min(1, max(0, red))
        config.image.blue = min(1, max(0, blue))
        transport?.whiteBalance(.manual, red: config.image.red, blue: config.image.blue)
    }

    /// Runtime manual focus (the focus sweep), without saving.
    public func setFocus(_ position: Double) {
        config.image.focusLocked = true
        transport?.focus(auto: false, position: min(1, max(0, position)))
    }

    public func updates() -> AsyncStream<Status> {
        let (stream, cont) = AsyncStream<Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let key = UUID()
        statusContinuations[key] = cont
        cont.yield(status)
        cont.onTermination = { [weak self] _ in Task { await self?.drop(key) } }
        return stream
    }

    private func drop(_ key: UUID) { statusContinuations[key] = nil }

    private func publish() {
        for c in statusContinuations.values { c.yield(status) }
    }

    // MARK: Supervised

    public func start(reporter: HealthReporter) async throws {
        self.reporter = reporter
        try connect()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Int(1000 / Self.rate)))
                await self?.tick()
            }
        }
    }

    public func stop() async {
        loop?.cancel()
        loop = nil
        transport?.stop()
        disconnect()
    }

    private func connect() throws {
        switch config.method {
        case .ndi:
            guard let ndiSource else { throw NDIError.noSourceConfigured }
            transport = NDIPTZ(source: ndiSource)
            status.connected = ndiSource.signal == .live || ndiSource.signal == .holding
            status.method = "NDI"
            reporter.running(detail: "NDI PTZ")
        case .viscaUDP, .viscaTCP:
            guard FieldValidation.isValidIPv4(config.host) else { throw PTZError.noAddress }
            let client = VISCAClient(host: config.host, port: config.port, mode: config.method == .viscaUDP ? .udp : .tcp)
            let reporter = self.reporter
            let label = "VISCA \(config.host):\(config.port)"
            client.start { [weak self] state in
                switch state {
                case .ready: reporter.running(detail: label)
                case .failed(let e): reporter.failed("Camera control: \(e.localizedDescription)")
                case .waiting(let e): reporter.degraded("Camera control waiting: \(e.localizedDescription)")
                default: break
                }
                Task { await self?.setConnected(state == .ready) }
            }
            visca = client
            transport = VISCAPTZ(client: client)
            status.method = config.method == .viscaUDP ? "VISCA UDP" : "VISCA TCP"
        }
        applyImage()
        publish()
    }

    private func setConnected(_ c: Bool) {
        status.connected = c
        publish()
    }

    private func disconnect() {
        visca?.cancel()
        visca = nil
        transport = nil
        status.connected = false
        publish()
    }

    // MARK: Control

    public func setOnAir(_ onAir: Bool) {
        guard status.onAir != onAir else { return }
        status.onAir = onAir
        publish()
    }

    /// Joystick position, −1…1 per axis (x right, y up). Call as often as the
    /// UI likes; the loop applies the curve, cap and easing.
    public func joystick(x: Double, y: Double) {
        target.x = x
        target.y = y
        if abs(x) > 0.02 || abs(y) > 0.02 { markAdjusted() }
    }

    /// Zoom rocker, −1…1.
    public func zoom(_ speed: Double) {
        target.z = speed
        if abs(speed) > 0.02 { markAdjusted() }
    }

    /// Joystick or controller released: stop now, explicitly, and make sure.
    public func release() {
        target = .zero
        current = .zero
        sendStop()
    }

    /// A small fixed move (nudge buttons, arrow keys). Shift → bigger.
    public func nudge(dx: Double, dy: Double, big: Bool) async {
        markAdjusted()
        let speed = big ? 0.6 : 0.3
        let ms = big ? 400 : 150
        let cap = speedCap
        transport?.move(pan: dx * min(speed, cap), tilt: dy * min(speed, cap))
        try? await Task.sleep(for: .milliseconds(ms))
        sendStop()
    }

    public func recall(presetID: String) {
        guard let p = config.presets.first(where: { $0.id == presetID }) else { return }
        transport?.recall(preset: p.number, speed: config.recallSpeed)
        status.activePreset = presetID
        status.adjusted = false
        publish()
        Log.event("PTZ", "Recall \(p.name) (#\(p.number))")
        if config.image.focusLocked {
            // Once the move has (about) finished, put this shot's focus back:
            // cameras differ on whether a preset restores focus.
            let position = lockedFocus
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                await self?.refocus(presetID: presetID, position: position)
            }
        }
    }

    public func store(presetID: String) {
        guard let p = config.presets.first(where: { $0.id == presetID }) else { return }
        transport?.store(preset: p.number)
        status.activePreset = presetID
        status.adjusted = false
        publish()
        Log.event("PTZ", "Stored \(p.name) (#\(p.number))")
    }

    private func refocus(presetID: String, position: Double) {
        guard status.activePreset == presetID, config.image.focusLocked else { return }
        transport?.focus(auto: false, position: position)
    }

    /// Back to the preset we were on before a manual adjustment.
    public func returnToPreset() {
        if let p = status.activePreset { recall(presetID: p) }
    }

    /// Re-save the current position as the active preset (bumped tripod fix).
    public func updateActivePresetFromCurrent() {
        if let p = status.activePreset { store(presetID: p) }
    }

    public func autoFocus() { transport?.autoFocus() }

    /// Scene change (plan §4.7): recall only if the preset differs, so a live
    /// adjustment isn't undone, unless that rule is turned off.
    public func sceneWantsPreset(_ presetID: String?, keepAdjustmentOnSamePreset: Bool) {
        guard let presetID else { return }
        if keepAdjustmentOnSamePreset, presetID == status.activePreset { return }
        recall(presetID: presetID)
    }

    // MARK: Loop

    var speedCap: Double { status.onAir ? config.onAirMaxSpeed : 1 }

    /// Fine control near the centre: speed grows with the square of the stick.
    static func curve(_ v: Double) -> Double { v * abs(v) }

    private func tick() {
        guard let transport else { return }
        let cap = speedCap
        let wanted = SIMD3(Self.curve(target.x) * cap, Self.curve(target.y) * cap, target.z * max(cap, 0.3))
        var next = current
        for i in 0..<3 {
            let d = wanted[i] - current[i]
            next[i] = current[i] + min(max(d, -Self.maxStep), Self.maxStep)
            if abs(next[i]) < 0.01 && wanted[i] == 0 { next[i] = 0 }
        }
        let changed = abs(next.x - current.x) > 0.01 || abs(next.y - current.y) > 0.01 || abs(next.z - current.z) > 0.01
        current = next
        let moving = next.x != 0 || next.y != 0 || next.z != 0
        if moving {
            // Re-send periodically too, in case a packet went missing.
            if changed || ContinuousClock.now - lastSend > .milliseconds(500) {
                transport.move(pan: next.x, tilt: next.y)
                transport.zoom(next.z)
                lastSend = .now
                stopSent = false
            }
        } else if !stopSent {
            sendStop()
        }
    }

    private func sendStop() {
        guard let transport else { return }
        transport.stop()
        stopSent = true
        lastSend = .now
        let sentAt = DispatchTime.now().uptimeNanoseconds
        // Watchdog: re-send the stop if it wasn't acknowledged.
        Task { [weak self] in
            for delay in [150, 400] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self else { return }
                if await self.stopIsConfirmed(since: sentAt) { return }
                await self.resendStop()
            }
        }
    }

    private func stopIsConfirmed(since: UInt64) -> Bool {
        // A newer move supersedes the stop.
        if current != .zero { return true }
        return transport?.stopAcknowledged(since: since) ?? true
    }

    private func resendStop() {
        guard current == .zero else { return }
        transport?.stop()
    }

    private func markAdjusted() {
        guard !status.adjusted else { return }
        status.adjusted = true
        publish()
    }
}

public enum PTZError: Error, LocalizedError {
    case noAddress
    public var errorDescription: String? {
        switch self {
        case .noAddress: "Enter the camera's IP address in Settings › Camera."
        }
    }
}

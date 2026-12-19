import Foundation
import LanternCore
import Network
import Synchronization

/// VISCA command bytes for camera address 1. Pure functions, so they're
/// tested byte for byte.
public enum VISCA {
    public static let maxPanSpeed = 0x18
    public static let maxTiltSpeed = 0x14

    /// pan, tilt: −1…1 (positive = right / up). Zero on both axes stops.
    public static func panTilt(pan: Double, tilt: Double) -> [UInt8] {
        let ps = speed(abs(pan), max: maxPanSpeed), ts = speed(abs(tilt), max: maxTiltSpeed)
        let pd: UInt8 = pan > 0.001 ? 0x02 : pan < -0.001 ? 0x01 : 0x03
        let td: UInt8 = tilt > 0.001 ? 0x01 : tilt < -0.001 ? 0x02 : 0x03
        return [0x81, 0x01, 0x06, 0x01, UInt8(max(1, ps)), UInt8(max(1, ts)), pd, td, 0xFF]
    }

    public static let stop: [UInt8] = [0x81, 0x01, 0x06, 0x01, 0x01, 0x01, 0x03, 0x03, 0xFF]

    /// speed −1…1 (positive = tele / zoom in). Zero stops.
    public static func zoom(_ speed: Double) -> [UInt8] {
        let s = UInt8(min(7, max(0, Int((abs(speed) * 7).rounded()))))
        if abs(speed) < 0.001 { return [0x81, 0x01, 0x04, 0x07, 0x00, 0xFF] }
        return [0x81, 0x01, 0x04, 0x07, (speed > 0 ? 0x20 : 0x30) | s, 0xFF]
    }

    public static let zoomStop: [UInt8] = [0x81, 0x01, 0x04, 0x07, 0x00, 0xFF]
    public static let autoFocus: [UInt8] = [0x81, 0x01, 0x04, 0x38, 0x02, 0xFF]
    public static let manualFocus: [UInt8] = [0x81, 0x01, 0x04, 0x38, 0x03, 0xFF]
    public static let focusStop: [UInt8] = [0x81, 0x01, 0x04, 0x08, 0x00, 0xFF]
    public static func focus(near: Bool) -> [UInt8] { [0x81, 0x01, 0x04, 0x08, near ? 0x03 : 0x02, 0xFF] }
    /// One-push autofocus, for "focus now" without leaving AF on.
    public static let onePushFocus: [UInt8] = [0x81, 0x01, 0x04, 0x18, 0x01, 0xFF]

    public static func storePreset(_ n: Int) -> [UInt8] { [0x81, 0x01, 0x04, 0x3F, 0x01, UInt8(clamping: n), 0xFF] }
    public static func recallPreset(_ n: Int) -> [UInt8] { [0x81, 0x01, 0x04, 0x3F, 0x02, UInt8(clamping: n), 0xFF] }

    /// Preset recall speed (1…0x18). Not standard Sony VISCA: this is the
    /// PTZOptics/AVKANS extension. Cameras that don't know it reply with a
    /// syntax error, which is harmless.
    public static func presetSpeed(_ speed: Double) -> [UInt8] {
        [0x81, 0x01, 0x06, 0x01, UInt8(max(1, Self.speed(speed, max: 0x18))), 0xFF]
    }

    // MARK: Picture (standard Sony VISCA; value ranges vary a little by
    // camera, so these use the common ones and clamp).

    /// Four-nibble value, as `0p 0q 0r 0s`.
    static func nibbles4(_ v: Int) -> [UInt8] {
        let x = UInt16(clamping: v)
        return [UInt8((x >> 12) & 0xF), UInt8((x >> 8) & 0xF), UInt8((x >> 4) & 0xF), UInt8(x & 0xF)]
    }
    /// Two-nibble value as `00 00 0p 0q`.
    static func nibbles2(_ v: Int) -> [UInt8] {
        let x = UInt8(clamping: v)
        return [0x00, 0x00, (x >> 4) & 0xF, x & 0xF]
    }

    public static let exposureAuto: [UInt8] = [0x81, 0x01, 0x04, 0x39, 0x00, 0xFF]
    /// "Bright" mode: the camera holds one brightness (iris and gain
    /// together), the closest VISCA has to NDI's single exposure level.
    public static let exposureBright: [UInt8] = [0x81, 0x01, 0x04, 0x39, 0x0D, 0xFF]
    /// level 0…1 → bright position 0x00…0x1F.
    public static func brightness(_ level: Double) -> [UInt8] {
        [0x81, 0x01, 0x04, 0x4D] + nibbles2(Int((min(1, max(0, level)) * 31).rounded())) + [0xFF]
    }

    public static func whiteBalanceMode(_ mode: CameraWhiteBalanceMode) -> [UInt8] {
        let m: UInt8 = switch mode {
        case .auto: 0x00
        case .indoor: 0x01
        case .outdoor: 0x02
        case .oneShot: 0x03
        case .manual: 0x05
        }
        return [0x81, 0x01, 0x04, 0x35, m, 0xFF]
    }
    /// One-push white balance trigger (in one-push mode).
    public static let whiteBalanceTrigger: [UInt8] = [0x81, 0x01, 0x04, 0x10, 0x05, 0xFF]
    /// Manual red / blue gain, 0…1 → 0x00…0xFF.
    public static func redGain(_ v: Double) -> [UInt8] { [0x81, 0x01, 0x04, 0x43] + nibbles2(Int((min(1, max(0, v)) * 255).rounded())) + [0xFF] }
    public static func blueGain(_ v: Double) -> [UInt8] { [0x81, 0x01, 0x04, 0x44] + nibbles2(Int((min(1, max(0, v)) * 255).rounded())) + [0xFF] }

    /// Manual focus position: 0 (infinity) … 1 (close) → 0x1000…0xF000,
    /// the usual Sony range.
    public static func focusPosition(_ v: Double) -> [UInt8] {
        [0x81, 0x01, 0x04, 0x48] + nibbles4(0x1000 + Int((min(1, max(0, v)) * Double(0xE000)).rounded())) + [0xFF]
    }

    static func speed(_ v: Double, max: Int) -> Int {
        Int((min(1, Swift.max(0, v)) * Double(max)).rounded())
    }

    /// Sony VISCA-over-IP framing: type (0x0100 command), length, sequence.
    public static func ipFrame(_ payload: [UInt8], sequence: UInt32) -> [UInt8] {
        let len = UInt16(payload.count)
        return [0x01, 0x00, UInt8(len >> 8), UInt8(len & 0xFF),
                UInt8((sequence >> 24) & 0xFF), UInt8((sequence >> 16) & 0xFF), UInt8((sequence >> 8) & 0xFF), UInt8(sequence & 0xFF)]
            + payload
    }

    public enum Reply: Equatable, Sendable {
        case ack, completion, error(UInt8), unknown
    }

    /// Parses a reply, with or without the 8-byte IP header.
    public static func parseReply(_ bytes: [UInt8]) -> Reply {
        var b = bytes
        if b.count >= 8, b[0] == 0x01, b[1] == 0x11 { b.removeFirst(8) }
        guard b.count >= 3, b[0] & 0xF0 == 0x90 else { return .unknown }
        switch b[1] & 0xF0 {
        case 0x40: return .ack
        case 0x50: return .completion
        case 0x60: return .error(b[2])
        default: return .unknown
        }
    }
}

/// Sends VISCA to the camera over UDP (Sony framing) or TCP (raw). Tracks
/// acknowledgements so a stop that isn't acknowledged can be re-sent.
public final class VISCAClient: @unchecked Sendable {
    public enum Mode: Sendable { case udp, tcp }

    private let connection: NWConnection
    private let mode: Mode
    private let queue = DispatchQueue(label: "Lantern.VISCA")
    private let sequence = Atomic<UInt32>(0)
    private let lastAckNanos = Atomic<UInt64>(0)
    private let lastReplyNanos = Atomic<UInt64>(0)

    public init(host: String, port: Int, mode: Mode) {
        self.mode = mode
        let params: NWParameters = mode == .udp ? .udp : .tcp
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: UInt16(clamping: port)), using: params)
    }

    public func start(onState: @escaping @Sendable (NWConnection.State) -> Void) {
        connection.stateUpdateHandler = onState
        connection.start(queue: queue)
        receive()
    }

    public func cancel() { connection.cancel() }

    public func send(_ payload: [UInt8]) {
        let bytes: [UInt8]
        switch mode {
        case .udp:
            let seq = sequence.add(1, ordering: .relaxed).newValue
            bytes = VISCA.ipFrame(payload, sequence: seq)
        case .tcp:
            bytes = payload
        }
        connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    /// Nanosecond uptime of the most recent ACK or completion, or 0.
    public var lastAcknowledged: UInt64 { lastAckNanos.load(ordering: .relaxed) }
    public var lastReply: UInt64 { lastReplyNanos.load(ordering: .relaxed) }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let now = DispatchTime.now().uptimeNanoseconds
                self.lastReplyNanos.store(now, ordering: .relaxed)
                switch VISCA.parseReply([UInt8](data)) {
                case .ack, .completion: self.lastAckNanos.store(now, ordering: .relaxed)
                default: break
                }
            }
            if error == nil, !isComplete { self.receive() } else if self.mode == .udp, error == nil { self.receive() }
        }
    }
}

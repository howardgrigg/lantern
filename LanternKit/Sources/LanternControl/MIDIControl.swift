import CoreMIDI
import Foundation
import LanternCore
import Synchronization

public enum MIDIError: Error, LocalizedError {
    case status(String, OSStatus)
    public var errorDescription: String? {
        switch self {
        case .status(let call, let s): "MIDI \(call) failed (\(s))."
        }
    }
}

/// One incoming MIDI message that can trigger an action.
public struct MIDIEvent: Sendable, Equatable {
    public var trigger: MIDITrigger
    /// Velocity, CC value or program number.
    public var value: Int
    public var sourceName: String
    public var at: Date
}

/// Turns Universal MIDI Packet words (MIDI 1.0 channel voice, message type 2)
/// into triggers. Note-offs and note-ons with velocity 0 are ignored, so a
/// cue fires once.
public enum MIDIParser {
    public static func events(fromUMP words: [UInt32]) -> [(MIDITrigger, Int)] {
        var out: [(MIDITrigger, Int)] = []
        var i = 0
        while i < words.count {
            let w = words[i]
            let mt = Int(w >> 28)
            // Words per packet by message type (UMP spec).
            let length = switch mt {
            case 0x0, 0x1, 0x2, 0x6, 0x7: 1
            case 0x3, 0x4, 0x8, 0x9, 0xA: 2
            case 0xB, 0xC: 3
            default: 4
            }
            if mt == 0x2 {
                let status = Int((w >> 16) & 0xFF)
                let d1 = Int((w >> 8) & 0x7F), d2 = Int(w & 0x7F)
                let channel = (status & 0x0F) + 1
                switch status & 0xF0 {
                case 0x90 where d2 > 0: out.append((MIDITrigger(channel: channel, type: .note, number: d1), d2))
                case 0xB0: out.append((MIDITrigger(channel: channel, type: .controlChange, number: d1), d2))
                case 0xC0: out.append((MIDITrigger(channel: channel, type: .programChange, number: d1), d1))
                default: break
                }
            } else if mt == 0x4 {
                // MIDI 2.0 channel voice, in case a sender negotiates it.
                let status = Int((w >> 16) & 0xFF)
                let channel = (status & 0x0F) + 1
                let index = Int((w >> 8) & 0x7F)
                let next = i + 1 < words.count ? words[i + 1] : 0
                switch status & 0xF0 {
                case 0x90 where next >> 16 > 0: out.append((MIDITrigger(channel: channel, type: .note, number: index), Int(next >> 25)))
                case 0xB0: out.append((MIDITrigger(channel: channel, type: .controlChange, number: index), Int(next >> 25)))
                case 0xC0: out.append((MIDITrigger(channel: channel, type: .programChange, number: Int((next >> 24) & 0x7F)), 0))
                default: break
                }
            }
            i += length
        }
        return out
    }

    /// Finds the action mapped to a trigger. CC mappings fire only on values
    /// of 64 and above, so a fader passing through doesn't spam actions.
    public static func action(for event: MIDIEvent, in mappings: [MIDIMapping]) -> LanternAction? {
        if event.trigger.type == .controlChange, event.value < 64 { return nil }
        return mappings.first { $0.trigger == event.trigger }?.action
    }
}

/// A CoreMIDI virtual destination named "Lantern" (so Proclaim can target it
/// without the IAC driver), plus listening on chosen existing sources
/// (plan §4.7). Events arrive on `events`; the app maps them to actions and
/// handles Learn mode.
public final class MIDIControl: SupervisedComponent, @unchecked Sendable {
    public let id: ComponentID = .midi
    public let displayName = "MIDI"

    private var client = MIDIClientRef()
    private var destination = MIDIEndpointRef()
    private var inputPort = MIDIPortRef()
    private let config: Mutex<Config>
    private let continuation: AsyncStream<MIDIEvent>.Continuation
    public let events: AsyncStream<MIDIEvent>

    public struct Config: Sendable, Equatable {
        public var destinationName: String
        public var listenSources: [String]
        public init(destinationName: String = "Lantern", listenSources: [String] = []) {
            self.destinationName = destinationName
            self.listenSources = listenSources
        }
    }

    public init(config: Config) {
        self.config = Mutex(config)
        (events, continuation) = AsyncStream<MIDIEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    public func update(config new: Config) { config.withLock { $0 = new } }

    public static func sourceNames() -> [String] {
        (0..<MIDIGetNumberOfSources()).compactMap { i in
            name(of: MIDIGetSource(i))
        }
    }

    static func name(of endpoint: MIDIEndpointRef) -> String? {
        var name: Unmanaged<CFString>?
        guard MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    public func start(reporter: HealthReporter) async throws {
        let cfg = config.withLock { $0 }
        let cont = continuation
        var s = MIDIClientCreateWithBlock("Lantern" as CFString, &client) { notification in
            if notification.pointee.messageID == .msgSetupChanged {
                reporter.detail("MIDI setup changed")
            }
        }
        guard s == noErr else { throw MIDIError.status("client", s) }

        s = MIDIDestinationCreateWithProtocol(client, cfg.destinationName as CFString, ._1_0, &destination) { list, _ in
            Self.deliver(list, source: cfg.destinationName, to: cont)
        }
        guard s == noErr else { throw MIDIError.status("virtual destination", s) }

        s = MIDIInputPortCreateWithProtocol(client, "Lantern input" as CFString, ._1_0, &inputPort) { list, refCon in
            let name = refCon.map { Unmanaged<NSString>.fromOpaque($0).takeUnretainedValue() as String } ?? "MIDI"
            Self.deliver(list, source: name, to: cont)
        }
        guard s == noErr else { throw MIDIError.status("input port", s) }

        var connected: [String] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let src = MIDIGetSource(i)
            guard let name = Self.name(of: src), cfg.listenSources.contains(name) else { continue }
            // The name object lives for the process (a handful of sources).
            let ref = Unmanaged.passRetained(name as NSString).toOpaque()
            if MIDIPortConnectSource(inputPort, src, ref) == noErr { connected.append(name) }
        }
        let detail = ([cfg.destinationName + " (virtual)"] + connected).joined(separator: ", ")
        reporter.running(detail: detail)
    }

    public func stop() async {
        if destination != 0 { MIDIEndpointDispose(destination) }
        if inputPort != 0 { MIDIPortDispose(inputPort) }
        if client != 0 { MIDIClientDispose(client) }
        destination = 0
        inputPort = 0
        client = 0
    }

    private static func deliver(_ list: UnsafePointer<MIDIEventList>, source: String, to cont: AsyncStream<MIDIEvent>.Continuation) {
        var words: [UInt32] = []
        for packet in list.unsafeSequence() {
            let count = Int(packet.pointee.wordCount)
            withUnsafeBytes(of: packet.pointee.words) { raw in
                let w = raw.bindMemory(to: UInt32.self)
                words.append(contentsOf: w.prefix(count))
            }
        }
        let now = Date.now
        for (trigger, value) in MIDIParser.events(fromUMP: words) {
            cont.yield(MIDIEvent(trigger: trigger, value: value, sourceName: source, at: now))
        }
    }
}

import Foundation

/// The lifecycle every supervised component goes through (plan §7.2):
/// `idle → starting → running → degraded → failed → restarting`.
public enum ComponentState: Sendable, Equatable, CustomStringConvertible {
    case idle
    case starting
    case running
    /// Working, but not fully: e.g. the camera is holding its last frame.
    case degraded(String)
    case failed(String)
    /// Waiting to restart; `attempt` counts from 1.
    case restarting(attempt: Int, after: Duration)

    public var description: String {
        switch self {
        case .idle: "Idle"
        case .starting: "Starting"
        case .running: "Running"
        case .degraded(let why): "Degraded: \(why)"
        case .failed(let why): "Failed: \(why)"
        case .restarting(let attempt, let after):
            "Restarting (attempt \(attempt), in \(after.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow))))"
        }
    }

    public var level: HealthLevel {
        switch self {
        case .running: .green
        case .idle, .starting, .degraded, .restarting: .amber
        case .failed: .red
        }
    }

    /// Whether moving from `self` to `next` is a legal transition. Illegal
    /// transitions are logged and ignored rather than trusted.
    public func canTransition(to next: ComponentState) -> Bool {
        switch (self, next) {
        case (_, .idle): true                       // stop is always allowed
        case (.idle, .starting): true
        case (.starting, .running), (.starting, .failed), (.starting, .degraded): true
        case (.running, .degraded), (.running, .failed), (.running, .running): true
        case (.degraded, .running), (.degraded, .degraded), (.degraded, .failed): true
        case (.failed, .restarting), (.failed, .failed): true
        case (.degraded, .restarting), (.running, .restarting): true
        case (.restarting, .starting), (.restarting, .restarting), (.restarting, .failed): true
        default: false
        }
    }
}

public enum HealthLevel: Int, Sendable, Comparable, Codable {
    case green, amber, red
    public static func < (a: HealthLevel, b: HealthLevel) -> Bool { a.rawValue < b.rawValue }
}

/// Identifies a supervised component. Stable strings so they can appear in logs
/// and session reports.
public struct ComponentID: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }
    public var description: String { rawValue }

    public static let camera: ComponentID = "camera"
    public static let slides: ComponentID = "slides"
    public static let deskAudio: ComponentID = "deskAudio"
    public static let foyerAudio: ComponentID = "foyerAudio"
    public static let playlist: ComponentID = "playlist"
    public static let stream: ComponentID = "stream"
    public static let recording: ComponentID = "recording"
    public static let midi: ComponentID = "midi"
    public static let ptz: ComponentID = "ptz"
    public static let lampstand: ComponentID = "lampstand"
    public static let youtube: ComponentID = "youtube"
    public static let compositor: ComponentID = "compositor"
}

public struct ComponentHealth: Sendable, Equatable, Identifiable {
    public var id: ComponentID
    public var name: String
    public var state: ComponentState
    public var since: Date
    /// Extra one-line detail for the status bar, e.g. "1080p25 · 4 ms".
    public var detail: String?

    public init(id: ComponentID, name: String, state: ComponentState = .idle, since: Date = .now, detail: String? = nil) {
        self.id = id
        self.name = name
        self.state = state
        self.since = since
        self.detail = detail
    }
}

/// A snapshot of every component, published to the UI.
public struct HealthSnapshot: Sendable, Equatable {
    public var components: [ComponentHealth]
    public init(components: [ComponentHealth] = []) { self.components = components }

    /// The single traffic light (plan §7.6). Optional components such as
    /// Lampstand only ever make it amber, and parts that haven't been started
    /// (the stream before Go Live) don't count.
    public var overall: HealthLevel {
        problems.map(level).max() ?? .green
    }

    /// Components needing attention, worst first. Idle ones aren't problems.
    public var problems: [ComponentHealth] {
        components.filter { $0.state != .idle && $0.state.level != .green }
            .sorted { level(of: $0) > level(of: $1) }
    }

    /// A component's colour on the traffic light.
    public func level(of c: ComponentHealth) -> HealthLevel {
        c.state.level == .red && Self.softComponents.contains(c.id) ? .amber : c.state.level
    }

    public subscript(id: ComponentID) -> ComponentHealth? {
        components.first { $0.id == id }
    }

    static let softComponents: Set<ComponentID> = [.lampstand, .youtube, .foyerAudio, .playlist, .midi, .ptz]
}

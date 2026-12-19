import Foundation

/// Something the supervisor can start, stop and restart. Sources, outputs and
/// integrations all conform (plan §7.2).
public protocol SupervisedComponent: AnyObject, Sendable {
    var id: ComponentID { get }
    var displayName: String { get }
    /// Bring the component up. Throwing counts as a failure and triggers the
    /// restart policy. Once running, report problems through `reporter`.
    func start(reporter: HealthReporter) async throws
    /// Tear down. Must not throw and must be safe to call twice.
    func stop() async
}

/// Handed to each component so it can report its own state changes.
public struct HealthReporter: Sendable {
    private let send: @Sendable (ComponentState, String?) -> Void

    public init(_ send: @escaping @Sendable (ComponentState, String?) -> Void) {
        self.send = send
    }

    public func running(detail: String? = nil) { send(.running, detail) }
    public func degraded(_ why: String, detail: String? = nil) { send(.degraded(why), detail) }
    public func failed(_ why: String) { send(.failed(why), nil) }
    public func detail(_ detail: String) { send(.running, detail) }

    /// A reporter that drops everything; handy for tests and spikes.
    public static let none = HealthReporter { _, _ in }
}

/// A fault and how long it took to recover, for the session report.
public struct FaultRecord: Sendable, Codable, Equatable {
    public var component: ComponentID
    public var message: String
    public var at: Date
    public var recoveredAt: Date?

    public var recoveryTime: TimeInterval? { recoveredAt.map { $0.timeIntervalSince(at) } }
}

/// Owns every component, applies restart policies and publishes one health
/// model. One component failing never takes another down: each has its own
/// task, and the supervisor never awaits one component on behalf of another.
public actor Supervisor {
    private struct Entry {
        var component: any SupervisedComponent
        var policy: RestartPolicy
        var health: ComponentHealth
        var wanted = false
        var attempt = 0
        var restartTask: Task<Void, Never>?
        var openFault: Int?
    }

    private var entries: [ComponentID: Entry] = [:]
    private var order: [ComponentID] = []
    private var continuations: [UUID: AsyncStream<HealthSnapshot>.Continuation] = [:]
    public private(set) var faults: [FaultRecord] = []
    private let log = Log.logger("Supervisor")

    /// Reports from components go through one ordered stream, so a quick
    /// "failed" then "running" can never arrive the other way round.
    private struct Report: Sendable {
        var id: ComponentID
        var state: ComponentState
        var detail: String?
    }
    private let reports: AsyncStream<Report>
    private let reportSink: AsyncStream<Report>.Continuation
    private var pump: Task<Void, Never>?

    public init() {
        (reports, reportSink) = AsyncStream<Report>.makeStream()
    }

    private func startPumpIfNeeded() {
        guard pump == nil else { return }
        let stream = reports
        pump = Task { [weak self] in
            for await r in stream {
                await self?.report(r.id, r.state, detail: r.detail)
            }
        }
    }

    public func register(_ component: any SupervisedComponent, policy: RestartPolicy = .standard) {
        startPumpIfNeeded()
        let id = component.id
        if entries[id] == nil { order.append(id) }
        // Replacing a component (e.g. a new stream for each Go Live): its
        // predecessor's pending restart must not fire on the new one.
        entries[id]?.restartTask?.cancel()
        entries[id] = Entry(component: component, policy: policy,
                            health: ComponentHealth(id: id, name: component.displayName))
        publish()
    }

    /// Track something that isn't started by the supervisor (e.g. an
    /// integration that only reports), so it still shows in the health model.
    public func registerPassive(id: ComponentID, name: String) {
        startPumpIfNeeded()
        if entries[id] == nil { order.append(id) }
        entries[id]?.restartTask?.cancel()
        entries[id] = Entry(component: PassiveComponent(id: id, displayName: name), policy: .standard,
                            health: ComponentHealth(id: id, name: name))
        publish()
    }

    nonisolated public func reporter(for id: ComponentID) -> HealthReporter {
        let sink = reportSink
        return HealthReporter { state, detail in
            sink.yield(Report(id: id, state: state, detail: detail))
        }
    }

    public func snapshot() -> HealthSnapshot {
        HealthSnapshot(components: order.compactMap { entries[$0]?.health })
    }

    public func updates() -> AsyncStream<HealthSnapshot> {
        let (stream, continuation) = AsyncStream<HealthSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let key = UUID()
        continuations[key] = continuation
        continuation.yield(snapshot())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(key) }
        }
        return stream
    }

    private func removeContinuation(_ key: UUID) { continuations[key] = nil }

    public func startAll() async {
        for id in order { await start(id) }
    }

    public func stopAll() async {
        for id in order.reversed() { await stop(id) }
    }

    public func start(_ id: ComponentID) async {
        guard var entry = entries[id] else { return }
        entry.wanted = true
        entry.attempt = 0
        entry.restartTask?.cancel()
        entry.restartTask = nil
        entries[id] = entry
        await launch(id)
    }

    public func stop(_ id: ComponentID) async {
        guard var entry = entries[id] else { return }
        entry.wanted = false
        entry.restartTask?.cancel()
        entry.restartTask = nil
        entries[id] = entry
        await entry.component.stop()
        set(id, .idle, detail: nil)
    }

    /// Force a restart now (used by fault injection and "Reconnect" buttons).
    public func restart(_ id: ComponentID) async {
        guard let entry = entries[id] else { return }
        await entry.component.stop()
        await start(id)
    }

    public func report(_ id: ComponentID, _ state: ComponentState, detail: String?) {
        guard let entry = entries[id] else { return }
        if case .failed = state, entry.wanted {
            set(id, state, detail: detail)
            scheduleRestart(id)
            return
        }
        set(id, state, detail: detail ?? entry.health.detail)
    }

    // MARK: - Internals

    private func launch(_ id: ComponentID) async {
        guard let entry = entries[id], entry.wanted else { return }
        set(id, .starting, detail: nil)
        do {
            try await entry.component.start(reporter: reporter(for: id))
            // The component may have reported its own state while starting.
            if entries[id]?.health.state == .starting { set(id, .running, detail: nil) }
            entries[id]?.attempt = 0
        } catch {
            log.error("\(id, privacy: .public) failed to start: \(String(describing: error), privacy: .public)")
            set(id, .failed(Self.describe(error)), detail: nil)
            scheduleRestart(id)
        }
    }

    private func scheduleRestart(_ id: ComponentID) {
        guard var entry = entries[id], entry.wanted, entry.restartTask == nil else { return }
        entry.attempt += 1
        guard let delay = entry.policy.delay(forAttempt: entry.attempt) else {
            log.error("\(id, privacy: .public) gave up after \(entry.attempt - 1) attempts")
            entries[id] = entry
            return
        }
        let attempt = entry.attempt
        entry.restartTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.performRestart(id)
        }
        entries[id] = entry
        set(id, .restarting(attempt: attempt, after: delay), detail: nil)
    }

    private func performRestart(_ id: ComponentID) async {
        guard let entry = entries[id] else { return }
        entries[id]?.restartTask = nil
        await entry.component.stop()
        await launch(id)
    }

    private func set(_ id: ComponentID, _ state: ComponentState, detail: String?) {
        guard var entry = entries[id] else { return }
        let old = entry.health.state
        if old != state {
            if !old.canTransition(to: state) {
                // Components can race their own reports; accept the newest state
                // but note it, so state-machine bugs are visible in the log.
                log.notice("\(id, privacy: .public): unusual transition \(old.description, privacy: .public) → \(state.description, privacy: .public)")
            }
            log.info("\(id, privacy: .public): \(old.description, privacy: .public) → \(state.description, privacy: .public)")
            entry.health.since = .now
            // Fault bookkeeping for the session report.
            switch state {
            case .failed(let why), .degraded(let why):
                if entry.openFault == nil {
                    faults.append(FaultRecord(component: id, message: why, at: .now))
                    entry.openFault = faults.count - 1
                }
            case .running:
                if let index = entry.openFault {
                    faults[index].recoveredAt = .now
                    entry.openFault = nil
                }
            default: break
            }
        }
        entry.health.state = state
        entry.health.detail = detail
        entries[id] = entry
        publish()
    }

    private func publish() {
        let snap = snapshot()
        for c in continuations.values { c.yield(snap) }
    }

    static func describe(_ error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
    }
}

private final class PassiveComponent: SupervisedComponent {
    let id: ComponentID
    let displayName: String
    init(id: ComponentID, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
    func start(reporter: HealthReporter) async throws {}
    func stop() async {}
}

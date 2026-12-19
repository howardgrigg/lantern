import Foundation
@testable import LanternCore
import Testing

@Suite struct RestartPolicyTests {
    @Test func backoffDoublesAndCaps() {
        let p = RestartPolicy(initial: .milliseconds(500), multiplier: 2, cap: .seconds(10), jitter: 0)
        let delays = (1...8).compactMap { p.delay(forAttempt: $0, random: 0.5)?.seconds }
        #expect(delays == [0.5, 1, 2, 4, 8, 10, 10, 10])
    }

    @Test func jitterStaysWithinBounds() {
        let p = RestartPolicy(initial: .seconds(1), multiplier: 2, cap: .seconds(10), jitter: 0.2)
        for r in [0.0, 0.25, 0.5, 1.0] {
            let d = p.delay(forAttempt: 2, random: r)?.seconds ?? 0
            #expect(d >= 1.6 && d <= 2.4)
        }
    }

    @Test func givesUpAfterMaxAttempts() {
        let p = RestartPolicy(maxAttempts: 2)
        #expect(p.delay(forAttempt: 2) != nil)
        #expect(p.delay(forAttempt: 3) == nil)
    }
}

@Suite struct StateMachineTests {
    @Test func legalTransitions() {
        #expect(ComponentState.idle.canTransition(to: .starting))
        #expect(ComponentState.starting.canTransition(to: .running))
        #expect(ComponentState.running.canTransition(to: .degraded("x")))
        #expect(ComponentState.degraded("x").canTransition(to: .running))
        #expect(ComponentState.failed("x").canTransition(to: .restarting(attempt: 1, after: .seconds(1))))
        #expect(ComponentState.restarting(attempt: 1, after: .seconds(1)).canTransition(to: .starting))
    }

    @Test func illegalTransitions() {
        #expect(!ComponentState.idle.canTransition(to: .running))
        #expect(!ComponentState.failed("x").canTransition(to: .running))
        #expect(!ComponentState.idle.canTransition(to: .restarting(attempt: 1, after: .zero)))
    }

    @Test func softComponentsOnlyMakeItAmber() {
        let snap = HealthSnapshot(components: [
            ComponentHealth(id: .stream, name: "Stream", state: .running),
            ComponentHealth(id: .lampstand, name: "Lampstand", state: .failed("offline")),
        ])
        #expect(snap.overall == .amber)
        let bad = HealthSnapshot(components: [ComponentHealth(id: .stream, name: "Stream", state: .failed("x"))])
        #expect(bad.overall == .red)
    }

    @Test func idleComponentsAreNotProblems() {
        let snap = HealthSnapshot(components: [
            ComponentHealth(id: .camera, name: "Camera", state: .running),
            ComponentHealth(id: .stream, name: "Stream", state: .idle),
        ])
        #expect(snap.overall == .green)
        #expect(snap.problems.isEmpty)
        let mixed = HealthSnapshot(components: [
            ComponentHealth(id: .lampstand, name: "Lampstand", state: .failed("offline")),
            ComponentHealth(id: .camera, name: "Camera", state: .failed("lost")),
        ])
        #expect(mixed.problems.first?.id == .camera)
    }
}

/// A component that fails a set number of times, for supervisor tests.
final class FlakyComponent: SupervisedComponent, @unchecked Sendable {
    let id: ComponentID = "flaky"
    let displayName = "Flaky"
    private let lock = NSLock()
    private var failuresLeft: Int
    private(set) var starts = 0
    private(set) var stops = 0
    var reporter: HealthReporter?

    init(failures: Int) { failuresLeft = failures }

    func start(reporter: HealthReporter) async throws {
        let fail: Bool = lock.withLock {
            starts += 1
            if failuresLeft > 0 {
                failuresLeft -= 1
                return true
            }
            return false
        }
        self.reporter = reporter
        if fail { throw CocoaError(.featureUnsupported) }
    }

    func stop() async { lock.withLock { stops += 1 } }
}

@Suite struct SupervisorTests {
    @Test func restartsUntilRunning() async throws {
        let sup = Supervisor()
        let c = FlakyComponent(failures: 2)
        await sup.register(c, policy: RestartPolicy(initial: .milliseconds(10), multiplier: 1, cap: .milliseconds(10), jitter: 0))
        await sup.start(c.id)
        try await Task.sleep(for: .milliseconds(200))
        #expect(c.starts == 3)
        #expect(await sup.snapshot()[c.id]?.state == .running)
        // Two faults recorded, both recovered.
        let faults = await sup.faults
        #expect(faults.count == 1)   // one open fault spanning the two failures
        #expect(faults.first?.recoveredAt != nil)
    }

    @Test func runtimeFailureTriggersRestart() async throws {
        let sup = Supervisor()
        let c = FlakyComponent(failures: 0)
        await sup.register(c, policy: RestartPolicy(initial: .milliseconds(10), multiplier: 1, cap: .milliseconds(10), jitter: 0))
        await sup.start(c.id)
        try await Task.sleep(for: .milliseconds(30))
        c.reporter?.failed("lost")
        try await Task.sleep(for: .milliseconds(150))
        #expect(c.starts == 2)
        #expect(await sup.snapshot()[c.id]?.state == .running)
    }

    @Test func stoppedComponentIsNotRestarted() async throws {
        let sup = Supervisor()
        let c = FlakyComponent(failures: 100)
        await sup.register(c, policy: RestartPolicy(initial: .milliseconds(10), multiplier: 1, cap: .milliseconds(10), jitter: 0))
        await sup.start(c.id)
        try await Task.sleep(for: .milliseconds(5))
        await sup.stop(c.id)
        let starts = c.starts
        try await Task.sleep(for: .milliseconds(100))
        #expect(c.starts == starts)
        #expect(await sup.snapshot()[c.id]?.state == .idle)
    }
}

@Suite struct RealtimeTests {
    @Test func tripleBufferKeepsLatest() {
        let tb = TripleBuffer<Int>()
        #expect(tb.latest().value == nil)
        tb.publish(1)
        tb.publish(2)
        tb.publish(3)
        let (v, isNew) = tb.latest()
        #expect(v == 3 && isNew)
        let (v2, isNew2) = tb.latest()
        #expect(v2 == 3 && !isNew2)
    }

    @Test func tripleBufferAcrossThreads() async {
        let tb = TripleBuffer<Int>()
        let producer = Task.detached {
            for i in 1...100_000 { tb.publish(i) }
        }
        var last = 0
        var monotonic = true
        while true {
            if let v = tb.latest().value {
                if v < last { monotonic = false }
                last = v
                if v == 100_000 { break }
            }
            await Task.yield()
        }
        await producer.value
        #expect(monotonic)
    }

    @Test func ringBufferWrapsAndPeeks() {
        let ring = AudioRingBuffer(capacityFrames: 4, channels: 2)
        var input: [Float] = [1, -1, 2, -2, 3, -3]
        #expect(ring.write(&input, frames: 3) == 3)
        #expect(ring.peek(frame: 1, channel: 1) == -2)
        var out = [Float](repeating: 0, count: 4)
        #expect(ring.read(into: &out, frames: 2) == 2)
        #expect(out == [1, -1, 2, -2])
        var more: [Float] = [4, -4, 5, -5, 6, -6]
        #expect(ring.write(&more, frames: 3) == 3)   // wraps
        #expect(ring.write(&more, frames: 1) == 0)   // full
        var all = [Float](repeating: 0, count: 8)
        #expect(ring.read(into: &all, frames: 4) == 4)
        #expect(all == [3, -3, 4, -4, 5, -5, 6, -6])
    }
}

@Suite struct TemplateTests {
    let service = ServiceInfo(id: "x", location: "city", startsAt: Date(timeIntervalSince1970: 1_797_000_000),
                              title: "Advent: The Light Has Come", series: "Advent 2026", passage: "John 1:1–14",
                              preacher: .init(name: "Sam Preacher", role: "Pastor"))

    @Test func titleTemplate() {
        let r = TemplateRenderer(service: service)
        #expect(r.render("{title} | {passage} | {preacher.name}") == "Advent: The Light Has Come | John 1:1–14 | Sam Preacher")
    }

    @Test func emptyValuesTidySeparators() {
        var s = service
        s.passage = nil
        let r = TemplateRenderer(service: s)
        #expect(r.render("{title} | {passage} | {preacher.name}") == "Advent: The Light Has Come | Sam Preacher")
        #expect(r.render("{series}\n{passage}\nPreacher: {preacher.name}") == "Advent 2026\nPreacher: Sam Preacher")
    }

    @Test func unknownPlaceholderLeftVisible() {
        #expect(TemplateRenderer(service: service).render("{nope} {title}") == "{nope} Advent: The Light Has Come")
    }

    @Test func countdown() {
        let start = Date(timeIntervalSince1970: 1000)
        #expect(TemplateRenderer.countdown(from: Date(timeIntervalSince1970: 1000 - 581), to: start) == "09:41")
        #expect(TemplateRenderer.countdown(from: Date(timeIntervalSince1970: 1000 - 3725), to: start) == "1:02:05")
        #expect(TemplateRenderer.countdown(from: Date(timeIntervalSince1970: 1001), to: start) == "Starting now")
    }

    @Test func decodesLampstandJSON() throws {
        let json = """
        {"id":"svc_2026_12_20_city_am","location":"city","starts_at":"2026-12-20T10:00:00+13:00",
         "title":"Advent: The Light Has Come","series":"Advent 2026","passage":"John 1:1–14",
         "preacher":{"name":"A","role":"B"},"service_leader":{"name":"C"},"team":"Red",
         "youtube":{"title":null,"description":null,"privacy":null}}
        """
        let s = try ServiceInfo.decoder().decode(ServiceInfo.self, from: Data(json.utf8))
        #expect(s.title == "Advent: The Light Has Come")
        #expect(s.serviceLeader?.name == "C")
        #expect(s.startsAt == Date(timeIntervalSince1970: 1_797_714_000))
    }
}

@Suite struct SceneTests {
    @Test func standardScenesAreValid() {
        #expect(SceneDocument.standard.validate().isEmpty)
        #expect(SceneDocument.standard.scenes.count == 6)
    }

    @Test func roundTripsThroughJSON() throws {
        let data = try ValidatedJSON.encode(SceneDocument.standard)
        let back = try JSONDecoder().decode(SceneDocument.self, from: data)
        #expect(back == SceneDocument.standard)
    }

    @Test func catchesBadLayouts() {
        var doc = SceneDocument.standard
        doc.scenes[2].layers[0].crop = NormRect(x: 0.5, y: 0, width: 0.8, height: 1)
        doc.scenes[3].layers[2].key.threshold = 2
        doc.scenes[5].layers[2].corners = [PixelPoint(x: 0, y: 0), PixelPoint(x: 100, y: 100), PixelPoint(x: 100, y: 0), PixelPoint(x: 0, y: 100)]
        let issues = doc.validate().map(\.message)
        #expect(issues.contains("crop is outside the source"))
        #expect(issues.contains("key threshold must be 0–1"))
        #expect(issues.contains("corners cross over"))
    }

    @Test func lenientLayerDecoding() throws {
        let json = #"{"id":"cam","source":{"type":"camera"},"frame":{"x":0,"y":0,"width":1920,"height":1080}}"#
        let layer = try JSONDecoder().decode(LayerSpec.self, from: Data(json.utf8))
        #expect(layer.opacity == 1 && layer.crop == .full && layer.key == .none && layer.enabled)
    }

    @Test func homographyMapsCorners() throws {
        let q = Quad(PixelPoint(x: 10, y: 20), PixelPoint(x: 200, y: 40), PixelPoint(x: 190, y: 300), PixelPoint(x: 0, y: 280))
        let h = try #require(Homography.unitSquare(to: q))
        let inv = try #require(h.inverse)
        for (unit, p) in zip([PixelPoint(x: 0, y: 0), PixelPoint(x: 1, y: 0), PixelPoint(x: 1, y: 1), PixelPoint(x: 0, y: 1)], q.points) {
            let mapped = h.apply(unit)
            #expect(abs(mapped.x - p.x) < 1e-6 && abs(mapped.y - p.y) < 1e-6)
            let back = inv.apply(p)
            #expect(abs(back.x - unit.x) < 1e-6 && abs(back.y - unit.y) < 1e-6)
        }
    }

    @Test func tiltRoundTrips() {
        let r = PixelRect(x: 900, y: 280, width: 920, height: 517.5)
        let q = Quad.tilted(r, degrees: -10)
        #expect(abs(q.approximateTiltDegrees - -10) < 1.5)
    }

    @Test func fallsBackToBackupThenDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "lantern-scenes-\(UUID().uuidString)")
        let url = dir.appending(path: "scenes.json")
        var doc = SceneDocument.standard
        doc.scenes[0].name = "Saved once"
        try doc.save(to: url)
        doc.scenes[0].name = "Saved twice"
        try doc.save(to: url)                                   // first save is now the backup
        try Data("{ not json".utf8).write(to: url)              // corrupt the main file
        let r = SceneDocument.load(from: url)
        #expect(r.origin == .backup)
        #expect(r.value.scenes[0].name == "Saved once")
        #expect(!r.problems.isEmpty)
        try Data("nope".utf8).write(to: AtomicFile.backupURL(for: url))
        #expect(SceneDocument.load(from: url).origin == .defaults)
    }
}

@Suite struct SettingsTests {
    @Test func defaultsAreValid() {
        #expect(LanternSettings().validate().isEmpty)
    }

    @Test func missingKeysTakeDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "lantern-settings-\(UUID().uuidString)")
        let url = dir.appending(path: "settings.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"version":1,"camera":{"ipAddress":"192.168.1.50"},"stream":{"frameRate":50}}"#.utf8).write(to: url)
        let r = LanternSettings.load(from: url)
        #expect(r.origin == .file)
        #expect(r.value.camera.ipAddress == "192.168.1.50")
        #expect(r.value.camera.viscaPort == 52381)
        #expect(r.value.stream.frameRate == .fps50)
        #expect(r.value.audio.delayMs == 0)
    }

    @Test func validation() {
        var s = LanternSettings()
        s.camera.ipAddress = "192.168.1.300"
        s.camera.viscaPort = 70000
        s.audio.delayMs = 900
        s.lampstand.serverURL = "lampstand"
        let paths = Set(s.validate().map(\.path))
        #expect(paths.isSuperset(of: ["camera.ipAddress", "camera.viscaPort", "audio.delayMs", "lampstand.serverURL"]))
        #expect(FieldValidation.isValidIPv4("10.0.0.1"))
        #expect(!FieldValidation.isValidIPv4("10.0.0"))
        #expect(!FieldValidation.isValidIPv4("01.0.0.1"))
    }

    @Test func midiActionsRoundTrip() throws {
        let m = MIDIMapping(trigger: MIDITrigger(channel: 1, type: .note, number: 60), action: .scene(.sermonSlide))
        let back = try JSONDecoder().decode(MIDIMapping.self, from: try JSONEncoder().encode(m))
        #expect(back == m)
    }
}

@Suite struct JournalTests {
    @Test func resumeOnlyIfRecent() {
        let j = LiveJournal(live: true, broadcastID: "b", sceneID: .sermon, recordingPath: nil, wentLiveAt: .now,
                            updatedAt: Date.now.addingTimeInterval(-60), streamKeyOnly: false)
        #expect(j.shouldOfferResume())
        var old = j
        old.updatedAt = Date.now.addingTimeInterval(-3600)
        #expect(!old.shouldOfferResume())
        var ended = j
        ended.live = false
        #expect(!ended.shouldOfferResume())
    }
}

@Suite struct ProgramClockTests {
    @Test func countsSkippedTicks() {
        #expect(ProgramClock.advance(from: 10, due: 10) == (11, 0))   // early: just the next one
        #expect(ProgramClock.advance(from: 10, due: 11) == (11, 0))   // on time
        #expect(ProgramClock.advance(from: 10, due: 14) == (14, 3))   // late: 11, 12, 13 skipped
    }
}

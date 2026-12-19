#if DEBUG
import AppKit
import CoreVideo
import LanternCore
import LanternSources

/// Debug builds only: `Lantern --camera-helper-test` exercises the camera
/// helper end to end with its built-in test pattern (no camera or NDI
/// runtime needed): frames across processes, discovery, the helper crashing
/// mid-stream with the last frame held, and the supervisor bringing it back.
/// Prints a report and exits 0 (pass) or 1 (fail).
@MainActor
enum CameraHelperTest {
    static var requested: Bool { CommandLine.arguments.contains("--camera-helper-test") }

    static func run() async -> Bool {
        var ok = true
        func check(_ pass: Bool, _ what: String) {
            print("\(pass ? "PASS" : "FAIL")  \(what)")
            if !pass { ok = false }
        }
        let camera = NDIRemoteSource(config: .init(sourceName: "Lantern Test Pattern"))
        let supervisor = Supervisor()
        await supervisor.register(camera, policy: RestartPolicy(initial: .milliseconds(500), cap: .seconds(2)))

        // Discovery goes through the helper (no runtime here, so an error).
        do {
            let names = try await NDIRemoteSource.discover(extraIPs: "", seconds: 1)
            check(true, "Discovery answered through the helper (\(names.count) sources)")
        } catch {
            check(error.localizedDescription.contains("NDI"), "Discovery answered through the helper: \(error.localizedDescription)")
        }

        let tStart = Date()
        Task {
            var last = ""
            for await snap in await supervisor.updates() {
                guard let c = snap.components.first(where: { $0.id == .camera }) else { continue }
                let d = c.state.description + " · " + (c.detail ?? "")
                if d != last { print(String(format: "      %5.2fs camera: ", Date().timeIntervalSince(tStart)) + d); last = d }
            }
        }
        let t0 = Date()
        await supervisor.start(.camera)
        try? await Task.sleep(for: .seconds(3))
        let s1 = camera.currentStats
        check(s1.framesReceived >= 60, "Frames arrive from the helper (\(s1.framesReceived) in ~3 s, started in \(Int(Date().timeIntervalSince(t0) * 1000 - 3000)) ms)")
        check(s1.width == 1920 && s1.height == 1080, "Frame size \(s1.width)×\(s1.height)")
        if let f = camera.latestFrame() {
            let byte = firstByte(f.pixelBuffer)
            check(byte == UInt8(truncatingIfNeeded: f.sequence), "Pixels come through shared memory (marker \(byte) = frame \(f.sequence % 256))")
        } else {
            check(false, "A frame is available to the compositor")
        }
        check(await state(supervisor) == "running", "Supervisor says running")

        // Crash the helper mid-stream.
        let before = camera.currentStats.framesReceived
        camera.crashHelperForTesting()
        try? await Task.sleep(for: .milliseconds(300))
        if let heldNow = camera.latestFrame() {
            // Reading it proves the surface outlived the process that made it.
            let byte = firstByte(heldNow.pixelBuffer)
            check(byte == UInt8(truncatingIfNeeded: heldNow.sequence), "Last frame still held and readable after the crash (frame \(heldNow.sequence))")
        } else {
            check(false, "Last frame still held after the crash")
        }

        let tCrash = Date()
        var recovered: TimeInterval?
        var sawFailure = false
        for _ in 0..<100 {
            try? await Task.sleep(for: .milliseconds(100))
            let st = await state(supervisor)
            if st != "running" { sawFailure = true }
            if camera.currentStats.framesReceived > before + 10 {
                recovered = Date().timeIntervalSince(tCrash)
                break
            }
        }
        check(sawFailure, "Supervisor noticed the helper died")
        check(recovered != nil, "Helper relaunched and frames resumed" + (recovered.map { String(format: " after %.1f s", $0) } ?? ""))
        try? await Task.sleep(for: .seconds(1))
        check(await state(supervisor) == "running", "Supervisor back to running")

        // Repeat a few times: no leak of connections or helpers.
        for i in 1...3 {
            let n = camera.currentStats.framesReceived
            camera.crashHelperForTesting()
            var back = false
            for _ in 0..<100 {
                try? await Task.sleep(for: .milliseconds(100))
                if camera.currentStats.framesReceived > n + 10 { back = true; break }
            }
            check(back, "Crash \(i + 1): recovered")
        }

        await supervisor.stopAll()
        try? await Task.sleep(for: .milliseconds(500))
        let after = camera.currentStats.framesReceived
        try? await Task.sleep(for: .seconds(1))
        check(camera.currentStats.framesReceived == after, "No frames after stop")
        print(ok ? "ALL PASSED" : "SOME CHECKS FAILED")
        return ok
    }

    private static func state(_ s: Supervisor) async -> String {
        guard let c = await s.snapshot().components.first(where: { $0.id == .camera }) else { return "missing" }
        switch c.state {
        case .running: return "running"
        default: return c.state.description
        }
    }

    private static func firstByte(_ pb: CVPixelBuffer) -> UInt8 {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        return CVPixelBufferGetBaseAddress(pb)?.load(as: UInt8.self) ?? 0
    }
}
#endif

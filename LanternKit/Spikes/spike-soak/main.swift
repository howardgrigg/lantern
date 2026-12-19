// Soak test: runs the real program engine (clock, compositor, mixer, feed)
// with moving test patterns and a tone for a long time, optionally streaming
// to an RTMP server and recording, and reports render latency, dropped
// ticks, memory and CPU every 10 s.
//
// Every 10 s it puts a sync marker on the program: one tick of full white
// video and a 50 ms 2 kHz beep, both from the same tick. Run
// Spikes/check-sync.py on the recording to measure A/V offset.
//
// The stream runs with the delay and loudness leveller as the app does
// (--delay N, --no-level to turn them off). --vary-level changes the
// tone's level every 20 s (−34 to −10 LUFS), to see the leveller work on
// the RTMP capture (ffmpeg -i x.flv -af ebur128 -f null -).
//
//   swift run -c release spike-soak [--minutes 10] [--rtmp URL/KEY] [--record DIR] [--fps 25] [--cycle]
//                                   [--delay 10] [--no-level] [--vary-level]
import Darwin
import Foundation
import LanternAudio
import LanternCompositor
import LanternCore
import LanternEngine
import LanternOutput
import LanternSources
import Synchronization

var minutes = 10.0
var rtmp: String?
var recordDir: String?
var fps = 25
var cycle = false
var encoderFaultAt: Int? = nil
var stallEvery: Int? = nil
var disconnectAt: Int? = nil
var randomFaults = false
var delay = 5.0
var level = true
var varyLevel = false
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--minutes": minutes = Double(it.next() ?? "") ?? minutes
    case "--rtmp": rtmp = it.next()
    case "--record": recordDir = it.next()
    case "--fps": fps = Int(it.next() ?? "") ?? fps
    case "--cycle": cycle = true
    case "--encoder-fault-at": encoderFaultAt = Int(it.next() ?? "")
    case "--stall-every": stallEvery = Int(it.next() ?? "")
    case "--disconnect-at": disconnectAt = Int(it.next() ?? "")
    case "--faults": randomFaults = true   // a random stream fault every 5–10 min
    case "--delay": delay = Double(it.next() ?? "") ?? delay
    case "--no-level": level = false
    case "--vary-level": varyLevel = true
    default: print("unknown argument \(a)"); exit(2)
    }
}

func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
}

func cpuSeconds() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
}

let compositor = try Compositor(assetsFolder: URL(fileURLWithPath: "/tmp"))
let camera = TestPatternSource(fps: fps, label: "CAMERA")
let slides = TestPatternSource(fps: 10, label: "SLIDES")
compositor.setSources(.init(camera: camera, slides: slides))

// Scenes: the standard six plus a white "flash" scene for sync markers.
var doc = SceneDocument.standard
let flash = SceneSpec(id: "flash", name: "Flash", audio: .desk, layers: [
    LayerSpec(id: "white", source: .color("#FFFFFF"), frame: PixelRect(x: 0, y: 0, width: 1920, height: 1080)),
])
doc.scenes.append(flash)
var service = ServiceInfo.placeholder()
service.title = "Soak test"
service.passage = "John 1:1–14"
var state = ProgramState(document: doc, scene: .sermonSlide, service: service)
compositor.setProgram(state)

// "Desk": a quiet 440 Hz tone, with a beep injected on demand.
let deskRing = AudioRingBuffer(capacityFrames: 96000, channels: 2)
let rate = AtomicFloat(48000)
let beepPending = Atomic<Int>(0)
/// Tone amplitude in thousandths (50 = 0.05, the default quiet tone).
let toneLevel = Atomic<Int>(50)
let toneQueue = DispatchQueue(label: "tone", qos: .userInteractive)
let toneTimer = DispatchSource.makeTimerSource(flags: .strict, queue: toneQueue)
var phase = 0.0, beepPhase = 0.0, beepLeft = 0
let chunk = UnsafeMutablePointer<Float>.allocate(capacity: 480 * 2)
toneTimer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .microseconds(500))
toneTimer.setEventHandler {
    if beepPending.exchange(0, ordering: .relaxed) == 1 { beepLeft = 2400 }
    let amp = Double(toneLevel.load(ordering: .relaxed)) / 1000
    for i in 0..<480 {
        var v = Float(sin(phase) * amp)
        phase += 2 * .pi * 440 / 48000
        if beepLeft > 0 {
            v = Float(sin(beepPhase) * 0.8)
            beepPhase += 2 * .pi * 2000 / 48000
            beepLeft -= 1
        }
        chunk[i * 2] = v
        chunk[i * 2 + 1] = v
    }
    deskRing.write(chunk, frames: 480)
}
toneTimer.resume()

let mixer = StreamMixer(deskRing: deskRing, deskRate: rate, playlistRing: AudioRingBuffer(capacityFrames: 4800, channels: 2))
mixer.select(.desk, playlistFade: 0)
let feed = ProgramFeed()
let engine = ProgramEngine(compositor: compositor, mixer: mixer, feed: feed, fps: fps)
var aux = ProgramEngine.AuxState()
aux.cameraPreviewEnabled = true   // like the app with the camera panel open
engine.setAux(aux)
engine.start()

// Let the engine run a bit before "going live", as in real use.
try await Task.sleep(for: .seconds(3))
feed.reset()

var stream: StreamOutput?
if let rtmp {
    let slash = rtmp.lastIndex(of: "/") ?? rtmp.endIndex
    let url = String(rtmp[..<slash]), key = String(rtmp[rtmp.index(after: slash)...])
    let s = StreamOutput(config: .init(primaryURL: url, backupURL: url, streamKey: key, fps: fps,
                                       videoBitrateKbps: 6000, minimumBitrateKbps: 3000, audioBitrateKbps: 160,
                                       delaySeconds: delay, leveler: level ? .init() : nil))
    feed.add(s)
    do {
        try await s.start(reporter: HealthReporter { st, d in print("  stream: \(st) \(d ?? "")") })
    } catch {
        print("stream didn't start: \(error.localizedDescription) (carrying on; reconnect loop not running)")
    }
    stream = s
}
var recorder: RecordOutput?
if let recordDir {
    let r = RecordOutput(config: .init(folder: URL(fileURLWithPath: recordDir), codec: .h264, bitrateKbps: 15000, fps: fps,
                                       minimumFreeGB: 5, baseName: "soak"))
    feed.add(r)
    try await r.start(reporter: HealthReporter { st, d in print("  record: \(st) \(d ?? "")") })
    recorder = r
    print("recording to \(r.currentFile?.path ?? "?")")
}

let scenes: [SceneID] = [.preService, .proclaimFull, .band, .bandLyrics, .sermon, .sermonSlide]
let start = Date.now
var lastCPU = cpuSeconds(), lastWall = Date.now
let startMB = residentMB()
var peakLatency = 0.0, late = 0
print(String(format: "start: %.0f MB resident", startMB))
print("  time   rendered skipped ticksDropped feedDrop audioDrop   lat avg/max ms   late   CPU%    MB   stream")
var second = 0
var nextFaultAt = Int.random(in: 300...600)
var faultCount = 0
while Date.now.timeIntervalSince(start) < minutes * 60 {
    try await Task.sleep(for: .seconds(1))
    second += 1
    if second % 10 == 5 {
        // Sync marker: one tick of white, and a beep, from the same moment.
        let back = state.scene
        state.scene = "flash"
        state.fromScene = nil
        compositor.setProgram(state)
        beepPending.store(1, ordering: .relaxed)
        try await Task.sleep(for: .milliseconds(1000 / fps))
        state.scene = back
        compositor.setProgram(state)
    }
    if varyLevel, second % 20 == 0 {
        // 440 Hz: 0.02 ≈ −34, 0.05 ≈ −26, 0.2 ≈ −14, 0.5 ≈ −6 LUFS (both channels).
        let levels = [20, 200, 50, 500, 30, 120]
        toneLevel.store(levels[(second / 20) % levels.count], ordering: .relaxed)
    }
    if cycle, second % 10 == 0 {
        let next = scenes[(second / 10) % scenes.count]
        state.fromScene = state.scene
        state.scene = next
        state.transitionStart = DispatchTime.now().uptimeNanoseconds
        state.transitionDuration = 0.4
        compositor.setProgram(state)
    }
    if randomFaults, second == nextFaultAt {
        nextFaultAt = second + Int.random(in: 300...600)
        faultCount += 1
        if Bool.random() {
            print("  -- fault \(faultCount): encoder at \(second)s --")
            stream?.injectEncoderFault()
        } else {
            print("  -- fault \(faultCount): disconnect at \(second)s --")
            if let stream { Task { await stream.injectDisconnect() } }
        }
    }
    if let at = disconnectAt, second == at, let stream {
        print("  -- injecting disconnect --")
        Task { await stream.injectDisconnect() }
    }
    if let every = stallEvery, second % every == every / 2 {
        engine.injectClockStall(milliseconds: 130)   // about 3 ticks at 25 fps
    }
    if let at = encoderFaultAt, second == at {
        print("  -- injecting encoder fault --")
        stream?.injectEncoderFault()
    }
    if second % 10 == 0 {
        let lat = engine.takeLatencyStats()
        peakLatency = max(peakLatency, lat.maxMs)
        late = lat.lateFrames
        let cpu = cpuSeconds(), now = Date.now
        let cpuPct = (cpu - lastCPU) / now.timeIntervalSince(lastWall) * 100
        lastCPU = cpu
        lastWall = now
        let st = stream?.stats
        let streamText = st.map { s in
            let loud = s.loudnessLUFS.map { String(format: "%.1f", $0) } ?? "-"
            let lvl = s.levelerGainDB.map { String(format: " gain=%+.1fdB L=%@ lim=%.1f", $0, loud, s.limiterDB) } ?? ""
            return "\(s.connected ? "up" : "DOWN") \(s.sentKbps)kbps rc=\(s.reconnects) enc=\(s.encoderRestarts) drop=\(s.droppedFrames) delay=\(String(format: "%.1f", s.delayedSeconds))s\(lvl)"
        } ?? "-"
        print(String(format: "%5ds %10d %7d %12d %8d %9d %8.1f / %6.1f %6d %6.1f %6.0f   %@",
                     second, engine.renderedFrames.load(ordering: .relaxed), engine.skippedFrames.load(ordering: .relaxed),
                     engine.droppedTicks, feed.framesDropped.load(ordering: .relaxed), feed.audioTicksDropped.load(ordering: .relaxed),
                     lat.averageMs, lat.maxMs, late, cpuPct, residentMB(), streamText))
    }
}

await stream?.finish()
await stream?.stop()
if let st = stream?.stats, let l = st.integratedLUFS { print(String(format: "stream integrated loudness: %.1f LUFS", l)) }
await feed.flush()
await recorder?.stop()
engine.stop()
let endMB = residentMB()
print(String(format: "done: peak latency %.1f ms, %d late frames, %d dropped ticks, memory %.0f → %.0f MB",
             peakLatency, late, engine.droppedTicks, startMB, endMB))
if let f = recorder?.files.last { print("recording: \(f.path)") }

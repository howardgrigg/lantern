// M0 spike 2: HaishinKit RTMPS from a test pattern (plus a 1 kHz tone) to an
// UNLISTED YouTube test broadcast, through the real program clock,
// compositor and feed.
//
//   swift run spike-rtmp <stream-key> [seconds] [rtmps-url]
import Foundation
import LanternAudio
import LanternCompositor
import LanternCore
import LanternEngine
import LanternOutput
import LanternSources

let args = Array(CommandLine.arguments.dropFirst())
guard let key = args.first else {
    print("usage: spike-rtmp <stream-key> [seconds] [rtmps-url]")
    exit(1)
}
let seconds = args.count > 1 ? Int(args[1]) ?? 120 : 120
let url = args.count > 2 ? args[2] : "rtmps://a.rtmps.youtube.com/live2"

let compositor = try Compositor(assetsFolder: URL(fileURLWithPath: "/tmp"))
let pattern = TestPatternSource(label: "LANTERN SPIKE")
compositor.setSources(.init(camera: pattern, slides: nil))
var state = ProgramState(document: .standard, scene: .band, service: .placeholder())
compositor.setProgram(state)

// A tone in the "desk" ring so audio is audible on YouTube.
let deskRing = AudioRingBuffer(capacityFrames: 96000, channels: 2)
let rate = AtomicFloat(48000)
let toneTimer = DispatchSource.makeTimerSource(queue: .global())
var phase = 0.0
let chunk = UnsafeMutablePointer<Float>.allocate(capacity: 960 * 2)
toneTimer.schedule(deadline: .now(), repeating: .milliseconds(20))
toneTimer.setEventHandler {
    for i in 0..<960 {
        let v = Float(sin(phase) * 0.2)
        chunk[i * 2] = v
        chunk[i * 2 + 1] = v
        phase += 2 * .pi * 1000 / 48000
    }
    deskRing.write(chunk, frames: 960)
}
toneTimer.resume()

let mixer = StreamMixer(deskRing: deskRing, deskRate: rate, playlistRing: AudioRingBuffer(capacityFrames: 4800, channels: 2))
mixer.select(.desk, playlistFade: 0)
let feed = ProgramFeed()
let stream = StreamOutput(config: .init(primaryURL: url, backupURL: "rtmps://b.rtmps.youtube.com/live2?backup=1", streamKey: key,
                                        fps: 25, videoBitrateKbps: 6000, minimumBitrateKbps: 3000, audioBitrateKbps: 160))
feed.add(stream)
let engine = ProgramEngine(compositor: compositor, mixer: mixer, feed: feed, fps: 25)
engine.start()
do {
    try await stream.start(reporter: HealthReporter { s, d in print("stream: \(s) \(d ?? "")") })
} catch {
    print("✗ \(error.localizedDescription)")
    exit(1)
}
for s in stride(from: 5, through: seconds, by: 5) {
    try await Task.sleep(for: .seconds(5))
    let st = stream.stats
    print("\(s)s connected=\(st.connected) sent=\(st.sentKbps) kbps target=\(st.currentBitrateKbps) dropped=\(st.droppedFrames) rendered=\(engine.renderedFrames.load(ordering: .relaxed)) reconnects=\(st.reconnects)")
    if s == 30 { state.scene = .sermonSlide; compositor.setProgram(state) }
}
await stream.stop()
engine.stop()

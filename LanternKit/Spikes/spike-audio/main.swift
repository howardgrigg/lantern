// M0 spike 4: X32 USB in plus a playlist out to the 3.5 mm jack at the same
// time, with the stream mix pulled on a 25 fps clock and written to a WAV
// for 30 minutes (or the given number of seconds), to check for drift.
//
//   swift run spike-audio                          # list devices
//   swift run spike-audio <inUID> <outUID> <musicFolder> [seconds]
import AVFoundation
import Foundation
import LanternAudio
import LanternCore

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 3 else {
    print("Inputs:")
    for d in AudioDevices.inputs() { print("  \(d.uid)  \(d.name)  \(d.inputChannels) ch @ \(Int(d.sampleRate))") }
    print("Outputs:")
    for d in AudioDevices.outputs() { print("  \(d.uid)  \(d.name)  \(d.outputChannels) ch @ \(Int(d.sampleRate))") }
    exit(0)
}
let seconds = args.count > 3 ? Int(args[3]) ?? 1800 : 1800
let desk = DeskInput(config: .init(deviceUID: args[0], channelPair: 0))
let playlist = PlaylistPlayer(config: .init(folder: URL(fileURLWithPath: args[2])))
let foyer = FoyerOutput(playlist: playlist, config: .init(deviceUID: args[1], channelPair: 0))
let log = HealthReporter { s, d in print("\(s) \(d ?? "")") }
try await desk.start(reporter: log)
try await playlist.start(reporter: log)
try await foyer.start(reporter: log)
playlist.play()

let mixer = StreamMixer(deskRing: desk.ring, deskRate: desk.deviceRate, playlistRing: playlist.streamRing)
mixer.select(.desk, playlistFade: 0)
mixer.deskTarget.store(1)
mixer.playlistTarget.store(0.5)
let url = URL(fileURLWithPath: "/tmp/lantern-audio-spike.wav")
let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
let file = try AVAudioFile(forWriting: url, settings: format.settings)
let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1920)!
let clock = ProgramClock(fps: 25) { _ in
    let p = mixer.pull(frames: 1920)
    for i in 0..<1920 {
        buffer.floatChannelData![0][i] = p[i * 2]
        buffer.floatChannelData![1][i] = p[i * 2 + 1]
    }
    buffer.frameLength = 1920
    try? file.write(from: buffer)
}
clock.start()
for s in stride(from: 10, through: seconds, by: 10) {
    try await Task.sleep(for: .seconds(10))
    print(String(format: "%5ds  desk %.1f dB  ratio %.6f  underruns %d  ticks dropped %d", s, desk.meter.peakDB, mixer.deskRatio,
                 mixer.deskUnderruns, clock.droppedTicks))
}
clock.stop()
print("Wrote \(url.path)")

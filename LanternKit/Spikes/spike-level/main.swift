// Runs a recording through the stream's loudness leveller exactly as the
// stream does (analysed as it enters the delay, levelled as it leaves) and
// writes the result, so it can be listened to and measured.
//
// Input and output are raw 48 kHz stereo float32 (interleaved):
//   ffmpeg -i service.m4a -ac 2 -ar 48000 -f f32le in.f32
//   swift run -c release spike-level in.f32 out.f32 [--delay 10] [--target -14] [--max-boost 12]
//   ffmpeg -f f32le -ar 48000 -ac 2 -i out.f32 out.wav
import Foundation
import LanternAudio

var args = Array(CommandLine.arguments.dropFirst())
var delay = 10.0
var config = LoudnessLeveler.Config()
var positional: [String] = []
var i = 0
while i < args.count {
    switch args[i] {
    case "--delay": delay = Double(args[i + 1]) ?? delay; i += 1
    case "--target": config.targetLUFS = Double(args[i + 1]) ?? config.targetLUFS; i += 1
    case "--max-boost": config.maxBoostDB = Double(args[i + 1]) ?? config.maxBoostDB; i += 1
    default: positional.append(args[i])
    }
    i += 1
}
guard positional.count == 2, let input = FileHandle(forReadingAtPath: positional[0]),
      FileManager.default.createFile(atPath: positional[1], contents: nil),
      let output = FileHandle(forWritingAtPath: positional[1]) else {
    print("usage: spike-level in.f32 out.f32 [--delay 10] [--target -14] [--max-boost 12]")
    exit(2)
}
// Streams through the file a tick (40 ms) at a time, holding only the delay.
let leveler = LoudnessLeveler(config: config, delay: delay)
let tick = 1920
let delayFrames = Int(delay * 48000)
var pending: [(left: [Float], right: [Float], at: Int)] = []
var pendingFrames = 0
var fed = 0
var gains: [Double] = []
var limiting = 0.0
let started = Date.now

func emit(_ chunk: (left: [Float], right: [Float], at: Int)) {
    let n = chunk.left.count
    var ol = [Float](repeating: 0, count: n), or = [Float](repeating: 0, count: n)
    chunk.left.withUnsafeBufferPointer { l in
        chunk.right.withUnsafeBufferPointer { r in
            ol.withUnsafeMutableBufferPointer { olp in
                or.withUnsafeMutableBufferPointer { orp in
                    guard let l = l.baseAddress, let r = r.baseAddress, let a = olp.baseAddress, let b = orp.baseAddress else { return }
                    leveler.apply(left: l, right: r, outLeft: a, outRight: b, frames: n, at: Int64(chunk.at))
                }
            }
        }
    }
    var interleaved = [Float](repeating: 0, count: n * 2)
    for k in 0..<n {
        interleaved[k * 2] = ol[k]
        interleaved[k * 2 + 1] = or[k]
    }
    autoreleasepool { output.write(interleaved.withUnsafeBufferPointer { Data(buffer: $0) }) }
    if (chunk.at + n) / 48000 != chunk.at / 48000 {
        gains.append(leveler.currentGainDB)
        limiting = min(limiting, leveler.takeLimiterReduction())
    }
}

while true {
    let data = autoreleasepool { input.readData(ofLength: tick * 8) }
    if data.isEmpty { break }
    let n = data.count / 8
    var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
    data.withUnsafeBytes { raw in
        let f = raw.bindMemory(to: Float.self)
        for k in 0..<n {
            l[k] = f[k * 2]
            r[k] = f[k * 2 + 1]
        }
    }
    l.withUnsafeBufferPointer { lp in
        r.withUnsafeBufferPointer { rp in
            guard let a = lp.baseAddress, let b = rp.baseAddress else { return }
            leveler.analyse(left: a, right: b, frames: n, at: Int64(fed))
        }
    }
    pending.append((l, r, fed))
    pendingFrames += n
    fed += n
    while let first = pending.first, pendingFrames - first.left.count >= delayFrames {
        pending.removeFirst()
        pendingFrames -= first.left.count
        emit(first)
    }
}
for chunk in pending { emit(chunk) }   // the end of the stream plays out
try output.close()

let gainText = gains.map { String(format: "%.1f", $0) }.joined(separator: " ")
try gainText.write(toFile: positional[1] + ".gain.txt", atomically: true, encoding: .utf8)
print(String(format: "delay %.1f s: %.0f s of audio in %.1f s; gain %.1f to %+.1f dB; deepest limiting %.1f dB; integrated out %.1f LUFS",
             delay, Double(fed) / 48000, Date.now.timeIntervalSince(started), gains.min() ?? 0, gains.max() ?? 0, limiting,
             leveler.integratedOutputLUFS ?? -99))

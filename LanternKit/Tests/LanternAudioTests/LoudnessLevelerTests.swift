import Foundation
@testable import LanternAudio
import Testing

/// The leveller as the stream uses it: audio is analysed as it enters a
/// 10 s delay and levelled as it leaves.
@Suite struct LoudnessLevelerTests {
    static let sr = 48000

    /// A stereo signal built from (seconds, LUFS) segments of a 1 kHz tone
    /// with a slow tremolo (so it isn't a perfectly steady test tone). nil
    /// LUFS is silence.
    static func signal(_ segments: [(Double, Double?)]) -> [Float] {
        let calibration = calibrationAmplitude()
        var out: [Float] = []
        var n = 0
        for (seconds, lufs) in segments {
            let count = Int(seconds * Double(sr))
            let amp = lufs.map { Float(calibration * pow(10, ($0 + 20) / 20)) } ?? 0
            for _ in 0..<count {
                let t = Double(n) / Double(sr)
                let tremolo = Float(1 + 0.2 * sin(2 * .pi * 0.7 * t))
                out.append(amp * tremolo * Float(sin(2 * .pi * 1000 * t)))
                n += 1
            }
        }
        return out
    }

    /// Amplitude that measures −20 LUFS (same signal in both channels).
    static func calibrationAmplitude() -> Double {
        let probe = (0..<(sr * 4)).map { Float(0.1 * sin(2 * .pi * 1000 * Double($0) / Double(sr))) }
        let measured = LoudnessLeveler.measure(left: probe, right: probe) ?? -20
        return 0.1 * pow(10, (-20 - measured) / 20)
    }

    /// Runs `input` (mono, sent to both channels) through the leveller in
    /// 40 ms ticks with `delay` seconds of look-ahead. Returns the output
    /// and the gain after each tick.
    static func run(_ input: [Float], delay: Double = 10, config: LoudnessLeveler.Config = .init()) -> (out: [Float], gains: [Double]) {
        let leveler = LoudnessLeveler(config: config, delay: delay)
        let tick = sr / 25
        let delayFrames = Int(delay * Double(sr))
        var out = [Float](repeating: 0, count: input.count)
        var right = [Float](repeating: 0, count: tick)
        var gains: [Double] = []
        var released = 0
        var fed = 0
        func release(upTo limit: Int) {
            while released < limit {
                let n = min(tick, limit - released)
                input.withUnsafeBufferPointer { src in
                    out.withUnsafeMutableBufferPointer { dst in
                        right.withUnsafeMutableBufferPointer { r in
                            guard let s = src.baseAddress, let d = dst.baseAddress, let rr = r.baseAddress else { return }
                            leveler.apply(left: s + released, right: s + released, outLeft: d + released, outRight: rr,
                                          frames: n, at: Int64(released))
                        }
                    }
                }
                gains.append(leveler.currentGainDB)
                released += n
            }
        }
        while fed < input.count {
            let n = min(tick, input.count - fed)
            input.withUnsafeBufferPointer { src in
                guard let s = src.baseAddress else { return }
                leveler.analyse(left: s + fed, right: s + fed, frames: n, at: Int64(fed))
            }
            fed += n
            release(upTo: max(0, fed - delayFrames))
        }
        release(upTo: input.count)   // drain at the end of the stream
        return (out, gains)
    }

    static func lufs(_ x: [Float], from a: Double, to b: Double) -> Double {
        let slice = Array(x[Int(a * Double(sr))..<Int(b * Double(sr))])
        return LoudnessLeveler.measure(left: slice, right: slice) ?? -99
    }

    @Test func meterMatchesBS1770() {
        // A 0 dBFS 997 Hz sine in one channel reads −3.01 LUFS.
        let n = Self.sr * 5
        let left = (0..<n).map { Float(sin(2 * .pi * 997 * Double($0) / Double(Self.sr))) }
        let right = [Float](repeating: 0, count: n)
        let l = LoudnessLeveler.measure(left: left, right: right) ?? 0
        #expect(abs(l - -3.01) < 0.1)
    }

    @Test func bringsQuietAndLoudToTarget() {
        let input = Self.signal([(20, -26), (20, -8), (20, -20)])
        let (out, _) = Self.run(input)
        for (a, b) in [(5.0, 15.0), (25.0, 35.0), (45.0, 55.0)] {
            let l = Self.lufs(out, from: a, to: b)
            #expect(abs(l - -14) < 1, "segment \(a)–\(b) s at \(l) LUFS")
        }
    }

    @Test func turnsDownBeforeALoudPart() {
        // Quiet reader, then the band: the gain is already down when the
        // band starts, so there's no blast.
        let input = Self.signal([(20, -26), (20, -8)])
        let (out, gains) = Self.run(input)
        let quietSettled = gains[10 * 25]
        let justBefore = gains[19 * 25 + 12]
        #expect(quietSettled > 10)
        #expect(justBefore < quietSettled - 1, "gain 0.5 s before the band \(justBefore) dB vs \(quietSettled) dB")
        // The band's first second is no more than 2 LU over the target.
        #expect(Self.lufs(out, from: 20, to: 21) < -12)
    }

    @Test func turnsUpOnceAQuietPartStarts() {
        // Band, then a quiet prayer: the end of the song isn't boosted, and
        // the prayer is on target within a few seconds.
        let input = Self.signal([(20, -8), (20, -26)])
        let (out, gains) = Self.run(input)
        let loudSettled = gains[10 * 25]
        #expect(abs(gains[19 * 25 + 20] - loudSettled) < 0.5, "gain rose before the song ended")
        #expect(Self.lufs(out, from: 18, to: 20) < -12)
        #expect(abs(Self.lufs(out, from: 26, to: 38) - -14) < 1.2)
    }

    @Test func holdsThroughSilence() {
        let input = Self.signal([(20, -24), (10, nil), (20, -24)])
        let (out, gains) = Self.run(input)
        let speaking = gains[10 * 25]
        let silent = gains[25 * 25]
        #expect(abs(silent - speaking) < 1.5, "gain in silence \(silent) dB vs \(speaking) dB")
        #expect(abs(Self.lufs(out, from: 32, to: 45) - -14) < 1)
    }

    @Test func gainMovesSmoothly() {
        let input = Self.signal([(15, -30), (15, -6), (15, -30)])
        let (_, gains) = Self.run(input)
        // The gain changes once per 100 ms hop, by at most 0.6 dB (6 dB/s).
        for i in 1..<gains.count {
            #expect(abs(gains[i] - gains[i - 1]) <= 0.6001)
        }
        #expect(gains.allSatisfy { $0 <= 12.0001 && $0 >= -12.0001 })
    }

    @Test func limiterCatchesPeaks() {
        // Quiet speech-level tone with full-scale clicks: the boost would
        // push the clicks far over, the limiter must hold them.
        var input = Self.signal([(30, -24)])
        for k in stride(from: 5 * Self.sr, to: input.count, by: Self.sr * 3) {
            for i in 0..<8 { input[k + i] = i % 2 == 0 ? 0.95 : -0.95 }
        }
        let (out, _) = Self.run(input)
        let ceiling = Float(pow(10, -1.5 / 20))
        let peak = out.map(abs).max() ?? 0
        #expect(peak <= ceiling * 1.0001, "peak \(20 * log10(peak)) dBFS")
        // And the tone around the clicks is still levelled.
        #expect(abs(Self.lufs(out, from: 10, to: 25) - -14) < 1.5)
    }

    @Test func silenceStaysSilent() {
        let input = [Float](repeating: 0, count: Self.sr * 20)
        let (out, gains) = Self.run(input)
        #expect(out.allSatisfy { $0 == 0 })
        #expect(gains.allSatisfy { $0 == 0 })
    }
}

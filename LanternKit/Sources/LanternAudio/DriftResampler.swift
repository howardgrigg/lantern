import Foundation
import LanternCore

/// Reads a ring buffer filled by one clock (an audio device) at the rate of
/// another (the program clock), correcting for drift (plan §4.5: separate
/// devices, different clocks, ring buffer plus drift-correcting resampling).
///
/// The fill level of the ring is held near `targetFrames` by nudging the read
/// ratio by at most ±0.5 %, which is inaudible. The audio delay for lip sync
/// is simply extra target fill. Large errors (start-up, a device returning,
/// a delay change) are fixed by an immediate skip or by waiting.
///
/// Linear interpolation is enough here: the ratio is within a fraction of a
/// percent of a whole-number relationship, and the source is a desk mix or
/// pre-service music.
///
/// Consumer side only; call from one thread. No allocation after init.
public final class DriftResampler: @unchecked Sendable {
    public let ring: AudioRingBuffer
    public var targetFrames: Int
    /// Input rate ÷ output rate, before correction.
    public var nominalRatio: Double
    private var phase: Double = 0
    private var smoothedFill: Double = -1
    private var integral: Double = 0
    private var priming = true
    public private(set) var ratio: Double = 1
    public private(set) var underruns = 0
    public private(set) var resyncs = 0

    public static let maxCorrection = 0.005

    public init(ring: AudioRingBuffer, targetFrames: Int, nominalRatio: Double = 1) {
        self.ring = ring
        self.targetFrames = targetFrames
        self.nominalRatio = nominalRatio
    }

    /// Writes `frames` interleaved stereo frames to `out`, multiplied by
    /// `gain`, ADDING to what's there if `add` is true. Silence when the ring
    /// is empty.
    public func render(into out: UnsafeMutablePointer<Float>, frames: Int, gain: Float = 1, add: Bool = false) {
        let fill = ring.availableToRead
        if smoothedFill < 0 { smoothedFill = Double(fill) }
        smoothedFill += (Double(fill) - smoothedFill) * 0.05
        let error = Double(fill - targetFrames)
        let hardLimit = Double(max(4800, targetFrames / 2))   // 100 ms, or half the target

        if priming {
            // Wait until there's enough buffered, then go.
            if fill >= targetFrames {
                priming = false
                smoothedFill = Double(fill)
                integral = 0
            } else {
                if !add { out.update(repeating: 0, count: frames * 2) }
                return
            }
        } else if error > hardLimit {
            ring.skip(fill - targetFrames)
            smoothedFill = Double(targetFrames)
            integral = 0
            resyncs += 1
        }

        // PI control on the smoothed fill, in seconds at 48 kHz.
        let e = (smoothedFill - Double(targetFrames)) / 48000
        integral = min(max(integral + e * 0.02, -0.5), 0.5)
        let correction = min(max(e * 0.05 + integral * 0.01, -Self.maxCorrection), Self.maxCorrection)
        ratio = nominalRatio * (1 + correction)

        let needed = Int((Double(frames) * ratio + phase).rounded(.up)) + 1
        if ring.availableToRead < needed {
            // Underrun: output silence and start priming again, rather than
            // playing a stutter.
            underruns += 1
            priming = true
            if !add { out.update(repeating: 0, count: frames * 2) }
            return
        }

        var pos = phase
        for i in 0..<frames {
            let i0 = Int(pos)
            let f = Float(pos - Double(i0))
            let l = ring.peek(frame: i0, channel: 0) * (1 - f) + ring.peek(frame: i0 + 1, channel: 0) * f
            let r = ring.peek(frame: i0, channel: 1) * (1 - f) + ring.peek(frame: i0 + 1, channel: 1) * f
            if add {
                out[i * 2] += l * gain
                out[i * 2 + 1] += r * gain
            } else {
                out[i * 2] = l * gain
                out[i * 2 + 1] = r * gain
            }
            pos += ratio
        }
        let consumed = Int(pos)
        ring.skip(consumed)
        phase = pos - Double(consumed)
    }

    /// Start again from empty (after the device changes).
    public func reset() {
        priming = true
        phase = 0
        smoothedFill = -1
        integral = 0
    }
}

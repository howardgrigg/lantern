import Foundation

/// Keeps the stream near a loudness target (YouTube's −14 LUFS) by looking
/// ahead: the stream is delayed, so by the time audio goes out Lantern has
/// already heard what's coming. It's DeChaff's slow leveller made live.
///
/// How it works:
/// - **Measure** (as audio enters the delay, `analyse`): K-weighted energy
///   per 100 ms (ITU-R BS.1770, the measure YouTube and EBU R128 use), and
///   the peak of each millisecond.
/// - **Read** each moment's loudness over ±2 s, gated as BS.1770 gates:
///   blocks under −50 LUFS (room noise) and more than 10 LU under the rest
///   (pauses between words) don't count. All silence → no reading.
/// - **Ride the gain** like a careful person on a fader, every 100 ms:
///   - something louder coming → start turning down early (up to 6 dB/s),
///     so it's already right when it arrives: no blast;
///   - something quieter → turn up once it's actually started, gently
///     (3 dB/s), so the end of a song isn't boosted;
///   - within 1 dB of the target → leave it, so steady speech doesn't pump;
///   - silence → hold, as DeChaff does, rather than lifting the room noise.
///   Gain is clamped to ±12 dB by default.
/// - **Catch peaks**: a look-ahead limiter (7 ms, 100 ms release) keeps
///   sample peaks under the ceiling after the gain.
///
/// Not thread-safe: use from one queue. 48 kHz stereo only (the program
/// feed's format). Times are sample counts on the program feed's clock.
public final class LoudnessLeveler {
    public struct Config: Sendable, Equatable {
        public var targetLUFS: Double
        public var maxBoostDB: Double
        public var maxCutDB: Double
        public var ceilingDBFS: Double

        public init(targetLUFS: Double = -14, maxBoostDB: Double = 12, maxCutDB: Double = 12, ceilingDBFS: Double = -1.5) {
            self.targetLUFS = targetLUFS
            self.maxBoostDB = maxBoostDB
            self.maxCutDB = maxCutDB
            self.ceilingDBFS = ceilingDBFS
        }
    }

    /// Look-ahead (seconds) the leveller uses fully. With less delay it
    /// still works, it just has less warning of loud passages.
    public static let preferredLookahead = Double(readingHops + anticipationHops + blockHops) / 10

    public static let sampleRate = 48000
    static let hopFrames = 4800          // 100 ms
    static let blockHops = 4             // 400 ms gating blocks (BS.1770)
    static let peakFrames = 48           // 1 ms limiter blocks
    static let limiterLookaheadBlocks = 6
    static let absoluteGateLUFS = -50.0
    static let relativeGateLU = -10.0
    static let readingHops = 20          // loudness read over ±2 s
    static let anticipationHops = 50     // turn down up to 5 s early
    static let upDBPerHop = 0.3          // 3 dB/s
    static let downDBPerHop = 0.6        // 6 dB/s
    static let deadbandDB = 1.0
    static let releasePerBlock = 1 - exp(-1.0 / 100)   // ~100 ms release

    public let config: Config
    /// How far ahead the turn-down can see, given the delay.
    private let anticipation: Int

    // Analysis (input side).
    private var filters = [KWeighting(), KWeighting()]
    private var analysedThrough: Int64?
    private var accHop: Int64 = -1
    private var accEnergy: Double = 0
    private var hopEnergy: TimeRing<Double>
    private var blockPeak: TimeRing<Float>

    // Output side.
    private var gains: TimeRing<Double>     // dB per hop, the gain at the hop's start
    private var desired: TimeRing<Double>   // the gain each hop's reading asks for (NaN: silence)
    private var nextGainHop: Int64?
    private var lastGainDB: Double?
    private var limiter: TimeRing<Float>    // envelope per 1 ms block
    private var nextLimiterBlock: Int64?
    private var lastEnvelope: Float = 1
    private let ceiling: Float

    // Reporting.
    public private(set) var currentGainDB: Double = 0
    /// Loudness of the audio around now, before the gain (nil in silence;
    /// pinned at the gain limits).
    public private(set) var windowLUFS: Double?
    /// Lowest limiter gain since the last `takeLimiterReduction()`.
    private var deepestLimit: Float = 1
    private var integrated = IntegratedLoudness()

    /// `delay`: how long audio waits between `analyse` and `apply`, in
    /// seconds (the stream delay). Sets the look-ahead and the history.
    public init(config: Config = Config(), delay: Double) {
        self.config = config
        let delayHops = Int(delay * 10)
        anticipation = max(0, min(Self.anticipationHops, delayHops - Self.readingHops - Self.blockHops - 1))
        let historyHops = delayHops + Self.readingHops * 2 + 64
        hopEnergy = TimeRing(capacity: historyHops, empty: 0)
        gains = TimeRing(capacity: historyHops, empty: 0)
        desired = TimeRing(capacity: historyHops, empty: 0)
        blockPeak = TimeRing(capacity: Int(delay * 1000) + 2000, empty: 0)
        limiter = TimeRing(capacity: 4096, empty: 1)
        ceiling = Float(pow(10, config.ceilingDBFS / 20))
    }

    // MARK: Input

    /// Measures audio as it enters the delay. Call in time order; a jump
    /// forward (dropped audio) is treated as silence.
    public func analyse(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int, at time: Int64) {
        var start = 0
        if let done = analysedThrough, time < done {
            start = Int(min(Int64(frames), done - time))   // already seen
        }
        guard start < frames else { return }
        let hop = Int64(Self.hopFrames)
        let pf = Int64(Self.peakFrames)
        var block = Int64.min
        var peak: Float = 0
        for i in start..<frames {
            let s = time + Int64(i)
            let h = s / hop
            if h != accHop {
                finishHop()
                accHop = h
            }
            let l = left[i], r = right[i]
            let kl = filters[0].process(Double(l)), kr = filters[1].process(Double(r))
            accEnergy += kl * kl + kr * kr
            let b = s / pf
            if b != block {
                if block != .min { blockPeak[block] = max(blockPeak[block] ?? 0, peak) }
                block = b
                peak = 0
            }
            peak = max(peak, abs(l), abs(r))
        }
        if block != .min { blockPeak[block] = max(blockPeak[block] ?? 0, peak) }
        analysedThrough = time + Int64(frames)
    }

    private func finishHop() {
        guard accHop >= 0 else { return }
        // Mean square summed over channels (BS.1770 weights L and R as 1).
        hopEnergy[accHop] = accEnergy / Double(Self.hopFrames)
        accEnergy = 0
    }

    // MARK: Output

    /// Applies the gain and limiter to audio leaving the delay, writing into
    /// `outLeft`/`outRight` (which may be the inputs).
    public func apply(left: UnsafePointer<Float>, right: UnsafePointer<Float>,
                      outLeft: UnsafeMutablePointer<Float>, outRight: UnsafeMutablePointer<Float>,
                      frames: Int, at time: Int64) {
        guard frames > 0 else { return }
        let hop = Int64(Self.hopFrames)
        let pf = Int64(Self.peakFrames)
        let lastSample = time + Int64(frames) - 1
        computeGains(through: lastSample / hop + 1)
        computeLimiter(from: time / pf, through: lastSample / pf + 1)

        var g0 = 0.0, g1 = 0.0
        var gainHop = Int64.min
        var e0: Float = 1, e1: Float = 1
        var envBlock = Int64.min
        for i in 0..<frames {
            let s = time + Int64(i)
            let h = s / hop
            if h != gainHop {
                gainHop = h
                g0 = pow(10, (gains[h] ?? lastGainDB ?? 0) / 20)
                g1 = pow(10, (gains[h + 1] ?? gains[h] ?? lastGainDB ?? 0) / 20)
            }
            let b = s / pf
            if b != envBlock {
                envBlock = b
                e0 = limiter[b] ?? 1
                e1 = limiter[b + 1] ?? e0
            }
            let gf = Float(g0 + (g1 - g0) * Double(s - h * hop) / Double(hop))
            let ef = e0 + (e1 - e0) * Float(s - b * pf) / Float(pf)
            let g = gf * ef
            outLeft[i] = left[i] * g
            outRight[i] = right[i] * g
        }
        currentGainDB = gains[lastSample / hop] ?? currentGainDB
    }

    /// The leveller's gain for each hop, in order, up to `last`.
    private func computeGains(through last: Int64) {
        var h = nextGainHop ?? 0
        while h <= last {
            let want = wanted(at: h)
            var g: Double
            if let prev = lastGainDB {
                g = prev
                if let want {
                    // Follow: up gently once it's quieter, down if louder,
                    // both only beyond the deadband.
                    let diff = want - prev
                    if diff > Self.deadbandDB {
                        g = prev + min(Self.upDBPerHop, diff - Self.deadbandDB)
                    } else if diff < -Self.deadbandDB {
                        g = prev + max(-Self.downDBPerHop, diff + Self.deadbandDB)
                    }
                }
            } else {
                // Start levelled: the look-ahead already knows what's coming.
                g = want ?? firstWanted(after: h) ?? 0
            }
            // Anticipate: be low enough now to reach anything louder that's
            // coming without turning down faster than `downDBPerHop`.
            if anticipation > 0 {
                for k in 1...anticipation {
                    guard let future = wanted(at: h + Int64(k)) else { continue }
                    g = min(g, future + Self.deadbandDB + Double(k) * Self.downDBPerHop)
                }
            }
            gains[h] = g
            lastGainDB = g
            windowLUFS = want.map { config.targetLUFS - $0 }
            recordOutputBlock(endingAt: h)
            h += 1
        }
        nextGainHop = h
    }

    /// The gain hop `h`'s loudness asks for (cached), or nil in silence.
    private func wanted(at h: Int64) -> Double? {
        if let cached = desired[h] { return cached.isNaN ? nil : cached }
        let reading = gatedLoudness(around: h)
        let value = reading.map { min(config.maxBoostDB, max(-config.maxCutDB, config.targetLUFS - $0)) }
        // Only cache once the audio it needs has been analysed.
        if accHop > h + Int64(Self.readingHops + Self.blockHops) { desired[h] = value ?? .nan }
        return value
    }

    private func firstWanted(after h: Int64) -> Double? {
        for k in 1...max(1, anticipation) {
            if let w = wanted(at: h + Int64(k)) { return w }
        }
        return nil
    }

    /// BS.1770 gated loudness of the 400 ms blocks centred within ±2 s of
    /// hop `h`. Nil if there's under a second of sound to go on (so the
    /// edges of a silence don't nudge the gain).
    private func gatedLoudness(around h: Int64) -> Double? {
        let w = Int64(Self.readingHops)
        var energies: [Double] = []
        energies.reserveCapacity(Int(2 * w + 1))
        for centre in (h - w)...(h + w) {
            let first = centre - 2           // a 4-hop block centred on `centre`
            guard first >= 0, let e = blockEnergy(startingAt: first) else { continue }
            if Self.lufs(e) > Self.absoluteGateLUFS { energies.append(e) }
        }
        guard energies.count >= 10 else { return nil }
        let threshold = energies.reduce(0, +) / Double(energies.count) * pow(10, Self.relativeGateLU / 10)
        let kept = energies.filter { $0 >= threshold }
        guard !kept.isEmpty else { return nil }
        return Self.lufs(kept.reduce(0, +) / Double(kept.count))
    }

    private func blockEnergy(startingAt first: Int64) -> Double? {
        var sum = 0.0
        for k in 0..<Int64(Self.blockHops) {
            guard let e = hopEnergy[first + k] else { return nil }
            sum += e
        }
        return sum / Double(Self.blockHops)
    }

    /// Limiter envelope per 1 ms block: enough reduction for any peak in
    /// the next few blocks (so it starts dipping early), released slowly.
    private func computeLimiter(from first: Int64, through last: Int64) {
        var b = max(nextLimiterBlock ?? first, first)
        let hop = Int64(Self.hopFrames), pf = Int64(Self.peakFrames)
        while b <= last {
            var target: Float = 1
            for k in (b - 1)...(b + Int64(Self.limiterLookaheadBlocks)) {
                guard let peak = blockPeak[k], peak > 0 else { continue }
                let s = k * pf
                let h = s / hop
                let gDB = max(gains[h] ?? lastGainDB ?? 0, gains[h + 1] ?? lastGainDB ?? 0)
                let peakOut = peak * Float(pow(10, gDB / 20))
                if peakOut > ceiling { target = min(target, ceiling / peakOut) }
            }
            let released = lastEnvelope + (1 - lastEnvelope) * Float(Self.releasePerBlock)
            let env = min(target, released)
            limiter[b] = env
            lastEnvelope = env
            deepestLimit = min(deepestLimit, env)
            b += 1
        }
        nextLimiterBlock = b
    }

    // MARK: Reporting

    /// The deepest limiting since last asked, in dB (0 = none).
    public func takeLimiterReduction() -> Double {
        defer { deepestLimit = 1 }
        return 20 * log10(Double(max(deepestLimit, 1e-6)))
    }

    /// Integrated loudness of what has gone out so far (BS.1770, before the
    /// limiter), for the session report.
    public var integratedOutputLUFS: Double? { integrated.value }

    private func recordOutputBlock(endingAt h: Int64) {
        let first = h - Int64(Self.blockHops) + 1
        guard first >= 0 else { return }
        var sum = 0.0
        for k in first...h {
            guard let e = hopEnergy[k], let g = gains[k] else { return }
            sum += e * pow(10, g / 10)
        }
        integrated.add(sum / Double(Self.blockHops))
    }

    static func lufs(_ energy: Double) -> Double { -0.691 + 10 * log10(max(energy, 1e-12)) }

    /// BS.1770 loudness of a whole stereo signal (for tests and tools).
    public static func measure(left: [Float], right: [Float]) -> Double? {
        var filters = [KWeighting(), KWeighting()]
        var integrated = IntegratedLoudness()
        var energies: [Double] = []
        var acc = 0.0
        for i in 0..<min(left.count, right.count) {
            let kl = filters[0].process(Double(left[i])), kr = filters[1].process(Double(right[i]))
            acc += kl * kl + kr * kr
            if (i + 1) % hopFrames == 0 {
                energies.append(acc / Double(hopFrames))
                acc = 0
            }
        }
        guard energies.count >= blockHops else { return nil }
        for first in 0...(energies.count - blockHops) {
            integrated.add(energies[first..<(first + blockHops)].reduce(0, +) / Double(blockHops))
        }
        return integrated.value
    }
}

/// BS.1770 K-weighting at 48 kHz: a high shelf then a high-pass.
struct KWeighting {
    private var s1 = Biquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                            a1: -1.69065929318241, a2: 0.73248077421585)
    private var s2 = Biquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
    mutating func process(_ x: Double) -> Double { s2.process(s1.process(x)) }
}

struct Biquad {
    let b0, b1, b2, a1, a2: Double
    private var z1 = 0.0, z2 = 0.0
    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }
    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// Integrated loudness by histogram (0.1 LU bins), so a two-hour service
/// costs a few kilobytes: absolute gate −70 LUFS, relative gate −10 LU.
struct IntegratedLoudness {
    private static let low = -70.0, binWidth = 0.1
    private var counts = [Int](repeating: 0, count: 800)
    private var energy = [Double](repeating: 0, count: 800)

    mutating func add(_ e: Double) {
        let l = LoudnessLeveler.lufs(e)
        guard l > Self.low else { return }
        let i = min(counts.count - 1, Int((l - Self.low) / Self.binWidth))
        counts[i] += 1
        energy[i] += e
    }

    var value: Double? {
        let n = counts.reduce(0, +)
        guard n > 0 else { return nil }
        let mean = energy.reduce(0, +) / Double(n)
        let threshold = LoudnessLeveler.lufs(mean) + LoudnessLeveler.relativeGateLU
        var c = 0, e = 0.0
        for i in counts.indices where Self.low + (Double(i) + 1) * Self.binWidth > threshold {
            c += counts[i]
            e += energy[i]
        }
        return c > 0 ? LoudnessLeveler.lufs(e / Double(c)) : nil
    }
}

/// A fixed-size store indexed by an ever-increasing time index (hop or
/// block number). An index that has been overwritten, or never written,
/// reads as nil.
struct TimeRing<T> {
    private var values: [T]
    private var stamps: [Int64]
    init(capacity: Int, empty: T) {
        values = [T](repeating: empty, count: capacity)
        stamps = [Int64](repeating: -1, count: capacity)
    }
    subscript(i: Int64) -> T? {
        get {
            guard i >= 0 else { return nil }
            let k = Int(i % Int64(values.count))
            return stamps[k] == i ? values[k] : nil
        }
        set {
            guard i >= 0, let newValue else { return }
            let k = Int(i % Int64(values.count))
            values[k] = newValue
            stamps[k] = i
        }
    }
}

import Foundation
import LanternCore
import Synchronization

/// The stream mix (plan §4.5): desk audio (delayed for lip sync) plus the
/// playlist, 48 kHz stereo, pulled once per program-clock tick so audio and
/// video share one timeline exactly.
///
/// Pulled on the render thread: no allocation, no locks. The program clock is
/// the master; the desk and playlist rings are read through drift-correcting
/// resamplers. If the desk device is gone, its ring is empty and the mix is
/// silence, never a gap.
public final class StreamMixer: @unchecked Sendable {
    public static let sampleRate = 48000

    private let desk: DriftResampler
    private let playlist: DriftResampler
    private let deskRate: AtomicFloat
    private let mixBuffer: UnsafeMutablePointer<Float>
    private let scratch: UnsafeMutablePointer<Float>
    private let maxFrames: Int

    // Gains, set from the main actor, ramped per sample here.
    public let deskTarget = AtomicFloat(0)
    public let playlistTarget = AtomicFloat(1)
    public let deskFadeSeconds = AtomicFloat(0.3)
    public let playlistFadeSeconds = AtomicFloat(3)
    /// Static trims in linear gain.
    public let deskTrim = AtomicFloat(1)
    public let playlistTrim = AtomicFloat(0.5)
    private var deskGain: Float = 0
    private var playlistGain: Float = 1

    /// Desk delay in ms (0…500), applied as extra buffering.
    public let delayMs = AtomicFloat(0)
    private static let baseLatencyFrames = 48 * 60   // 60 ms of safety

    public let mixMeter = MeterValue()

    public init(deskRing: AudioRingBuffer, deskRate: AtomicFloat, playlistRing: AudioRingBuffer, maxFramesPerPull: Int = 4800) {
        desk = DriftResampler(ring: deskRing, targetFrames: Self.baseLatencyFrames)
        playlist = DriftResampler(ring: playlistRing, targetFrames: 48 * 200)
        self.deskRate = deskRate
        maxFrames = maxFramesPerPull
        mixBuffer = .allocate(capacity: maxFramesPerPull * 2)
        scratch = .allocate(capacity: maxFramesPerPull * 2)
    }

    deinit {
        mixBuffer.deallocate()
        scratch.deallocate()
    }

    /// Frames per video frame at `fps` (1920 at 25 fps).
    public static func framesPerTick(fps: Int) -> Int { sampleRate / max(fps, 1) }

    /// Produce `frames` frames of the stream mix. The returned pointer is
    /// valid until the next call. Render thread only.
    public func pull(frames requested: Int) -> UnsafePointer<Float> {
        let frames = min(requested, maxFrames)
        desk.nominalRatio = Double(deskRate.load()) / Double(Self.sampleRate)
        desk.targetFrames = Self.baseLatencyFrames + Int(Double(delayMs.load()) * 48)

        desk.render(into: mixBuffer, frames: frames)
        playlist.render(into: scratch, frames: frames)

        let dGoal = deskTarget.load() * deskTrim.load()
        let pGoal = playlistTarget.load() * playlistTrim.load()
        let dStep = 1 / max(deskFadeSeconds.load() * 48000, 1)
        let pStep = 1 / max(playlistFadeSeconds.load() * 48000, 1)
        var dg = deskGain, pg = playlistGain
        var peak: Float = 0, sum: Float = 0
        for i in 0..<frames {
            dg = dg < dGoal ? min(dGoal, dg + dStep) : max(dGoal, dg - dStep)
            pg = pg < pGoal ? min(pGoal, pg + pStep) : max(pGoal, pg - pStep)
            for c in 0..<2 {
                let j = i * 2 + c
                // Soft clip so an overload never wraps.
                let v = mixBuffer[j] * dg + scratch[j] * pg
                let clipped = v > 1 ? 1 : v < -1 ? -1 : v
                mixBuffer[j] = clipped
                peak = max(peak, abs(clipped))
                sum += clipped * clipped
            }
        }
        deskGain = dg
        playlistGain = pg
        mixMeter.update(peak: peak, rms: frames > 0 ? (sum / Float(frames * 2)).squareRoot() : 0)
        return UnsafePointer(mixBuffer)
    }

    /// Switch the stream between playlist and desk (plan §4.5 per-scene audio).
    public func select(_ audio: SceneAudio, playlistFade: Double) {
        switch audio {
        case .playlist:
            deskFadeSeconds.store(0.3)
            playlistFadeSeconds.store(0.5)
            deskTarget.store(0)
            playlistTarget.store(1)
        case .desk:
            playlistFadeSeconds.store(Float(max(0.05, playlistFade)))
            deskFadeSeconds.store(0.3)
            playlistTarget.store(0)
            deskTarget.store(1)
        }
    }

    public var deskUnderruns: Int { desk.underruns }
    public var deskRatio: Double { desk.ratio }
}

public extension Double {
    /// dB → linear gain.
    var dbToGain: Float { Float(pow(10, self / 20)) }
}

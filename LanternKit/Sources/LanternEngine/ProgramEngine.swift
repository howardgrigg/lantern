import CoreVideo
import Foundation
import LanternAudio
import LanternCompositor
import LanternCore
import LanternOutput
import LanternSources
import Synchronization

/// The heart of the pipeline (plan §4.2). On every program-clock tick:
///
/// 1. pull one tick of the stream mix (48000 / fps frames) into the feed's
///    lock-free audio ring;
/// 2. render the program into a pooled pixel buffer;
/// 3. when the GPU finishes, fan the frame out to the preview, the stream and
///    the recorder.
///
/// Auxiliary previews (camera-only, Layout mode) render on the same thread at
/// a reduced rate, and are the first thing to slow down under thermal
/// pressure (plan §7.3). Nothing here waits on a source.
public final class ProgramEngine: @unchecked Sendable {
    public let compositor: Compositor
    public let mixer: StreamMixer
    public let feed: ProgramFeed
    public let fps: Int
    private var clock: ProgramClock?

    /// Latest program frame for the main preview.
    public let programPreview = TripleBuffer<CVPixelBuffer>()
    /// Latest camera-only frame for the camera panel and setup mode.
    public let cameraPreview = TripleBuffer<CVPixelBuffer>()
    /// The camera as the camera made it (without Lantern's correction),
    /// 960×540 about four times a second, while `cameraAnalysis` is on.
    /// For measuring exposure, white balance and focus (`CameraAnalysis`).
    public let cameraAnalysisFrames = TripleBuffer<CVPixelBuffer>()
    public let cameraAnalysis = Atomic<Bool>(false)
    private let analysisPool = PixelBufferPool(width: 960, height: 540, maxBuffers: 6)
    /// Latest Layout-mode frame.
    public let layoutPreview = TripleBuffer<CVPixelBuffer>()

    /// Small live renders of each scene for the scene buttons, in the order
    /// of `AuxState.thumbnailScenes` (up to `maxThumbnails`).
    public static let maxThumbnails = 8
    public let thumbnails: [TripleBuffer<CVPixelBuffer>] = (0..<ProgramEngine.maxThumbnails).map { _ in TripleBuffer() }
    private let thumbnailPool = PixelBufferPool(width: 480, height: 270, maxBuffers: 3 * ProgramEngine.maxThumbnails + 4)
    private var nextThumbnail = 0   // render thread only

    private let cameraPool = PixelBufferPool(width: 960, height: 540, maxBuffers: 4)
    private let layoutPool = PixelBufferPool(width: 1920, height: 1080, maxBuffers: 4)
    private let auxState = TripleBuffer<AuxState>()
    private var aux = AuxState()   // render thread only

    /// 1 = every tick; 2 = every other tick; raised under thermal pressure.
    public let previewDivider = Atomic<Int>(1)
    public let renderedFrames = Atomic<Int>(0)
    public let skippedFrames = Atomic<Int>(0)
    /// Tick-to-GPU-complete latency of program frames, in microseconds.
    /// `latencyMaxMicros` is the worst since the last `resetLatencyStats()`.
    public let latencySumMicros = Atomic<Int>(0)
    public let latencyCount = Atomic<Int>(0)
    public let latencyMaxMicros = Atomic<Int>(0)
    /// Frames that took longer than one frame interval end to end.
    public let lateFrames = Atomic<Int>(0)
    private static let timebase: (numer: UInt32, denom: UInt32) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (info.numer, info.denom)
    }()

    public struct AuxState: Sendable {
        public var cameraPreviewEnabled = false
        /// The scene being edited in Layout mode, with the layer whose matte
        /// to show (if any).
        public var layoutScene: SceneSpec?
        public var layoutMatteLayer: String?
        /// Scenes to keep thumbnails of (empty: none).
        public var thumbnailScenes: [SceneSpec] = []
        public var service = ServiceInfo.placeholder()
        public init() {}
    }

    static let cameraOnlyScene = SceneSpec(id: "camera-only", name: "Camera", audio: .desk, layers: [
        LayerSpec(id: "camera", source: .camera, frame: PixelRect(x: 0, y: 0, width: 1920, height: 1080)),
    ])

    public init(compositor: Compositor, mixer: StreamMixer, feed: ProgramFeed, fps: Int) {
        self.compositor = compositor
        self.mixer = mixer
        self.feed = feed
        self.fps = fps
    }

    public func setAux(_ s: AuxState) { auxState.publish(s) }

    public func start() {
        guard clock == nil else { return }
        let c = ProgramClock(fps: fps) { [weak self] tick in self?.tick(tick) }
        clock = c
        c.start()
    }

    public func stop() {
        clock?.stop()
        clock = nil
    }

    public var droppedTicks: Int { clock?.droppedTicks ?? 0 }

    /// Fault injection: stall the program clock (see `ProgramClock.injectStall`).
    public func injectClockStall(milliseconds: Int) { clock?.injectStall(milliseconds: milliseconds) }

    public struct LatencyStats: Sendable {
        public var averageMs: Double
        public var maxMs: Double
        public var lateFrames: Int
    }

    /// Average and worst render latency since the last call.
    public func takeLatencyStats() -> LatencyStats {
        let sum = latencySumMicros.exchange(0, ordering: .relaxed)
        let count = latencyCount.exchange(0, ordering: .relaxed)
        let mx = latencyMaxMicros.exchange(0, ordering: .relaxed)
        return LatencyStats(averageMs: count > 0 ? Double(sum) / Double(count) / 1000 : 0, maxMs: Double(mx) / 1000,
                            lateFrames: lateFrames.load(ordering: .relaxed))
    }

    private func recordLatency(since hostTime: UInt64) {
        let now = mach_absolute_time()
        guard now > hostTime else { return }
        let micros = Int((now - hostTime) * UInt64(Self.timebase.numer) / UInt64(Self.timebase.denom) / 1000)
        latencySumMicros.add(micros, ordering: .relaxed)
        latencyCount.add(1, ordering: .relaxed)
        var current = latencyMaxMicros.load(ordering: .relaxed)
        while micros > current {
            let (exchanged, original) = latencyMaxMicros.compareExchange(expected: current, desired: micros, ordering: .relaxed)
            if exchanged { break }
            current = original
        }
        if micros > 1_000_000 / max(1, fps) { lateFrames.add(1, ordering: .relaxed) }
    }

    private func tick(_ tick: ProgramClock.Tick) {
        // 1. Audio: exactly one tick's worth, every tick, even if video drops
        // and even for ticks the clock skipped (up to a second's worth), so
        // the audio timeline never has a gap.
        let frames = StreamMixer.framesPerTick(fps: tick.fps)
        for skipped in stride(from: tick.frame - Int64(min(tick.missed, tick.fps)), to: tick.frame, by: 1) {
            feed.pushAudio(mixer.pull(frames: frames), frames: frames, tick: skipped)
        }
        let samples = mixer.pull(frames: frames)
        feed.pushAudio(samples, frames: frames, tick: tick.frame)

        // 2. Program video.
        let rendered = compositor.renderProgram(tick: tick) { [weak self] frame in
            guard let self else { return }
            self.recordLatency(since: frame.hostTime)
            self.programPreview.publish(frame.pixelBuffer)
            self.feed.deliver(pixelBuffer: frame.pixelBuffer, tick: frame.frameNumber, fps: frame.fps)
        }
        if rendered { renderedFrames.add(1, ordering: .relaxed) } else { skippedFrames.add(1, ordering: .relaxed) }

        // 3. Auxiliary previews at a reduced rate.
        let (a, isNew) = auxState.latest()
        if isNew, let a { aux = a }
        let divider = max(1, previewDivider.load(ordering: .relaxed)) * 2
        // Thumbnails: one scene every other tick, round-robin (about 2 fps
        // each for six scenes at 25 fps). Off when the Mac is hot.
        if !aux.thumbnailScenes.isEmpty, divider <= 2, tick.frame % 2 == 1 {
            let count = min(aux.thumbnailScenes.count, Self.maxThumbnails)
            let i = nextThumbnail % count
            nextThumbnail = (i + 1) % count
            let slot = thumbnails[i]
            compositor.renderAuxiliary(aux.thumbnailScenes[i], service: aux.service, pool: thumbnailPool) { pb in
                slot.publish(pb)
            }
        }
        if cameraAnalysis.load(ordering: .relaxed), tick.frame % Int64(max(1, tick.fps / 4)) == 0 {
            compositor.renderAuxiliary(Self.cameraOnlyScene, service: aux.service, pool: analysisPool, corrected: false) { [weak self] pb in
                self?.cameraAnalysisFrames.publish(pb)
            }
        }
        guard tick.frame % Int64(divider) == 0 else { return }
        if aux.cameraPreviewEnabled {
            compositor.renderAuxiliary(Self.cameraOnlyScene, service: aux.service, pool: cameraPool) { [weak self] pb in
                self?.cameraPreview.publish(pb)
            }
        }
        if let scene = aux.layoutScene {
            compositor.renderAuxiliary(scene, service: aux.service, pool: layoutPool, showMatteFor: aux.layoutMatteLayer) { [weak self] pb in
                self?.layoutPreview.publish(pb)
            }
        }
    }
}

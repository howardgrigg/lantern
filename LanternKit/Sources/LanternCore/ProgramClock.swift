import Foundation
import Synchronization

/// The single program clock (plan §4.2). Ticks at the output frame rate from a
/// high-priority dispatch timer scheduled against absolute deadlines, so it
/// doesn't drift with the screen refresh or with how long a tick took.
///
/// A tick that runs late doesn't cause a burst of catch-up ticks: missed
/// ticks are counted as dropped and the clock moves on. Sources never block
/// it, because the compositor only reads their latest frame.
public final class ProgramClock: @unchecked Sendable {
    public struct Tick: Sendable {
        /// Frame number since start; presentation time is frame / fps.
        public var frame: Int64
        public var fps: Int
        public var hostTime: UInt64
        /// Ticks skipped just before this one because the clock ran late.
        /// Their video is gone, but their audio must still be pulled, or
        /// the audio timeline gets a gap (a recording's AAC track closes it
        /// up, putting the audio a frame early from then on).
        public var missed: Int = 0
        public init(frame: Int64, fps: Int, hostTime: UInt64, missed: Int = 0) {
            self.frame = frame
            self.fps = fps
            self.hostTime = hostTime
            self.missed = missed
        }
        public var presentationSeconds: Double { Double(frame) / Double(fps) }
    }

    public let fps: Int
    private let queue: DispatchQueue
    private var timer: (any DispatchSourceTimer)?
    private var startNanos: UInt64 = 0
    private var frame: Int64 = 0
    private let dropped = Atomic<Int>(0)
    private let busy = Atomic<Bool>(false)
    private let handler: @Sendable (Tick) -> Void

    public init(fps: Int, label: String = "Lantern.ProgramClock", handler: @escaping @Sendable (Tick) -> Void) {
        self.fps = max(1, fps)
        self.handler = handler
        queue = DispatchQueue(label: label, qos: .userInteractive, autoreleaseFrequency: .workItem)
    }

    public var droppedTicks: Int { dropped.load(ordering: .relaxed) }

    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            startNanos = DispatchTime.now().uptimeNanoseconds
            frame = 0
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let interval = 1_000_000_000 / UInt64(fps)
            t.schedule(deadline: .now(), repeating: .nanoseconds(Int(interval)), leeway: .microseconds(500))
            t.setEventHandler { [weak self] in self?.fire() }
            timer = t
            t.resume()
        }
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    private func fire() {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now &- startNanos
        // Which frame should be on screen now, from wall time; skip any we
        // missed rather than queueing them.
        let due = Int64(Double(elapsed) * Double(fps) / 1e9)
        let (next, missed) = Self.advance(from: frame, due: due)
        if missed > 0 { dropped.add(missed, ordering: .relaxed) }
        frame = next
        handler(Tick(frame: frame, fps: fps, hostTime: mach_absolute_time(), missed: missed))
    }

    /// The next frame, and how many were skipped to get there.
    static func advance(from frame: Int64, due: Int64) -> (frame: Int64, missed: Int) {
        let next = max(frame + 1, due)
        return (next, Int(next - frame - 1))
    }

    /// Fault injection: block the clock's queue, as a stall would, so the
    /// next tick finds it has missed some.
    public func injectStall(milliseconds: Int) {
        queue.async { usleep(useconds_t(milliseconds * 1000)) }
    }
}

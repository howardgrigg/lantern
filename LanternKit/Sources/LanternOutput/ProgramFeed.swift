@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import LanternCore
import Synchronization

/// Something that takes the finished program: the stream and the recorder.
public protocol ProgramSink: AnyObject, Sendable {
    func consume(video: CMSampleBuffer)
    func consume(audio: AVAudioPCMBuffer, at time: CMTime)
}

/// Joins program video (from the compositor's completion handler) and program
/// audio (pulled on the render thread) and fans both out to the sinks (plan
/// §4.2).
///
/// Timing: every program tick pulls exactly one tick of audio, and the render
/// thread tags it with the tick number in `ticks` as it goes into the ring.
/// A session (Go Live, Resume) starts at the first video tick delivered after
/// `reset()`, and both audio and video timestamps are counted in ticks from
/// there. So audio and video share one clock and start together, sample
/// accurately, however long the engine ran before going live.
///
/// The render thread only writes floats and two integers; sample buffers are
/// built here, on the feed's own queue.
public final class ProgramFeed: @unchecked Sendable {
    public static let sampleRate = 48000
    public let audioRing = AudioRingBuffer(capacityFrames: 48000 * 2, channels: 2)
    /// (tick number, frames) for each tick of audio in `audioRing`, in order.
    private let ticks = PairRing(capacity: 256)
    private let sinks = Mutex<[any ProgramSink]>([])
    private let queue = DispatchQueue(label: "Lantern.ProgramFeed", qos: .userInteractive)
    // Queue only:
    private var baseTick: Int64?
    private var formatDescription: CMVideoFormatDescription?
    private var lastWidth = 0, lastHeight = 0
    private let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 48000 * 2 * 2)

    public let framesDelivered = Atomic<Int>(0)
    public let framesDropped = Atomic<Int>(0)
    /// Ticks of audio dropped because the feed queue fell more than ~2 s behind.
    public let audioTicksDropped = Atomic<Int>(0)

    public init() {}
    deinit { scratch.deallocate() }

    public func add(_ sink: any ProgramSink) { sinks.withLock { $0.append(sink) } }
    public func remove(_ sink: any ProgramSink) { sinks.withLock { $0.removeAll { $0 === sink } } }
    public var hasSinks: Bool { sinks.withLock { !$0.isEmpty } }

    /// Render thread: this tick's audio. No allocation, no locks. A tick is
    /// written whole or not at all, so the tags always match the samples.
    public func pushAudio(_ samples: UnsafePointer<Float>, frames: Int, tick: Int64) {
        guard audioRing.availableToWrite >= frames, !ticks.isFull else {
            audioTicksDropped.add(1, ordering: .relaxed)
            return
        }
        audioRing.write(samples, frames: frames)
        ticks.push(tick, Int64(frames))
    }

    /// Metal completion thread: the finished frame for `tick`.
    public func deliver(pixelBuffer: CVPixelBuffer, tick: Int64, fps: Int) {
        let pb = UnsafeSendable(pixelBuffer)
        queue.async { [self] in
            let current = sinks.withLock { $0 }
            guard !current.isEmpty else {
                // Nobody's listening: keep the ring empty and the next
                // session's start open.
                discardAudio(before: .max)
                baseTick = nil
                return
            }
            if baseTick == nil {
                baseTick = tick
                discardAudio(before: tick)
            }
            guard let base = baseTick, tick >= base else { return }
            // Audio first (everything up to and including this tick), so the
            // encoders never see video ahead of its audio.
            deliverAudio(through: tick, base: base, fps: fps, to: current)
            guard let sb = makeSampleBuffer(pb.value, frame: tick - base, fps: fps) else {
                framesDropped.add(1, ordering: .relaxed)
                return
            }
            for s in current { s.consume(video: sb) }
            framesDelivered.add(1, ordering: .relaxed)
        }
    }

    /// Start a new session: timestamps restart from zero at the next frame.
    public func reset() {
        queue.async { [self] in baseTick = nil }
    }

    /// Wait until everything queued so far has been handed to the sinks.
    public func flush() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { c.resume() }
        }
    }

    private func discardAudio(before tick: Int64) {
        while let (t, n) = ticks.peek(), t < tick {
            audioRing.skip(Int(n))
            ticks.pop()
        }
    }

    private func deliverAudio(through tick: Int64, base: Int64, fps: Int, to current: [any ProgramSink]) {
        discardAudio(before: base)
        let perTick = Int64(Self.sampleRate / max(1, fps))
        // Gather contiguous ticks into one buffer; a gap (dropped audio)
        // starts a new buffer so each carries the right timestamp.
        while let (first, _) = ticks.peek(), first <= tick {
            var frames = 0
            var expected = first
            let capacity = 48000 * 2
            while let (t, n) = ticks.peek(), t == expected, t <= tick, frames + Int(n) <= capacity {
                frames += audioRing.read(into: scratch.advanced(by: frames * 2), frames: Int(n))
                ticks.pop()
                expected += 1
            }
            guard frames > 0 else {
                // Shouldn't happen; drop the stuck tag rather than spin.
                ticks.pop()
                continue
            }
            guard let audioFormat, let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(frames)),
                  let channels = buffer.floatChannelData else { return }
            for i in 0..<frames {
                channels[0][i] = scratch[i * 2]
                channels[1][i] = scratch[i * 2 + 1]
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            let time = CMTime(value: (first - base) * perTick, timescale: CMTimeScale(Self.sampleRate))
            for s in current { s.consume(audio: buffer, at: time) }
        }
    }

    private func makeSampleBuffer(_ pb: CVPixelBuffer, frame: Int64, fps: Int) -> CMSampleBuffer? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if formatDescription == nil || w != lastWidth || h != lastHeight {
            var fd: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fd) == noErr else { return nil }
            formatDescription = fd
            lastWidth = w
            lastHeight = h
        }
        guard let formatDescription else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                                        presentationTimeStamp: CMTime(value: frame, timescale: CMTimeScale(fps)),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: formatDescription,
                                                              sampleTiming: &timing, sampleBufferOut: &sb)
        return status == noErr ? sb : nil
    }
}


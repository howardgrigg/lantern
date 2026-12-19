@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import LanternCore
@testable import LanternOutput
import Synchronization
import Testing

final class RecordingSink: ProgramSink, @unchecked Sendable {
    struct Audio { var time: CMTime; var frames: Int; var firstSample: Float }
    let video = Mutex<[CMTime]>([])
    let audio = Mutex<[Audio]>([])
    func consume(video sb: CMSampleBuffer) { video.withLock { $0.append(sb.presentationTimeStamp) } }
    func consume(audio buf: AVAudioPCMBuffer, at time: CMTime) {
        let first = buf.floatChannelData?[0][0] ?? -1
        audio.withLock { $0.append(.init(time: time, frames: Int(buf.frameLength), firstSample: first)) }
    }
}

@Suite struct ProgramFeedTests {
    static func pixelBuffer() -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_32BGRA, nil, &pb)
        return pb
    }

    /// Push one tick of audio whose samples all equal the tick number, so we
    /// can tell which tick a buffer starts with.
    static func push(_ feed: ProgramFeed, tick: Int64, fps: Int) {
        let n = 48000 / fps
        let samples = [Float](repeating: Float(tick), count: n * 2)
        samples.withUnsafeBufferPointer { feed.pushAudio($0.baseAddress!, frames: n, tick: tick) }
    }

    @Test func sessionStartsAudioAndVideoTogether() async throws {
        let feed = ProgramFeed()
        let fps = 25
        let pb = try #require(Self.pixelBuffer())
        // The engine has been running for a while with nobody listening.
        for t in Int64(0)..<1000 {
            Self.push(feed, tick: t, fps: fps)
            feed.deliver(pixelBuffer: pb, tick: t, fps: fps)
        }
        await feed.flush()

        // Go live at tick 1000.
        let sink = RecordingSink()
        feed.reset()
        feed.add(sink)
        Self.push(feed, tick: 1000, fps: fps)
        Self.push(feed, tick: 1001, fps: fps)   // audio runs ahead of video; it's held, not sent early
        feed.deliver(pixelBuffer: pb, tick: 1000, fps: fps)
        await feed.flush()
        let v = sink.video.withLock { $0 }
        let a = sink.audio.withLock { $0 }
        #expect(v.first == CMTime(value: 0, timescale: 25))
        #expect(a.first?.time == CMTime(value: 0, timescale: 48000))
        #expect(a.first?.firstSample == 1000)
        #expect(a.count == 1)   // the future tick isn't sent ahead of its video
    }

    @Test func audioStaysContiguousAndLockedToVideo() async throws {
        let feed = ProgramFeed()
        let fps = 25
        let pb = try #require(Self.pixelBuffer())
        let sink = RecordingSink()
        feed.add(sink)
        feed.reset()
        // Audio runs one tick ahead of video, and video skips tick 50 (a
        // dropped render): audio must still be continuous.
        Self.push(feed, tick: 0, fps: fps)
        for t in Int64(0)..<200 {
            Self.push(feed, tick: t + 1, fps: fps)
            if t != 50 { feed.deliver(pixelBuffer: pb, tick: t, fps: fps) }
            // Let delivery keep up, as it does at a real 25 fps; a tight loop
            // can fill the audio ring, which (correctly) drops whole ticks.
            if t % 10 == 9 { await feed.flush() }
        }
        await feed.flush()
        #expect(feed.audioTicksDropped.load(ordering: .relaxed) == 0)
        let a = sink.audio.withLock { $0 }
        var expected: Int64 = 0
        for chunk in a {
            #expect(chunk.time.value == expected)
            #expect(chunk.firstSample == Float(expected / 1920))
            expected += Int64(chunk.frames)
        }
        #expect(expected == 200 * 1920)
        let v = sink.video.withLock { $0 }
        #expect(v.count == 199)
        #expect(v.last == CMTime(value: 199, timescale: 25))
    }

    @Test func secondSessionRestartsFromZero() async throws {
        let feed = ProgramFeed()
        let pb = try #require(Self.pixelBuffer())
        let first = RecordingSink()
        feed.add(first)
        feed.reset()
        for t in Int64(0)..<10 { Self.push(feed, tick: t, fps: 25); feed.deliver(pixelBuffer: pb, tick: t, fps: 25) }
        await feed.flush()
        feed.remove(first)
        for t in Int64(10)..<20 { Self.push(feed, tick: t, fps: 25); feed.deliver(pixelBuffer: pb, tick: t, fps: 25) }
        await feed.flush()
        let second = RecordingSink()
        feed.reset()
        feed.add(second)
        for t in Int64(20)..<30 { Self.push(feed, tick: t, fps: 25); feed.deliver(pixelBuffer: pb, tick: t, fps: 25) }
        await feed.flush()
        #expect(second.video.withLock { $0.first } == CMTime(value: 0, timescale: 25))
        #expect(second.audio.withLock { $0.first?.firstSample } == 20)
    }
}

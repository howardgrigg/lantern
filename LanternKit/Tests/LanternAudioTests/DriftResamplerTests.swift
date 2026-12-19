import Foundation
@testable import LanternAudio
import LanternCore
import Testing

@Suite struct DriftResamplerTests {
    /// Simulates a device writing at `inputRate` while we read 1920 frames
    /// per 25 fps tick, for `seconds`. Returns the resampler.
    func simulate(inputRate: Double, nominal: Double = 1, seconds: Int = 120, delayFrames: Int = 0) -> (DriftResampler, [Int]) {
        let ring = AudioRingBuffer(capacityFrames: 48000 * 2, channels: 2)
        let r = DriftResampler(ring: ring, targetFrames: 2880 + delayFrames, nominalRatio: nominal)
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 1920 * 2)
        defer { out.deallocate() }
        var produced = 0.0
        var fills: [Int] = []
        let chunk = [Float](repeating: 0.25, count: 4096 * 2)
        for tick in 0..<(seconds * 25) {
            // The device delivers in 512-frame blocks at its own rate.
            produced += inputRate / 25
            while produced >= 512 {
                chunk.withUnsafeBufferPointer { _ = ring.write($0.baseAddress!, frames: 512) }
                produced -= 512
            }
            // Measure before the read, as the controller does.
            if tick % 25 == 0 { fills.append(ring.availableToRead) }
            r.render(into: out, frames: 1920)
        }
        return (r, fills)
    }

    @Test func holdsFillWithFastDevice() {
        // A device 100 ppm fast.
        let (r, fills) = simulate(inputRate: 48004.8)
        let tail = fills.suffix(30)
        let avg = Double(tail.reduce(0, +)) / Double(tail.count)
        #expect(abs(avg - 2880) < 1200, "fill drifted to \(avg) \(fills) underruns \(r.underruns) resyncs \(r.resyncs) ratio \(r.ratio)")
        #expect(r.ratio > 1)
        #expect(r.underruns <= 1)
    }

    @Test func holdsFillWithSlowDevice() {
        let (r, fills) = simulate(inputRate: 47995.2)
        let tail = fills.suffix(30)
        let avg = Double(tail.reduce(0, +)) / Double(tail.count)
        #expect(abs(avg - 2880) < 1200, "fill drifted to \(avg) \(fills) underruns \(r.underruns) resyncs \(r.resyncs) ratio \(r.ratio)")
        #expect(r.ratio < 1)
    }

    @Test func convertsFrom44k1() {
        let (r, fills) = simulate(inputRate: 44100, nominal: 44100.0 / 48000.0, seconds: 60)
        let tail = fills.suffix(20)
        let avg = Double(tail.reduce(0, +)) / Double(tail.count)
        #expect(abs(avg - 2880) < 1500, "fill \(avg)")
        #expect(r.underruns <= 2)
    }

    @Test func silenceWhenEmpty() {
        let ring = AudioRingBuffer(capacityFrames: 9600, channels: 2)
        let r = DriftResampler(ring: ring, targetFrames: 2880)
        var out = [Float](repeating: 9, count: 1920 * 2)
        out.withUnsafeMutableBufferPointer { r.render(into: $0.baseAddress!, frames: 1920) }
        #expect(out.allSatisfy { $0 == 0 })
    }

    @Test func mixerFollowsSceneAudio() {
        let desk = AudioRingBuffer(capacityFrames: 48000, channels: 2)
        let playlist = AudioRingBuffer(capacityFrames: 48000, channels: 2)
        let mixer = StreamMixer(deskRing: desk, deskRate: AtomicFloat(48000), playlistRing: playlist)
        let ones = [Float](repeating: 0.5, count: 48000 * 2)
        mixer.playlistTrim.store(1)
        mixer.select(.desk, playlistFade: 0.1)
        var last: Float = 0
        for _ in 0..<50 {
            ones.withUnsafeBufferPointer { _ = desk.write($0.baseAddress!, frames: 1920) }
            let p = mixer.pull(frames: 1920)
            last = p[1919 * 2]
        }
        #expect(abs(last - 0.5) < 0.01)
    }
}

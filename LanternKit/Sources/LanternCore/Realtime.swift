import Foundation
import Synchronization

/// Lock-free "latest value" slot between one producer thread and one consumer
/// thread (plan §4.2: the compositor pulls the latest frame, never queues).
///
/// Classic triple buffer: the producer owns `back`, the consumer owns `front`,
/// and `middle` is swapped atomically. Each slot is touched only by the side
/// that currently owns its index, so no locks are needed. The consumer never
/// blocks: if nothing new arrived it keeps its current value.
public final class TripleBuffer<Value>: @unchecked Sendable {
    // Bits 0-1: middle index. Bit 2: "middle holds something new".
    private let state: Atomic<Int>
    private let slots: UnsafeMutablePointer<Value?>
    private var backIndex = 1     // producer only
    private var frontIndex = 2    // consumer only

    public init() {
        slots = .allocate(capacity: 3)
        slots.initialize(repeating: nil, count: 3)
        state = Atomic(0)
    }

    deinit {
        slots.deinitialize(count: 3)
        slots.deallocate()
    }

    /// Producer: publish a new value. Replaces anything not yet consumed.
    public func publish(_ value: Value) {
        slots[backIndex] = value
        let old = state.exchange(backIndex | 4, ordering: .acquiringAndReleasing)
        backIndex = old & 3
        // Drop our reference to the stale value promptly, so pooled pixel
        // buffers return to their pool.
        slots[backIndex] = nil
    }

    /// Consumer: the newest value, and whether it is new since the last call.
    public func latest() -> (value: Value?, isNew: Bool) {
        guard state.load(ordering: .acquiring) & 4 != 0 else { return (slots[frontIndex], false) }
        let old = state.exchange(frontIndex, ordering: .acquiringAndReleasing)
        frontIndex = old & 3
        return (slots[frontIndex], true)
    }

    /// Consumer: forget the current value (e.g. when a source is lost).
    public func clearFront() { slots[frontIndex] = nil }
}

/// Single-producer single-consumer ring of interleaved Float samples, for
/// audio between threads. Never allocates or locks after init.
public final class AudioRingBuffer: @unchecked Sendable {
    public let capacity: Int        // in frames
    public let channels: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)   // total frames written
    private let readIndex = Atomic<Int>(0)    // total frames read

    public init(capacityFrames: Int, channels: Int) {
        capacity = max(1, capacityFrames)
        self.channels = max(1, channels)
        storage = .allocate(capacity: capacity * self.channels)
        storage.initialize(repeating: 0, count: capacity * self.channels)
    }

    deinit { storage.deallocate() }

    public var availableToRead: Int {
        writeIndex.load(ordering: .acquiring) - readIndex.load(ordering: .acquiring)
    }

    public var availableToWrite: Int { capacity - availableToRead }

    /// Producer. Writes up to `frames` interleaved frames; returns how many fit.
    @discardableResult
    public func write(_ src: UnsafePointer<Float>, frames: Int) -> Int {
        produce(frames) { i, dst in
            for c in 0..<channels { storage[dst + c] = src[i * channels + c] }
        }
    }

    /// Producer: write a stereo pair from two channel pointers. Realtime-safe
    /// (no array allocation).
    @discardableResult
    public func writeStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int, gain: Float = 1) -> Int {
        produce(frames) { i, dst in
            storage[dst] = left[i] * gain
            if channels > 1 { storage[dst + 1] = right[i] * gain }
        }
    }

    /// Reserves space for up to `frames` frames, calls `fill(frame, offset)`
    /// for each with the frame's offset into `storage`, then publishes them.
    /// Inlined, so the closure costs nothing on the audio thread.
    @inline(__always)
    private func produce(_ frames: Int, _ fill: (Int, Int) -> Void) -> Int {
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        let n = min(frames, capacity - (w - r))
        guard n > 0 else { return 0 }
        for i in 0..<n { fill(i, ((w + i) % capacity) * channels) }
        writeIndex.store(w + n, ordering: .releasing)
        return n
    }

    /// Consumer. Reads up to `frames` frames; returns how many were read.
    @discardableResult
    public func read(into dst: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let n = min(frames, w - r)
        guard n > 0 else { return 0 }
        for i in 0..<n {
            let src = ((r + i) % capacity) * channels
            for c in 0..<channels { dst[i * channels + c] = storage[src + c] }
        }
        readIndex.store(r + n, ordering: .releasing)
        return n
    }

    /// Consumer: look at frame `offset` ahead of the read position without
    /// consuming it. Returns 0 past the end. Used by the resampler.
    public func peek(frame offset: Int, channel: Int) -> Float {
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        guard offset >= 0, r + offset < w else { return 0 }
        return storage[((r + offset) % capacity) * channels + min(channel, channels - 1)]
    }

    /// Consumer: drop `frames` frames.
    public func skip(_ frames: Int) {
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        readIndex.store(r + min(max(0, frames), w - r), ordering: .releasing)
    }
}

/// A Float shared between threads without locks (meters, gains).
public final class AtomicFloat: Sendable {
    private let bits: Atomic<UInt32>
    public init(_ value: Float = 0) { bits = Atomic(value.bitPattern) }
    public var value: Float {
        get { Float(bitPattern: bits.load(ordering: .relaxed)) }
        set { bits.store(newValue.bitPattern, ordering: .relaxed) }
    }
    public func store(_ v: Float) { bits.store(v.bitPattern, ordering: .relaxed) }
    public func load() -> Float { Float(bitPattern: bits.load(ordering: .relaxed)) }
}

/// Peak and RMS for one meter, written by the audio path, read by the UI.
public final class MeterValue: Sendable {
    public let peak = AtomicFloat()
    public let rms = AtomicFloat()
    public init() {}

    /// Peak-hold with decay, so short transients stay visible to the UI poll.
    public func update(peak p: Float, rms r: Float) {
        let decayed = peak.load() * 0.85
        peak.store(max(p, decayed))
        rms.store(r)
    }

    public var peakDB: Float { Self.db(peak.load()) }
    public var rmsDB: Float { Self.db(rms.load()) }

    public static func db(_ linear: Float) -> Float { linear > 0.000_01 ? 20 * log10(linear) : -100 }
}

/// Single-producer single-consumer queue of Int64 pairs (no locks, no
/// allocation after init). The program feed uses it to tag each tick's audio
/// in the sample ring with its tick number, so audio and video timestamps
/// come from the same clock.
public final class PairRing: @unchecked Sendable {
    public let capacity: Int
    private let a: UnsafeMutablePointer<Int64>
    private let b: UnsafeMutablePointer<Int64>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
        a = .allocate(capacity: self.capacity)
        b = .allocate(capacity: self.capacity)
        a.initialize(repeating: 0, count: self.capacity)
        b.initialize(repeating: 0, count: self.capacity)
    }

    deinit {
        a.deallocate()
        b.deallocate()
    }

    public var count: Int { writeIndex.load(ordering: .acquiring) - readIndex.load(ordering: .acquiring) }
    public var isFull: Bool { count >= capacity }

    /// Producer. Returns false (and stores nothing) when full.
    @discardableResult
    public func push(_ first: Int64, _ second: Int64) -> Bool {
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        guard w - r < capacity else { return false }
        a[w % capacity] = first
        b[w % capacity] = second
        writeIndex.store(w + 1, ordering: .releasing)
        return true
    }

    /// Consumer: the oldest pair without removing it.
    public func peek() -> (Int64, Int64)? {
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        guard r < w else { return nil }
        return (a[r % capacity], b[r % capacity])
    }

    /// Consumer: remove the oldest pair.
    public func pop() {
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        guard r < w else { return }
        readIndex.store(r + 1, ordering: .releasing)
    }
}

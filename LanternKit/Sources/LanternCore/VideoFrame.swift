import CoreVideo
import Foundation
import Synchronization

/// A frame from a source, as the compositor sees it.
public struct VideoFrame: @unchecked Sendable {
    public enum Layout: Sendable {
        /// 32-bit BGRA, one texel per pixel.
        case bgra
        /// UYVY 4:2:2 bytes stored in a BGRA buffer half the image's width:
        /// each texel holds U Y0 V Y1. The compositor converts it to RGB in a
        /// shader (plan §4.3: request UYVY, convert in Metal).
        case uyvyPacked
    }

    public let pixelBuffer: CVPixelBuffer
    public let layout: Layout
    /// The image size in pixels (for UYVY, twice the buffer's width).
    public let width: Int
    public let height: Int
    public let sequence: UInt64

    public init(pixelBuffer: CVPixelBuffer, layout: Layout, width: Int, height: Int, sequence: UInt64) {
        self.pixelBuffer = pixelBuffer
        self.layout = layout
        self.width = width
        self.height = height
        self.sequence = sequence
    }
}

/// How a source's picture should be treated on air (plan §7.3).
public enum SourceSignal: UInt8, Sendable {
    /// Frames arriving.
    case live = 0
    /// No new frames for a moment: hold the last one, badge it in preview only.
    case holding = 1
    /// Gone long enough to give up: show the slate (camera) or hide (slides).
    case lost = 2
    /// Never connected.
    case none = 3
}

/// The contract between a video source and the compositor.
public protocol VideoSource: AnyObject, Sendable {
    /// Called only from the render thread. Never blocks.
    func latestFrame() -> VideoFrame?
    var signal: SourceSignal { get }
}

/// A source whose frames are pushed in from elsewhere. Sources compose one of
/// these rather than re-implementing the hand-off.
public final class FrameMailbox: VideoSource, @unchecked Sendable {
    private let buffer = TripleBuffer<VideoFrame>()
    private let signalBits = Atomic<UInt8>(SourceSignal.none.rawValue)
    private let lastFrameNanos = Atomic<UInt64>(0)
    private var current: VideoFrame?       // render thread only

    public init() {}

    public func post(_ frame: VideoFrame) {
        buffer.publish(frame)
        lastFrameNanos.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
        signalBits.store(SourceSignal.live.rawValue, ordering: .relaxed)
    }

    public func latestFrame() -> VideoFrame? {
        let (value, isNew) = buffer.latest()
        if isNew { current = value }
        if signal == .lost {
            return nil
        }
        return current
    }

    public var signal: SourceSignal {
        get { SourceSignal(rawValue: signalBits.load(ordering: .relaxed)) ?? .none }
        set { signalBits.store(newValue.rawValue, ordering: .relaxed) }
    }

    /// Seconds since the last frame arrived, or nil if none ever did.
    public var secondsSinceLastFrame: Double? {
        let last = lastFrameNanos.load(ordering: .relaxed)
        guard last > 0 else { return nil }
        return Double(DispatchTime.now().uptimeNanoseconds &- last) / 1e9
    }

    /// Applies the hold/lost thresholds (plan §4.3 watchdog). Call about
    /// once a second from the owning source.
    public func updateWatchdog(holdAfter: Double = 1, loseAfter: Double = 10) -> SourceSignal {
        guard let age = secondsSinceLastFrame else { return signal }
        let s: SourceSignal = age > loseAfter ? .lost : age > holdAfter ? .holding : .live
        signal = s
        return s
    }
}

/// An IOSurface-backed, Metal-compatible pixel buffer pool with a hard cap,
/// so a slow consumer can't make memory grow (plan §7.3 memory growth).
public final class PixelBufferPool: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let maxBuffers: Int
    private let pool: CVPixelBufferPool?

    public init(width: Int, height: Int, pixelFormat: OSType = kCVPixelFormatType_32BGRA, maxBuffers: Int = 6) {
        self.width = width
        self.height = height
        self.maxBuffers = maxBuffers
        var attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        if pixelFormat == kCVPixelFormatType_32BGRA {
            attrs[kCVPixelBufferCGImageCompatibilityKey as String] = true
        }
        let poolAttrs: [String: Any] = [kCVPixelBufferPoolMinimumBufferCountKey as String: 2]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &p)
        pool = p
    }

    /// A buffer, or nil if the pool is at its cap (drop the frame instead of
    /// queueing) or allocation failed.
    public func make() -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: maxBuffers] as CFDictionary
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &pb)
        guard status == kCVReturnSuccess else { return nil }
        return pb
    }
}

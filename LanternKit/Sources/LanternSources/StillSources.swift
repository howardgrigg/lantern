import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import ImageIO
import LanternCore

/// A source that always shows the same picture: fixtures for tests, the
/// "sample slide" in Layout mode, and the camera stand-in in spikes.
public final class StillSource: VideoSource, @unchecked Sendable {
    private let frame: VideoFrame?
    public init(frame: VideoFrame?) { self.frame = frame }
    public convenience init(image: CGImage?) {
        self.init(frame: image.flatMap { PixelBuffers.make(from: $0) }.map {
            VideoFrame(pixelBuffer: $0, layout: .bgra, width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0), sequence: 1)
        })
    }
    public func latestFrame() -> VideoFrame? { frame }
    public var signal: SourceSignal { frame == nil ? .none : .live }
}

/// A moving test pattern (bars plus a sweeping line and frame counter), so a
/// stream test shows motion and timing. Generates on a background timer.
public final class TestPatternSource: VideoSource, @unchecked Sendable {
    public let mailbox = FrameMailbox()
    private let pool: PixelBufferPool
    private var timer: (any DispatchSourceTimer)?
    private var n: UInt64 = 0
    private let label: String

    public init(width: Int = 1920, height: Int = 1080, fps: Int = 25, label: String = "LANTERN TEST") {
        pool = PixelBufferPool(width: width, height: height, maxBuffers: 4)
        self.label = label
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Lantern.TestPattern", qos: .userInitiated))
        t.schedule(deadline: .now(), repeating: 1.0 / Double(fps))
        t.setEventHandler { [weak self] in self?.render() }
        timer = t
        t.resume()
    }

    deinit { timer?.cancel() }

    public func latestFrame() -> VideoFrame? { mailbox.latestFrame() }
    public var signal: SourceSignal { mailbox.signal }

    private func render() {
        guard let pb = pool.make() else { return }
        n += 1
        PixelBuffers.draw(into: pb) { ctx, w, h in
            let bars: [(CGFloat, CGFloat, CGFloat)] = [(0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0),
                                                       (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75)]
            let bw = CGFloat(w) / CGFloat(bars.count)
            for (i, c) in bars.enumerated() {
                ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
                ctx.fill(CGRect(x: CGFloat(i) * bw, y: 0, width: bw + 1, height: CGFloat(h)))
            }
            let x = CGFloat(n % 100) / 100 * CGFloat(w)
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: x, y: 0, width: 8, height: CGFloat(h)))
            TextRasterizer.draw("\(label)  \(n)", in: ctx, rect: CGRect(x: 0, y: CGFloat(h) * 0.42, width: CGFloat(w), height: 120),
                                style: TextStyle(size: 80, weight: "bold"), flipped: false)
        }
        mailbox.post(VideoFrame(pixelBuffer: pb, layout: .bgra, width: pool.width, height: pool.height, sequence: n))
    }
}

/// Loads images for image layers, from the scenes folder.
public enum ImageSource {
    public static func load(named name: String, in folder: URL) -> CGImage? {
        let url = folder.appending(path: name)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    public static func load(url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

public enum PixelBuffers {
    public static func make(width: Int, height: Int) -> CVPixelBuffer? {
        PixelBufferPool(width: width, height: height, maxBuffers: 1).make()
    }

    public static func make(from image: CGImage) -> CVPixelBuffer? {
        guard let pb = make(width: image.width, height: image.height) else { return nil }
        draw(into: pb) { ctx, w, h in ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        return pb
    }

    /// Draw with Core Graphics into a BGRA pixel buffer (origin bottom-left).
    public static func draw(into pb: CVPixelBuffer, _ body: (CGContext, Int, Int) -> Void) {
        withContext(pb, lock: []) { ctx in body(ctx, ctx.width, ctx.height) }
    }

    /// A CGImage copy of a BGRA pixel buffer (for tests and reference stills).
    public static func image(from pb: CVPixelBuffer) -> CGImage? {
        withContext(pb, lock: .readOnly) { $0.makeImage() } ?? nil
    }

    /// A Core Graphics context over a BGRA pixel buffer's memory, valid only
    /// inside `body` (the buffer is locked for that long).
    private static func withContext<T>(_ pb: CVPixelBuffer, lock: CVPixelBufferLockFlags, _ body: (CGContext) -> T) -> T? {
        CVPixelBufferLockBaseAddress(pb, lock)
        defer { CVPixelBufferUnlockBaseAddress(pb, lock) }
        guard let base = CVPixelBufferGetBaseAddress(pb),
              let ctx = CGContext(data: base, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        return body(ctx)
    }
}

/// Core Text → pixels, for the pre-service title and countdown (plan §4.1
/// TextSource). The compositor caches the result per layer and only
/// re-renders when the string changes (once a second for the countdown).
public enum TextRasterizer {
    public static func font(for style: TextStyle) -> CTFont {
        let weight: CGFloat = switch style.weight.lowercased() {
        case "light": -0.4
        case "medium": 0.23
        case "semibold": 0.3
        case "bold": 0.4
        case "heavy", "black": 0.56
        default: 0
        }
        var traits: [CFString: Any] = [kCTFontWeightTrait: weight]
        _ = traits
        let family = style.font
        var attrs: [CFString: Any] = [kCTFontSizeAttribute: style.size]
        if family.hasPrefix("SF Pro") || family == "System" || family.isEmpty {
            // The system font isn't addressable by family name.
            let sys = CTFontCreateUIFontForLanguage(.system, style.size, nil)
                ?? CTFontCreateWithName("Helvetica Neue" as CFString, style.size, nil)
            traits = [kCTFontWeightTrait: weight]
            attrs[kCTFontTraitsAttribute] = traits
            attrs[kCTFontFamilyNameAttribute] = CTFontCopyFamilyName(sys)
        } else {
            attrs[kCTFontFamilyNameAttribute] = family
            attrs[kCTFontTraitsAttribute] = [kCTFontWeightTrait: weight]
        }
        if style.monospacedDigits {
            attrs[kCTFontFeatureSettingsAttribute] = [[
                kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
                kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector,
            ]]
        }
        let desc = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
        return CTFontCreateWithFontDescriptor(desc, style.size, nil)
    }

    /// Draws `text` centred vertically in `rect`, aligned per the style,
    /// shrinking to fit the width if needed.
    public static func draw(_ text: String, in ctx: CGContext, rect: CGRect, style: TextStyle, flipped: Bool) {
        guard !text.isEmpty else { return }
        let color = RGBA(hex: style.color) ?? .white
        var scaled = style
        var line = makeLine(text, style: scaled, color: color)
        var bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        if bounds.width > rect.width, bounds.width > 0 {
            scaled.size = max(6, style.size * rect.width / bounds.width * 0.98)
            line = makeLine(text, style: scaled, color: color)
            bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        }
        let x: CGFloat = switch style.alignment {
        case .leading: rect.minX - bounds.minX
        case .center: rect.midX - bounds.width / 2 - bounds.minX
        case .trailing: rect.maxX - bounds.width - bounds.minX
        }
        let font = self.font(for: scaled)
        let capMid = (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2
        ctx.saveGState()
        if flipped {
            ctx.translateBy(x: 0, y: rect.midY * 2)
            ctx.scaleBy(x: 1, y: -1)
        }
        ctx.textPosition = CGPoint(x: x, y: rect.midY - capMid)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    static func makeLine(_ text: String, style: TextStyle, color: RGBA) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font(for: style),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a),
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    }

    /// Renders text into a transparent BGRA buffer of the layer's size.
    public static func render(_ text: String, size: CGSize, style: TextStyle) -> CVPixelBuffer? {
        let w = max(1, Int(size.width.rounded())), h = max(1, Int(size.height.rounded()))
        guard let pb = PixelBuffers.make(width: w, height: h) else { return nil }
        PixelBuffers.draw(into: pb) { ctx, w, h in
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setShouldSmoothFonts(false)
            draw(text, in: ctx, rect: CGRect(x: 0, y: 0, width: w, height: h), style: style, flipped: false)
        }
        return pb
    }
}

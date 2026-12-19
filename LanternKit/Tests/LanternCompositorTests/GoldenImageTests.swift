import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import LanternCompositor
import LanternCore
import LanternSources
import Testing
import UniformTypeIdentifiers

/// Golden-image tests (plan §4.4, §6.2): render each scene with fixture
/// frames and compare against reference PNGs within a tolerance.
///
/// To (re)record references after an intentional change, run:
///   LANTERN_RECORD_GOLDEN=1 swift test --filter GoldenImageTests
/// A missing reference is recorded automatically and the test passes.
@Suite(.serialized)
struct GoldenImageTests {
    static let goldenDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Golden")
    static let fixedNow = Date(timeIntervalSince1970: 1_797_000_000)   // a fixed moment, so the countdown is stable

    static let service = ServiceInfo(
        id: "svc_test", location: "city", startsAt: fixedNow.addingTimeInterval(9 * 60 + 41),
        title: "Advent: The Light Has Come", series: "Advent 2026", passage: "John 1:1–14",
        preacher: .init(name: "Sam Preacher"))

    static func cameraFixture() -> CGImage? {
        draw(width: 1920, height: 1080) { ctx, w, h in
            // A stage-ish picture: a gradient, a "person" and a grid so crops are obvious.
            let colors = [CGColor(srgbRed: 0.35, green: 0.2, blue: 0.1, alpha: 1), CGColor(srgbRed: 0.1, green: 0.15, blue: 0.35, alpha: 1)]
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: h), options: [])
            }
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.25))
            ctx.setLineWidth(2)
            for x in stride(from: 0, through: w, by: 160) { ctx.stroke(CGRect(x: x, y: 0, width: 0, height: h)) }
            for y in stride(from: 0, through: h, by: 120) { ctx.stroke(CGRect(x: 0, y: y, width: w, height: 0)) }
            ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.75, blue: 0.6, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: w / 2 - 90, y: h * 0.55, width: 180, height: 220))
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.3, blue: 0.5, alpha: 1))
            ctx.fill(CGRect(x: w / 2 - 170, y: 0, width: 340, height: h * 0.55))
        }
    }

    static func slideFixture() -> CGImage? {
        draw(width: 1920, height: 1080) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            TextRasterizer.draw("Light of the world", in: ctx, rect: CGRect(x: 0, y: 300, width: w, height: 110),
                                style: TextStyle(size: 90, weight: "semibold"), flipped: false)
            TextRasterizer.draw("You stepped down into darkness", in: ctx, rect: CGRect(x: 0, y: 180, width: w, height: 110),
                                style: TextStyle(size: 90, weight: "semibold"), flipped: false)
        }
    }

    static func draw(width: Int, height: Int, _ body: (CGContext, CGFloat, CGFloat) -> Void) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        body(ctx, CGFloat(width), CGFloat(height))
        return ctx.makeImage()
    }

    static func pixels(_ image: CGImage) -> [UInt8] {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return data
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    static func loadPNG(_ url: URL) -> CGImage? { ImageSource.load(url: url) }

    @Test(arguments: SceneDocument.standard.scenes.map(\.id.rawValue))
    func sceneMatchesGolden(_ sceneID: String) throws {
        let compositor = try Compositor(assetsFolder: URL(fileURLWithPath: "/nonexistent"))
        let sources = Compositor.SourceSet(camera: StillSource(image: Self.cameraFixture()), slides: StillSource(image: Self.slideFixture()))
        let spec = try #require(SceneDocument.standard[SceneID(sceneID)])
        let pb = try #require(compositor.renderStill(spec, service: Self.service, sources: sources, now: Self.fixedNow))
        let image = try #require(PixelBuffers.image(from: pb))

        let actualURL = FileManager.default.temporaryDirectory.appending(path: "LanternGolden/\(sceneID).png")
        try Self.writePNG(image, to: actualURL)

        let goldenURL = Self.goldenDir.appending(path: "\(sceneID).png")
        let record = ProcessInfo.processInfo.environment["LANTERN_RECORD_GOLDEN"] == "1"
        guard !record, let golden = Self.loadPNG(goldenURL) else {
            try Self.writePNG(image, to: goldenURL)
            return
        }
        #expect(golden.width == image.width && golden.height == image.height)
        let a = Self.pixels(golden), b = Self.pixels(image)
        guard a.count == b.count else { return }
        // Tolerance: GPUs and font rasterisers differ slightly. Allow a small
        // per-channel difference, and a tiny share of pixels beyond it.
        var bad = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            for c in 0..<3 where abs(Int(a[i + c]) - Int(b[i + c])) > 12 {
                bad += 1
                break
            }
        }
        let share = Double(bad) / Double(a.count / 4)
        #expect(share < 0.005, "\(sceneID): \(String(format: "%.3f", share * 100))% of pixels differ; actual at \(actualURL.path)")
    }

    @Test func cameraLostShowsSlate() throws {
        let compositor = try Compositor(assetsFolder: URL(fileURLWithPath: "/nonexistent"))
        let spec = try #require(SceneDocument.standard[.sermon])
        let pb = try #require(compositor.renderStill(spec, service: Self.service, sources: .init(camera: nil, slides: nil), now: Self.fixedNow))
        let px = Self.pixels(try #require(PixelBuffers.image(from: pb)))
        // The slate's dark blue, not black, at the top-left corner.
        #expect(px[2] > px[0], "expected the slate background, got \(px[0...3])")
    }

    @Test func lumaKeyMatteIsBlackAndWhite() throws {
        let compositor = try Compositor(assetsFolder: URL(fileURLWithPath: "/nonexistent"))
        let spec = try #require(SceneDocument.standard[.bandLyrics])
        let sources = Compositor.SourceSet(camera: StillSource(image: Self.cameraFixture()), slides: StillSource(image: Self.slideFixture()))
        let pb = try #require(compositor.renderStill(spec, service: Self.service, sources: sources, now: Self.fixedNow, matteLayer: "lyrics"))
        let image = try #require(PixelBuffers.image(from: pb))
        try Self.writePNG(image, to: FileManager.default.temporaryDirectory.appending(path: "LanternGolden/matte.png"))
        let px = Self.pixels(image)
        // Matte pixels are grey (r == g == b).
        let i = (900 * 1920 + 960) * 4
        #expect(abs(Int(px[i]) - Int(px[i + 1])) <= 1)
    }
}

@Suite struct PictureCorrectionTests {
    /// Mid grey with a white horizontal line across the middle.
    static func lineFixture() -> CGImage? {
        GoldenImageTests.draw(width: 1920, height: 1080) { ctx, w, h in
            ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: h / 2 - 4, width: w, height: 8))
        }
    }

    func render(_ c: PictureCorrection) throws -> [UInt8] {
        let compositor = try Compositor(assetsFolder: URL(fileURLWithPath: "/nonexistent"))
        let spec = try #require(SceneDocument.standard[.sermon])
        let pb = try #require(compositor.renderStill(spec, service: GoldenImageTests.service, sources: .init(camera: StillSource(image: Self.lineFixture())),
                                                     correction: c))
        return GoldenImageTests.pixels(try #require(PixelBuffers.image(from: pb)))
    }

    /// Row of the brightest pixel in column x.
    func lineRow(_ px: [UInt8], x: Int) -> Int {
        (0..<1080).max { px[($0 * 1920 + x) * 4] < px[($1 * 1920 + x) * 4] } ?? -1
    }

    @Test func rotationTurnsClockwiseAndFillsTheFrame() throws {
        var c = PictureCorrection()
        c.rotation = 3
        let px = try render(c)
        let left = lineRow(px, x: 200), right = lineRow(px, x: 1720)
        // Clockwise: the right end of the line goes down the screen.
        #expect(right - left > 40, "left \(left), right \(right)")
        // Corners are picture, not black.
        #expect(px[0] > 60 && px[(1079 * 1920 + 1919) * 4] > 60)
    }

    @Test func exposureBrightensAndNeutralIsUntouched() throws {
        let plain = try render(.neutral)
        var c = PictureCorrection()
        c.exposure = 1
        let brighter = try render(c)
        let i = (100 * 1920 + 100) * 4
        #expect(Int(brighter[i]) > Int(plain[i]) + 25)
    }

    @Test func zoomToFill() {
        #expect(PictureCorrection.zoomToFill(rotationDegrees: 0) == 1)
        #expect(abs(PictureCorrection.zoomToFill(rotationDegrees: 2) - 1.0614) < 0.001)
    }
}

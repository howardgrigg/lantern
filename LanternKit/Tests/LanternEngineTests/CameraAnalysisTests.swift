import CoreGraphics
import Foundation
@testable import LanternEngine
import Testing

@Suite struct CameraAnalysisTests {
    /// Draws into a BGRA buffer and measures it.
    func measure(face: CGRect? = nil, _ draw: (CGContext, CGFloat, CGFloat) -> Void) throws -> CameraMeasurement {
        let w = 480, h = 270
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        try bytes.withUnsafeMutableBytes { raw in
            let ctx = try #require(CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                             space: space, bitmapInfo: info))
            draw(ctx, CGFloat(w), CGFloat(h))
        }
        return bytes.withUnsafeBufferPointer { p in
            CameraAnalysis.measure(.init(base: p.baseAddress!, width: w, height: h, rowBytes: w * 4), face: face)   // swiftlint:disable:this force_unwrapping
        }
    }

    @Test func brightnessOfTheFaceNotTheBackground() throws {
        let face = CGRect(x: 0.4, y: 0.2, width: 0.2, height: 0.35)
        let m = try measure(face: face) { ctx, w, h in
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))          // bright screen behind
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(CGColor(srgbRed: 0.3, green: 0.3, blue: 0.3, alpha: 1))   // darker face
            ctx.fill(CGRect(x: face.minX * w, y: (1 - face.maxY) * h, width: face.width * w, height: face.height * h))
        }
        #expect(abs(m.brightness - 0.3) < 0.05)
    }

    @Test func centreColourIsLinear() throws {
        let m = try measure { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0.5, blue: 0.5, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        #expect(m.centreRGB.x > m.centreRGB.y * 3)   // 0.5 in sRGB is ~0.22 linear
    }

    @Test func sharpEdgesScoreHigherThanBlurred() throws {
        func stripes(blur: CGFloat) throws -> Double {
            try measure { ctx, w, h in
                ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                if blur > 0 { ctx.setShadow(offset: .zero, blur: blur, color: CGColor(gray: 0, alpha: 1)) }
                ctx.setFillColor(CGColor(gray: blur > 0 ? 0.5 : 0, alpha: 1))
                for x in stride(from: 0, to: w, by: 12) { ctx.fill(CGRect(x: x, y: 0, width: 6, height: h)) }
            }.sharpness
        }
        #expect(try stripes(blur: 0) > 4 * stripes(blur: 6))
    }
}

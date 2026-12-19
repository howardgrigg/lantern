import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A YouTube thumbnail (1280×720 JPEG, under YouTube's 2 MB limit) from
/// series artwork. Wide artwork (the series' 16:9 picture) is just resized,
/// filling the frame. Square artwork goes in the middle, on a blurred,
/// darkened, enlarged copy of itself, so it fills a 16:9 frame without bars
/// or cropping.
public enum YouTubeThumbnail {
    public static let width = 1280
    public static let height = 720

    public static func make(from imageData: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let art = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return make(from: art)
    }

    public static func make(from art: CGImage) -> Data? {
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high

        let aspect = Double(art.width) / Double(max(1, art.height))
        if aspect > 1.5 {
            // Already wide: fill the frame (cropping a sliver if it isn't
            // exactly 16:9).
            let scale = max(Double(width) / Double(art.width), Double(height) / Double(art.height))
            let w = Double(art.width) * scale, h = Double(art.height) * scale
            ctx.draw(art, in: CGRect(x: (Double(width) - w) / 2, y: (Double(height) - h) / 2, width: w, height: h))
            return jpeg(ctx)
        }

        // Background: the artwork filling the frame, blurred and darkened.
        if let background = blurredFill(art, size: canvas.size) {
            ctx.draw(background, in: canvas)
        }
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.35))
        ctx.fill(canvas)

        // Foreground: the artwork as it is (fitted, aspect kept), with a soft
        // shadow and rounded corners.
        let side = Double(height) * 0.82
        let size = aspect >= 1 ? CGSize(width: side, height: side / aspect) : CGSize(width: side * aspect, height: side)
        let rect = CGRect(x: (Double(width) - size.width) / 2, y: (Double(height) - size.height) / 2, width: size.width, height: size.height)
        let rounded = CGPath(roundedRect: rect, cornerWidth: 18, cornerHeight: 18, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 40, color: CGColor(gray: 0, alpha: 0.6))
        ctx.addPath(rounded)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(rounded)
        ctx.clip()
        ctx.draw(art, in: rect)
        ctx.restoreGState()
        return jpeg(ctx)
    }

    private static func jpeg(_ ctx: CGContext) -> Data? {
        guard let image = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func blurredFill(_ art: CGImage, size: CGSize) -> CGImage? {
        let image = CIImage(cgImage: art)
        let scale = max(size.width / image.extent.width, size.height / image.extent.height) * 1.15
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = scaled.clampedToExtent().applyingGaussianBlur(sigma: 40)
        let x = (scaled.extent.width - size.width) / 2, y = (scaled.extent.height - size.height) / 2
        let crop = CGRect(x: x, y: y, width: size.width, height: size.height)
        return CIContext().createCGImage(blurred.cropped(to: crop), from: crop)
    }
}

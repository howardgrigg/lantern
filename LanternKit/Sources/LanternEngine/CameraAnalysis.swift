import CoreVideo
import Foundation
import Vision

/// What Lantern measures in the camera picture, to steer the camera's own
/// exposure, white balance and focus.
public struct CameraMeasurement: Sendable, Equatable {
    /// The largest face, normalised (0…1, origin top left), if any.
    public var face: CGRect?
    /// Brightness of the face (its middle, mostly skin), or of the centre of
    /// the picture if there's no face: mean gamma-encoded luma, 0…1.
    public var brightness: Double
    /// Mean colour of the centre of the picture, linear light (for white
    /// balance against a white sheet held up to the camera).
    public var centreRGB: SIMD3<Double>
    /// How sharp the face (or the centre) is: variance of the Laplacian.
    /// Only meaningful compared with itself at other focus positions.
    public var sharpness: Double
}

public enum CameraAnalysis {
    /// Measures a BGRA frame. `faces: false` skips face detection;
    /// `knownFace` measures that area instead (so a focus sweep keeps
    /// judging the same place as the picture blurs).
    public static func measure(_ pb: CVPixelBuffer, faces: Bool = true, knownFace: CGRect? = nil) -> CameraMeasurement? {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return nil }
        let face = knownFace ?? (faces ? largestFace(in: pb) : nil)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let image = BGRAImage(base: base.assumingMemoryBound(to: UInt8.self), width: CVPixelBufferGetWidth(pb),
                              height: CVPixelBufferGetHeight(pb), rowBytes: CVPixelBufferGetBytesPerRow(pb))
        return measure(image, face: face)
    }

    /// A BGRA image in memory.
    public struct BGRAImage {
        public let base: UnsafePointer<UInt8>
        public let width: Int
        public let height: Int
        public let rowBytes: Int
        public init(base: UnsafePointer<UInt8>, width: Int, height: Int, rowBytes: Int) {
            self.base = base
            self.width = width
            self.height = height
            self.rowBytes = rowBytes
        }
        func luma(_ x: Int, _ y: Int) -> Double {
            let p = base + y * rowBytes + x * 4
            return (0.0722 * Double(p[0]) + 0.7152 * Double(p[1]) + 0.2126 * Double(p[2])) / 255
        }
    }

    public static func measure(_ image: BGRAImage, face: CGRect?) -> CameraMeasurement {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        // Brightness: the middle of the face (cheeks, forehead), or the
        // centre of the picture.
        let skin = face.map { $0.insetBy(dx: $0.width * 0.25, dy: $0.height * 0.2) } ?? CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.5)
        let brightness = meanLuma(image, in: skin.intersection(full))
        let centreRGB = meanLinearRGB(image, in: CGRect(x: 0.4, y: 0.35, width: 0.2, height: 0.3))
        let focusArea = face.map { $0.insetBy(dx: -$0.width * 0.2, dy: -$0.height * 0.2) } ?? CGRect(x: 0.35, y: 0.25, width: 0.3, height: 0.5)
        let sharpness = laplacianVariance(image, in: focusArea.intersection(full))
        return CameraMeasurement(face: face, brightness: brightness, centreRGB: centreRGB, sharpness: sharpness)
    }

    static func pixelRect(_ r: CGRect, _ image: BGRAImage) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
        let x0 = max(0, Int(r.minX * Double(image.width))), x1 = min(image.width, Int(r.maxX * Double(image.width)))
        let y0 = max(0, Int(r.minY * Double(image.height))), y1 = min(image.height, Int(r.maxY * Double(image.height)))
        return (x0, y0, max(x0, x1), max(y0, y1))
    }

    static func meanLuma(_ image: BGRAImage, in r: CGRect) -> Double {
        let (x0, y0, x1, y1) = pixelRect(r, image)
        var sum = 0.0, n = 0
        for y in stride(from: y0, to: y1, by: 2) {
            for x in stride(from: x0, to: x1, by: 2) {
                sum += image.luma(x, y)
                n += 1
            }
        }
        return n > 0 ? sum / Double(n) : 0
    }

    static func meanLinearRGB(_ image: BGRAImage, in r: CGRect) -> SIMD3<Double> {
        let (x0, y0, x1, y1) = pixelRect(r, image)
        var sum = SIMD3<Double>(0, 0, 0)
        var n = 0
        for y in stride(from: y0, to: y1, by: 2) {
            let row = image.base + y * image.rowBytes
            for x in stride(from: x0, to: x1, by: 2) {
                let p = row + x * 4
                sum += SIMD3(linear(p[2]), linear(p[1]), linear(p[0]))
                n += 1
            }
        }
        return n > 0 ? sum / Double(n) : sum
    }

    static func linear(_ v: UInt8) -> Double { pow(Double(v) / 255, 2.2) }

    /// Variance of the 4-neighbour Laplacian of luma: big when edges are
    /// crisp, small when blurred.
    static func laplacianVariance(_ image: BGRAImage, in r: CGRect) -> Double {
        let (x0, y0, x1, y1) = pixelRect(r, image)
        var sum = 0.0, sumSq = 0.0, n = 0
        for y in max(1, y0)..<max(max(1, y0), min(image.height - 1, y1)) {
            for x in max(1, x0)..<max(max(1, x0), min(image.width - 1, x1)) {
                let l = 4 * image.luma(x, y) - image.luma(x - 1, y) - image.luma(x + 1, y) - image.luma(x, y - 1) - image.luma(x, y + 1)
                sum += l
                sumSq += l * l
                n += 1
            }
        }
        guard n > 1 else { return 0 }
        let mean = sum / Double(n)
        return sumSq / Double(n) - mean * mean
    }

    /// The largest face Vision finds, normalised with the origin top left.
    static func largestFace(in pb: CVPixelBuffer) -> CGRect? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
        guard (try? handler.perform([request])) != nil else { return nil }
        let faces = request.results ?? []
        guard let best = faces.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }),
              best.confidence > 0.5 else { return nil }
        let b = best.boundingBox   // Vision: origin bottom left
        return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
    }
}

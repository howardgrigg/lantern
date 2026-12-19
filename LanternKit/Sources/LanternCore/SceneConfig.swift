import Foundation

// The scene model. `scenes.json` is the file a future maintainer edits, so the
// Codable shapes here are deliberately plain and documented in docs/SCENES.md.
// The compositor draws exactly this model; Layout mode edits a copy of it.

public struct SceneDocument: Codable, Sendable, Equatable {
    public var version: Int
    public var canvas: CanvasSize
    public var scenes: [SceneSpec]

    public init(version: Int = 1, canvas: CanvasSize = .hd, scenes: [SceneSpec]) {
        self.version = version
        self.canvas = canvas
        self.scenes = scenes
    }

    public subscript(sceneID: SceneID) -> SceneSpec? {
        get { scenes.first { $0.id == sceneID } }
        set {
            guard let newValue, let i = scenes.firstIndex(where: { $0.id == sceneID }) else { return }
            scenes[i] = newValue
        }
    }
}

public struct CanvasSize: Codable, Sendable, Equatable {
    public var width: Int
    public var height: Int
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
    public static let hd = CanvasSize(width: 1920, height: 1080)
}

public struct SceneID: Hashable, Sendable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }
    public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
    public var description: String { rawValue }

    public static let preService: SceneID = "preservice"
    public static let proclaimFull: SceneID = "proclaim"
    public static let band: SceneID = "band"
    public static let bandLyrics: SceneID = "band-lyrics"
    public static let sermon: SceneID = "sermon"
    public static let sermonSlide: SceneID = "sermon-slide"
}

public enum SceneAudio: String, Codable, Sendable {
    /// Pre-service playlist on the stream.
    case playlist
    /// The X32 desk mix on the stream.
    case desk
}

public struct SceneSpec: Codable, Sendable, Equatable, Identifiable {
    public var id: SceneID
    public var name: String
    /// Keyboard shortcut, "1"…"6".
    public var shortcut: String?
    public var audio: SceneAudio
    /// A camera preset id from Settings › Camera (e.g. "band", "sermon"), or
    /// nil to leave the camera where it is.
    public var cameraPreset: String?
    public var layers: [LayerSpec]

    public init(id: SceneID, name: String, shortcut: String? = nil, audio: SceneAudio, cameraPreset: String? = nil, layers: [LayerSpec]) {
        self.id = id
        self.name = name
        self.shortcut = shortcut
        self.audio = audio
        self.cameraPreset = cameraPreset
        self.layers = layers
    }

    /// Whether any visible layer shows the camera.
    public var usesCamera: Bool { layers.contains { $0.enabled && $0.source.kind == .camera } }
}

public struct LayerSpec: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String?
    public var enabled: Bool
    public var source: LayerSource
    /// Normalised source rectangle (0…1). Defaults to the whole source.
    public var crop: NormRect
    /// Destination rectangle on the canvas, in pixels.
    public var frame: PixelRect
    /// Optional perspective: the four destination corners (TL, TR, BR, BL) in
    /// canvas pixels. When set, it replaces `frame` for drawing.
    public var corners: [PixelPoint]?
    public var opacity: Double
    public var cornerRadius: Double
    public var key: KeySpec
    public var shadow: ShadowSpec?
    public var text: TextStyle?

    public init(id: String, name: String? = nil, enabled: Bool = true, source: LayerSource, crop: NormRect = .full, frame: PixelRect,
                corners: [PixelPoint]? = nil, opacity: Double = 1, cornerRadius: Double = 0, key: KeySpec = .none,
                shadow: ShadowSpec? = nil, text: TextStyle? = nil) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.source = source
        self.crop = crop
        self.frame = frame
        self.corners = corners
        self.opacity = opacity
        self.cornerRadius = cornerRadius
        self.key = key
        self.shadow = shadow
        self.text = text
    }

    enum CodingKeys: String, CodingKey {
        case id, name, enabled, source, crop, frame, corners, opacity, cornerRadius, key, shadow, text
    }

    // Lenient decoding: everything except id, source and frame has a default,
    // so scenes.json stays short and readable.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        source = try c.decode(LayerSource.self, forKey: .source)
        crop = try c.decodeIfPresent(NormRect.self, forKey: .crop) ?? .full
        frame = try c.decode(PixelRect.self, forKey: .frame)
        corners = try c.decodeIfPresent([PixelPoint].self, forKey: .corners)
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 1
        cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 0
        key = try c.decodeIfPresent(KeySpec.self, forKey: .key) ?? .none
        shadow = try c.decodeIfPresent(ShadowSpec.self, forKey: .shadow)
        text = try c.decodeIfPresent(TextStyle.self, forKey: .text)
    }

    public var displayName: String { name ?? id }

    /// The quad actually drawn: perspective corners if set, else the frame.
    public var quad: Quad {
        if let corners, corners.count == 4 {
            return Quad(corners[0], corners[1], corners[2], corners[3])
        }
        return Quad(rect: frame)
    }
}

public struct LayerSource: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case camera, slides, image, text, color, gradient
    }
    public var kind: Kind
    /// For `image`: a file name in the scenes folder.
    public var name: String?
    /// For `text`: a template, e.g. "{title}" or "{countdown}".
    public var template: String?
    /// For `color`: one hex colour. For `gradient`: two or more, top to bottom.
    public var colors: [String]?

    enum CodingKeys: String, CodingKey { case kind = "type", name, template, colors }

    public init(kind: Kind, name: String? = nil, template: String? = nil, colors: [String]? = nil) {
        self.kind = kind
        self.name = name
        self.template = template
        self.colors = colors
    }

    public static let camera = LayerSource(kind: .camera)
    public static let slides = LayerSource(kind: .slides)
    public static func image(_ name: String) -> LayerSource { .init(kind: .image, name: name) }
    public static func text(_ template: String) -> LayerSource { .init(kind: .text, template: template) }
    public static func color(_ hex: String) -> LayerSource { .init(kind: .color, colors: [hex]) }
    public static func gradient(_ hex: [String]) -> LayerSource { .init(kind: .gradient, colors: hex) }
}

public struct KeySpec: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        case none
        /// Luminance to alpha: dark becomes transparent.
        case luma
        /// Screen blend: black disappears, white stays white.
        case screen
    }
    public var mode: Mode
    /// Luma below this is transparent (0…1).
    public var threshold: Double
    /// Width of the ramp above the threshold (0…1).
    public var softness: Double
    /// Multiplies the resulting alpha (0.1…4).
    public var gain: Double

    public init(mode: Mode, threshold: Double = 0.1, softness: Double = 0.2, gain: Double = 1) {
        self.mode = mode
        self.threshold = threshold
        self.softness = softness
        self.gain = gain
    }

    enum CodingKeys: String, CodingKey { case mode, threshold, softness, gain }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .none
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? 0.1
        softness = try c.decodeIfPresent(Double.self, forKey: .softness) ?? 0.2
        gain = try c.decodeIfPresent(Double.self, forKey: .gain) ?? 1
    }

    public static let none = KeySpec(mode: .none)
}

public struct ShadowSpec: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var blur: Double
    public var offsetX: Double
    public var offsetY: Double
    public var opacity: Double

    public init(enabled: Bool = true, blur: Double = 30, offsetX: Double = 0, offsetY: Double = 16, opacity: Double = 0.5) {
        self.enabled = enabled
        self.blur = blur
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.opacity = opacity
    }
}

public struct TextStyle: Codable, Sendable, Equatable {
    public enum Alignment: String, Codable, Sendable, CaseIterable { case leading, center, trailing }
    public var font: String
    public var size: Double
    /// "regular", "medium", "semibold", "bold", "heavy".
    public var weight: String
    public var color: String
    public var alignment: Alignment
    /// Use tabular (fixed-width) digits, for the countdown.
    public var monospacedDigits: Bool

    public init(font: String = "SF Pro Display", size: Double = 48, weight: String = "regular", color: String = "#FFFFFF",
                alignment: Alignment = .center, monospacedDigits: Bool = false) {
        self.font = font
        self.size = size
        self.weight = weight
        self.color = color
        self.alignment = alignment
        self.monospacedDigits = monospacedDigits
    }

    enum CodingKeys: String, CodingKey { case font, size, weight, color, alignment, monospacedDigits }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        font = try c.decodeIfPresent(String.self, forKey: .font) ?? "SF Pro Display"
        size = try c.decodeIfPresent(Double.self, forKey: .size) ?? 48
        weight = try c.decodeIfPresent(String.self, forKey: .weight) ?? "regular"
        color = try c.decodeIfPresent(String.self, forKey: .color) ?? "#FFFFFF"
        alignment = try c.decodeIfPresent(Alignment.self, forKey: .alignment) ?? .center
        monospacedDigits = try c.decodeIfPresent(Bool.self, forKey: .monospacedDigits) ?? false
    }
}

// MARK: - Geometry

public struct PixelRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
}

public struct NormRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
    public static let full = NormRect(x: 0, y: 0, width: 1, height: 1)
}

public struct PixelPoint: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
    // Encoded as a compact [x, y] pair.
    public init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        x = try c.decode(Double.self)
        y = try c.decode(Double.self)
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(x)
        try c.encode(y)
    }
}

/// Four corners: top-left, top-right, bottom-right, bottom-left.
public struct Quad: Sendable, Equatable {
    public var tl: PixelPoint
    public var tr: PixelPoint
    public var br: PixelPoint
    public var bl: PixelPoint

    public init(_ tl: PixelPoint, _ tr: PixelPoint, _ br: PixelPoint, _ bl: PixelPoint) {
        self.tl = tl
        self.tr = tr
        self.br = br
        self.bl = bl
    }

    public init(rect r: PixelRect) {
        self.init(PixelPoint(x: r.x, y: r.y), PixelPoint(x: r.maxX, y: r.y),
                  PixelPoint(x: r.maxX, y: r.maxY), PixelPoint(x: r.x, y: r.maxY))
    }

    public var points: [PixelPoint] { [tl, tr, br, bl] }

    public var bounds: PixelRect {
        let xs = points.map(\.x), ys = points.map(\.y)
        let minX = xs.min() ?? 0, minY = ys.min() ?? 0
        return PixelRect(x: minX, y: minY, width: (xs.max() ?? 0) - minX, height: (ys.max() ?? 0) - minY)
    }

    /// Corners for a card turned about its vertical axis by `degrees`
    /// (positive turns the right edge away from the viewer). Used by the
    /// Layout-mode angle slider.
    public static func tilted(_ r: PixelRect, degrees: Double, focal: Double = 2400) -> Quad {
        let a = degrees * .pi / 180
        let halfW = r.width / 2, halfH = r.height / 2
        func project(_ dx: Double, _ dy: Double) -> PixelPoint {
            let x = dx * cos(a)
            let z = dx * sin(a)
            let s = focal / (focal + z)
            return PixelPoint(x: r.midX + x * s, y: r.midY + dy * s)
        }
        return Quad(project(-halfW, -halfH), project(halfW, -halfH), project(halfW, halfH), project(-halfW, halfH))
    }

    /// Estimates the tilt angle back from corners (inverse of `tilted`), for
    /// showing the slider value. Returns 0 for a plain rectangle.
    public var approximateTiltDegrees: Double {
        let leftH = bl.y - tl.y, rightH = br.y - tr.y
        guard leftH > 0, rightH > 0 else { return 0 }
        let ratio = leftH / rightH
        // For small angles, ratio ≈ (f + w/2·sinA)/(f − w/2·sinA).
        let w = max(1, tr.x - tl.x)
        let sinA = 2400 * (ratio - 1) / ((ratio + 1) * w / 2)
        return asin(min(max(sinA, -1), 1)) * 180 / .pi
    }
}

/// A 3×3 projective transform, row-major. Maps (x, y, 1) → (x', y', w').
public struct Homography: Sendable, Equatable {
    public var m: [Double]   // 9 values

    public init(_ m: [Double]) { self.m = m.count == 9 ? m : [1, 0, 0, 0, 1, 0, 0, 0, 1] }
    public static let identity = Homography([1, 0, 0, 0, 1, 0, 0, 0, 1])

    public func apply(_ p: PixelPoint) -> PixelPoint {
        let x = m[0] * p.x + m[1] * p.y + m[2]
        let y = m[3] * p.x + m[4] * p.y + m[5]
        let w = m[6] * p.x + m[7] * p.y + m[8]
        guard abs(w) > 1e-12 else { return PixelPoint(x: 0, y: 0) }
        return PixelPoint(x: x / w, y: y / w)
    }

    /// The transform taking the unit square (0,0)(1,0)(1,1)(0,1) to `quad`.
    /// Heckbert's closed form; returns nil for a degenerate quad.
    public static func unitSquare(to q: Quad) -> Homography? {
        let x0 = q.tl.x, y0 = q.tl.y, x1 = q.tr.x, y1 = q.tr.y
        let x2 = q.br.x, y2 = q.br.y, x3 = q.bl.x, y3 = q.bl.y
        let dx1 = x1 - x2, dx2 = x3 - x2, dy1 = y1 - y2, dy2 = y3 - y2
        let sx = x0 - x1 + x2 - x3, sy = y0 - y1 + y2 - y3
        var g = 0.0, h = 0.0
        if abs(sx) > 1e-9 || abs(sy) > 1e-9 {
            let det = dx1 * dy2 - dx2 * dy1
            guard abs(det) > 1e-9 else { return nil }
            g = (sx * dy2 - dx2 * sy) / det
            h = (dx1 * sy - sx * dy1) / det
        }
        let a = x1 - x0 + g * x1, b = x3 - x0 + h * x3, c = x0
        let d = y1 - y0 + g * y1, e = y3 - y0 + h * y3, f = y0
        let H = Homography([a, b, c, d, e, f, g, h, 1])
        return H.determinant.magnitude > 1e-12 ? H : nil
    }

    public var determinant: Double {
        m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6])
    }

    public var inverse: Homography? {
        let det = determinant
        guard abs(det) > 1e-12 else { return nil }
        let inv = [
            (m[4] * m[8] - m[5] * m[7]), -(m[1] * m[8] - m[2] * m[7]), (m[1] * m[5] - m[2] * m[4]),
            -(m[3] * m[8] - m[5] * m[6]), (m[0] * m[8] - m[2] * m[6]), -(m[0] * m[5] - m[2] * m[3]),
            (m[3] * m[7] - m[4] * m[6]), -(m[0] * m[7] - m[1] * m[6]), (m[0] * m[4] - m[1] * m[3]),
        ].map { $0 / det }
        return Homography(inv)
    }
}

// MARK: - Colour

public struct RGBA: Sendable, Equatable {
    public var r, g, b, a: Double
    public init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    /// Parses "#RRGGBB" or "#RRGGBBAA". Returns nil on anything else.
    public init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        if s.count == 6 {
            self.init(r: Double((v >> 16) & 0xFF) / 255, g: Double((v >> 8) & 0xFF) / 255, b: Double(v & 0xFF) / 255)
        } else {
            self.init(r: Double((v >> 24) & 0xFF) / 255, g: Double((v >> 16) & 0xFF) / 255,
                      b: Double((v >> 8) & 0xFF) / 255, a: Double(v & 0xFF) / 255)
        }
    }

    public var hex: String {
        func c(_ v: Double) -> String { String(format: "%02X", Int((min(max(v, 0), 1) * 255).rounded())) }
        return "#" + c(r) + c(g) + c(b) + (a < 1 ? c(a) : "")
    }

    public static let black = RGBA(r: 0, g: 0, b: 0)
    public static let white = RGBA(r: 1, g: 1, b: 1)
}

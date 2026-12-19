import Foundation

public struct ValidationIssue: Sendable, Equatable, CustomStringConvertible {
    public var path: String
    public var message: String
    public init(_ path: String, _ message: String) {
        self.path = path
        self.message = message
    }
    public var description: String { "\(path): \(message)" }
}

public extension SceneDocument {
    /// Checks layout values before saving or using them (plan §6.2 Saving,
    /// §7.3 Bad config). An empty array means valid.
    func validate() -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        if version != 1 { issues.append(.init("version", "unsupported version \(version)")) }
        if canvas.width < 320 || canvas.height < 180 || canvas.width > 7680 || canvas.height > 4320 {
            issues.append(.init("canvas", "size \(canvas.width)×\(canvas.height) is out of range"))
        }
        if scenes.isEmpty { issues.append(.init("scenes", "there are no scenes")) }
        var sceneIDs = Set<SceneID>()
        let w = Double(canvas.width), h = Double(canvas.height)
        // Layers may hang off the canvas a little (shadows, tilted cards), but
        // not wander away entirely.
        let slack = 0.25
        for scene in scenes {
            let sp = "scene \(scene.id)"
            if !sceneIDs.insert(scene.id).inserted { issues.append(.init(sp, "duplicate scene id")) }
            var layerIDs = Set<String>()
            for layer in scene.layers {
                let lp = "\(sp) › \(layer.id)"
                if !layerIDs.insert(layer.id).inserted { issues.append(.init(lp, "duplicate layer id")) }
                let f = layer.frame
                if !(f.width > 0 && f.height > 0) { issues.append(.init(lp, "frame has no size")) }
                if f.x < -w * slack || f.y < -h * slack || f.maxX > w * (1 + slack) || f.maxY > h * (1 + slack) {
                    issues.append(.init(lp, "frame is outside the canvas"))
                }
                if ![f.x, f.y, f.width, f.height].allSatisfy(\.isFinite) { issues.append(.init(lp, "frame isn't a number")) }
                let c = layer.crop
                if !(c.width > 0 && c.height > 0) { issues.append(.init(lp, "crop has no size")) }
                if c.x < 0 || c.y < 0 || c.x + c.width > 1.0001 || c.y + c.height > 1.0001 {
                    issues.append(.init(lp, "crop is outside the source"))
                }
                if let corners = layer.corners {
                    if corners.count != 4 {
                        issues.append(.init(lp, "corners must have four points"))
                    } else if Homography.unitSquare(to: layer.quad) == nil {
                        issues.append(.init(lp, "corners don't make a usable shape"))
                    } else if !Self.isConvex(layer.quad) {
                        issues.append(.init(lp, "corners cross over"))
                    }
                }
                if !(0...1).contains(layer.opacity) { issues.append(.init(lp, "opacity must be 0–1")) }
                if layer.cornerRadius < 0 || layer.cornerRadius > min(f.width, f.height) / 2 {
                    issues.append(.init(lp, "corner radius is too large"))
                }
                let k = layer.key
                if !(0...1).contains(k.threshold) { issues.append(.init(lp, "key threshold must be 0–1")) }
                if !(0...1).contains(k.softness) { issues.append(.init(lp, "key softness must be 0–1")) }
                if !(0.1...4).contains(k.gain) { issues.append(.init(lp, "key gain must be 0.1–4")) }
                if let s = layer.shadow {
                    if !(0...200).contains(s.blur) { issues.append(.init(lp, "shadow blur must be 0–200")) }
                    if !(0...1).contains(s.opacity) { issues.append(.init(lp, "shadow opacity must be 0–1")) }
                }
                switch layer.source.kind {
                case .image where (layer.source.name ?? "").isEmpty:
                    issues.append(.init(lp, "image layer needs a name"))
                case .text where layer.source.template == nil:
                    issues.append(.init(lp, "text layer needs a template"))
                case .color, .gradient:
                    let colors = layer.source.colors ?? []
                    if colors.isEmpty || colors.contains(where: { RGBA(hex: $0) == nil }) {
                        issues.append(.init(lp, "colours must be #RRGGBB or #RRGGBBAA"))
                    }
                default: break
                }
                if let t = layer.text {
                    if !(6...400).contains(t.size) { issues.append(.init(lp, "text size must be 6–400")) }
                    if RGBA(hex: t.color) == nil { issues.append(.init(lp, "text colour isn't a hex colour")) }
                }
            }
        }
        return issues
    }

    static func isConvex(_ q: Quad) -> Bool {
        let p = q.points
        var sign = 0.0
        for i in 0..<4 {
            let a = p[i], b = p[(i + 1) % 4], c = p[(i + 2) % 4]
            let cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            if abs(cross) < 1e-9 { continue }
            if sign == 0 { sign = cross } else if (cross > 0) != (sign > 0) { return false }
        }
        return true
    }
}

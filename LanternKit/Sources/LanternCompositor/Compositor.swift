import CoreVideo
import Foundation
import LanternCore
import LanternSources
import Metal
import MetalKit
import simd
import Synchronization

public enum CompositorError: Error, LocalizedError {
    case noMetalDevice
    case shaderCompile(String)
    case pipeline(String)

    public var errorDescription: String? {
        switch self {
        case .noMetalDevice: "This Mac has no Metal GPU available."
        case .shaderCompile(let s): "Compositor shaders failed to compile: \(s)"
        case .pipeline(let s): "Compositor pipeline failed: \(s)"
        }
    }
}

/// A finished program frame, ready for the preview, encoder and recorder.
public struct RenderedFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let frameNumber: Int64
    public let fps: Int
    public let hostTime: UInt64
    public var presentationSeconds: Double { Double(frameNumber) / Double(fps) }
}

/// What the program should show. Published from the main actor, read by the
/// render thread through a lock-free triple buffer.
public struct ProgramState: Sendable {
    public var document: SceneDocument
    public var scene: SceneID
    /// The outgoing scene during a crossfade.
    public var fromScene: SceneID?
    public var transitionStart: UInt64 = 0        // DispatchTime uptime ns
    public var transitionDuration: Double = 0     // s
    public var service: ServiceInfo
    /// Scene-specific overrides used while Layout mode applies an edit with a
    /// crossfade: `fromDocument` holds the old layout.
    public var fromDocument: SceneDocument?

    public init(document: SceneDocument, scene: SceneID, service: ServiceInfo) {
        self.document = document
        self.scene = scene
        self.service = service
    }
}

/// The Metal renderer (plan §4.4). One render pass per scene, layers back to
/// front; a crossfade renders both scenes and mixes them. The same code draws
/// the program, the camera-only preview and Layout mode's editing preview, so
/// what you see is what goes to air.
public final class Compositor: @unchecked Sendable {
    public let device: any MTLDevice
    public let canvas: CanvasSize
    private let queue: any MTLCommandQueue
    private let layerPipeline: any MTLRenderPipelineState
    private let screenPipeline: any MTLRenderPipelineState
    private let mixPipeline: any MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private let textureLoader: MTKTextureLoader

    // Shared configuration, handed over lock-free.
    private let programState = TripleBuffer<ProgramState>()
    private let sources = TripleBuffer<SourceSet>()
    private let correctionBuffer = TripleBuffer<PictureCorrection>()
    private var correction = PictureCorrection.neutral

    // Render-thread state.
    private var state: ProgramState?
    private var sourceSet = SourceSet()
    private var sceneTextures: [any MTLTexture] = []
    private let outputPool: PixelBufferPool
    private var textCache: [String: CachedTexture] = [:]
    private var imageCache: [String: (any MTLTexture)?] = [:]
    private var slate: CachedTexture?
    private let inFlight = Atomic<Int>(0)

    /// Folder that image layers are loaded from.
    public let assetsFolder: URL

    public struct SourceSet: @unchecked Sendable {
        public var camera: (any VideoSource)?
        public var slides: (any VideoSource)?
        public init(camera: (any VideoSource)? = nil, slides: (any VideoSource)? = nil) {
            self.camera = camera
            self.slides = slides
        }
    }

    struct CachedTexture: @unchecked Sendable {
        let texture: any MTLTexture
        let cvTexture: CVMetalTexture?   // keeps the pixel-buffer-backed texture alive
        let pixelBuffer: CVPixelBuffer?
    }

    public init(canvas: CanvasSize = .hd, assetsFolder: URL, device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw CompositorError.noMetalDevice }
        self.device = device
        self.queue = queue
        self.canvas = canvas
        self.assetsFolder = assetsFolder
        textureLoader = MTKTextureLoader(device: device)
        outputPool = PixelBufferPool(width: canvas.width, height: canvas.height, maxBuffers: 10)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

        let library: any MTLLibrary
        do {
            library = try device.makeLibrary(source: Shaders.source, options: nil)
        } catch {
            throw CompositorError.shaderCompile(error.localizedDescription)
        }
        func pipeline(_ v: String, _ f: String, screen: Bool = false, blend: Bool = true) throws -> any MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: v)
            d.fragmentFunction = library.makeFunction(name: f)
            let ca = d.colorAttachments[0]
            ca?.pixelFormat = .bgra8Unorm
            if blend {
                ca?.isBlendingEnabled = true
                ca?.rgbBlendOperation = .add
                ca?.alphaBlendOperation = .add
                ca?.sourceRGBBlendFactor = .one
                ca?.destinationRGBBlendFactor = screen ? .oneMinusSourceColor : .oneMinusSourceAlpha
                ca?.sourceAlphaBlendFactor = .one
                ca?.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            do { return try device.makeRenderPipelineState(descriptor: d) } catch {
                throw CompositorError.pipeline(error.localizedDescription)
            }
        }
        layerPipeline = try pipeline("layerVertex", "layerFragment")
        screenPipeline = try pipeline("layerVertex", "layerFragment", screen: true)
        mixPipeline = try pipeline("fullscreenVertex", "mixFragment", blend: false)
        sceneTextures = (0..<2).compactMap { _ in makeCanvasTexture() }
    }

    private func makeCanvasTexture(width: Int? = nil, height: Int? = nil) -> (any MTLTexture)? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width ?? canvas.width,
                                                         height: height ?? canvas.height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    // MARK: - Control (any thread)

    public func setProgram(_ s: ProgramState) { programState.publish(s) }
    public func setSources(_ s: SourceSet) { sources.publish(s) }

    /// Lantern's correction of the camera picture (any thread).
    public func setCameraCorrection(_ c: PictureCorrection) { correctionBuffer.publish(c) }

    /// Frames still being rendered on the GPU. If this climbs, frames are
    /// dropped rather than queued.
    public var framesInFlight: Int { inFlight.load(ordering: .relaxed) }

    // MARK: - Rendering (render thread only)

    /// Renders one program frame. `completion` is called on a Metal thread
    /// once the GPU has finished. Returns false if the frame was dropped.
    @discardableResult
    public func renderProgram(tick: ProgramClock.Tick, completion: @escaping @Sendable (RenderedFrame) -> Void) -> Bool {
        refreshInputs()
        guard let state, inFlight.load(ordering: .relaxed) < 3,
              let pb = outputPool.make(), let target = texture(for: pb),
              let cb = queue.makeCommandBuffer() else { return false }
        inFlight.add(1, ordering: .relaxed)

        let now = DispatchTime.now().uptimeNanoseconds
        let renderer = TemplateRenderer(service: state.service)
        var t = 1.0
        if let _ = state.fromScene, state.transitionDuration > 0 {
            t = min(1, Double(now &- state.transitionStart) / 1e9 / state.transitionDuration)
        }
        if let from = state.fromScene, t < 1, sceneTextures.count == 2,
           let fromSpec = (state.fromDocument ?? state.document)[from], let toSpec = state.document[state.scene] {
            drawScene(fromSpec, into: sceneTextures[0], cb: cb, renderer: renderer)
            drawScene(toSpec, into: sceneTextures[1], cb: cb, renderer: renderer)
            mix(sceneTextures[0], sceneTextures[1], t: Float(t), into: target.texture, cb: cb)
        } else if let spec = state.document[state.scene] {
            drawScene(spec, into: target.texture, cb: cb, renderer: renderer)
        }

        // The CoreVideo texture cache keeps an entry for every buffer it has
        // wrapped until it's flushed; without this it grows slowly for the
        // whole service (seen in a 45-minute soak). Flushing only drops
        // entries nobody holds, so in-flight frames are safe.
        if tick.frame % 50 == 0, let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }

        let frame = RenderedFrame(pixelBuffer: pb, frameNumber: tick.frame, fps: tick.fps, hostTime: tick.hostTime)
        let keepAlive = target
        cb.addCompletedHandler { [self] _ in
            _ = keepAlive
            inFlight.subtract(1, ordering: .relaxed)
            completion(frame)
        }
        cb.commit()
        return true
    }

    /// Renders any scene (e.g. Layout mode's editing copy, the camera-only
    /// preview) into a pixel buffer from `pool`. Render thread only.
    /// `corrected: false` leaves out Lantern's picture correction (for
    /// measuring what the camera itself produces).
    public func renderAuxiliary(_ spec: SceneSpec, service: ServiceInfo, pool: PixelBufferPool, showMatteFor layerID: String? = nil,
                                corrected: Bool = true, completion: @escaping @Sendable (CVPixelBuffer) -> Void) {
        refreshInputs()
        guard let pb = pool.make(), let target = texture(for: pb), let cb = queue.makeCommandBuffer() else { return }
        let scale = Double(pool.width) / Double(canvas.width)
        drawScene(spec, into: target.texture, cb: cb, renderer: TemplateRenderer(service: service), matteLayer: layerID, scale: scale,
                  corrected: corrected)
        cb.addCompletedHandler { _ in
            if let pb = target.pixelBuffer { completion(pb) }
        }
        cb.commit()
    }

    /// Synchronous single render, for tests and reference stills.
    public func renderStill(_ spec: SceneSpec, service: ServiceInfo, sources: SourceSet, now: Date = .now, matteLayer: String? = nil,
                            correction: PictureCorrection = .neutral) -> CVPixelBuffer? {
        sourceSet = sources
        self.correction = correction
        guard let pb = PixelBufferPool(width: canvas.width, height: canvas.height, maxBuffers: 1).make(),
              let target = texture(for: pb), let cb = queue.makeCommandBuffer() else { return nil }
        drawScene(spec, into: target.texture, cb: cb, renderer: TemplateRenderer(service: service, now: now), matteLayer: matteLayer)
        cb.commit()
        cb.waitUntilCompleted()
        return pb
    }

    private func refreshInputs() {
        let (s, newState) = programState.latest()
        if newState, let s { state = s }
        let (src, newSources) = sources.latest()
        if newSources, let src {
            sourceSet = src
        }
        let (c, newCorrection) = correctionBuffer.latest()
        if newCorrection, let c { correction = c }
    }

    // MARK: Scene drawing

    private func drawScene(_ spec: SceneSpec, into texture: any MTLTexture, cb: any MTLCommandBuffer, renderer: TemplateRenderer,
                           matteLayer: String? = nil, scale: Double = 1, corrected: Bool = true) {
        // Packed UYVY is unpacked by the layer shader as it samples.
        let cameraTex = sourceTexture(sourceSet.camera, cb: cb)
        let slidesTex = sourceTexture(sourceSet.slides, cb: cb)
        // CVMetalTextures must outlive the GPU work that reads them. Collect
        // them here, then hand the GPU's completion handler a finished copy
        // (nothing shared is mutated once another thread can see it).
        var keep = [cameraTex?.keepAlive, slidesTex?.keepAlive].compactMap { $0 }
        defer {
            let held = keep
            cb.addCompletedHandler { _ in _ = held }
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        defer { enc.endEncoding() }

        let viewSize = SIMD2<Float>(Float(texture.width), Float(texture.height))
        for layer in spec.layers where layer.enabled {
            var tex: (any MTLTexture)?
            var kind: Int32 = 0
            var uyvy = false
            var sourceWidth: Float = 0
            var crop = layer.crop
            var key = layer.key
            switch layer.source.kind {
            case .camera:
                if let c = cameraTex {
                    tex = c.texture
                    uyvy = c.uyvy
                    sourceWidth = Float(c.width)
                } else {
                    // Lost or never connected: the slate, uncropped (plan §7.3).
                    tex = slateTexture()?.texture
                    crop = .full
                    key = .none
                }
            case .slides:
                guard let s = slidesTex else { continue }   // hidden when lost
                tex = s.texture
                uyvy = s.uyvy
                sourceWidth = Float(s.width)
            case .image:
                guard let name = layer.source.name, let t = imageTexture(name) else { continue }
                tex = t
            case .text:
                let text = renderer.render(layer.source.template ?? "")
                guard let t = textTexture(text, layer: layer, scale: scale) else { continue }
                keep.append(t)
                tex = t.texture
            case .color:
                kind = 1
            case .gradient:
                kind = 2
            }
            if kind == 0, tex == nil { continue }

            guard var u = uniforms(for: layer, viewSize: viewSize, scale: scale) else { continue }
            u.sourceKind = kind
            u.crop = SIMD4(Float(crop.x), Float(crop.y), Float(crop.width), Float(crop.height))
            u.key = SIMD4(Float(key.threshold), Float(key.softness), Float(key.gain),
                          key.mode == .luma ? 1 : key.mode == .screen ? 2 : 0)
            u.uyvy = uyvy ? 1 : 0
            u.sourceWidth = sourceWidth
            if corrected, layer.source.kind == .camera, cameraTex != nil, !correction.isNeutral {
                let aspect = cameraTex.map { Float($0.width) / Float(max(1, $0.texture.height)) } ?? 16 / 9
                Self.apply(correction, to: &u, aspect: aspect)
            }
            u.showMatte = (matteLayer == layer.id) ? 1 : 0
            let colors = (layer.source.colors ?? []).compactMap(RGBA.init(hex:))
            let c0 = colors.first ?? .black, c1 = colors.last ?? c0
            u.color0 = SIMD4(Float(c0.r), Float(c0.g), Float(c0.b), Float(c0.a))
            u.color1 = SIMD4(Float(c1.r), Float(c1.g), Float(c1.b), Float(c1.a))

            if let shadow = layer.shadow, shadow.enabled, shadow.opacity > 0 {
                var su = u
                su.isShadow = 1
                let pad = Float(shadow.blur + max(abs(shadow.offsetX), abs(shadow.offsetY))) * Float(scale)
                su.bbox = SIMD4(u.bbox.x - pad, u.bbox.y - pad, u.bbox.z + pad * 2, u.bbox.w + pad * 2)
                su.shadowOffset = SIMD2(Float(shadow.offsetX * scale), Float(shadow.offsetY * scale))
                su.shadowBlur = Float(shadow.blur * scale)
                su.shadowOpacity = Float(shadow.opacity)
                draw(enc, uniforms: su, texture: tex, pipeline: layerPipeline)
            }
            draw(enc, uniforms: u, texture: tex, pipeline: key.mode == .screen && matteLayer != layer.id ? screenPipeline : layerPipeline)
        }
    }

    /// Packs the picture correction into the layer uniforms (see the shader).
    static func apply(_ c: PictureCorrection, to u: inout LayerUniforms, aspect: Float) {
        let r = Float(c.rotation * .pi / 180)
        let zoom = Float(PictureCorrection.zoomToFill(rotationDegrees: c.rotation, aspect: Double(aspect)))
        u.grade0 = SIMD4(Float(pow(2, c.exposure)), Float(c.contrast), Float(c.saturation), 1)
        // Sampling turns the picture the opposite way to the sample positions.
        u.grade1 = SIMD4(Float(c.warmth), Float(c.tint), cos(r) / zoom, -sin(r) / zoom)
        u.sourceAspect = aspect
    }

    private func draw(_ enc: any MTLRenderCommandEncoder, uniforms: LayerUniforms, texture: (any MTLTexture)?, pipeline: any MTLRenderPipelineState) {
        var u = uniforms
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
        if let texture { enc.setFragmentTexture(texture, index: 0) } else if let slate = slateTexture() {
            enc.setFragmentTexture(slate.texture, index: 0)   // any bound texture; unused for colour layers
        }
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    func uniforms(for layer: LayerSpec, viewSize: SIMD2<Float>, scale: Double) -> LayerUniforms? {
        var quad = layer.quad
        if scale != 1 {
            quad = Quad(quad.tl.scaled(scale), quad.tr.scaled(scale), quad.br.scaled(scale), quad.bl.scaled(scale))
        }
        guard let h = Homography.unitSquare(to: quad), let inv = h.inverse else { return nil }
        let m = inv.m.map(Float.init)
        var u = LayerUniforms()
        u.invHomography = simd_float3x3(rows: [SIMD3(m[0], m[1], m[2]), SIMD3(m[3], m[4], m[5]), SIMD3(m[6], m[7], m[8])])
        u.canvasSize = viewSize
        u.layerSize = SIMD2(Float(layer.frame.width * scale), Float(layer.frame.height * scale))
        let b = quad.bounds
        u.bbox = SIMD4(Float(b.x) - 1, Float(b.y) - 1, Float(b.width) + 2, Float(b.height) + 2)
        u.opacity = Float(layer.opacity)
        u.cornerRadius = Float(layer.cornerRadius * scale)
        return u
    }

    private func mix(_ a: any MTLTexture, _ b: any MTLTexture, t: Float, into target: any MTLTexture, cb: any MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        var m = SIMD4<Float>(t, 0, 0, 0)
        enc.setRenderPipelineState(mixPipeline)
        enc.setFragmentBytes(&m, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        enc.setFragmentTexture(a, index: 0)
        enc.setFragmentTexture(b, index: 1)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }

    // MARK: Textures

    struct SourceTexture {
        let texture: any MTLTexture
        let uyvy: Bool
        let width: Int
        let keepAlive: CachedTexture
    }

    private func sourceTexture(_ source: (any VideoSource)?, cb: any MTLCommandBuffer) -> SourceTexture? {
        guard let source, let frame = source.latestFrame() else { return nil }
        guard let cached = texture(for: frame.pixelBuffer) else { return nil }
        // Guard against nonsense sizes from outside (plan §7.1).
        guard frame.width > 0, frame.height > 0 else { return nil }
        return SourceTexture(texture: cached.texture, uyvy: frame.layout == .uyvyPacked, width: frame.width, keepAlive: cached)
    }

    private func texture(for pb: CVPixelBuffer) -> CachedTexture? {
        guard let cache = textureCache else { return nil }
        var cv: CVMetalTexture?
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        guard status == kCVReturnSuccess, let cv, let tex = CVMetalTextureGetTexture(cv) else { return nil }
        return CachedTexture(texture: tex, cvTexture: cv, pixelBuffer: pb)
    }

    private func imageTexture(_ name: String) -> (any MTLTexture)? {
        if let cached = imageCache[name] { return cached }
        let url = assetsFolder.appending(path: name)
        let tex = try? textureLoader.newTexture(URL: url, options: [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft])
        imageCache[name] = tex
        return tex
    }

    /// Forget cached images (after the scenes folder changes).
    public func reloadImages() { imageCache.removeAll() }

    private func textTexture(_ text: String, layer: LayerSpec, scale: Double) -> CachedTexture? {
        let style = layer.text ?? TextStyle()
        let w = layer.frame.width * scale, h = layer.frame.height * scale
        let key = "\(layer.id)|\(Int(w))x\(Int(h))|\(style.size)|\(style.color)|\(style.weight)|\(style.font)|\(style.alignment.rawValue)|\(text)"
        if let hit = textCache[key] { return hit }
        var scaledStyle = style
        scaledStyle.size = style.size * scale
        guard let pb = TextRasterizer.render(text, size: CGSize(width: w, height: h), style: scaledStyle),
              let tex = texture(for: pb) else { return nil }
        // Keep the cache small: one entry per layer and size.
        let prefix = "\(layer.id)|\(Int(w))x\(Int(h))|"
        textCache = textCache.filter { !$0.key.hasPrefix(prefix) }
        textCache[key] = tex
        return tex
    }

    private func slateTexture() -> CachedTexture? {
        if let slate { return slate }
        guard let pb = PixelBuffers.make(width: canvas.width, height: canvas.height) else { return nil }
        PixelBuffers.draw(into: pb) { ctx, w, h in
            ctx.setFillColor(red: 0.08, green: 0.12, blue: 0.18, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            TextRasterizer.draw("We’ll be right back", in: ctx, rect: CGRect(x: 0, y: CGFloat(h) * 0.47, width: CGFloat(w), height: 120),
                                style: TextStyle(size: 84, weight: "bold"), flipped: false)
            TextRasterizer.draw("City on a Hill", in: ctx, rect: CGRect(x: 0, y: CGFloat(h) * 0.38, width: CGFloat(w), height: 70),
                                style: TextStyle(size: 40, weight: "medium", color: "#FFFFFFAA"), flipped: false)
        }
        slate = texture(for: pb)
        return slate
    }
}

/// Holds textures until a command buffer completes.

/// Mirrors `LayerUniforms` in the shader source; field order and types must
/// match.
struct LayerUniforms {
    var invHomography = matrix_identity_float3x3
    var canvasSize = SIMD2<Float>(0, 0)
    var layerSize = SIMD2<Float>(0, 0)
    var bbox = SIMD4<Float>(0, 0, 0, 0)
    var crop = SIMD4<Float>(0, 0, 1, 1)
    var color0 = SIMD4<Float>(0, 0, 0, 1)
    var color1 = SIMD4<Float>(0, 0, 0, 1)
    var key = SIMD4<Float>(0, 0, 1, 0)
    var shadowOffset = SIMD2<Float>(0, 0)
    var shadowBlur: Float = 0
    var shadowOpacity: Float = 0
    var opacity: Float = 1
    var cornerRadius: Float = 0
    var sourceKind: Int32 = 0
    var isShadow: Int32 = 0
    var showMatte: Int32 = 0
    var uyvy: Int32 = 0
    var sourceWidth: Float = 0
    var sourceAspect: Float = 1
    /// Picture correction: (exposure gain, contrast, saturation, on) and
    /// (warmth, tint, cos θ / zoom, sin θ / zoom).
    var grade0 = SIMD4<Float>(1, 1, 1, 0)
    var grade1 = SIMD4<Float>(0, 0, 1, 0)
}

extension PixelPoint {
    func scaled(_ s: Double) -> PixelPoint { PixelPoint(x: x * s, y: y * s) }
}

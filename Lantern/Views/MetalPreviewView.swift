import CoreVideo
import LanternCore
import Metal
import MetalKit
import SwiftUI

/// Shows the latest frame from a `TripleBuffer<CVPixelBuffer>`, aspect-fit.
///
/// AppKit bridge: SwiftUI has no Metal view, so this wraps an MTKView
/// (plan §4.0: the one expected place to drop to AppKit). It only ever reads
/// the newest frame, so a slow preview can't hold up the program.
struct MetalPreviewView: NSViewRepresentable {
    let source: TripleBuffer<CVPixelBuffer>
    var framesPerSecond = 30

    func makeCoordinator() -> Renderer { Renderer(source: source) }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator.device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = framesPerSecond
        view.framebufferOnly = true
        view.delegate = context.coordinator
        view.layer?.isOpaque = true
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        view.preferredFramesPerSecond = framesPerSecond
        // The engine is rebuilt when the frame rate changes; follow it.
        if context.coordinator.source !== source { context.coordinator.source = source }
    }

    final class Renderer: NSObject, MTKViewDelegate {
        let device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
        var source: TripleBuffer<CVPixelBuffer>
        private var queue: (any MTLCommandQueue)?
        private var pipeline: (any MTLRenderPipelineState)?
        private var cache: CVMetalTextureCache?
        private var current: CVPixelBuffer?

        init(source: TripleBuffer<CVPixelBuffer>) {
            self.source = source
            super.init()
            guard let device else { return }
            queue = device.makeCommandQueue()
            CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
            let src = """
            #include <metal_stdlib>
            using namespace metal;
            struct V { float4 p [[position]]; float2 uv; };
            vertex V v(uint id [[vertex_id]], constant float4 &r [[buffer(0)]]) {
                float2 c[4] = { float2(0,0), float2(1,0), float2(0,1), float2(1,1) };
                V o; o.uv = c[id];
                float2 xy = r.xy + c[id] * r.zw;
                o.p = float4(xy.x * 2 - 1, 1 - xy.y * 2, 0, 1);
                return o;
            }
            fragment float4 f(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {
                constexpr sampler s(filter::linear);
                return float4(t.sample(s, in.uv).rgb, 1);
            }
            """
            guard let lib = try? device.makeLibrary(source: src, options: nil) else { return }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "v")
            d.fragmentFunction = lib.makeFunction(name: "f")
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try? device.makeRenderPipelineState(descriptor: d)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            let (latest, isNew) = source.latest()
            if isNew { current = latest }
            guard let queue, let pipeline, let cache, let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable, let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
            if let pb = current {
                var cv: CVMetalTexture?
                let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
                if CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv) == kCVReturnSuccess,
                   let cv, let tex = CVMetalTextureGetTexture(cv) {
                    // Aspect fit, in normalised drawable coordinates.
                    let ds = view.drawableSize
                    let scale = min(ds.width / CGFloat(w), ds.height / CGFloat(h))
                    let fw = CGFloat(w) * scale / ds.width, fh = CGFloat(h) * scale / ds.height
                    var rect = SIMD4<Float>(Float((1 - fw) / 2), Float((1 - fh) / 2), Float(fw), Float(fh))
                    enc.setRenderPipelineState(pipeline)
                    enc.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                    enc.setFragmentTexture(tex, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    let keep = UnsafeTextureBox(cv)
                    cb.addCompletedHandler { _ in _ = keep }
                }
            }
            enc.endEncoding()
            cb.present(drawable)
            cb.commit()
        }
    }
}

private final class UnsafeTextureBox: @unchecked Sendable {
    let texture: CVMetalTexture
    init(_ t: CVMetalTexture) { texture = t }
}

/// The rectangle an aspect-fit 16:9 image occupies in `size`.
func aspectFitRect(canvas: CGSize, in size: CGSize) -> CGRect {
    let scale = min(size.width / canvas.width, size.height / canvas.height)
    let w = canvas.width * scale, h = canvas.height * scale
    return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
}

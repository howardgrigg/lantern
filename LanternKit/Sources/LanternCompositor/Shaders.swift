// Metal shaders, compiled at run time from source so the package builds the
// same way under `swift build` and Xcode (SwiftPM's command line doesn't
// compile .metal files). Compiling takes a few milliseconds at launch.

enum Shaders {
    static let source = #"""
#include <metal_stdlib>
using namespace metal;

// Must match LayerUniforms in Compositor.swift.
struct LayerUniforms {
    float3x3 invHomography;   // canvas px -> unit square
    float2 canvasSize;        // px
    float2 layerSize;         // px, the layer's own (unprojected) size
    float4 bbox;              // x, y, w, h in canvas px (draw area)
    float4 crop;              // normalised source rect
    float4 color0;            // solid / gradient top (straight alpha)
    float4 color1;            // gradient bottom
    float4 key;               // threshold, softness, gain, mode (0 none, 1 luma, 2 screen)
    float2 shadowOffset;      // px
    float shadowBlur;         // px
    float shadowOpacity;
    float opacity;
    float cornerRadius;       // px
    int sourceKind;           // 0 texture, 1 solid, 2 gradient
    int isShadow;
    int showMatte;
    int uyvy;                 // texture holds packed UYVY
    float sourceWidth;        // image width in px (for UYVY unpacking)
    float sourceAspect;       // width / height of the source image
    float4 grade0;            // exposure gain, contrast, saturation, on
    float4 grade1;            // warmth, tint, cos(rotation)/zoom, sin(rotation)/zoom
};

// Rotates (and zooms) a source position about the image centre, in pixel
// proportions so a 16:9 picture isn't sheared.
static float2 straighten(float2 uv, float4 g, float aspect) {
    float2 p = (uv - 0.5) * float2(aspect, 1.0);
    float2 q = float2(g.z * p.x - g.w * p.y, g.w * p.x + g.z * p.y);
    return q / float2(aspect, 1.0) + 0.5;
}

// Lantern's picture correction, on straight (not premultiplied) colour.
static float3 grade(float3 c, float4 g0, float4 g1) {
    float3 lin = pow(max(c, 0.0), 2.2);
    lin *= g0.x;                                              // exposure
    lin *= float3(1.0 + 0.18 * g1.x, 1.0 - 0.12 * g1.y, 1.0 - 0.18 * g1.x);  // warmth, tint
    float3 v = pow(max(lin, 0.0), 1.0 / 2.2);
    v = (v - 0.5) * g0.y + 0.5;                               // contrast about mid grey
    float l = dot(v, float3(0.2126, 0.7152, 0.0722));
    v = mix(float3(l), v, g0.z);                              // saturation
    return clamp(v, 0.0, 1.0);
}

struct VOut {
    float4 position [[position]];
    float2 canvas;            // canvas px
};

vertex VOut layerVertex(uint vid [[vertex_id]], constant LayerUniforms &u [[buffer(0)]]) {
    float2 corners[4] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1) };
    float2 c = corners[vid];
    float2 px = u.bbox.xy + c * u.bbox.zw;
    VOut o;
    o.canvas = px;
    float2 ndc = float2(px.x / u.canvasSize.x * 2.0 - 1.0, 1.0 - px.y / u.canvasSize.y * 2.0);
    o.position = float4(ndc, 0, 1);
    return o;
}

static float roundedRectSDF(float2 p, float2 size, float r) {
    float2 halfSize = size * 0.5;
    float2 q = abs(p - halfSize) - (halfSize - r);
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static float3 uyvyToRGB(texture2d<float> tex, sampler s, float2 uv, float imageWidth) {
    // Each texel is (B,G,R,A) = (U, Y0, V, Y1) after the BGRA swizzle:
    // sample.b = U, sample.g = Y0, sample.r = V, sample.a = Y1.
    float x = uv.x * imageWidth;
    float4 t = tex.sample(s, float2((floor(x / 2.0) + 0.5) / (imageWidth / 2.0), uv.y));
    float y = (fmod(floor(x), 2.0) < 1.0) ? t.g : t.a;
    float cb = t.b - 0.5;
    float cr = t.r - 0.5;
    // BT.709, video range.
    float Y = (y - 16.0 / 255.0) * (255.0 / 219.0);
    cb *= 255.0 / 224.0;
    cr *= 255.0 / 224.0;
    float3 rgb = float3(Y + 1.5748 * cr, Y - 0.1873 * cb - 0.4681 * cr, Y + 1.8556 * cb);
    return clamp(rgb, 0.0, 1.0);
}

fragment float4 layerFragment(VOut in [[stage_in]],
                              constant LayerUniforms &u [[buffer(0)]],
                              texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float2 p = in.canvas;
    if (u.isShadow != 0) { p -= u.shadowOffset; }
    float3 h = u.invHomography * float3(p, 1.0);
    if (h.z <= 0.0) { discard_fragment(); }
    float2 uv = h.xy / h.z;

    // Coverage from a rounded-rectangle distance in the layer's own pixels.
    float2 local = uv * u.layerSize;
    float d = roundedRectSDF(local, u.layerSize, min(u.cornerRadius, min(u.layerSize.x, u.layerSize.y) * 0.5));

    if (u.isShadow != 0) {
        float blur = max(u.shadowBlur, 1.0);
        float a = (1.0 - smoothstep(-blur * 0.5, blur * 0.5, d)) * u.shadowOpacity * u.opacity;
        if (a <= 0.0) { discard_fragment(); }
        return float4(0, 0, 0, a);
    }

    float coverage = clamp(0.5 - d, 0.0, 1.0);
    if (coverage <= 0.0) { discard_fragment(); }

    float4 c;   // premultiplied
    if (u.sourceKind == 1) {
        c = float4(u.color0.rgb * u.color0.a, u.color0.a);
    } else if (u.sourceKind == 2) {
        float4 g = mix(u.color0, u.color1, clamp(uv.y, 0.0, 1.0));
        c = float4(g.rgb * g.a, g.a);
    } else {
        float2 suv = u.crop.xy + clamp(uv, 0.0, 1.0) * u.crop.zw;
        if (u.grade0.w > 0.5) { suv = straighten(suv, u.grade1, u.sourceAspect); }
        if (u.uyvy != 0) {
            c = float4(uyvyToRGB(tex, s, suv, u.sourceWidth), 1.0);
        } else {
            c = tex.sample(s, suv);   // textures are premultiplied (or opaque)
        }
        if (u.grade0.w > 0.5) {
            float3 straight = c.a > 0.0 ? c.rgb / c.a : c.rgb;
            c = float4(grade(straight, u.grade0, u.grade1) * c.a, c.a);
        }
    }

    int mode = int(u.key.w + 0.5);
    float luma = dot(c.rgb, float3(0.2126, 0.7152, 0.0722));
    if (mode == 1) {
        // Luminance to alpha. Colour is normalised so anti-aliased grey edges
        // of white text stay white, just more transparent.
        float a = clamp((luma - u.key.x) / max(u.key.y, 0.001), 0.0, 1.0);
        a = clamp(a * u.key.z, 0.0, 1.0) * c.a;
        float3 straight = clamp(c.rgb / max(luma, 0.001), 0.0, 1.0);
        float m = max(straight.r, max(straight.g, straight.b));
        straight = m > 1.0 ? straight / m : straight;
        c = float4(straight * a, a);
    } else if (mode == 2) {
        // Screen blend: the pipeline blends with (1, 1 - srcColor), so we
        // output the colour scaled by gain and opacity; black adds nothing.
        float3 rgb = clamp(c.rgb * u.key.z, 0.0, 1.0);
        c = float4(rgb, luma);
    }

    c *= u.opacity * coverage;
    if (u.showMatte != 0) {
        return float4(c.a, c.a, c.a, 1.0);
    }
    return c;
}

// Full-screen mix of two scene textures for the crossfade, and a plain copy
// when only one is given (t = 0).
struct MixUniforms { float t; float pad[3]; };

struct FSOut { float4 position [[position]]; float2 uv; };

vertex FSOut fullscreenVertex(uint vid [[vertex_id]]) {
    float2 pos[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
    FSOut o;
    o.position = float4(pos[vid], 0, 1);
    o.uv = float2((pos[vid].x + 1) * 0.5, 1 - (pos[vid].y + 1) * 0.5);
    return o;
}

fragment float4 mixFragment(FSOut in [[stage_in]],
                            constant MixUniforms &m [[buffer(0)]],
                            texture2d<float> a [[texture(0)]],
                            texture2d<float> b [[texture(1)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float4 ca = a.sample(s, in.uv);
    float4 cb = b.sample(s, in.uv);
    float4 c = mix(ca, cb, clamp(m.t, 0.0, 1.0));
    return float4(c.rgb, 1.0);
}
"""#
}

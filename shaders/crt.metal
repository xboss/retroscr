#include <metal_stdlib>
using namespace metal;

struct Params {
    float scanline;
    float mask;
    float curvature;
    float vignette;
    float period;
    float gain;
    float pad0;
    float pad1;
};

struct RasterData {
    float4 position [[position]];
    float2 uv;
};

// A single oversized triangle covers the entire viewport. No vertex buffer.
vertex RasterData fullscreen_vertex(uint id [[vertex_id]]) {
    const float2 corners[3] = {
        float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)
    };
    float2 p = corners[id];
    RasterData out;
    out.position = float4(p, 0.0, 1.0);
    out.uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
    return out;
}

fragment float4 crt_fragment(RasterData in [[stage_in]],
                             texture2d<float> source [[texture(0)]],
                             constant Params& p [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 q = in.uv * 2.0 - 1.0;
    // A curved preset intentionally changes visual click alignment near edges.
    float2 warped = q * (1.0 + p.curvature * float2(q.y * q.y, q.x * q.x));
    float2 uv = warped * 0.5 + 0.5;
    if (any(uv < 0.0) || any(uv > 1.0)) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }

    // The capture and drawable use BGRA8Unorm, tagged with sRGB color space.
    // This inexpensive effect operates in display-encoded color, not linear light.
    float3 color = source.sample(smp, uv).rgb;
    float scan = 0.5 + 0.5 * cos((in.position.y - 0.5) * 6.2831853 / p.period);
    color *= 1.0 - p.scanline * (1.0 - scan);

    uint channel = uint(in.position.x) % 3u;
    float3 phosphor = float3(1.0 - p.mask);
    phosphor[channel] = 1.0;
    color *= phosphor;

    float edge = clamp(dot(q, q) * 0.5, 0.0, 1.0);
    color *= (1.0 - p.vignette * edge) * p.gain;
    return float4(clamp(color, 0.0, 1.0), 1.0);
}

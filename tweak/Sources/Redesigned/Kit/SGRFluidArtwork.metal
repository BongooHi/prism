#include <metal_stdlib>
using namespace metal;

struct SGRFluidUniforms {
    float time;
    float speed;
    float warp;
    float grain;
    float blur;
    float saturation;
    float brightness;
    float crossfade;
    float aspect;
    float padding0;
    float padding1;
    float padding2;
};

struct SGRFluidVertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex SGRFluidVertexOut sgr_fluid_vertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    constexpr float2 uvs[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };
    SGRFluidVertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

static inline float sgrHash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float sgrNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);

    float a = sgrHash12(i + float2(0.0, 0.0));
    float b = sgrHash12(i + float2(1.0, 0.0));
    float c = sgrHash12(i + float2(0.0, 1.0));
    float d = sgrHash12(i + float2(1.0, 1.0));

    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float sgrFbm(float2 p) {
    float value = 0.0;
    float amp = 0.55;
    // Slight rotation between octaves removes axis-aligned grid artifacts.
    constexpr float2x2 rot = float2x2(0.80, -0.60, 0.60, 0.80);
    value += amp * sgrNoise(p);
    p = rot * p * 1.92 + float2(1.7, 9.2);
    amp *= 0.5;
    value += amp * sgrNoise(p);
    return value;
}

static inline float3 sgrSampleArtwork(
    texture2d<float> texPrev,
    texture2d<float> texCurr,
    sampler samp,
    float2 uv,
    float lod,
    float crossfade
) {
    float3 curr = texCurr.sample(samp, uv, level(lod)).rgb;
    if (crossfade >= 0.999) return curr;
    if (crossfade <= 0.001) return texPrev.sample(samp, uv, level(lod)).rgb;
    float3 prev = texPrev.sample(samp, uv, level(lod)).rgb;
    return mix(prev, curr, crossfade);
}

fragment float4 sgr_fluid_fragment(
    SGRFluidVertexOut in [[stage_in]],
    texture2d<float> texPrev [[texture(0)]],
    texture2d<float> texCurr [[texture(1)]],
    constant SGRFluidUniforms &u [[buffer(0)]]
) {
    constexpr sampler sgrSampler(
        coord::normalized,
        address::clamp_to_edge,
        filter::linear,
        mip_filter::linear
    );

    float aspect = max(u.aspect, 0.25);
    float2 p = in.uv - 0.5;
    p.x *= aspect;

    float t = u.time * u.speed * 0.26;

    // Two-stage domain warp + slow harmonic swirl for organic Apple Music / Chroma flow.
    float2 q = float2(
        sgrFbm(p * 1.35 + float2(t * 0.34, -t * 0.23)),
        sgrFbm(p * 1.35 + float2(-t * 0.27, t * 0.31) + float2(5.2, 1.3))
    ) - 0.5;

    float2 r = float2(
        sgrFbm(p * 1.55 + 1.75 * q + float2(1.7, 9.2) + float2(t * 0.22, t * 0.17)),
        sgrFbm(p * 1.55 + 1.75 * q + float2(8.3, 2.8) + float2(-t * 0.19, t * 0.25))
    ) - 0.5;

    float2 harmonic = float2(
        sin(p.y * 2.1 + t * 0.65) * 0.18,
        cos(p.x * 2.0 - t * 0.55) * 0.18
    );

    float2 flow = (q * 0.45 + r * 0.85 + harmonic) * (u.warp * 0.38);

    // Slight zoom keeps warped samples away from extreme edge borders.
    float2 baseUV = (in.uv - 0.5) * 0.80 + 0.5;
    float2 warpedUV = clamp(baseUV + flow, float2(0.03), float2(0.97));

    // Real-time blur via mipmap LOD + 9-tap Vogel spiral kernel.
    float lod = clamp(u.blur * 0.28, 0.0, 6.0);
    float radius = clamp(u.blur * 0.0044, 0.0, 0.11);

    constexpr float2 discOffsets[8] = {
        float2( 1.000,  0.000) * 0.45,
        float2( 0.309,  0.951) * 0.65,
        float2(-0.809,  0.588) * 0.85,
        float2(-0.809, -0.588) * 1.00,
        float2( 0.309, -0.951) * 0.72,
        float2( 0.707,  0.707) * 0.92,
        float2(-0.707,  0.707) * 0.52,
        float2(-0.200, -0.980) * 0.88
    };

    float3 rgb = sgrSampleArtwork(texPrev, texCurr, sgrSampler, warpedUV, lod, u.crossfade) * 0.20;
    for (int i = 0; i < 8; i++) {
        float2 tapUV = clamp(warpedUV + discOffsets[i] * radius, float2(0.02), float2(0.98));
        rgb += sgrSampleArtwork(texPrev, texCurr, sgrSampler, tapUV, lod, u.crossfade) * 0.10;
    }

    // Saturation & brightness uniforms.
    float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
    rgb = mix(float3(luma), rgb, u.saturation);
    rgb = max(rgb * u.brightness, float3(0.0));

    // Gentle highlight compression so bright covers preserve white text contrast.
    rgb = (rgb * 1.08) / (1.0 + rgb * 0.24);

    // Subtle vertical readability vignette (richer top/center, grounded bottom behind controls).
    float vignette = mix(0.92, 0.68, smoothstep(0.30, 1.0, in.uv.y));
    rgb *= vignette;

    // Fine film grain + subtle 8-bit anti-banding dither.
    float grainNoise = sgrHash12(in.position.xy + float2(fract(u.time * 2.5) * 31.0, 0.0)) - 0.5;
    float grainStrength = max(u.grain, 0.0) * 0.042 + (1.0 / 255.0);
    rgb += grainNoise * grainStrength;

    return float4(clamp(rgb, 0.0, 1.0), 1.0);
}

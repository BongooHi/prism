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
    float4 prevColors[4];
    float4 currColors[4];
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

static inline float sgrBlobDistance(
    float2 pos,
    float2 center,
    float t,
    float angleOffset,
    float stretchRate
) {
    float2 d = pos - center;
    float a = t * stretchRate + angleOffset;
    float ca = cos(a);
    float sa = sin(a);
    float2 rd = float2(ca * d.x - sa * d.y, sa * d.x + ca * d.y);
    rd.x *= 0.76 + 0.16 * sin(t * 0.62 + angleOffset);
    rd.y *= 1.18 + 0.16 * cos(t * 0.54 + angleOffset);
    return length(rd);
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

    float cf = clamp(u.crossfade, 0.0, 1.0);
    float3 col0 = mix(u.prevColors[0].rgb, u.currColors[0].rgb, cf);
    float3 col1 = mix(u.prevColors[1].rgb, u.currColors[1].rgb, cf);
    float3 col2 = mix(u.prevColors[2].rgb, u.currColors[2].rgb, cf);
    float3 col3 = mix(u.prevColors[3].rgb, u.currColors[3].rgb, cf);

    float aspect = max(u.aspect, 0.25);
    float2 uv = in.uv;
    // Clamp aspect scaling so both tall players and wide preview banners spread all 4 blobs cleanly.
    float2 aspectScale = float2(clamp(aspect, 0.65, 1.55), 1.0);
    float2 p = (uv - 0.5) * aspectScale;

    // u.time increments every frame scaled by speed on the CPU so live speed changes never jump.
    float t = u.time * 0.58;
    float warpAmt = clamp(u.warp, 0.0, 2.0);

    // Fluid rotational swirl + two-stage FBM domain warp for Apple Music / Chroma lava-lamp flow.
    float r2 = dot(p, p);
    float swirlAngle = sin(t * 0.42 + r2 * 2.1) * 0.62 * warpAmt;
    float cs = cos(swirlAngle);
    float sn = sin(swirlAngle);
    float2 sp = float2(cs * p.x - sn * p.y, sn * p.x + cs * p.y);

    float2 q = float2(
        sgrFbm(sp * 1.45 + float2(t * 0.36, -t * 0.27)),
        sgrFbm(sp * 1.45 + float2(-t * 0.31, t * 0.39) + float2(5.2, 1.3))
    ) - 0.5;

    float2 r = float2(
        sgrFbm(sp * 1.70 + 1.90 * q + float2(1.7, 9.2) + float2(t * 0.28, t * 0.22)),
        sgrFbm(sp * 1.70 + 1.90 * q + float2(8.3, 2.8) + float2(-t * 0.24, t * 0.31))
    ) - 0.5;

    float2 harmonic = float2(
        sin(sp.y * 2.6 + t * 0.85) * 0.16,
        cos(sp.x * 2.5 - t * 0.72) * 0.16
    );

    float2 flow = q * 0.50 + r * 0.85 + harmonic;
    float2 domain = sp + flow * (0.42 * warpAmt);

    // 4 large orbiting organic color blobs with non-harmonic periods.
    float2 c0 = float2(0.34 * cos(t * 0.43 + 0.4), 0.35 * sin(t * 0.37 + 1.1));
    float2 c1 = float2(0.36 * sin(t * 0.51 + 2.2), 0.33 * cos(t * 0.41 + 0.7));
    float2 c2 = float2(0.35 * cos(t * 0.39 + 3.8), 0.36 * sin(t * 0.49 + 2.9));
    float2 c3 = float2(0.33 * sin(t * 0.47 + 5.1), 0.34 * cos(t * 0.53 + 4.3));

    float d0 = sgrBlobDistance(domain, c0, t, 0.3,  0.34);
    float d1 = sgrBlobDistance(domain, c1, t, 1.9, -0.29);
    float d2 = sgrBlobDistance(domain, c2, t, 3.4,  0.26);
    float d3 = sgrBlobDistance(domain, c3, t, 4.7, -0.37);

    float sigma = 0.34 + clamp(u.blur, 2.0, 25.0) * 0.022;
    float inv2s2 = 1.0 / (2.0 * sigma * sigma);

    float w0 = exp(-d0 * d0 * inv2s2) * (1.0 + 0.22 * sin(t * 0.62 + 0.0));
    float w1 = exp(-d1 * d1 * inv2s2) * (1.0 + 0.22 * sin(t * 0.75 + 1.8));
    float w2 = exp(-d2 * d2 * inv2s2) * (1.0 + 0.22 * sin(t * 0.54 + 3.3));
    float w3 = exp(-d3 * d3 * inv2s2) * (1.0 + 0.22 * sin(t * 0.69 + 4.9));

    float wSum = w0 + w1 + w2 + w3 + 0.06;
    float3 baseMix = (col0 + col1 + col2 + col3) * 0.22;
    float3 blobRGB = (col0 * w0 + col1 * w1 + col2 * w2 + col3 * w3 + baseMix * 0.06) / wSum;

    // Subtle warped artwork texture sheen (never darkens the vibrant blob field).
    float2 baseUV = (uv - 0.5) * 0.78 + 0.5;
    float2 warpedUV = clamp(baseUV + flow * (0.28 * warpAmt), float2(0.03), float2(0.97));
    float lod = clamp(2.5 + u.blur * 0.20, 1.5, 6.0);
    float3 artSample = sgrSampleArtwork(texPrev, texCurr, sgrSampler, warpedUV, lod, cf);
    float3 rgb = mix(blobRGB, max(blobRGB, artSample * 1.15), 0.16);

    // Saturation & brightness uniforms.
    float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
    rgb = mix(float3(luma), rgb, u.saturation);
    rgb = max(rgb * u.brightness, float3(0.0));

    // Soft filmic shoulder keeps saturated highlights vivid without blowing out white text.
    rgb = (rgb * 1.12) / (1.0 + rgb * 0.22);

    // Subtle bottom readability shade (keeps thumbnails punchy and player controls legible).
    float shade = mix(0.98, 0.76, smoothstep(0.45, 1.0, uv.y));
    rgb *= shade;

    // Fine film grain + subtle 8-bit anti-banding dither.
    float grainNoise = sgrHash12(in.position.xy + float2(fract(u.time * 2.5) * 31.0, 0.0)) - 0.5;
    float grainStrength = max(u.grain, 0.0) * 0.038 + (1.0 / 255.0);
    rgb += grainNoise * grainStrength;

    return float4(clamp(rgb, 0.0, 1.0), 1.0);
}

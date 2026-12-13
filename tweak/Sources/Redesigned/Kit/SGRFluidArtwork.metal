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
    float lyricsDim;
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
        float2(-1.0f, -1.0f),
        float2( 1.0f, -1.0f),
        float2(-1.0f,  1.0f),
        float2( 1.0f,  1.0f)
    };
    constexpr float2 uvs[4] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f)
    };
    SGRFluidVertexOut out;
    out.position = float4(positions[vid], 0.0f, 1.0f);
    out.uv = uvs[vid];
    return out;
}

static inline float sgrHash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031f);
    p3 += dot(p3, p3.yzx + 33.33f);
    return fract((p3.x + p3.y) * p3.z);
}

static inline float sgrNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);

    float a = sgrHash12(i + float2(0.0f, 0.0f));
    float b = sgrHash12(i + float2(1.0f, 0.0f));
    float c = sgrHash12(i + float2(0.0f, 1.0f));
    float d = sgrHash12(i + float2(1.0f, 1.0f));

    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float2 sgrRotate2D(float2 p) {
    return float2(0.80f * p.x - 0.60f * p.y, 0.60f * p.x + 0.80f * p.y);
}

static inline float sgrFbm(float2 p) {
    float value = 0.0f;
    float amp = 0.55f;
    value += amp * sgrNoise(p);
    p = sgrRotate2D(p) * 1.95f + float2(1.7f, 9.2f);
    amp *= 0.5f;
    value += amp * sgrNoise(p);
    p = sgrRotate2D(p) * 1.95f + float2(4.3f, 2.1f);
    amp *= 0.5f;
    value += amp * sgrNoise(p);
    return value;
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
    rd.x *= 0.78f + 0.16f * sin(t * 0.62f + angleOffset);
    rd.y *= 1.16f + 0.16f * cos(t * 0.54f + angleOffset);
    return length(rd);
}

fragment float4 sgr_fluid_fragment(
    SGRFluidVertexOut in [[stage_in]],
    constant SGRFluidUniforms &u [[buffer(0)]]
) {
    float cf = clamp(u.crossfade, 0.0f, 1.0f);
    float3 cols[4];
    for (int i = 0; i < 4; i++) {
        cols[i] = mix(u.prevColors[i].rgb, u.currColors[i].rgb, cf);
    }

    float aspect = max(u.aspect, 0.25f);
    float2 uv = in.uv;
    float2 aspectScale = float2(clamp(aspect, 0.70f, 1.45f), 1.0f);
    float2 p = (uv - 0.5f) * aspectScale;

    // u.time increments every frame scaled by speed on the CPU so live speed changes never jump.
    float t = u.time * 0.65f;
    float warpAmt = clamp(u.warp, 0.0f, 2.0f);

    // Rotational fluid swirl + two-stage domain warp for calm Apple Music / Chroma lava-lamp flow.
    float r2 = dot(p, p);
    float swirlAngle = sin(t * 0.45f + r2 * 2.1f) * 0.62f * warpAmt;
    float cs = cos(swirlAngle);
    float sn = sin(swirlAngle);
    float2 sp = float2(cs * p.x - sn * p.y, sn * p.x + cs * p.y);

    float2 q = float2(
        sgrFbm(sp * 1.45f + float2(t * 0.34f, -t * 0.26f)),
        sgrFbm(sp * 1.45f + float2(-t * 0.29f, t * 0.37f) + float2(5.2f, 1.3f))
    ) - 0.5f;

    float2 r = float2(
        sgrFbm(sp * 1.75f + 1.80f * q + float2(1.7f, 9.2f) + float2(t * 0.25f, t * 0.20f)),
        sgrFbm(sp * 1.75f + 1.80f * q + float2(8.3f, 2.8f) + float2(-t * 0.22f, t * 0.29f))
    ) - 0.5f;

    float2 harmonic = float2(
        sin(sp.y * 2.4f + t * 0.78f) * 0.11f,
        cos(sp.x * 2.3f - t * 0.68f) * 0.11f
    );

    float2 flow = q * 0.48f + r * 0.85f + harmonic;
    float2 domain = sp + flow * (0.34f * warpAmt);

    // 4 large orbiting organic color pockets with non-harmonic periods.
    float2 centers[4] = {
        float2(0.32f * cos(t * 0.43f + 0.3f), 0.34f * sin(t * 0.37f + 1.1f)),
        float2(0.33f * sin(t * 0.51f + 2.1f), 0.32f * cos(t * 0.41f + 0.7f)),
        float2(0.31f * cos(t * 0.39f + 3.8f), 0.33f * sin(t * 0.49f + 2.9f)),
        float2(0.28f * sin(t * 0.47f + 5.1f), 0.30f * cos(t * 0.53f + 4.3f))
    };
    float baseRadii[4] = {0.42f, 0.44f, 0.40f, 0.38f};
    float angleOffsets[4] = {0.3f, 1.9f, 3.4f, 4.7f};
    float stretchRates[4] = {0.34f, -0.29f, 0.26f, -0.37f};

    // Calibrated Blur: 0..10 keeps crisp, distinct lava-lamp pockets; 11..25 softens into dreamy clouds.
    float blurNorm = clamp(u.blur / 25.0f, 0.0f, 1.0f);
    float edge = mix(0.06f, 0.44f, pow(blurNorm, 0.85f));

    float m[4];
    float pWeights[4];
    float pSum = 0.0f;
    float mSum = 0.0f;
    float invField = 1.0f;

    for (int i = 0; i < 4; i++) {
        float dist = sgrBlobDistance(domain, centers[i], t, angleOffsets[i], stretchRates[i]);
        float R = baseRadii[i] * (1.0f + 0.11f * sin(t * 0.65f + float(i) * 1.5f));
        float core = smoothstep(R + edge, max(0.01f, R - edge * 0.75f), dist);
        float haloSigma = R * 0.75f + edge * 0.55f;
        float halo = exp(-(dist * dist) / (2.0f * haloSigma * haloSigma));
        float mi = clamp(core * 0.88f + halo * 0.32f, 0.0f, 1.0f);
        m[i] = mi;
        float pw = pow(mi + 1e-4f, 2.3f);
        pWeights[i] = pw;
        pSum += pw;
        mSum += mi;
        invField *= (1.0f - mi);
    }

    float3 blobColor = float3(0.0f);
    float3 valleyColor = float3(0.0f);
    for (int i = 0; i < 4; i++) {
        blobColor += cols[i] * pWeights[i];
        valleyColor += cols[i] * m[i];
    }
    blobColor /= max(pSum, 1e-4f);
    valleyColor = (valleyColor / (mSum + 0.25f)) * 0.30f;

    float field = clamp(1.0f - invField, 0.0f, 1.0f);
    float3 rgb = mix(valleyColor, blobColor, smoothstep(0.05f, 0.92f, field));

    // Subtle bloom where blobs overlap (proportional to blob color so dark covers stay dark).
    float overlap = clamp(mSum - 1.15f, 0.0f, 0.8f);
    rgb += blobColor * (overlap * 0.08f);

    // Saturation & brightness uniforms.
    float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    rgb = max(mix(float3(luma), rgb, u.saturation), float3(0.0f));
    rgb *= u.brightness;

    // Gentle highlight shoulder above 0.74 preserves midtone punch while keeping bright blobs smooth.
    float3 over = max(rgb - 0.74f, float3(0.0f));
    rgb = min(rgb, float3(0.74f)) + over / (1.0f + over * 1.15f);

    // When lyrics are active, softly roll off peak brightness on bright album palettes
    // so white lyrics remain high-contrast without darkening already dark covers.
    if (u.lyricsDim > 0.001f) {
        float postLuma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
        float capLuma = 0.38f;
        if (postLuma > capLuma) {
            float compressed = capLuma + (postLuma - capLuma) * 0.28f;
            float targetLuma = mix(postLuma, compressed, clamp(u.lyricsDim, 0.0f, 1.0f));
            rgb *= targetLuma / max(postLuma, 1e-4f);
        }
    }

    // Subtle bottom readability shade.
    float shade = mix(1.0f, 0.86f, smoothstep(0.55f, 1.0f, uv.y));
    rgb *= shade;

    // Fine film grain + subtle 8-bit anti-banding dither.
    float grainNoise = sgrHash12(in.position.xy + float2(fract(u.time * 2.5f) * 31.0f, 0.0f)) - 0.5f;
    float grainStrength = max(u.grain, 0.0f) * 0.032f + (1.0f / 255.0f);
    rgb += grainNoise * grainStrength;

    return float4(clamp(rgb, 0.0f, 1.0f), 1.0f);
}

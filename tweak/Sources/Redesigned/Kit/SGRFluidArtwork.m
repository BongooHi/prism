#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <simd/simd.h>
#import "Core/SGCore.h"
#import "SGRFluidArtwork.h"
#import "SGRFluidArtworkShader.h"
#import "SGRBridges.h"
#import "SGRTokens.h"

NSNotificationName const SGRFluidArtworkSettingsDidChangeNotification = @"spotifyglass.redesign.fluid.settingsDidChange";

enum {
    kArtworkTexSize = 32,
};
static const CFTimeInterval kCrossfadeDuration = 0.6;
static const NSInteger kThrottledFPS = 15;
static const NSInteger kDefaultFPS = 24;
static const NSInteger kMaxAmbientFPS = 30;
static NSString *const kFluidTuningVersionKey = @"spotifyglass.redesign.fluid.tuningVersion";
static const NSInteger kFluidTuningVersion = 4;

static NSHashTable<SGRFluidArtworkView *> *sgr_liveFluidViews(void) {
    static NSHashTable<SGRFluidArtworkView *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}

static BOOL sgr_hasVisibleFluidOverlay(void) {
    for (SGRFluidArtworkView *v in sgr_liveFluidViews().allObjects) {
        if (v.isFullscreenOverlay && v.window != nil && !v.hidden && v.alpha > 0.01) {
            return YES;
        }
    }
    return NO;
}

static void sgr_publishFluidTelemetry(void) {
    int32_t activeCount = 0;
    int32_t maxFPS = 0;
    BOOL anyPausedForCanvas = NO;
    BOOL canvasFS = SGTelemetryCanvasIsFullScreenActive();
    for (SGRFluidArtworkView *v in sgr_liveFluidViews().allObjects) {
        if (!v.isFullscreenOverlay && !v.ignoresMotionToggle && canvasFS && v.window != nil) {
            anyPausedForCanvas = YES;
        }
        MTKView *mv = [v valueForKey:@"_mtkView"];
        if (mv && !mv.paused && v.window != nil && !v.hidden && v.alpha > 0.01) {
            activeCount++;
            if ((int32_t)mv.preferredFramesPerSecond > maxFPS) {
                maxFPS = (int32_t)mv.preferredFramesPerSecond;
            }
        }
    }
    SGTelemetryFluidSetState(activeCount, maxFPS, anyPausedForCanvas);
}

typedef struct {
    simd_float4 colors[4];
} SGRFluidPaletteColors;

typedef struct {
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
    simd_float4 prevColors[4];
    simd_float4 currColors[4];
} SGRFluidUniforms;

#pragma mark - Presets & Persistence

SGRFluidPreset SGRCurrentFluidPreset(void) {
    NSInteger v = SGInt(SGRKeyFluidPreset, SGRFluidPresetDefault);
    if (v < SGRFluidPresetAppleMusic || v > SGRFluidPresetVivid) return SGRFluidPresetDefault;
    return (SGRFluidPreset)v;
}

NSString *SGRFluidPresetName(SGRFluidPreset preset) {
    switch (preset) {
        case SGRFluidPresetAppleMusic: return @"Apple Music";
        case SGRFluidPresetDefault:    return @"Default";
        case SGRFluidPresetSoft:       return @"Soft";
        case SGRFluidPresetVivid:      return @"Vivid";
    }
    return @"Default";
}

SGRFluidParams SGRFluidPresetParams(SGRFluidPreset preset) {
    switch (preset) {
        case SGRFluidPresetAppleMusic:
            return (SGRFluidParams){
                .speed = 0.35f,
                .warp = 0.60f,
                .grain = 0.25f,
                .blur = 10.0f,
                .saturation = 1.00f,
                .brightness = 0.70f,
            };
        case SGRFluidPresetSoft:
            return (SGRFluidParams){
                .speed = 0.25f,
                .warp = 0.45f,
                .grain = 0.30f,
                .blur = 17.0f,
                .saturation = 0.85f,
                .brightness = 0.65f,
            };
        case SGRFluidPresetVivid:
            return (SGRFluidParams){
                .speed = 0.60f,
                .warp = 1.00f,
                .grain = 0.45f,
                .blur = 3.0f,
                .saturation = 1.25f,
                .brightness = 0.90f,
            };
        case SGRFluidPresetDefault:
        default:
            return (SGRFluidParams){
                .speed = 0.40f,
                .warp = 0.75f,
                .grain = 0.35f,
                .blur = 5.0f,
                .saturation = 1.05f,
                .brightness = 0.75f,
            };
    }
}

static void storeParams(SGRFluidParams p);

static void migrateFluidTuningIfNeeded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (SGInt(kFluidTuningVersionKey, 0) >= kFluidTuningVersion) return;
        SGRFluidPreset preset = SGRCurrentFluidPreset();
        storeParams(SGRFluidPresetParams(preset));
        SGSetInt(kFluidTuningVersionKey, kFluidTuningVersion);
    });
}

static float readFloat(NSString *key, float fallback, float minVal, float maxVal) {
    id raw = [NSUserDefaults.standardUserDefaults objectForKey:key];
    if (![raw respondsToSelector:@selector(floatValue)]) return fallback;
    float v = [raw floatValue];
    if (!isfinite(v)) return fallback;
    return fminf(maxVal, fmaxf(minVal, v));
}

SGRFluidParams SGRCurrentFluidParams(void) {
    migrateFluidTuningIfNeeded();
    SGRFluidParams base = SGRFluidPresetParams(SGRCurrentFluidPreset());
    return (SGRFluidParams){
        .speed      = readFloat(SGRKeyFluidSpeed,      base.speed,      0.15f, 3.00f),
        .warp       = readFloat(SGRKeyFluidWarp,       base.warp,       0.00f, 2.00f),
        .grain      = readFloat(SGRKeyFluidGrain,      base.grain,      0.00f, 2.00f),
        .blur       = readFloat(SGRKeyFluidBlur,       base.blur,       0.00f, 25.00f),
        .saturation = readFloat(SGRKeyFluidSaturation, base.saturation, 0.50f, 3.00f),
        .brightness = readFloat(SGRKeyFluidBrightness, base.brightness, 0.50f, 1.50f),
    };
}

static void storeParams(SGRFluidParams p) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setDouble:p.speed      forKey:SGRKeyFluidSpeed];
    [ud setDouble:p.warp       forKey:SGRKeyFluidWarp];
    [ud setDouble:p.grain      forKey:SGRKeyFluidGrain];
    [ud setDouble:p.blur       forKey:SGRKeyFluidBlur];
    [ud setDouble:p.saturation forKey:SGRKeyFluidSaturation];
    [ud setDouble:p.brightness forKey:SGRKeyFluidBrightness];
}

static void postSettingsChanged(void) {
    if (NSThread.isMainThread) {
        [NSNotificationCenter.defaultCenter postNotificationName:SGRFluidArtworkSettingsDidChangeNotification object:nil];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:SGRFluidArtworkSettingsDidChangeNotification object:nil];
        });
    }
}

void SGRApplyFluidPreset(SGRFluidPreset preset) {
    SGSetInt(SGRKeyFluidPreset, preset);
    storeParams(SGRFluidPresetParams(preset));
    postSettingsChanged();
}

void SGRSetFluidParam(NSString *key, double value) {
    if (!key.length) return;
    [NSUserDefaults.standardUserDefaults setDouble:value forKey:key];
    postSettingsChanged();
}

void SGRResetFluidParamsToPreset(void) {
    storeParams(SGRFluidPresetParams(SGRCurrentFluidPreset()));
    postSettingsChanged();
}

BOOL SGRFluidParamsAreCustomized(void) {
    SGRFluidParams cur = SGRCurrentFluidParams();
    SGRFluidParams base = SGRFluidPresetParams(SGRCurrentFluidPreset());
    return fabsf(cur.speed - base.speed) > 0.01f
        || fabsf(cur.warp - base.warp) > 0.01f
        || fabsf(cur.grain - base.grain) > 0.01f
        || fabsf(cur.blur - base.blur) > 0.1f
        || fabsf(cur.saturation - base.saturation) > 0.01f
        || fabsf(cur.brightness - base.brightness) > 0.01f;
}

NSString *SGRFluidSummary(void) {
    if (!SGEnabled(SGRKeyPlayerMotion)) return @"Off";
    NSString *name = SGRFluidPresetName(SGRCurrentFluidPreset());
    return SGRFluidParamsAreCustomized() ? [name stringByAppendingString:@" · Custom"] : name;
}

#pragma mark - 4-Color Area-Weighted Palette Extraction

static SGRFluidPaletteColors SGRFluidFallbackPalette(void) {
    SGRFluidPaletteColors p;
    p.colors[0] = simd_make_float4(0.020f, 0.027f, 0.039f, 1.0f); // #05070A
    p.colors[1] = simd_make_float4(0.027f, 0.039f, 0.055f, 1.0f); // #070A0E
    p.colors[2] = simd_make_float4(0.035f, 0.051f, 0.071f, 1.0f); // #090D12
    p.colors[3] = simd_make_float4(0.047f, 0.067f, 0.094f, 1.0f); // #0C1118
    return p;
}

static void rgbToHsv(float r, float g, float b, float *h, float *s, float *v) {
    float hi = fmaxf(r, fmaxf(g, b));
    float lo = fminf(r, fminf(g, b));
    float d = hi - lo;
    *v = hi;
    *s = (hi > 1e-4f) ? (d / hi) : 0.0f;
    if (d < 1e-4f) {
        *h = 0.0f;
        return;
    }
    if (hi == r) {
        *h = (g - b) / d + (g < b ? 6.0f : 0.0f);
    } else if (hi == g) {
        *h = (b - r) / d + 2.0f;
    } else {
        *h = (r - g) / d + 4.0f;
    }
    *h /= 6.0f;
}

static simd_float4 hsvToRgb(float h, float s, float v) {
    h = h - floorf(h);
    float c = v * s;
    float x = c * (1.0f - fabsf(fmodf(h * 6.0f, 2.0f) - 1.0f));
    float m = v - c;
    float r = 0, g = 0, b = 0;
    float sector = h * 6.0f;
    if (sector < 1.0f)      { r = c; g = x; b = 0; }
    else if (sector < 2.0f) { r = x; g = c; b = 0; }
    else if (sector < 3.0f) { r = 0; g = c; b = x; }
    else if (sector < 4.0f) { r = 0; g = x; b = c; }
    else if (sector < 5.0f) { r = x; g = 0; b = c; }
    else                    { r = c; g = 0; b = x; }
    return simd_make_float4(fminf(1.0f, fmaxf(0.0f, r + m)),
                            fminf(1.0f, fmaxf(0.0f, g + m)),
                            fminf(1.0f, fmaxf(0.0f, b + m)),
                            1.0f);
}

typedef struct {
    float r, g, b;
    int count;
} SGRAreaCluster;

static float rgbDistSq(float r0, float g0, float b0, float r1, float g1, float b1) {
    float dr = r0 - r1, dg = g0 - g1, db = b0 - b1;
    return dr * dr + dg * dg + db * db;
}

static void sortClustersDescending(SGRAreaCluster *clusters, int count) {
    for (int i = 0; i < count - 1; i++) {
        for (int j = i + 1; j < count; j++) {
            if (clusters[j].count > clusters[i].count) {
                SGRAreaCluster tmp = clusters[i];
                clusters[i] = clusters[j];
                clusters[j] = tmp;
            }
        }
    }
}

static void mergeIntoCluster(SGRAreaCluster *dst, const SGRAreaCluster *src) {
    int tot = dst->count + src->count;
    if (tot <= 0) return;
    dst->r = (dst->r * (float)dst->count + src->r * (float)src->count) / (float)tot;
    dst->g = (dst->g * (float)dst->count + src->g * (float)src->count) / (float)tot;
    dst->b = (dst->b * (float)dst->count + src->b * (float)src->count) / (float)tot;
    dst->count = tot;
}

static SGRFluidPaletteColors extractAreaPalette(const uint8_t *px, NSUInteger size) {
    if (!px || size < 4) return SGRFluidFallbackPalette();

    // Sample all pixels on the 32x32 grid with equal spatial area weight (never discard dark pixels).
    enum { kMaxPx = 32 * 32, kBins = 512, kMaxSeeds = 12 };
    float pixR[kMaxPx], pixG[kMaxPx], pixB[kMaxPx];
    int pixCount = 0;

    double binR[kBins] = {0}, binG[kBins] = {0}, binB[kBins] = {0};
    int binCnt[kBins] = {0};

    for (NSUInteger y = 0; y < size && pixCount < kMaxPx; y++) {
        for (NSUInteger x = 0; x < size && pixCount < kMaxPx; x++) {
            const uint8_t *p = px + (y * size + x) * 4;
            float r = 0, g = 0, b = 0;
            if (p[3] >= 16) {
                float a = (float)p[3] / 255.0f;
                r = fminf(1.0f, ((float)p[0] / 255.0f) / a);
                g = fminf(1.0f, ((float)p[1] / 255.0f) / a);
                b = fminf(1.0f, ((float)p[2] / 255.0f) / a);
            }
            pixR[pixCount] = r;
            pixG[pixCount] = g;
            pixB[pixCount] = b;
            pixCount++;

            int br = MIN(7, MAX(0, (int)(r * 7.99f)));
            int bg = MIN(7, MAX(0, (int)(g * 7.99f)));
            int bb = MIN(7, MAX(0, (int)(b * 7.99f)));
            int bin = (br << 6) | (bg << 3) | bb;
            binR[bin] += r;
            binG[bin] += g;
            binB[bin] += b;
            binCnt[bin]++;
        }
    }
    if (pixCount == 0) return SGRFluidFallbackPalette();

    SGRAreaCluster dense[kBins];
    int denseCount = 0;
    for (int i = 0; i < kBins; i++) {
        if (binCnt[i] >= 3) {
            dense[denseCount++] = (SGRAreaCluster){
                (float)(binR[i] / binCnt[i]),
                (float)(binG[i] / binCnt[i]),
                (float)(binB[i] / binCnt[i]),
                binCnt[i],
            };
        }
    }
    if (denseCount == 0) {
        for (int i = 0; i < kBins; i++) {
            if (binCnt[i] > 0) {
                dense[denseCount++] = (SGRAreaCluster){
                    (float)(binR[i] / binCnt[i]),
                    (float)(binG[i] / binCnt[i]),
                    (float)(binB[i] / binCnt[i]),
                    binCnt[i],
                };
            }
        }
    }
    if (denseCount == 0) return SGRFluidFallbackPalette();
    sortClustersDescending(dense, denseCount);

    // Deterministic farthest-first density-weighted seed selection so tiny edge artifacts cannot steal a centroid.
    float seedR[kMaxSeeds], seedG[kMaxSeeds], seedB[kMaxSeeds];
    int seedCount = 1;
    seedR[0] = dense[0].r;
    seedG[0] = dense[0].g;
    seedB[0] = dense[0].b;
    int maxSeeds = MIN(kMaxSeeds, denseCount);
    while (seedCount < maxSeeds) {
        int bestIdx = -1;
        float bestScore = -1.0f;
        for (int i = 0; i < denseCount; i++) {
            float minD2 = 1e9f;
            for (int s = 0; s < seedCount; s++) {
                float d2 = rgbDistSq(dense[i].r, dense[i].g, dense[i].b, seedR[s], seedG[s], seedB[s]);
                if (d2 < minD2) minD2 = d2;
            }
            float sc = minD2 * sqrtf((float)dense[i].count);
            if (sc > bestScore) {
                bestScore = sc;
                bestIdx = i;
            }
        }
        if (bestIdx < 0) break;
        seedR[seedCount] = dense[bestIdx].r;
        seedG[seedCount] = dense[bestIdx].g;
        seedB[seedCount] = dense[bestIdx].b;
        seedCount++;
    }

    // 8 k-means iterations over all 1024 pixels.
    for (int iter = 0; iter < 8; iter++) {
        double sumR[kMaxSeeds] = {0}, sumG[kMaxSeeds] = {0}, sumB[kMaxSeeds] = {0};
        int cnt[kMaxSeeds] = {0};
        for (int p = 0; p < pixCount; p++) {
            int best = 0;
            float bestD2 = rgbDistSq(pixR[p], pixG[p], pixB[p], seedR[0], seedG[0], seedB[0]);
            for (int s = 1; s < seedCount; s++) {
                float d2 = rgbDistSq(pixR[p], pixG[p], pixB[p], seedR[s], seedG[s], seedB[s]);
                if (d2 < bestD2) {
                    bestD2 = d2;
                    best = s;
                }
            }
            sumR[best] += pixR[p];
            sumG[best] += pixG[p];
            sumB[best] += pixB[p];
            cnt[best]++;
        }
        for (int s = 0; s < seedCount; s++) {
            if (cnt[s] > 0) {
                seedR[s] = (float)(sumR[s] / cnt[s]);
                seedG[s] = (float)(sumG[s] / cnt[s]);
                seedB[s] = (float)(sumB[s] / cnt[s]);
            }
        }
    }

    double finR[kMaxSeeds] = {0}, finG[kMaxSeeds] = {0}, finB[kMaxSeeds] = {0};
    int finCnt[kMaxSeeds] = {0};
    for (int p = 0; p < pixCount; p++) {
        int best = 0;
        float bestD2 = rgbDistSq(pixR[p], pixG[p], pixB[p], seedR[0], seedG[0], seedB[0]);
        for (int s = 1; s < seedCount; s++) {
            float d2 = rgbDistSq(pixR[p], pixG[p], pixB[p], seedR[s], seedG[s], seedB[s]);
            if (d2 < bestD2) {
                bestD2 = d2;
                best = s;
            }
        }
        finR[best] += pixR[p];
        finG[best] += pixG[p];
        finB[best] += pixB[p];
        finCnt[best]++;
    }

    SGRAreaCluster clusters[kMaxSeeds];
    int clusterCount = 0;
    for (int s = 0; s < seedCount; s++) {
        if (finCnt[s] > 0) {
            clusters[clusterCount++] = (SGRAreaCluster){
                (float)(finR[s] / finCnt[s]),
                (float)(finG[s] / finCnt[s]),
                (float)(finB[s] / finCnt[s]),
                finCnt[s],
            };
        }
    }
    if (clusterCount == 0) return SGRFluidFallbackPalette();
    sortClustersDescending(clusters, clusterCount);

    // Consolidate near-black clusters, tight RGB duplicates, and same-hue gradient bands.
    SGRAreaCluster merged[kMaxSeeds];
    int mergedCount = 0;
    for (int c = 0; c < clusterCount; c++) {
        float cLuma = 0.2126f * clusters[c].r + 0.7152f * clusters[c].g + 0.0722f * clusters[c].b;
        float ch = 0, cs = 0, cv = 0;
        rgbToHsv(clusters[c].r, clusters[c].g, clusters[c].b, &ch, &cs, &cv);
        int target = -1;
        for (int m = 0; m < mergedCount; m++) {
            float mLuma = 0.2126f * merged[m].r + 0.7152f * merged[m].g + 0.0722f * merged[m].b;
            float mh = 0, ms = 0, mv = 0;
            rgbToHsv(merged[m].r, merged[m].g, merged[m].b, &mh, &ms, &mv);
            float dh = fabsf(ch - mh);
            if (dh > 0.5f) dh = 1.0f - dh;
            float d2 = rgbDistSq(clusters[c].r, clusters[c].g, clusters[c].b, merged[m].r, merged[m].g, merged[m].b);
            BOOL sameDark = (cLuma < 0.055f && mLuma < 0.055f);
            BOOL sameHue = (cs > 0.25f && ms > 0.25f && cLuma > 0.055f && mLuma > 0.055f && dh < 0.085f && d2 < (0.45f * 0.45f));
            if (sameDark || d2 < (0.14f * 0.14f) || sameHue) {
                target = m;
                break;
            }
        }
        if (target >= 0) {
            mergeIntoCluster(&merged[target], &clusters[c]);
        } else {
            merged[mergedCount++] = clusters[c];
        }
    }

    // Absorb tiny edge-noise clusters (< 3.5% of grid area) into their nearest major cluster.
    int minAreaCount = MAX(1, (int)lroundf((float)pixCount * 0.035f));
    sortClustersDescending(merged, mergedCount);
    while (mergedCount > 1 && merged[mergedCount - 1].count < minAreaCount) {
        SGRAreaCluster small = merged[--mergedCount];
        int best = 0;
        float bestD2 = rgbDistSq(small.r, small.g, small.b, merged[0].r, merged[0].g, merged[0].b);
        for (int m = 1; m < mergedCount; m++) {
            float d2 = rgbDistSq(small.r, small.g, small.b, merged[m].r, merged[m].g, merged[m].b);
            if (d2 < bestD2) {
                bestD2 = d2;
                best = m;
            }
        }
        mergeIntoCluster(&merged[best], &small);
        sortClustersDescending(merged, mergedCount);
    }

    if (mergedCount > 4) {
        for (int extra = 4; extra < mergedCount; extra++) {
            int best = 0;
            float bestD2 = rgbDistSq(merged[extra].r, merged[extra].g, merged[extra].b, merged[0].r, merged[0].g, merged[0].b);
            for (int m = 1; m < 4; m++) {
                float d2 = rgbDistSq(merged[extra].r, merged[extra].g, merged[extra].b, merged[m].r, merged[m].g, merged[m].b);
                if (d2 < bestD2) {
                    bestD2 = d2;
                    best = m;
                }
            }
            mergeIntoCluster(&merged[best], &merged[extra]);
        }
        mergedCount = 4;
        sortClustersDescending(merged, mergedCount);
    }

    int totalCount = 0;
    for (int i = 0; i < mergedCount; i++) totalCount += merged[i].count;

    float quotas[4] = {0};
    int slots[4] = {0};
    int assigned = 0;
    for (int i = 0; i < mergedCount; i++) {
        quotas[i] = ((float)merged[i].count / (float)totalCount) * 4.0f;
        slots[i] = (int)floorf(quotas[i]);
        assigned += slots[i];
    }
    for (int i = 0; i < mergedCount && assigned < 4; i++) {
        if (slots[i] == 0 && ((float)merged[i].count / (float)totalCount) >= 0.11f) {
            slots[i] = 1;
            assigned++;
        }
    }
    while (assigned < 4) {
        int best = 0;
        float bestRem = -1e9f;
        for (int i = 0; i < mergedCount; i++) {
            float rem = quotas[i] - (float)slots[i];
            if (rem > bestRem) {
                bestRem = rem;
                best = i;
            }
        }
        slots[best]++;
        assigned++;
    }
    while (assigned > 4) {
        int worst = -1;
        float worstScore = 1e9f;
        for (int i = 0; i < mergedCount; i++) {
            if (slots[i] <= 0) continue;
            float sc = quotas[i] - (float)(slots[i] - 1);
            if (sc < worstScore) {
                worstScore = sc;
                worst = i;
            }
        }
        if (worst < 0) break;
        slots[worst]--;
        assigned--;
    }

    // Fold any 0-slot same-hue clusters into their matching winning slot so gradient accents keep true hue.
    for (int i = 0; i < mergedCount; i++) {
        if (slots[i] != 0) continue;
        float cLuma = 0.2126f * merged[i].r + 0.7152f * merged[i].g + 0.0722f * merged[i].b;
        if (cLuma < 0.055f) continue;
        float ch = 0, cs = 0, cv = 0;
        rgbToHsv(merged[i].r, merged[i].g, merged[i].b, &ch, &cs, &cv);
        for (int j = 0; j < mergedCount; j++) {
            if (slots[j] == 0) continue;
            float mh = 0, ms = 0, mv = 0;
            rgbToHsv(merged[j].r, merged[j].g, merged[j].b, &mh, &ms, &mv);
            float dh = fabsf(ch - mh);
            if (dh > 0.5f) dh = 1.0f - dh;
            if (cs > 0.20f && ms > 0.20f && dh < 0.10f) {
                mergeIntoCluster(&merged[j], &merged[i]);
                break;
            }
        }
    }

    // Subtle accent hue only to give pure-black obsidian slots (#05070A - #0D131A) cohesive depth.
    int accentIdx = 0;
    for (int i = 0; i < mergedCount; i++) {
        float luma = 0.2126f * merged[i].r + 0.7152f * merged[i].g + 0.0722f * merged[i].b;
        float hi = fmaxf(merged[i].r, fmaxf(merged[i].g, merged[i].b));
        float lo = fminf(merged[i].r, fminf(merged[i].g, merged[i].b));
        if (luma > 0.055f && (hi - lo) > 0.06f) {
            accentIdx = i;
            break;
        }
    }
    float ah = 0, as = 0, av = 0;
    rgbToHsv(merged[accentIdx].r, merged[accentIdx].g, merged[accentIdx].b, &ah, &as, &av);
    if (as <= 0.06f) {
        ah = 0.58f;
        as = 0.25f;
    }

    SGRFluidPaletteColors out;
    int outIdx = 0;
    for (int i = 0; i < mergedCount && outIdx < 4; i++) {
        float luma = 0.2126f * merged[i].r + 0.7152f * merged[i].g + 0.0722f * merged[i].b;
        for (int k = 0; k < slots[i] && outIdx < 4; k++) {
            if (luma < 0.055f) {
                float v = 0.035f + 0.025f * ((float)k / (float)MAX(1, slots[i]));
                out.colors[outIdx++] = hsvToRgb(ah, fminf(0.45f, fmaxf(0.18f, as * 0.50f)), v);
            } else {
                out.colors[outIdx++] = simd_make_float4(merged[i].r, merged[i].g, merged[i].b, 1.0f);
            }
        }
    }
    while (outIdx < 4) {
        out.colors[outIdx] = out.colors[0];
        outIdx++;
    }
    return out;
}

#pragma mark - Shared Metal Pipeline & Palette Cache

@interface SGRFluidArtworkAsset : NSObject
@property (nonatomic) SGRFluidPaletteColors palette;
@end

@implementation SGRFluidArtworkAsset
@end

@interface SGRFluidMetalContext : NSObject
@property (nonatomic, readonly) id<MTLDevice> device;
@property (nonatomic, readonly) id<MTLCommandQueue> commandQueue;
@property (nonatomic, readonly) id<MTLRenderPipelineState> pipeline;
@property (nonatomic, readonly) CIContext *ciContext;
@property (nonatomic, readonly) dispatch_queue_t textureQueue;
@property (nonatomic, readonly) NSCache<NSString *, SGRFluidArtworkAsset *> *assetCache;
+ (instancetype)shared;
@end

@implementation SGRFluidMetalContext

+ (instancetype)shared {
    static SGRFluidMetalContext *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [SGRFluidMetalContext new];
    });
    return shared.pipeline ? shared : nil;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _device = MTLCreateSystemDefaultDevice();
    if (!_device) return nil;
    _commandQueue = [_device newCommandQueue];
    if (!_commandQueue) return nil;

    NSError *error = nil;
    id<MTLLibrary> library = nil;

    if (kSGRFluidShaderMetallibLength > 0) {
        dispatch_data_t data = dispatch_data_create(kSGRFluidShaderMetallibBytes, kSGRFluidShaderMetallibLength, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        library = [_device newLibraryWithData:data error:&error];
        if (!library) SGLog(@"fluid: precompiled metallib load failed (%@), compiling MSL source", error.localizedDescription);
    }

    if (!library && kSGRFluidShaderSourceLength > 0) {
        NSString *source = [[NSString alloc] initWithBytes:kSGRFluidShaderSourceBytes length:kSGRFluidShaderSourceLength encoding:NSUTF8StringEncoding];
        if (source.length) {
            error = nil;
            library = [_device newLibraryWithSource:source options:nil error:&error];
        }
    }

    if (!library) {
        SGLog(@"fluid: failed to build shader library: %@", error.localizedDescription);
        return nil;
    }

    id<MTLFunction> vert = [library newFunctionWithName:@"sgr_fluid_vertex"];
    id<MTLFunction> frag = [library newFunctionWithName:@"sgr_fluid_fragment"];
    if (!vert || !frag) {
        SGLog(@"fluid: missing shader entry points");
        return nil;
    }

    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vert;
    desc.fragmentFunction = frag;
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;

    error = nil;
    _pipeline = [_device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!_pipeline) {
        SGLog(@"fluid: failed to create pipeline: %@", error.localizedDescription);
        return nil;
    }

    _textureQueue = dispatch_queue_create("spotifyglass.redesign.fluidTexture",
                                          dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    _ciContext = [CIContext contextWithMTLDevice:_device options:@{kCIContextCacheIntermediates: @NO}];
    _assetCache = [NSCache new];
    _assetCache.countLimit = 16;
    __weak SGRFluidMetalContext *weakSelf = self;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(__unused NSNotification *note) {
        [weakSelf.assetCache removeAllObjects];
    }];
    return self;
}

- (void)assetForImage:(UIImage *)image identity:(NSString *)identity completion:(void (^)(SGRFluidArtworkAsset *asset))completion {
    if (!image || !completion) return;
    if (identity.length) {
        SGRFluidArtworkAsset *cached = [_assetCache objectForKey:identity];
        if (cached) {
            completion(cached);
            return;
        }
    }

    CGImageRef cg = image.CGImage;
    CIImage *ci = !cg ? image.CIImage : nil;
    if (!cg && !ci) {
        completion(nil);
        return;
    }
    if (cg) CGImageRetain(cg);
    dispatch_async(_textureQueue, ^{
        CGImageRef ownedCG = cg;
        if (!ownedCG && ci) {
            CIContext *ciCtx = self.ciContext ?: [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
            ownedCG = [ciCtx createCGImage:ci fromRect:ci.extent];
        }
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(NULL, kArtworkTexSize, kArtworkTexSize, 8, kArtworkTexSize * 4,
                                                 srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(srgb);

        SGRFluidArtworkAsset *asset = nil;
        if (ctx && ownedCG) {
            CGFloat iw = CGImageGetWidth(ownedCG), ih = CGImageGetHeight(ownedCG);
            if (iw > 0 && ih > 0) {
                CGFloat scale = MAX((CGFloat)kArtworkTexSize / iw, (CGFloat)kArtworkTexSize / ih);
                CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
                CGContextDrawImage(ctx, CGRectMake((kArtworkTexSize - iw * scale) / 2.0,
                                                   (kArtworkTexSize - ih * scale) / 2.0,
                                                   iw * scale, ih * scale), ownedCG);
                const uint8_t *px = CGBitmapContextGetData(ctx);
                if (px) {
                    asset = [SGRFluidArtworkAsset new];
                    asset.palette = extractAreaPalette(px, kArtworkTexSize);
                }
            }
        }
        if (ctx) CGContextRelease(ctx);
        if (ownedCG) CGImageRelease(ownedCG);

        if (asset && identity.length) [self.assetCache setObject:asset forKey:identity];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(asset);
        });
    });
}

@end

#pragma mark - SGRFluidArtworkView

@interface SGRFluidArtworkView () <MTKViewDelegate>
- (void)updateRenderState;
@end

static BOOL fluidAppIsActive(void) {
    return !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

static BOOL fluidHierarchyIsVisible(UIView *view) {
    if (!view || !view.window) return NO;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden || v.alpha <= 0.01) return NO;
    }
    return YES;
}

@implementation SGRFluidArtworkView {
    SGRFluidMetalContext *_ctx;
    MTKView *_mtkView;
    UIView *_lyricsScrim;
    SGRFluidPaletteColors _prevPalette;
    SGRFluidPaletteColors _currPalette;
    __weak UIImage *_image;
    NSString *_identity;
    NSUInteger _generation;
    CFTimeInterval _driftTime;
    CFTimeInterval _lastFrameTime;
    float _crossfadeProgress;
    float _lyricsDimFactor;
    float _targetLyricsDim;
    BOOL _lyricsDimAnimating;
    BOOL _crossfading;
    BOOL _drifting;
    BOOL _observedArtwork;
    BOOL _hasRenderedFrame;
    BOOL _wasOverlayVisible;
    CGSize _lastLayoutSize;
}

+ (BOOL)isSupported {
    return [SGRFluidMetalContext shared] != nil;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.backgroundColor = [UIColor colorWithRed:0.03 green:0.04 blue:0.06 alpha:1.0];

    _usesStoredParams = YES;
    _params = SGRCurrentFluidParams();
    _activePreferredFPS = kDefaultFPS;
    _crossfadeProgress = 1.0f;
    _driftTime = 2.4;
    _prevPalette = SGRFluidFallbackPalette();
    _currPalette = SGRFluidFallbackPalette();

    _ctx = [SGRFluidMetalContext shared];
    if (_ctx) {
        _mtkView = [[MTKView alloc] initWithFrame:self.bounds device:_ctx.device];
        _mtkView.delegate = self;
        _mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        _mtkView.clearColor = MTLClearColorMake(0.03, 0.04, 0.06, 1.0);
        _mtkView.framebufferOnly = YES;
        _mtkView.opaque = YES;
        _mtkView.userInteractionEnabled = NO;
        _mtkView.autoResizeDrawable = YES;
        _mtkView.enableSetNeedsDisplay = NO;
        _mtkView.contentScaleFactor = 0.5;
        _mtkView.preferredFramesPerSecond = kDefaultFPS;
        _mtkView.paused = YES;
        [self addSubview:_mtkView];
    }

    _lyricsScrim = [[UIView alloc] initWithFrame:self.bounds];
    _lyricsScrim.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.36];
    _lyricsScrim.alpha = 0.0;
    _lyricsScrim.userInteractionEnabled = NO;
    _lyricsScrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:_lyricsScrim];

    [sgr_liveFluidViews() addObject:self];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(appWillPause) name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(appDidBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(memoryWarning) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    for (NSNotificationName name in @[UIApplicationDidBecomeActiveNotification,
                                      UIApplicationWillEnterForegroundNotification,
                                      NSProcessInfoPowerStateDidChangeNotification,
                                      UIAccessibilityReduceMotionStatusDidChangeNotification,
                                      SGPowerThrottleDidChangeNotification,
                                      SGCanvasFullScreenStateDidChangeNotification]) {
        [center addObserver:self selector:@selector(powerOrLifecycleChanged:) name:name object:nil];
    }
    [center addObserver:self selector:@selector(settingsDidChange) name:SGRFluidArtworkSettingsDidChangeNotification object:nil];
    SGRObservePlayerTransition(self, ^(id owner) { [owner updateRenderState]; }, ^(id owner) { [owner updateRenderState]; });
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    _mtkView.paused = YES;
    _mtkView.delegate = nil;
    [_mtkView releaseDrawables];
    [sgr_liveFluidViews() removeObject:self];
}

- (void)setUsesStoredParams:(BOOL)usesStoredParams {
    _usesStoredParams = usesStoredParams;
    if (usesStoredParams) {
        _params = SGRCurrentFluidParams();
        [self requestSingleFrame];
    }
}

- (void)setParams:(SGRFluidParams)params {
    _params = params;
    [self requestSingleFrame];
}

- (void)setMotionHeld:(BOOL)motionHeld {
    if (_motionHeld == motionHeld) return;
    _motionHeld = motionHeld;
    [self updateRenderState];
}

- (void)setRenderingSuspended:(BOOL)renderingSuspended {
    if (_renderingSuspended == renderingSuspended) return;
    _renderingSuspended = renderingSuspended;
    if (renderingSuspended) {
        _drifting = NO;
        _lastFrameTime = 0;
        if (_mtkView) _mtkView.paused = YES;
    } else {
        [self updateRenderState];
        if (_mtkView.paused) [self requestSingleFrame];
    }
}

- (void)setIgnoresPowerThrottle:(BOOL)ignoresPowerThrottle {
    if (_ignoresPowerThrottle == ignoresPowerThrottle) return;
    _ignoresPowerThrottle = ignoresPowerThrottle;
    [self updateRenderState];
}

- (void)setActivePreferredFPS:(NSInteger)activePreferredFPS {
    _activePreferredFPS = MAX(15, MIN(kMaxAmbientFPS, activePreferredFPS));
    [self updateRenderState];
}

- (void)setIgnoresMotionToggle:(BOOL)ignoresMotionToggle {
    if (_ignoresMotionToggle == ignoresMotionToggle) return;
    _ignoresMotionToggle = ignoresMotionToggle;
    [self updateRenderState];
}

- (void)setIsFullscreenOverlay:(BOOL)isFullscreenOverlay {
    if (_isFullscreenOverlay == isFullscreenOverlay) return;
    _isFullscreenOverlay = isFullscreenOverlay;
    [self updateOverlayBroadcast];
    [self updateRenderState];
}

- (void)releaseDrawableResources {
    if (!_mtkView) return;
    _mtkView.paused = YES;
    _lastFrameTime = 0;
    [_mtkView releaseDrawables];
}

- (void)updateOverlayBroadcast {
    if (!_isFullscreenOverlay) return;
    BOOL nowVisible = self.window != nil && !self.hidden && self.alpha > 0.01;
    if (nowVisible == _wasOverlayVisible) return;
    _wasOverlayVisible = nowVisible;
    for (SGRFluidArtworkView *v in sgr_liveFluidViews().allObjects) {
        if (v != self && !v.isFullscreenOverlay) {
            [v updateRenderState];
        }
    }
}

- (void)setLyricsReadabilityActive:(BOOL)lyricsReadabilityActive {
    [self setLyricsReadabilityActive:lyricsReadabilityActive animated:NO];
}

- (void)setLyricsReadabilityActive:(BOOL)active animated:(BOOL)animated {
    if (_lyricsReadabilityActive == active) return;
    _lyricsReadabilityActive = active;
    _targetLyricsDim = active ? 1.0f : 0.0f;

    BOOL shouldAnimate = animated && self.window != nil && !SGRReduceMotion();
    if (shouldAnimate) {
        _lyricsDimAnimating = YES;
        _lastFrameTime = 0;
        [UIView animateWithDuration:0.48 delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
            self->_lyricsScrim.alpha = active ? 1.0 : 0.0;
        } completion:nil];
    } else {
        [_lyricsScrim.layer removeAllAnimations];
        _lyricsScrim.alpha = active ? 1.0 : 0.0;
        _lyricsDimFactor = _targetLyricsDim;
        _lyricsDimAnimating = NO;
    }
    [self updateRenderState];
    [self requestSingleFrame];
}

- (void)setTracksNowPlayingArtwork:(BOOL)tracksNowPlayingArtwork {
    if (_tracksNowPlayingArtwork == tracksNowPlayingArtwork) return;
    _tracksNowPlayingArtwork = tracksNowPlayingArtwork;
    if (tracksNowPlayingArtwork && !_observedArtwork) {
        _observedArtwork = YES;
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(nowPlayingArtworkChanged)
                                                   name:SGRNowPlayingArtworkDidChangeNotification
                                                 object:nil];
    }
    if (tracksNowPlayingArtwork) {
        [self syncFromNowPlayingAnimated:NO];
    }
}

- (void)nowPlayingArtworkChanged {
    if (!_tracksNowPlayingArtwork) return;
    [self syncFromNowPlayingAnimated:(self.window != nil)];
}

- (void)syncFromNowPlayingAnimated:(BOOL)animated {
    NSString *identity = nil;
    UIImage *art = SGRNowPlayingArtwork(NULL, &identity);
    if (art) [self setArtwork:art identity:identity animated:animated];
}

- (void)settingsDidChange {
    if (_usesStoredParams) {
        _params = SGRCurrentFluidParams();
    }
    [self updateRenderState];
    if (_usesStoredParams) [self requestSingleFrame];
}

- (void)appWillPause {
    if (NSThread.isMainThread) {
        _drifting = NO;
        _lastFrameTime = 0;
        _mtkView.paused = YES;
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [self appWillPause]; });
    }
}

- (void)appDidBackground {
    if (NSThread.isMainThread) {
        _drifting = NO;
        _lastFrameTime = 0;
        _mtkView.paused = YES;
        [_mtkView releaseDrawables];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [self appDidBackground]; });
    }
}

- (void)memoryWarning {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.window || self.hidden || self.alpha <= 0.01 || self->_mtkView.paused) {
            [self->_mtkView releaseDrawables];
        }
    });
}

- (void)powerOrLifecycleChanged:(__unused NSNotification *)note {
    if (NSThread.isMainThread) {
        [self updateRenderState];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateRenderState];
        });
    }
}

- (void)setHidden:(BOOL)hidden {
    if (self.hidden == hidden) return;
    [super setHidden:hidden];
    [self updateOverlayBroadcast];
    [self updateRenderState];
    if (hidden) [_mtkView releaseDrawables];
}

- (void)setAlpha:(CGFloat)alpha {
    if (fabs(self.alpha - alpha) < 0.001) return;
    [super setAlpha:alpha];
    [self updateOverlayBroadcast];
    [self updateRenderState];
}

- (void)didMoveToSuperview {
    [super didMoveToSuperview];
    [self updateOverlayBroadcast];
    [self updateRenderState];
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    [super willMoveToWindow:newWindow];
    if (!newWindow) {
        _drifting = NO;
        _lastFrameTime = 0;
        if (_mtkView) _mtkView.paused = YES;
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    _lastFrameTime = 0;
    [self updateOverlayBroadcast];
    if (self.window && _tracksNowPlayingArtwork) {
        [self syncFromNowPlayingAnimated:NO];
    }
    [self updateRenderState];
    if (self.window) {
        if (!_renderingSuspended) {
            if (!CGSizeEqualToSize(_lastLayoutSize, self.bounds.size)) [self setNeedsLayout];
            if (_mtkView.paused) [self requestSingleFrame];
        }
    } else {
        [_mtkView releaseDrawables];
    }
}

- (CGFloat)targetScaleForSize:(CGSize)size {
    // Full-screen blurred lava-lamp backgrounds need only 0.5x scale (75% fewer fragment invocations);
    // small preview cards stay at 1.0x so miniature silhouettes look crisp.
    return (MAX(size.width, size.height) > 220.0) ? 0.5 : 1.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (!_mtkView) return;
    CGRect bounds = self.bounds;
    BOOL sizeChanged = !CGSizeEqualToSize(_lastLayoutSize, bounds.size);
    _lastLayoutSize = bounds.size;

    if (!CGRectEqualToRect(_lyricsScrim.frame, bounds)) {
        _lyricsScrim.frame = bounds;
    }
    CGFloat desiredScale = [self targetScaleForSize:bounds.size];
    if (fabs(_mtkView.contentScaleFactor - desiredScale) > 0.01) {
        _mtkView.contentScaleFactor = desiredScale;
    }
    if (!CGRectEqualToRect(_mtkView.frame, bounds)) {
        _mtkView.frame = bounds;
    }
    [self updateRenderState];
    if (_mtkView.paused && (sizeChanged || !_hasRenderedFrame)) [self requestSingleFrame];
}

- (void)updateRenderState {
    if (!_mtkView) return;
    BOOL front = fluidAppIsActive();
    BOOL visible = fluidHierarchyIsVisible(self) && !_renderingSuspended;
    BOOL featureOn = _ignoresMotionToggle || SGEnabled(SGRKeyPlayerMotion);
    BOOL canvasOccluded = !_isFullscreenOverlay && !_ignoresMotionToggle && SGTelemetryCanvasIsFullScreenActive();
    BOOL occluded = canvasOccluded || (!_isFullscreenOverlay && sgr_hasVisibleFluidOverlay());
    BOOL throttled = !_ignoresPowerThrottle && SGPowerIsThrottled();
    BOOL transitioning = !_ignoresPowerThrottle && SGRPlayerIsTransitioning();

    NSInteger targetFPS = throttled ? kThrottledFPS : _activePreferredFPS;
    if (_mtkView.preferredFramesPerSecond != targetFPS) {
        _mtkView.preferredFramesPerSecond = targetFPS;
    }
    BOOL shouldDrift = visible && front && featureOn && !occluded && !transitioning && !SGRReduceMotion() && !throttled && !_motionHeld;
    if (shouldDrift && !_drifting) _lastFrameTime = 0;
    _drifting = shouldDrift;

    BOOL shouldTick = visible && front && featureOn && !occluded && (_drifting || _crossfading || _lyricsDimAnimating);
    if (!shouldTick && !_mtkView.paused) {
        _lastFrameTime = 0;
    }
    if (_mtkView.paused != !shouldTick) {
        _mtkView.paused = !shouldTick;
    }
    if (canvasOccluded) {
        [_mtkView releaseDrawables];
    }
    sgr_publishFluidTelemetry();
}

- (void)requestSingleFrame {
    if (!_mtkView || _renderingSuspended || !fluidAppIsActive() || !fluidHierarchyIsVisible(self)) return;
    if (!(_ignoresMotionToggle || SGEnabled(SGRKeyPlayerMotion))) return;
    if (!_isFullscreenOverlay && !_ignoresMotionToggle && SGTelemetryCanvasIsFullScreenActive()) return;
    if (!_isFullscreenOverlay && sgr_hasVisibleFluidOverlay()) return;
    if (_mtkView.drawableSize.width < 1 || _mtkView.drawableSize.height < 1) return;
    if (_mtkView.paused) [_mtkView draw];
}

- (void)setArtwork:(UIImage *)image identity:(NSString *)identity animated:(BOOL)animated {
    if (!_ctx) return;
    if (!image) {
        if (!_image && !_identity) return;
        _image = nil;
        _identity = nil;
        _generation++;
        [self applyPalette:SGRFluidFallbackPalette() animated:animated];
        return;
    }
    if (image == _image || (identity.length && [identity isEqualToString:_identity])) return;
    _image = image;
    _identity = [identity copy];
    NSUInteger generation = ++_generation;

    __weak SGRFluidArtworkView *weakSelf = self;
    [_ctx assetForImage:image identity:identity completion:^(SGRFluidArtworkAsset *asset) {
        SGRFluidArtworkView *strongSelf = weakSelf;
        if (!strongSelf || !asset || generation != strongSelf->_generation) return;
        [strongSelf applyPalette:asset.palette animated:animated];
    }];
}

- (void)applyPalette:(SGRFluidPaletteColors)palette animated:(BOOL)animated {
    BOOL same = YES;
    for (int i = 0; i < 4; i++) {
        if (simd_distance_squared(_currPalette.colors[i], palette.colors[i]) > 1e-4f) {
            same = NO;
            break;
        }
    }
    BOOL shouldFade = animated && !same && self.window != nil && !SGRReduceMotion();
    if (shouldFade) {
        _prevPalette = _currPalette;
        _currPalette = palette;
        _crossfadeProgress = 0.0f;
        _crossfading = YES;
        _lastFrameTime = 0;
    } else {
        _prevPalette = palette;
        _currPalette = palette;
        _crossfadeProgress = 1.0f;
        _crossfading = NO;
    }
    [self updateRenderState];
    [self requestSingleFrame];
}

#pragma mark - MTKViewDelegate

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    if (size.width >= 1 && size.height >= 1 && _mtkView.paused) {
        [self requestSingleFrame];
    }
}

- (void)drawInMTKView:(MTKView *)view {
    if (!_ctx || _renderingSuspended || !fluidAppIsActive() || !fluidHierarchyIsVisible(self)
        || (!_isFullscreenOverlay && !_ignoresMotionToggle && SGTelemetryCanvasIsFullScreenActive())) {
        _drifting = NO;
        _lastFrameTime = 0;
        if (_mtkView) _mtkView.paused = YES;
        sgr_publishFluidTelemetry();
        return;
    }
    if (view.drawableSize.width < 1 || view.drawableSize.height < 1) return;
    _hasRenderedFrame = YES;
    SGTelemetryFluidFrameRendered();

    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt = (_lastFrameTime > 0) ? MIN(0.1, MAX(0.0, now - _lastFrameTime)) : (1.0 / (double)MAX(15, view.preferredFramesPerSecond));
    _lastFrameTime = now;

    if (_drifting) {
        _driftTime += dt * (double)fmaxf(0.10f, _params.speed);
    }

    if (_lyricsDimAnimating) {
        float step = (float)(dt / 0.48);
        if (_targetLyricsDim > _lyricsDimFactor) {
            _lyricsDimFactor = fminf(_targetLyricsDim, _lyricsDimFactor + step);
        } else {
            _lyricsDimFactor = fmaxf(_targetLyricsDim, _lyricsDimFactor - step);
        }
        if (fabsf(_lyricsDimFactor - _targetLyricsDim) < 0.005f) {
            _lyricsDimFactor = _targetLyricsDim;
            _lyricsDimAnimating = NO;
            [self updateRenderState];
        }
    }

    if (_crossfading) {
        _crossfadeProgress += (float)(dt / kCrossfadeDuration);
        if (_crossfadeProgress >= 1.0f) {
            _crossfadeProgress = 1.0f;
            _crossfading = NO;
            _prevPalette = _currPalette;
            [self updateRenderState];
        }
    }

    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd) return;

    float cf = _crossfadeProgress * _crossfadeProgress * (3.0f - 2.0f * _crossfadeProgress);
    CGSize boundsSize = view.bounds.size;
    float aspect = (boundsSize.height > 1.0) ? (float)(boundsSize.width / boundsSize.height) : 1.0f;

    SGRFluidUniforms u = {
        .time = (float)fmod(_driftTime, 3600.0),
        .speed = _params.speed,
        .warp = _params.warp,
        .grain = _params.grain,
        .blur = _params.blur,
        .saturation = _params.saturation,
        .brightness = _params.brightness,
        .crossfade = cf,
        .aspect = aspect,
        .lyricsDim = _lyricsDimFactor,
    };
    for (int i = 0; i < 4; i++) {
        u.prevColors[i] = _prevPalette.colors[i];
        u.currColors[i] = _currPalette.colors[i];
    }

    id<MTLCommandBuffer> cb = [_ctx.commandQueue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
    [enc setRenderPipelineState:_ctx.pipeline];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];

    [cb presentDrawable:drawable];
    [cb commit];
}

@end

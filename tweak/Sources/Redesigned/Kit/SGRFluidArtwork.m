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
    kArtworkTexSize = 128,
    kFallbackTexSize = 64,
};
static const CFTimeInterval kCrossfadeDuration = 0.6;
static const NSInteger kThrottledFPS = 15;
static const NSInteger kDefaultFPS = 30;
static NSString *const kFluidTuningVersionKey = @"spotifyglass.redesign.fluid.tuningVersion";
static const NSInteger kFluidTuningVersion = 2;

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
    float padding0;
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
                .speed = 1.05f,
                .warp = 0.70f,
                .grain = 0.35f,
                .blur = 12.0f,
                .saturation = 1.65f,
                .brightness = 1.00f,
            };
        case SGRFluidPresetSoft:
            return (SGRFluidParams){
                .speed = 0.75f,
                .warp = 0.55f,
                .grain = 0.40f,
                .blur = 17.0f,
                .saturation = 1.35f,
                .brightness = 0.95f,
            };
        case SGRFluidPresetVivid:
            return (SGRFluidParams){
                .speed = 1.85f,
                .warp = 1.25f,
                .grain = 0.75f,
                .blur = 6.0f,
                .saturation = 2.35f,
                .brightness = 1.15f,
            };
        case SGRFluidPresetDefault:
        default:
            return (SGRFluidParams){
                .speed = 1.40f,
                .warp = 0.85f,
                .grain = 0.55f,
                .blur = 8.0f,
                .saturation = 1.85f,
                .brightness = 1.05f,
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
        .speed      = readFloat(SGRKeyFluidSpeed,      base.speed,      0.25f, 3.00f),
        .warp       = readFloat(SGRKeyFluidWarp,       base.warp,       0.00f, 2.00f),
        .grain      = readFloat(SGRKeyFluidGrain,      base.grain,      0.00f, 2.00f),
        .blur       = readFloat(SGRKeyFluidBlur,       base.blur,       2.00f, 25.00f),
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

#pragma mark - 4-Color Vibrant Palette Extraction

static SGRFluidPaletteColors SGRFluidFallbackPalette(void) {
    SGRFluidPaletteColors p;
    p.colors[0] = simd_make_float4(0.08f, 0.74f, 0.94f, 1.0f); // Electric cyan
    p.colors[1] = simd_make_float4(0.92f, 0.18f, 0.58f, 1.0f); // Vivid magenta
    p.colors[2] = simd_make_float4(0.45f, 0.20f, 0.95f, 1.0f); // Deep royal violet
    p.colors[3] = simd_make_float4(0.14f, 0.42f, 0.95f, 1.0f); // Luminous cobalt blue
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

static BOOL colorDistinctFrom(simd_float4 cand, const simd_float4 *picked, int pickedCount) {
    float ch = 0, cs = 0, cv = 0;
    rgbToHsv(cand.x, cand.y, cand.z, &ch, &cs, &cv);
    for (int i = 0; i < pickedCount; i++) {
        float dx = cand.x - picked[i].x;
        float dy = cand.y - picked[i].y;
        float dz = cand.z - picked[i].z;
        float distSq = dx * dx + dy * dy + dz * dz;
        float ph = 0, ps = 0, pv = 0;
        rgbToHsv(picked[i].x, picked[i].y, picked[i].z, &ph, &ps, &pv);
        float dh = fabsf(ch - ph);
        if (dh > 0.5f) dh = 1.0f - dh;
        if (distSq < 0.035f && (cs < 0.25f || ps < 0.25f || dh < 0.09f)) {
            return NO;
        }
    }
    return YES;
}

typedef struct {
    simd_float4 rgb;
    double score;
} SGRColorCandidate;

static int collectQuadrantCandidates(const uint8_t *px, NSUInteger size, NSUInteger x0, NSUInteger y0, NSUInteger x1, NSUInteger y1,
                                     SGRColorCandidate *outTop, int maxTop) {
    enum { kBins = 512 };
    double sumR[kBins] = {0}, sumG[kBins] = {0}, sumB[kBins] = {0}, sumW[kBins] = {0}, scores[kBins] = {0};
    for (NSUInteger y = y0; y < y1; y += 2) {
        for (NSUInteger x = x0; x < x1; x += 2) {
            const uint8_t *p = px + (y * size + x) * 4;
            if (p[3] < 64) continue;
            float a = (float)p[3] / 255.0f;
            float r = fminf(1.0f, ((float)p[0] / 255.0f) / a);
            float g = fminf(1.0f, ((float)p[1] / 255.0f) / a);
            float b = fminf(1.0f, ((float)p[2] / 255.0f) / a);

            float hi = fmaxf(r, fmaxf(g, b));
            float lo = fminf(r, fminf(g, b));
            float sat = (hi > 0.005f) ? (hi - lo) / hi : 0.0f;

            // Strongly prefer saturated midtones; suppress crushed black and blown white.
            float darkPenalty = (hi < 0.14f) ? 0.12f : (hi < 0.24f ? 0.45f : 1.0f);
            float whitePenalty = (lo > 0.90f) ? 0.20f : 1.0f;
            float w = (0.08f + powf(sat, 1.35f) * 3.5f) * darkPenalty * whitePenalty;

            int br = MIN(7, MAX(0, (int)(r * 7.99f)));
            int bg = MIN(7, MAX(0, (int)(g * 7.99f)));
            int bb = MIN(7, MAX(0, (int)(b * 7.99f)));
            int bin = (br << 6) | (bg << 3) | bb;
            sumR[bin] += r * w;
            sumG[bin] += g * w;
            sumB[bin] += b * w;
            sumW[bin] += w;
            scores[bin] += w;
        }
    }

    int count = 0;
    BOOL used[kBins] = {0};
    for (int k = 0; k < maxTop; k++) {
        int best = -1;
        for (int i = 0; i < kBins; i++) {
            if (used[i] || sumW[i] <= 0.0) continue;
            if (best < 0 || scores[i] > scores[best]) best = i;
        }
        if (best < 0) break;
        used[best] = YES;
        outTop[count++] = (SGRColorCandidate){
            .rgb = simd_make_float4((float)(sumR[best] / sumW[best]),
                                    (float)(sumG[best] / sumW[best]),
                                    (float)(sumB[best] / sumW[best]),
                                    1.0f),
            .score = scores[best],
        };
    }
    return count;
}

static SGRFluidPaletteColors extractVibrantPalette(const uint8_t *px, NSUInteger size) {
    if (!px || size < 4) return SGRFluidFallbackPalette();

    NSUInteger half = size / 2;
    NSUInteger regions[4][4] = {
        {0,    0,    half, half},
        {half, 0,    size, half},
        {0,    half, half, size},
        {half, half, size, size},
    };

    enum { kPerQuad = 8 };
    SGRColorCandidate quadCands[4][kPerQuad];
    int quadCounts[4] = {0};
    SGRColorCandidate globalCands[4 * kPerQuad];
    int globalCount = 0;

    for (int q = 0; q < 4; q++) {
        quadCounts[q] = collectQuadrantCandidates(px, size, regions[q][0], regions[q][1], regions[q][2], regions[q][3], quadCands[q], kPerQuad);
        for (int i = 0; i < quadCounts[q]; i++) {
            globalCands[globalCount++] = quadCands[q][i];
        }
    }

    if (globalCount == 0) return SGRFluidFallbackPalette();

    // Sort global candidates descending by score for fallback diversity picks.
    for (int i = 0; i < globalCount - 1; i++) {
        for (int j = i + 1; j < globalCount; j++) {
            if (globalCands[j].score > globalCands[i].score) {
                SGRColorCandidate tmp = globalCands[i];
                globalCands[i] = globalCands[j];
                globalCands[j] = tmp;
            }
        }
    }

    simd_float4 raw[4] = {0};
    int picked = 0;
    for (int q = 0; q < 4; q++) {
        BOOL found = NO;
        for (int i = 0; i < quadCounts[q]; i++) {
            if (colorDistinctFrom(quadCands[q][i].rgb, raw, picked)) {
                raw[picked++] = quadCands[q][i].rgb;
                found = YES;
                break;
            }
        }
        if (!found) {
            for (int i = 0; i < globalCount; i++) {
                if (colorDistinctFrom(globalCands[i].rgb, raw, picked)) {
                    raw[picked++] = globalCands[i].rgb;
                    found = YES;
                    break;
                }
            }
        }
        if (!found) {
            // Cover is genuinely monochromatic/two-tone: derive an analogous hue + luminance shift.
            simd_float4 base = (quadCounts[q] > 0) ? quadCands[q][0].rgb : globalCands[0].rgb;
            float h = 0, s = 0, v = 0;
            rgbToHsv(base.x, base.y, base.z, &h, &s, &v);
            static const float hueShifts[4] = {0.0f, 0.08f, -0.07f, 0.14f};
            static const float valTarget[4] = {0.58f, 0.72f, 0.44f, 0.66f};
            if (s <= 0.06f) {
                // Monochrome cover: obsidian/indigo/slate depth.
                h = 0.62f + hueShifts[q] * 0.5f;
                s = 0.22f;
            } else {
                h = h + hueShifts[q];
            }
            raw[picked++] = hsvToRgb(h, fmaxf(s, 0.52f), valTarget[q]);
        }
    }

    // Boost chroma and prevent muddy grey-black collapse across all 4 blobs.
    SGRFluidPaletteColors out;
    for (int i = 0; i < 4; i++) {
        float h = 0, s = 0, v = 0;
        rgbToHsv(raw[i].x, raw[i].y, raw[i].z, &h, &s, &v);
        if (s > 0.06f) {
            s = fminf(0.96f, fmaxf(s * 1.32f, 0.56f));
            v = 0.38f + 0.48f * fminf(1.0f, fmaxf(0.0f, v));
        } else {
            // Achromatic pixel fallback: sleek slate/indigo tonal spread.
            static const float monoV[4] = {0.24f, 0.40f, 0.56f, 0.72f};
            h = 0.62f + (float)i * 0.04f;
            s = 0.20f;
            v = monoV[i];
        }
        out.colors[i] = hsvToRgb(h, s, v);
    }
    return out;
}

#pragma mark - Shared Metal Pipeline & Texture Upload

@interface SGRFluidArtworkAsset : NSObject
@property (nonatomic, strong) id<MTLTexture> texture;
@property (nonatomic) SGRFluidPaletteColors palette;
@end

@implementation SGRFluidArtworkAsset
@end

@interface SGRFluidMetalContext : NSObject
@property (nonatomic, readonly) id<MTLDevice> device;
@property (nonatomic, readonly) id<MTLCommandQueue> commandQueue;
@property (nonatomic, readonly) id<MTLRenderPipelineState> pipeline;
@property (nonatomic, readonly) id<MTLTexture> fallbackTexture;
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
    _assetCache = [NSCache new];
    _assetCache.countLimit = 12;
    _fallbackTexture = [self makeFallbackTexture];
    return self;
}

- (id<MTLTexture>)makeFallbackTexture {
    SGRFluidPaletteColors p = SGRFluidFallbackPalette();
    uint8_t pixels[kFallbackTexSize * kFallbackTexSize * 4];
    for (NSUInteger y = 0; y < kFallbackTexSize; y++) {
        float ny = (float)y / (float)(kFallbackTexSize - 1);
        for (NSUInteger x = 0; x < kFallbackTexSize; x++) {
            float nx = (float)x / (float)(kFallbackTexSize - 1);
            simd_float4 top = simd_mix(p.colors[0], p.colors[1], nx);
            simd_float4 bot = simd_mix(p.colors[2], p.colors[3], nx);
            simd_float4 c = simd_mix(top, bot, ny);
            NSUInteger idx = (y * kFallbackTexSize + x) * 4;
            pixels[idx + 0] = (uint8_t)fminf(255.0f, fmaxf(0.0f, c.x * 255.0f));
            pixels[idx + 1] = (uint8_t)fminf(255.0f, fmaxf(0.0f, c.y * 255.0f));
            pixels[idx + 2] = (uint8_t)fminf(255.0f, fmaxf(0.0f, c.z * 255.0f));
            pixels[idx + 3] = 255;
        }
    }
    return [self uploadRGBABytes:pixels size:kFallbackTexSize waitForMipmaps:YES];
}

- (id<MTLTexture>)uploadRGBABytes:(const uint8_t *)bytes size:(NSUInteger)size waitForMipmaps:(BOOL)wait {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                    width:size
                                                                                   height:size
                                                                                mipmapped:YES];
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [_device newTextureWithDescriptor:desc];
    if (!tex) return nil;

    [tex replaceRegion:MTLRegionMake2D(0, 0, size, size) mipmapLevel:0 withBytes:bytes bytesPerRow:size * 4];

    id<MTLCommandBuffer> cb = [_commandQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit generateMipmapsForTexture:tex];
    [blit endEncoding];
    [cb commit];
    if (wait) [cb waitUntilCompleted];
    return tex;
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
    if (!cg) {
        completion(nil);
        return;
    }
    CGImageRetain(cg);
    dispatch_async(_textureQueue, ^{
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(NULL, kArtworkTexSize, kArtworkTexSize, 8, kArtworkTexSize * 4,
                                                 srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(srgb);

        SGRFluidArtworkAsset *asset = nil;
        if (ctx) {
            CGFloat iw = CGImageGetWidth(cg), ih = CGImageGetHeight(cg);
            if (iw > 0 && ih > 0) {
                CGFloat scale = MAX((CGFloat)kArtworkTexSize / iw, (CGFloat)kArtworkTexSize / ih);
                CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
                CGContextDrawImage(ctx, CGRectMake((kArtworkTexSize - iw * scale) / 2.0,
                                                   (kArtworkTexSize - ih * scale) / 2.0,
                                                   iw * scale, ih * scale), cg);
                const uint8_t *px = CGBitmapContextGetData(ctx);
                if (px) {
                    id<MTLTexture> tex = [self uploadRGBABytes:px size:kArtworkTexSize waitForMipmaps:YES];
                    if (tex) {
                        asset = [SGRFluidArtworkAsset new];
                        asset.texture = tex;
                        asset.palette = extractVibrantPalette(px, kArtworkTexSize);
                    }
                }
            }
            CGContextRelease(ctx);
        }
        CGImageRelease(cg);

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

@implementation SGRFluidArtworkView {
    SGRFluidMetalContext *_ctx;
    MTKView *_mtkView;
    id<MTLTexture> _prevTexture;
    id<MTLTexture> _currTexture;
    SGRFluidPaletteColors _prevPalette;
    SGRFluidPaletteColors _currPalette;
    UIImage *_image;
    NSString *_identity;
    NSUInteger _generation;
    CFTimeInterval _driftTime;
    CFTimeInterval _lastFrameTime;
    float _crossfadeProgress;
    BOOL _crossfading;
    BOOL _drifting;
    BOOL _observedArtwork;
}

+ (BOOL)isSupported {
    return [SGRFluidMetalContext shared] != nil;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.backgroundColor = [UIColor colorWithRed:0.06 green:0.06 blue:0.12 alpha:1.0];

    _usesStoredParams = YES;
    _params = SGRCurrentFluidParams();
    _activePreferredFPS = kDefaultFPS;
    _crossfadeProgress = 1.0f;
    _driftTime = 1.7;
    _prevPalette = SGRFluidFallbackPalette();
    _currPalette = SGRFluidFallbackPalette();

    _ctx = [SGRFluidMetalContext shared];
    if (_ctx) {
        _prevTexture = _ctx.fallbackTexture;
        _currTexture = _ctx.fallbackTexture;

        _mtkView = [[MTKView alloc] initWithFrame:self.bounds device:_ctx.device];
        _mtkView.delegate = self;
        _mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        _mtkView.clearColor = MTLClearColorMake(0.06, 0.05, 0.12, 1.0);
        _mtkView.framebufferOnly = YES;
        _mtkView.opaque = YES;
        _mtkView.userInteractionEnabled = NO;
        _mtkView.autoResizeDrawable = YES;
        _mtkView.enableSetNeedsDisplay = NO;
        _mtkView.contentScaleFactor = 1.0;
        _mtkView.preferredFramesPerSecond = kDefaultFPS;
        _mtkView.paused = NO;
        [self addSubview:_mtkView];
    }

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIApplicationDidBecomeActiveNotification,
                                      UIApplicationWillResignActiveNotification,
                                      UIApplicationDidEnterBackgroundNotification,
                                      UIApplicationWillEnterForegroundNotification,
                                      NSProcessInfoPowerStateDidChangeNotification,
                                      UIAccessibilityReduceMotionStatusDidChangeNotification,
                                      SGPowerThrottleDidChangeNotification]) {
        [center addObserver:self selector:@selector(powerOrLifecycleChanged) name:name object:nil];
    }
    [center addObserver:self selector:@selector(settingsDidChange) name:SGRFluidArtworkSettingsDidChangeNotification object:nil];
    SGRObservePlayerTransition(self, ^(id owner) { [owner updateRenderState]; }, ^(id owner) { [owner updateRenderState]; });
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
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

- (void)setIgnoresPowerThrottle:(BOOL)ignoresPowerThrottle {
    if (_ignoresPowerThrottle == ignoresPowerThrottle) return;
    _ignoresPowerThrottle = ignoresPowerThrottle;
    [self updateRenderState];
}

- (void)setActivePreferredFPS:(NSInteger)activePreferredFPS {
    _activePreferredFPS = MAX(15, MIN(60, activePreferredFPS));
    [self updateRenderState];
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
    if (!_usesStoredParams) return;
    _params = SGRCurrentFluidParams();
    [self requestSingleFrame];
}

- (void)powerOrLifecycleChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateRenderState];
    });
}

- (void)setHidden:(BOOL)hidden {
    [super setHidden:hidden];
    [self updateRenderState];
}

- (void)setAlpha:(CGFloat)alpha {
    [super setAlpha:alpha];
    [self updateRenderState];
}

- (void)didMoveToSuperview {
    [super didMoveToSuperview];
    [self updateRenderState];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    _lastFrameTime = 0;
    if (self.window && _tracksNowPlayingArtwork) {
        [self syncFromNowPlayingAnimated:NO];
    }
    [self updateRenderState];
    if (self.window && _mtkView.paused) {
        [self requestSingleFrame];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (!_mtkView) return;
    _mtkView.contentScaleFactor = 1.0;
    if (!CGRectEqualToRect(_mtkView.frame, self.bounds)) {
        _mtkView.frame = self.bounds;
        [_mtkView setNeedsLayout];
        [_mtkView layoutIfNeeded];
    }
    [self updateRenderState];
    if (_mtkView.paused) [self requestSingleFrame];
}

- (void)updateRenderState {
    if (!_mtkView) return;
    BOOL front = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState != UIApplicationStateBackground;
    BOOL visible = self.window != nil && !self.hidden && self.alpha > 0.01;
    BOOL throttled = !_ignoresPowerThrottle && SGPowerIsThrottled();
    BOOL transitioning = !_ignoresPowerThrottle && SGRPlayerIsTransitioning();

    _mtkView.enableSetNeedsDisplay = NO;
    _mtkView.preferredFramesPerSecond = throttled ? kThrottledFPS : _activePreferredFPS;
    BOOL shouldDrift = visible && front && !transitioning && !SGRReduceMotion() && !throttled && !_motionHeld;
    if (shouldDrift && !_drifting) _lastFrameTime = 0;
    _drifting = shouldDrift;

    BOOL shouldTick = visible && front && (_drifting || _crossfading);
    if (!shouldTick && !_mtkView.paused) {
        _lastFrameTime = 0;
    }
    _mtkView.paused = !shouldTick;
}

- (void)requestSingleFrame {
    if (!_mtkView || !self.window || self.hidden || self.alpha <= 0.01) return;
    if (SGAppIsBackgrounded()) return;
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
        [self applyTexture:_ctx.fallbackTexture palette:SGRFluidFallbackPalette() animated:animated];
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
        [strongSelf applyTexture:asset.texture palette:asset.palette animated:animated];
    }];
}

- (void)applyTexture:(id<MTLTexture>)tex palette:(SGRFluidPaletteColors)palette animated:(BOOL)animated {
    BOOL shouldFade = animated && self.window != nil && !SGRReduceMotion() && _currTexture != nil && _currTexture != tex;
    if (shouldFade) {
        _prevTexture = _currTexture;
        _currTexture = tex;
        _prevPalette = _currPalette;
        _currPalette = palette;
        _crossfadeProgress = 0.0f;
        _crossfading = YES;
        _lastFrameTime = 0;
    } else {
        _prevTexture = tex;
        _currTexture = tex;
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
    if (!_ctx || SGAppIsBackgrounded()) return;
    if (view.drawableSize.width < 1 || view.drawableSize.height < 1) return;

    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt = (_lastFrameTime > 0) ? MIN(0.1, MAX(0.0, now - _lastFrameTime)) : (1.0 / (double)MAX(15, view.preferredFramesPerSecond));
    _lastFrameTime = now;

    if (_drifting) {
        _driftTime += dt * (double)fmaxf(0.10f, _params.speed);
    }

    if (_crossfading) {
        _crossfadeProgress += (float)(dt / kCrossfadeDuration);
        if (_crossfadeProgress >= 1.0f) {
            _crossfadeProgress = 1.0f;
            _crossfading = NO;
            _prevTexture = _currTexture;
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
    };
    for (int i = 0; i < 4; i++) {
        u.prevColors[i] = _prevPalette.colors[i];
        u.currColors[i] = _currPalette.colors[i];
    }

    id<MTLCommandBuffer> cb = [_ctx.commandQueue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
    [enc setRenderPipelineState:_ctx.pipeline];
    [enc setFragmentTexture:(_prevTexture ?: _ctx.fallbackTexture) atIndex:0];
    [enc setFragmentTexture:(_currTexture ?: _ctx.fallbackTexture) atIndex:1];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];

    [cb presentDrawable:drawable];
    [cb commit];
}

@end

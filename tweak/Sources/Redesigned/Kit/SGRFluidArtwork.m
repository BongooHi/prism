#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import "Core/SGCore.h"
#import "SGRFluidArtwork.h"
#import "SGRFluidArtworkShader.h"
#import "SGRBridges.h"
#import "SGRTokens.h"

NSNotificationName const SGRFluidArtworkSettingsDidChangeNotification = @"spotifyglass.redesign.fluid.settingsDidChange";

static const NSUInteger kArtworkTexSize = 128;
static const NSUInteger kFallbackTexSize = 64;
static const CFTimeInterval kCrossfadeDuration = 0.6;
static const NSInteger kThrottledFPS = 15;
static const NSInteger kDefaultFPS = 60;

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
                .speed = 1.00f,
                .warp = 0.65f,
                .grain = 0.40f,
                .blur = 14.0f,
                .saturation = 1.55f,
                .brightness = 1.00f,
            };
        case SGRFluidPresetSoft:
            return (SGRFluidParams){
                .speed = 0.80f,
                .warp = 0.60f,
                .grain = 0.45f,
                .blur = 18.0f,
                .saturation = 1.25f,
                .brightness = 0.95f,
            };
        case SGRFluidPresetVivid:
            return (SGRFluidParams){
                .speed = 1.75f,
                .warp = 1.05f,
                .grain = 0.90f,
                .blur = 10.0f,
                .saturation = 2.15f,
                .brightness = 1.10f,
            };
        case SGRFluidPresetDefault:
        default:
            return (SGRFluidParams){
                .speed = 1.25f,
                .warp = 0.85f,
                .grain = 0.65f,
                .blur = 12.0f,
                .saturation = 1.70f,
                .brightness = 1.05f,
            };
    }
}

static float readFloat(NSString *key, float fallback, float minVal, float maxVal) {
    id raw = [NSUserDefaults.standardUserDefaults objectForKey:key];
    if (![raw respondsToSelector:@selector(floatValue)]) return fallback;
    float v = [raw floatValue];
    if (!isfinite(v)) return fallback;
    return fminf(maxVal, fmaxf(minVal, v));
}

SGRFluidParams SGRCurrentFluidParams(void) {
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

#pragma mark - Shared Metal Pipeline & Texture Upload

@interface SGRFluidMetalContext : NSObject
@property (nonatomic, readonly) id<MTLDevice> device;
@property (nonatomic, readonly) id<MTLCommandQueue> commandQueue;
@property (nonatomic, readonly) id<MTLRenderPipelineState> pipeline;
@property (nonatomic, readonly) id<MTLTexture> fallbackTexture;
@property (nonatomic, readonly) dispatch_queue_t textureQueue;
@property (nonatomic, readonly) NSCache<NSString *, id<MTLTexture>> *textureCache;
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
    _textureCache = [NSCache new];
    _textureCache.countLimit = 8;
    _fallbackTexture = [self makeFallbackTexture];
    return self;
}

- (id<MTLTexture>)makeFallbackTexture {
    uint8_t pixels[kFallbackTexSize * kFallbackTexSize * 4];
    for (NSUInteger y = 0; y < kFallbackTexSize; y++) {
        float ny = (float)y / (float)(kFallbackTexSize - 1);
        for (NSUInteger x = 0; x < kFallbackTexSize; x++) {
            float nx = (float)x / (float)(kFallbackTexSize - 1);
            // Deep oceanic indigo / violet / teal ambient fallback palette.
            float r = 0.08f + 0.24f * (1.0f - nx) * ny + 0.14f * sinf(nx * 3.14f);
            float g = 0.12f + 0.26f * nx * (1.0f - ny) + 0.06f * ny;
            float b = 0.30f + 0.34f * (0.5f + 0.5f * cosf((nx - ny) * 2.5f));
            NSUInteger idx = (y * kFallbackTexSize + x) * 4;
            pixels[idx + 0] = (uint8_t)fminf(255.0f, fmaxf(0.0f, r * 255.0f));
            pixels[idx + 1] = (uint8_t)fminf(255.0f, fmaxf(0.0f, g * 255.0f));
            pixels[idx + 2] = (uint8_t)fminf(255.0f, fmaxf(0.0f, b * 255.0f));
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

- (void)textureForImage:(UIImage *)image identity:(NSString *)identity completion:(void (^)(id<MTLTexture> tex))completion {
    if (!image || !completion) return;
    if (identity.length) {
        id<MTLTexture> cached = [_textureCache objectForKey:identity];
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

        id<MTLTexture> tex = nil;
        if (ctx) {
            CGFloat iw = CGImageGetWidth(cg), ih = CGImageGetHeight(cg);
            if (iw > 0 && ih > 0) {
                CGFloat scale = MAX((CGFloat)kArtworkTexSize / iw, (CGFloat)kArtworkTexSize / ih);
                CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
                CGContextDrawImage(ctx, CGRectMake((kArtworkTexSize - iw * scale) / 2.0,
                                                   (kArtworkTexSize - ih * scale) / 2.0,
                                                   iw * scale, ih * scale), cg);
                const uint8_t *px = CGBitmapContextGetData(ctx);
                if (px) tex = [self uploadRGBABytes:px size:kArtworkTexSize waitForMipmaps:YES];
            }
            CGContextRelease(ctx);
        }
        CGImageRelease(cg);

        if (tex && identity.length) [self.textureCache setObject:tex forKey:identity];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(tex);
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
    self.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1.0];

    _usesStoredParams = YES;
    _params = SGRCurrentFluidParams();
    _activePreferredFPS = kDefaultFPS;
    _crossfadeProgress = 1.0f;

    _ctx = [SGRFluidMetalContext shared];
    if (_ctx) {
        _prevTexture = _ctx.fallbackTexture;
        _currTexture = _ctx.fallbackTexture;

        _mtkView = [[MTKView alloc] initWithFrame:self.bounds device:_ctx.device];
        _mtkView.delegate = self;
        _mtkView.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        _mtkView.clearColor = MTLClearColorMake(0.05, 0.05, 0.06, 1.0);
        _mtkView.framebufferOnly = YES;
        _mtkView.opaque = YES;
        _mtkView.userInteractionEnabled = NO;
        _mtkView.enableSetNeedsDisplay = NO;
        _mtkView.contentScaleFactor = 1.0;
        _mtkView.preferredFramesPerSecond = kDefaultFPS;
        _mtkView.paused = YES;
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
        if (_mtkView.paused) [self requestSingleFrame];
    }
}

- (void)updateRenderState {
    if (!_mtkView) return;
    BOOL front = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    BOOL visible = self.window != nil && !self.hidden && self.alpha > 0.01;
    BOOL throttled = SGPowerIsThrottled() || NSProcessInfo.processInfo.lowPowerModeEnabled;

    _mtkView.preferredFramesPerSecond = throttled ? kThrottledFPS : _activePreferredFPS;
    BOOL shouldDrift = visible && front && !SGRPlayerIsTransitioning() && !SGRReduceMotion() && !throttled && !_motionHeld;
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
    if (_mtkView.paused) [_mtkView draw];
}

- (void)setArtwork:(UIImage *)image identity:(NSString *)identity animated:(BOOL)animated {
    if (!_ctx || !image) return;
    if (image == _image || (identity.length && [identity isEqualToString:_identity])) return;
    _image = image;
    _identity = [identity copy];
    NSUInteger generation = ++_generation;

    __weak SGRFluidArtworkView *weakSelf = self;
    [_ctx textureForImage:image identity:identity completion:^(id<MTLTexture> tex) {
        SGRFluidArtworkView *strongSelf = weakSelf;
        if (!strongSelf || !tex || generation != strongSelf->_generation) return;
        [strongSelf applyTexture:tex animated:animated];
    }];
}

- (void)applyTexture:(id<MTLTexture>)tex animated:(BOOL)animated {
    BOOL shouldFade = animated && self.window != nil && !SGRReduceMotion() && _currTexture != nil && _currTexture != tex;
    if (shouldFade) {
        _prevTexture = _currTexture;
        _currTexture = tex;
        _crossfadeProgress = 0.0f;
        _crossfading = YES;
        _lastFrameTime = 0;
    } else {
        _prevTexture = tex;
        _currTexture = tex;
        _crossfadeProgress = 1.0f;
        _crossfading = NO;
    }
    [self updateRenderState];
    [self requestSingleFrame];
}

#pragma mark - MTKViewDelegate

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
}

- (void)drawInMTKView:(MTKView *)view {
    if (!_ctx || SGAppIsBackgrounded()) return;
    if (view.drawableSize.width < 1 || view.drawableSize.height < 1) return;

    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt = (_lastFrameTime > 0) ? MIN(0.1, MAX(0.0, now - _lastFrameTime)) : (1.0 / (double)MAX(15, view.preferredFramesPerSecond));
    _lastFrameTime = now;

    if (_drifting) {
        _driftTime += dt;
    }

    if (_crossfading) {
        _crossfadeProgress += (float)(dt / kCrossfadeDuration);
        if (_crossfadeProgress >= 1.0f) {
            _crossfadeProgress = 1.0f;
            _crossfading = NO;
            _prevTexture = _currTexture;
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

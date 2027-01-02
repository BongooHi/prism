// Redesigned Now Playing Animated Artwork / Canvas backdrop:
//   - Upper section: unobstructed, full-bleed sharp animated artwork/canvas.
//   - Lower controls section: pixel-continuous vertically mirrored bottom extension of the live
//     video referencing the EXACT same single AVQueuePlayer (companion AVPlayerLayer, zero second
//     decoder), so live canvas colors flow seamlessly behind all controls with zero dark dead gap.
//   - True optically progressive variable blur (CABackdropLayer + CAFilter "variableBlur" driven by
//     a cached quintic smootherstep 1x512 mask image, never regenerated per layout pass) starting
//     gently with 0.0pt radius above the song title and building progressively through the controls.
//   - 8-stop eased luminance-adaptive translucent scrim matching the blur curve so vivid colors
//     glow brightly while bright/white canvases never wash out white titles, scrubber, or icons.
//   - Inline Lyrics Blurred Canvas mode: smoothly blurs the live full-screen canvas behind inline
//     lyrics while keeping SGRFluidArtwork's Metal shader strictly paused (zero dual GPU/decoder load).
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <string.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Canvas/Canvas.h"
#import "Player.h"

static char kCanvasBackdropKey;
static const NSInteger kSGRCanvasBackdropTag = 0x50524356; // 'PRCV'
static const CGFloat kBottomBleed = 320.0;
static const CGFloat kVariableBlurMaxRadius = 28.0;
// Top 26% of the 1x512 mask ramps smoothly from 0.0 -> 1.0 with quintic smootherstep;
// bottom 74% stays 1.0 for steady full blur across the controls region.
static const double kVariableBlurRampFraction = 0.26;

static CGImageRef cachedVariableBlurMaskImage(void) {
    static CGImageRef maskImg = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const size_t h = 512;
        uint8_t *buf = (uint8_t *)calloc(h, 4);
        if (!buf) return;
        for (size_t y = 0; y < h; y++) {
            double t = (double)y / (double)(h - 1);
            double u = t / kVariableBlurRampFraction;
            if (u < 0.0) u = 0.0;
            if (u > 1.0) u = 1.0;
            // Quintic smootherstep: zero 1st & 2nd derivatives at both ends (zero visible shelf).
            double eased = u * u * u * (u * (6.0 * u - 15.0) + 10.0);
            uint8_t a = (uint8_t)lrint(eased * 255.0);
            // Premultiplied RGBA8 top-down (row 0 = top of layer = radius 0).
            buf[y * 4 + 0] = a;
            buf[y * 4 + 1] = a;
            buf[y * 4 + 2] = a;
            buf[y * 4 + 3] = a;
        }
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(buf, 1, h, 8, 4, cs,
                                                 (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
        CGColorSpaceRelease(cs);
        if (ctx) {
            maskImg = CGBitmapContextCreateImage(ctx);
            CGContextRelease(ctx);
        }
        free(buf);
    });
    return maskImg;
}

@interface SGRCanvasVariableBlurView : UIView
@property (nonatomic, readonly) BOOL usingVariableBlur;
@property (nonatomic, getter=isBlurActive) BOOL blurActive;
@end

@implementation SGRCanvasVariableBlurView {
    BOOL _usingVariableBlur;
    BOOL _blurActive;
    BOOL _hadWindow;
    id _varBlurFilter;
}

+ (Class)layerClass {
    Class cls = NSClassFromString(@"CABackdropLayer");
    return cls ?: CALayer.class;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.layer.backgroundColor = UIColor.clearColor.CGColor;
    self.hidden = YES;

    Class backdropCls = NSClassFromString(@"CABackdropLayer");
    Class filterCls = NSClassFromString(@"CAFilter");
    SEL filterSel = NSSelectorFromString(@"filterWithType:");
    CGImageRef mask = cachedVariableBlurMaskImage();

    if (backdropCls && [self.layer isKindOfClass:backdropCls] && [filterCls respondsToSelector:filterSel] && mask) {
        id vblur = ((id (*)(id, SEL, id))objc_msgSend)(filterCls, filterSel, @"variableBlur");
        if (vblur) {
            [vblur setValue:@(kVariableBlurMaxRadius) forKey:@"inputRadius"];
            [vblur setValue:(__bridge id)mask forKey:@"inputMaskImage"];
            [vblur setValue:@YES forKey:@"inputNormalizeEdges"];
            _varBlurFilter = vblur;
            SEL scaleSel = NSSelectorFromString(@"setScale:");
            if ([self.layer respondsToSelector:scaleSel]) {
                ((void (*)(id, SEL, CGFloat))objc_msgSend)(self.layer, scaleSel, 0.5);
            }
            // Start inactive (filters = nil) until Canvas video is visibly displayed on screen.
            self.layer.filters = nil;
            _usingVariableBlur = YES;
        }
    }
    return self;
}

- (void)dealloc {
    self.layer.filters = nil;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) {
        _hadWindow = YES;
        if (_blurActive && _varBlurFilter && (self.layer.filters.count != 1 || self.layer.filters.firstObject != _varBlurFilter)) {
            self.layer.filters = @[_varBlurFilter];
            self.hidden = NO;
        }
    } else if (_hadWindow) {
        _hadWindow = NO;
        _blurActive = NO;
        self.layer.filters = nil;
        self.hidden = YES;
    }
}

- (BOOL)usingVariableBlur {
    return _usingVariableBlur;
}

- (BOOL)isBlurActive {
    return _blurActive;
}

- (void)setBlurActive:(BOOL)active {
    // Allow arming as soon as attached to a superview (e.g. viewWillAppear before first frame)
    // so Now Playing's progressive title blur renders on frame 0 with zero pop-in.
    BOOL want = active && _usingVariableBlur && _varBlurFilter != nil && (self.window != nil || self.superview != nil);
    if (_blurActive == want && self.hidden == !want) {
        if (want && (self.layer.filters.count != 1 || self.layer.filters.firstObject != _varBlurFilter)) {
            self.layer.filters = @[_varBlurFilter];
        } else if (!want && self.layer.filters.count > 0) {
            self.layer.filters = nil;
        }
        return;
    }
    _blurActive = want;
    // Always replace the filters array cleanly (never append) and clear completely when inactive
    // so detached/hidden CABackdropLayers can never accumulate live GPU blur passes.
    self.layer.filters = want ? @[_varBlurFilter] : nil;
    self.hidden = !want;
}

@end

// Saturation-preserving full-screen Gaussian backdrop blur for Blurred Canvas Lyrics mode.
// Unlike UIBlurEffectStyleSystemThickMaterialDark (which paints an ~85% opaque dark charcoal slab
// that buries the live Canvas video), CABackdropLayer + gaussianBlur preserves full motion and vivid hues.
@interface SGRCanvasFullBlurView : UIView
@property (nonatomic, readonly) BOOL usingBackdropBlur;
@property (nonatomic, getter=isBlurActive) BOOL blurActive;
@end

@implementation SGRCanvasFullBlurView {
    BOOL _usingBackdropBlur;
    BOOL _blurActive;
    BOOL _hadWindow;
    id _blurFilter;
}

+ (Class)layerClass {
    Class cls = NSClassFromString(@"CABackdropLayer");
    return cls ?: CALayer.class;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.layer.backgroundColor = UIColor.clearColor.CGColor;
    self.hidden = YES;

    Class backdropCls = NSClassFromString(@"CABackdropLayer");
    Class filterCls = NSClassFromString(@"CAFilter");
    SEL filterSel = NSSelectorFromString(@"filterWithType:");
    if (backdropCls && [self.layer isKindOfClass:backdropCls] && [filterCls respondsToSelector:filterSel]) {
        id blur = ((id (*)(id, SEL, id))objc_msgSend)(filterCls, filterSel, @"gaussianBlur");
        if (blur) {
            [blur setValue:@26.0 forKey:@"inputRadius"];
            [blur setValue:@YES forKey:@"inputNormalizeEdges"];
            _blurFilter = blur;
            SEL scaleSel = NSSelectorFromString(@"setScale:");
            if ([self.layer respondsToSelector:scaleSel]) {
                ((void (*)(id, SEL, CGFloat))objc_msgSend)(self.layer, scaleSel, 0.5);
            }
            self.layer.filters = nil;
            _usingBackdropBlur = YES;
        }
    }
    return self;
}

- (void)dealloc {
    self.layer.filters = nil;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) {
        _hadWindow = YES;
        if (_blurActive && _blurFilter && (self.layer.filters.count != 1 || self.layer.filters.firstObject != _blurFilter)) {
            self.layer.filters = @[_blurFilter];
            self.hidden = NO;
        }
    } else if (_hadWindow) {
        _hadWindow = NO;
        _blurActive = NO;
        self.layer.filters = nil;
        self.hidden = YES;
    }
}

- (BOOL)usingBackdropBlur {
    return _usingBackdropBlur;
}

- (BOOL)isBlurActive {
    return _blurActive;
}

- (void)setBlurActive:(BOOL)active {
    BOOL want = active && _usingBackdropBlur && _blurFilter != nil && (self.window != nil || self.superview != nil);
    if (_blurActive == want && self.hidden == !want) {
        if (want && (self.layer.filters.count != 1 || self.layer.filters.firstObject != _blurFilter)) {
            self.layer.filters = @[_blurFilter];
        } else if (!want && self.layer.filters.count > 0) {
            self.layer.filters = nil;
        }
        return;
    }
    _blurActive = want;
    self.layer.filters = want ? @[_blurFilter] : nil;
    self.hidden = !want;
}

@end

static CGFloat colorRelativeLuminance(UIColor *color) {
    if (!color) return 0.18;
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat w = 0;
        if ([color getWhite:&w alpha:&a]) r = g = b = w;
        else return 0.18;
    }
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

static UIColor *deepControlBackdropTint(UIColor *raw) {
    if (!raw) return [UIColor colorWithRed:0.12 green:0.14 blue:0.20 alpha:1.0];
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([raw getHue:&h saturation:&s brightness:&b alpha:&a]) {
        // Preserve rich, vibrant artwork hues behind the frosted blur so colorful canvases
        // glow warmly all the way down instead of turning dark charcoal.
        CGFloat richSat = MIN(0.90, MAX(0.38, s * 1.05));
        CGFloat richBri = MIN(0.52, MAX(0.24, b * 0.78));
        return [UIColor colorWithHue:h saturation:richSat brightness:richBri alpha:1.0];
    }
    return [UIColor colorWithRed:0.12 green:0.14 blue:0.20 alpha:1.0];
}

// Fast 8x8 downsampled luminance estimate of the artwork's top and bottom halves so bright/white
// canvases dynamically strengthen contrast scrims without blocking the main thread.
static void estimateImageRegionLuminance(UIImage *image, CGFloat *topLumaOut, CGFloat *bottomLumaOut) {
    if (topLumaOut) *topLumaOut = 0.25;
    if (bottomLumaOut) *bottomLumaOut = 0.25;
    CGImageRef cg = image.CGImage;
    if (!cg) return;
    enum { kDim = 8 };
    uint8_t px[kDim * kDim * 4];
    memset(px, 0, sizeof(px));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px, kDim, kDim, 8, kDim * 4, cs,
                                             (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(cs);
    if (!ctx) return;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, kDim, kDim), cg);
    CGContextRelease(ctx);

    double topSum = 0.0, botSum = 0.0;
    int topCnt = 0, botCnt = 0;
    for (int y = 0; y < kDim; y++) {
        for (int x = 0; x < kDim; x++) {
            const uint8_t *p = px + (y * kDim + x) * 4;
            double l = (0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2]) / 255.0;
            // CoreGraphics bitmap row 0 is bottom of image, row kDim-1 is top of image.
            if (y >= kDim / 2) { topSum += l; topCnt++; }
            else { botSum += l; botCnt++; }
        }
    }
    if (topLumaOut && topCnt > 0) *topLumaOut = (CGFloat)(topSum / topCnt);
    if (bottomLumaOut && botCnt > 0) *bottomLumaOut = (CGFloat)(botSum / botCnt);
}

@class SGRPlayerCanvasView;
static __weak UIView *sg_npPlane;
static __weak SGRPlayerCanvasView *sg_npCanvasView;
static BOOL sg_npPlaneOnScreen;

@interface SGRPlayerCanvasView : UIView
@property (nonatomic, readonly) AVPlayerLayer *playerLayer;
@property (nonatomic, readonly) BOOL showingVideo;
@property (nonatomic, readonly) BOOL hasShownCurrentTrack;
- (void)setBaseTintColor:(UIColor *)color;
- (void)updateLuminanceFromCover:(UIImage *)image trackURI:(NSString *)uri;
- (void)prepareForSeamlessReopen;
- (void)refreshTitleAlignmentIfNeeded;
- (void)syncActiveVisualState;
- (void)teardownAndDetach;
@end

@implementation SGRPlayerCanvasView {
    UIView *_videoHost;
    AVPlayerLayer *_playerLayer;
    UIView *_mirrorHost;
    AVPlayerLayer *_mirrorPlayerLayer;
    CAGradientLayer *_topScrim;

    // Progressive variable blur over the lower controls region (true 0 -> 28pt radius ramp,
    // zero hard shelf) with a defensive fallback blur view if variableBlur is unavailable.
    SGRCanvasVariableBlurView *_variableBlur;
    UIVisualEffectView *_fallbackBlur;
    CAGradientLayer *_fallbackBlurMask;
    CAGradientLayer *_lowerGradient;

    // Full-screen saturation-preserving blur + balanced contrast scrim for Inline Lyrics Blurred Canvas mode.
    SGRCanvasFullBlurView *_lyricsFullBlur;
    UIVisualEffectView *_lyricsFallbackBlur;
    UIView *_lyricsFullScrim;

    UIColor *_tintColor;
    CGFloat _colorLuma;
    CGFloat _coverTopLuma;
    CGFloat _coverBottomLuma;
    NSString *_lumaTrackURI;
    NSString *_readyTrackURI;
    NSUInteger _reopenFallbackGen;
    CGFloat _lastTitleTopY;
    BOOL _showingVideo;
    BOOL _showingBlurredLyrics;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.tag = kSGRCanvasBackdropTag;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.clipsToBounds = NO;
    self.alpha = 0.0;
    self.hidden = YES;
    // Keep zPosition at 0 so view-tree order inside NPVBackgroundViewController's background plane
    // strictly places Canvas above SGRArtworkField and strictly behind all foreground player UI.
    self.layer.zPosition = 0.0;

    _tintColor = deepControlBackdropTint(nil);
    _colorLuma = 0.25;
    _coverTopLuma = 0.25;
    _coverBottomLuma = 0.25;

    // 1. Upper unobstructed full-bleed Canvas video plane.
    _videoHost = [[UIView alloc] initWithFrame:CGRectZero];
    _videoHost.clipsToBounds = YES;
    _videoHost.userInteractionEnabled = NO;
    [self addSubview:_videoHost];

    _playerLayer = [AVPlayerLayer layer];
    _playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [_videoHost.layer addSublayer:_playerLayer];

    // 2. Lower full-bleed colored extension sharing the EXACT same AVQueuePlayer
    //    (lightweight companion AVPlayerLayer — zero second decoder, zero pitch-black void).
    _mirrorHost = [[UIView alloc] initWithFrame:CGRectZero];
    _mirrorHost.clipsToBounds = YES;
    _mirrorHost.userInteractionEnabled = NO;
    _mirrorHost.backgroundColor = _tintColor;
    [self addSubview:_mirrorHost];

    _mirrorPlayerLayer = [AVPlayerLayer layer];
    _mirrorPlayerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    _mirrorPlayerLayer.anchorPoint = CGPointMake(0.5, 0.5);
    [_mirrorHost.layer addSublayer:_mirrorPlayerLayer];

    // 3. Adaptive top scrim so status bar & pull-down grabber remain crisp over bright frames.
    _topScrim = [CAGradientLayer layer];
    [self.layer addSublayer:_topScrim];

    // 4. Seamless progressive variable blur (CABackdropLayer + CAFilter "variableBlur")
    //    starting gently at 0.0pt radius above the song title and ramping smoothly via quintic
    //    smootherstep to full frosted blur behind the controls — zero visible seam or shelf.
    _variableBlur = [[SGRCanvasVariableBlurView alloc] initWithFrame:CGRectZero];
    if (_variableBlur.usingVariableBlur) {
        [self addSubview:_variableBlur];
    } else {
        _variableBlur = nil;
        _fallbackBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        _fallbackBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        _fallbackBlur.userInteractionEnabled = NO;
        _fallbackBlur.contentView.userInteractionEnabled = NO;
        _fallbackBlurMask = [CAGradientLayer layer];
        _fallbackBlurMask.colors = @[
            (id)[UIColor colorWithWhite:0 alpha:0.00].CGColor,
            (id)[UIColor colorWithWhite:0 alpha:0.05].CGColor,
            (id)[UIColor colorWithWhite:0 alpha:0.18].CGColor,
            (id)[UIColor colorWithWhite:0 alpha:0.42].CGColor,
            (id)[UIColor colorWithWhite:0 alpha:0.72].CGColor,
            (id)[UIColor colorWithWhite:0 alpha:0.93].CGColor,
            (id)[UIColor colorWithWhite:0 alpha:1.00].CGColor,
            (id)[UIColor colorWithWhite:0 alpha:1.00].CGColor,
        ];
        _fallbackBlurMask.locations = @[@0.00, @0.05, @0.10, @0.16, @0.22, @0.27, @0.32, @1.00];
        _fallbackBlur.layer.mask = _fallbackBlurMask;
        [self addSubview:_fallbackBlur];
    }

    // 5. Adaptive luminance-aware contrast scrim over the blur so white icons & text stay ultra-crisp.
    _lowerGradient = [CAGradientLayer layer];
    [self.layer addSublayer:_lowerGradient];

    // 6. Full-screen saturation-preserving blur + balanced contrast scrim for Inline Lyrics Blurred Canvas mode.
    _lyricsFullBlur = [[SGRCanvasFullBlurView alloc] initWithFrame:CGRectZero];
    if (_lyricsFullBlur.usingBackdropBlur) {
        _lyricsFullBlur.alpha = 0.0;
        [self addSubview:_lyricsFullBlur];
    } else {
        _lyricsFullBlur = nil;
        _lyricsFallbackBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        _lyricsFallbackBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        _lyricsFallbackBlur.userInteractionEnabled = NO;
        _lyricsFallbackBlur.contentView.userInteractionEnabled = NO;
        _lyricsFallbackBlur.alpha = 0.0;
        _lyricsFallbackBlur.hidden = YES;
        [self addSubview:_lyricsFallbackBlur];
    }

    _lyricsFullScrim = [[UIView alloc] initWithFrame:CGRectZero];
    _lyricsFullScrim.userInteractionEnabled = NO;
    _lyricsFullScrim.alpha = 0.0;
    [self addSubview:_lyricsFullScrim];

    [self applyAdaptiveScrims];

    SGCanvasManager *mgr = [SGCanvasManager shared];
    [mgr registerSurface:_playerLayer role:SGCanvasSurfaceNowPlaying];
    [mgr registerCompanionLayer:_mirrorPlayerLayer forRole:SGCanvasSurfaceNowPlaying];
    return self;
}

- (void)dealloc {
    [_variableBlur setBlurActive:NO];
    [_lyricsFullBlur setBlurActive:NO];
    _playerLayer.player = nil;
    _mirrorPlayerLayer.player = nil;
    if (sg_npCanvasView == self || sg_npCanvasView == nil) {
        SGCanvasManager *mgr = [SGCanvasManager shared];
        [mgr unregisterCompanionLayerForRole:SGCanvasSurfaceNowPlaying];
        [mgr unregisterSurfaceForRole:SGCanvasSurfaceNowPlaying];
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        // Immediately disarm live CABackdropLayer filters & detach AVPlayerLayers when off-window
        // so orphaned or cached Now Playing view controllers never stack live GPU blur passes.
        [_variableBlur setBlurActive:NO];
        [_lyricsFullBlur setBlurActive:NO];
        if (_fallbackBlur) _fallbackBlur.hidden = YES;
        if (_lyricsFallbackBlur) _lyricsFallbackBlur.hidden = YES;
        _playerLayer.player = nil;
        _mirrorPlayerLayer.player = nil;
    } else if (sg_npCanvasView == self) {
        SGCanvasManager *mgr = [SGCanvasManager shared];
        [mgr registerSurface:_playerLayer role:SGCanvasSurfaceNowPlaying];
        [mgr registerCompanionLayer:_mirrorPlayerLayer forRole:SGCanvasSurfaceNowPlaying];
        if (_showingVideo && !_showingBlurredLyrics) {
            [_variableBlur setBlurActive:YES];
            if (_fallbackBlur) _fallbackBlur.hidden = NO;
        } else if (_showingVideo && _showingBlurredLyrics) {
            [_lyricsFullBlur setBlurActive:YES];
            if (_lyricsFallbackBlur) _lyricsFallbackBlur.hidden = NO;
        }
    }
}

- (void)teardownAndDetach {
    _reopenFallbackGen++;
    _showingVideo = NO;
    _showingBlurredLyrics = NO;
    [_variableBlur setBlurActive:NO];
    [_lyricsFullBlur setBlurActive:NO];
    if (_fallbackBlur) _fallbackBlur.hidden = YES;
    if (_lyricsFallbackBlur) {
        _lyricsFallbackBlur.alpha = 0.0;
        _lyricsFallbackBlur.hidden = YES;
    }
    _lyricsFullBlur.alpha = 0.0;
    _lyricsFullScrim.alpha = 0.0;
    _mirrorHost.hidden = NO;
    _lowerGradient.opacity = 1.0f;
    _topScrim.opacity = 1.0f;
    _playerLayer.player = nil;
    _mirrorPlayerLayer.player = nil;
    self.alpha = 0.0;
    self.hidden = YES;
    [self removeFromSuperview];
}

// Strictly non-interactive backdrop: never intercept taps or Spotify's pan-to-dismiss gestures.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return NO;
}

- (AVPlayerLayer *)playerLayer {
    return _playerLayer;
}

- (BOOL)showingVideo {
    return _showingVideo;
}

- (BOOL)hasShownCurrentTrack {
    SGCanvasManager *mgr = [SGCanvasManager shared];
    NSString *curURI = mgr.currentAsset.trackURI;
    return mgr.hasActiveCanvasForCurrentTrack && curURI.length > 0 && [_readyTrackURI isEqualToString:curURI];
}

- (void)applyAdaptiveScrims {
    UIColor *tint = _tintColor ?: deepControlBackdropTint(nil);
    _mirrorHost.backgroundColor = tint;

    // Combine dominant color luminance with sampled artwork bottom-half luminance (0 = dark, 1 = bright white).
    CGFloat botLuma = MAX(_colorLuma, _coverBottomLuma);
    CGFloat topLuma = MAX(_colorLuma * 0.85, _coverTopLuma);
    // Normalized brightness boost in [0, 1] starting ONLY on genuinely bright/white artwork (> 0.36).
    CGFloat boost = MIN(1.0, MAX(0.0, (botLuma - 0.36) / 0.48));

    // 8-stop eased luminance-adaptive translucent scrim matching the variableBlur S-curve:
    // lets vivid canvas hues glow cleanly through the blur while guaranteeing crisp text/icon
    // contrast on bright or white artwork with zero hard shelf above the song title.
    CGFloat a1 = 0.006 + 0.02 * boost;  // whisper-soft upper entry well above title
    CGFloat a2 = 0.022 + 0.06 * boost;  // soft feathered ramp
    CGFloat a3 = 0.055 + 0.11 * boost;  // just above title row
    CGFloat a4 = 0.095 + 0.16 * boost;  // song title, artist, star & ... row
    CGFloat a5 = 0.130 + 0.18 * boost;  // scrubber & audio badge zone
    CGFloat a6 = 0.165 + 0.18 * boost;  // transport controls zone
    CGFloat a7 = 0.195 + 0.18 * boost;  // footer & bottom safe area (max ~0.37 on snow-white art)

    // Hue-preserving deep tint (never muddy charcoal or flat black).
    CGFloat h = 0, s = 0, b = 0, al = 1;
    UIColor *deepHue = [UIColor colorWithRed:0.05 green:0.06 blue:0.09 alpha:1.0];
    if ([tint getHue:&h saturation:&s brightness:&b alpha:&al]) {
        deepHue = [UIColor colorWithHue:h saturation:MIN(0.78, MAX(0.28, s * 0.88)) brightness:0.16 alpha:1.0];
    }

    _lowerGradient.colors = @[
        (id)[tint colorWithAlphaComponent:0.00].CGColor,
        (id)[tint colorWithAlphaComponent:a1].CGColor,
        (id)[tint colorWithAlphaComponent:a2].CGColor,
        (id)[deepHue colorWithAlphaComponent:a3].CGColor,
        (id)[deepHue colorWithAlphaComponent:a4].CGColor,
        (id)[deepHue colorWithAlphaComponent:a5].CGColor,
        (id)[deepHue colorWithAlphaComponent:a6].CGColor,
        (id)[deepHue colorWithAlphaComponent:a7].CGColor,
    ];
    if (!_lowerGradient.locations.count) {
        _lowerGradient.locations = @[@0.00, @0.06, @0.12, @0.19, @0.28, @0.42, @0.62, @1.00];
    }

    CGFloat topBoost = MIN(1.0, MAX(0.0, (topLuma - 0.20) / 0.55));
    _topScrim.colors = @[
        (id)[UIColor colorWithWhite:0 alpha:0.30 + 0.22 * topBoost].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.10 + 0.12 * topBoost].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.00].CGColor,
    ];
    _topScrim.locations = @[@0.0, @0.46, @1.0];

    // Balanced translucent hue-preserving scrim for Blurred Canvas Lyrics: keeps white lyric text
    // crisp while letting the blurred live Canvas motion & colors shine unmistakably through.
    CGFloat lyricsAlpha = 0.22 + 0.16 * boost;
    _lyricsFullScrim.backgroundColor = [deepHue colorWithAlphaComponent:lyricsAlpha];
}

- (void)setBaseTintColor:(UIColor *)color {
    CGFloat nextLuma = colorRelativeLuminance(color);
    UIColor *deep = deepControlBackdropTint(color);
    BOOL sameColor = _tintColor && CGColorEqualToColor(_tintColor.CGColor, deep.CGColor);
    if (sameColor && fabs(_colorLuma - nextLuma) < 0.02) return;
    _tintColor = deep;
    _colorLuma = nextLuma;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self applyAdaptiveScrims];
    [CATransaction commit];
}

- (void)updateLuminanceFromCover:(UIImage *)image trackURI:(NSString *)uri {
    if (!image || (uri.length && [uri isEqualToString:_lumaTrackURI])) return;
    _lumaTrackURI = [uri copy];
    CGFloat topL = 0.25, botL = 0.25;
    estimateImageRegionLuminance(image, &topL, &botL);
    _coverTopLuma = topL;
    _coverBottomLuma = botL;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self applyAdaptiveScrims];
    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat w = b.size.width;
    CGFloat screenH = self.window ? self.window.bounds.size.height : b.size.height;
    if (w < 100 || screenH < 200) return;

    // Pull the sharp Canvas video down cleanly to the song title row, then mirror it seamlessly
    // pixel-for-pixel across the join while the progressive variableBlur ramps from 0.0pt radius
    // starting gently above the title down to full 28pt frosted blur across all controls.
    CGFloat liveTitleY = SGRPlayerInfoRowTopYIn(self);
    CGFloat titleTopY = (liveTitleY > 100.0) ? round(liveTitleY) : round(screenH * 0.64);
    _lastTitleTopY = titleTopY;

    CGFloat totalH = MAX(b.size.height, screenH) + kBottomBleed;
    CGFloat videoH = _showingBlurredLyrics ? MAX(b.size.height, screenH) : round(MIN(screenH * 0.74, titleTopY + 28.0));
    CGFloat mirrorH = MAX(1.0, totalH - videoH);

    // Keep blurZoneH anchored to screen height (not growing scroll height) so the 26% mask ramp
    // (~146pt physical distance) stays locked from (titleTopY - 88pt) to (titleTopY + 58pt).
    CGFloat blurTop = round(MAX(screenH * 0.34, titleTopY - 88.0));
    CGFloat blurZoneH = round(MAX(560.0, screenH - blurTop + 140.0));
    CGFloat gradTop = blurTop;
    CGFloat gradH = MAX(1.0, totalH - gradTop);

    _videoHost.frame = CGRectMake(0, 0, w, videoH);
    _mirrorHost.frame = CGRectMake(0, videoH, w, mirrorH);
    _mirrorHost.hidden = _showingBlurredLyrics;
    if (_variableBlur) {
        _variableBlur.frame = CGRectMake(0, blurTop, w, blurZoneH);
    } else if (_fallbackBlur) {
        _fallbackBlur.frame = CGRectMake(0, blurTop, w, blurZoneH);
    }
    if (_lyricsFullBlur) _lyricsFullBlur.frame = CGRectMake(0, 0, w, totalH);
    if (_lyricsFallbackBlur) _lyricsFallbackBlur.frame = CGRectMake(0, 0, w, totalH);
    _lyricsFullScrim.frame = CGRectMake(0, 0, w, totalH);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _playerLayer.frame = _videoHost.bounds;

    // Pixel-continuous vertical reflection of _playerLayer: exact same w x videoH bounds flipped
    // around Y so row 0 of _mirrorHost equals the bottom row of _videoHost with zero jump or seam.
    _mirrorPlayerLayer.bounds = CGRectMake(0, 0, w, videoH);
    _mirrorPlayerLayer.transform = CATransform3DMakeScale(1.0, -1.0, 1.0);
    _mirrorPlayerLayer.position = CGPointMake(w * 0.5, videoH * 0.5);

    _topScrim.frame = CGRectMake(0, 0, w, round(screenH * 0.14));
    if (_fallbackBlurMask) _fallbackBlurMask.frame = _fallbackBlur.bounds;
    _lowerGradient.frame = CGRectMake(0, gradTop, w, gradH);

    CGFloat (^normPt)(CGFloat, CGFloat, CGFloat) = ^CGFloat(CGFloat targetY, CGFloat topY, CGFloat layerH) {
        return MIN(1.0, MAX(0.0, (targetY - topY) / layerH));
    };
    _lowerGradient.locations = @[
        @0.00,
        @(normPt(titleTopY - 58.0, gradTop, gradH)),
        @(normPt(titleTopY - 30.0, gradTop, gradH)),
        @(normPt(titleTopY - 6.0, gradTop, gradH)),
        @(normPt(titleTopY + 24.0, gradTop, gradH)),
        @(normPt(titleTopY + 76.0, gradTop, gradH)),
        @(normPt(titleTopY + 146.0, gradTop, gradH)),
        @1.00,
    ];
    [CATransaction commit];
}

- (void)refreshTitleAlignmentIfNeeded {
    if (!self.window) return;
    CGFloat liveY = SGRPlayerInfoRowTopYIn(self);
    if (liveY > 100.0 && fabs(liveY - _lastTitleTopY) > 1.5) {
        [self setNeedsLayout];
    }
}

- (void)prepareForSeamlessReopen {
    SGCanvasManager *mgr = [SGCanvasManager shared];
    if (![mgr hasCachedReadyCanvasForCurrentTrack]) return;
    if (SGRPlayerLyricsOpen() || SGRPlayerQueueOpen()) return;

    NSString *curURI = mgr.currentAsset.trackURI;
    if (curURI.length) _readyTrackURI = [curURI copy];

    if (mgr.currentAsset.bgColor) [self setBaseTintColor:mgr.currentAsset.bgColor];
    else if (SGRPlayerField().fieldColor) [self setBaseTintColor:SGRPlayerField().fieldColor];

    // Attach the shared AVPlayerLayer, arm the progressive title blur, lay out synchronously, and
    // hide the static cover BEFORE the first rendered frame so Now Playing opens with zero pop-in.
    [UIView performWithoutAnimation:^{
        [mgr prepareNowPlayingSurfaceForPresentation];
        SGRPlayerSetCoverHiddenForCanvasImmediate(YES);

        self->_showingVideo = YES;
        self->_showingBlurredLyrics = NO;
        self.hidden = NO;
        self.alpha = 1.0;
        [self->_lyricsFullBlur setBlurActive:NO];
        if (self->_lyricsFallbackBlur) {
            self->_lyricsFallbackBlur.alpha = 0.0;
            self->_lyricsFallbackBlur.hidden = YES;
        }
        self->_lyricsFullScrim.alpha = 0.0;
        self->_mirrorHost.hidden = NO;
        self->_lowerGradient.opacity = 1.0f;
        self->_topScrim.opacity = 1.0f;
        [self->_variableBlur setBlurActive:YES];
        if (self->_fallbackBlur) self->_fallbackBlur.hidden = NO;
        [self setNeedsLayout];
        [self layoutIfNeeded];
    }];

    // Safety fallback: if AVPlayerLayer hasn't signaled readyForDisplay within 1.5s, restore static cover.
    NSUInteger gen = ++_reopenFallbackGen;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SGRPlayerCanvasView *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_reopenFallbackGen != gen) return;
        if (![[SGCanvasManager shared] isRoleActiveAndReady:SGCanvasSurfaceNowPlaying]) {
            strongSelf->_showingVideo = NO;
            [strongSelf->_variableBlur setBlurActive:NO];
            if (strongSelf->_fallbackBlur) strongSelf->_fallbackBlur.hidden = YES;
            strongSelf.alpha = 0.0;
            strongSelf.hidden = YES;
            SGRPlayerSetCoverHiddenForCanvas(NO);
        }
    });
}

- (void)syncActiveVisualState {
    SGCanvasManager *mgr = [SGCanvasManager shared];
    BOOL inlineLyrics = SGRPlayerLyricsOpen();
    BOOL inlineQueue = SGRPlayerQueueOpen();
    BOOL blurredLyricsMode = inlineLyrics && (SGCanvasCurrentLyricsBackgroundMode() == SGCanvasLyricsBackgroundBlurredCanvas);
    BOOL ready = [mgr isRoleActiveAndReady:SGCanvasSurfaceNowPlaying]
              && !inlineQueue
              && (!inlineLyrics || blurredLyricsMode)
              && self.window != nil;

    if (mgr.currentAsset.bgColor) {
        [self setBaseTintColor:mgr.currentAsset.bgColor];
    } else if (SGRPlayerField().fieldColor) {
        [self setBaseTintColor:SGRPlayerField().fieldColor];
    }
    NSString *artURI = nil;
    UIImage *art = SGRNowPlayingArtwork(&artURI, NULL);
    if (art) [self updateLuminanceFromCover:art trackURI:artURI];

    NSString *curAssetURI = mgr.currentAsset.trackURI;
    if (ready && curAssetURI.length) {
        _readyTrackURI = [curAssetURI copy];
        _reopenFallbackGen++; // ready confirmed; cancel any reopen fallback watchdog
    } else if (!mgr.hasActiveCanvasForCurrentTrack || !curAssetURI.length || ![curAssetURI isEqualToString:_readyTrackURI]) {
        _readyTrackURI = nil;
    }

    // Preserve seamless cached reopen state for the brief 1-3 frames while AVPlayerLayer re-signals readyForDisplay.
    BOOL cachedReopenPending = (!ready
                                && _showingVideo
                                && [mgr hasCachedReadyCanvasForCurrentTrack]
                                && !inlineQueue
                                && (!inlineLyrics || blurredLyricsMode)
                                && self.window != nil);
    BOOL effectiveReady = ready || cachedReopenPending;

    // Only suppress the static cover once AVPlayerLayer is actually readyForDisplay & playing
    // (or during a cached-ready reopen / inline Lyrics/Queue transition). Never leave bare Now Playing black.
    BOOL keepStaticHidden = effectiveReady || ((inlineLyrics || inlineQueue) && [self hasShownCurrentTrack]);
    if (keepStaticHidden) {
        if (cachedReopenPending || inlineLyrics || inlineQueue || [self hasShownCurrentTrack]) {
            SGRPlayerSetCoverHiddenForCanvasImmediate(YES);
        } else {
            SGRPlayerSetCoverHiddenForCanvas(YES);
        }
    } else {
        SGRPlayerSetCoverHiddenForCanvas(NO);
    }

    BOOL wantBlurredLyricsOverlay = effectiveReady && blurredLyricsMode;
    // Never stack _variableBlur underneath _lyricsFullBlur: enable variableBlur ONLY when Canvas
    // is actively shown in normal Now Playing mode (not Blurred Lyrics and not hidden).
    BOOL wantLowerBlur = effectiveReady && !wantBlurredLyricsOverlay && (self.window != nil || self.superview != nil);
    [_variableBlur setBlurActive:wantLowerBlur];
    if (_fallbackBlur) _fallbackBlur.hidden = !wantLowerBlur;

    if (wantBlurredLyricsOverlay != _showingBlurredLyrics) {
        _showingBlurredLyrics = wantBlurredLyricsOverlay;
        if (wantBlurredLyricsOverlay) {
            [_lyricsFullBlur setBlurActive:YES];
            if (_lyricsFallbackBlur) _lyricsFallbackBlur.hidden = NO;
        }
        // Expand _videoHost full-screen for Blurred Canvas Lyrics or restore upper-bleed + mirror for Now Playing.
        [self setNeedsLayout];
        [self layoutIfNeeded];
        void (^applyBlur)(void) = ^{
            self->_lyricsFullBlur.alpha = wantBlurredLyricsOverlay ? 1.0 : 0.0;
            if (self->_lyricsFallbackBlur) self->_lyricsFallbackBlur.alpha = wantBlurredLyricsOverlay ? 1.0 : 0.0;
            self->_lyricsFullScrim.alpha = wantBlurredLyricsOverlay ? 1.0 : 0.0;
            self->_lowerGradient.opacity = wantBlurredLyricsOverlay ? 0.0f : 1.0f;
            self->_topScrim.opacity = wantBlurredLyricsOverlay ? 0.0f : 1.0f;
        };
        void (^doneBlur)(BOOL) = ^(__unused BOOL finished) {
            if (!self->_showingBlurredLyrics) {
                [self->_lyricsFullBlur setBlurActive:NO];
                if (self->_lyricsFallbackBlur) self->_lyricsFallbackBlur.hidden = YES;
            }
        };
        if (self.window && !SGRReduceMotion()) {
            [UIView animateWithDuration:0.32 delay:0
                                options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                             animations:applyBlur completion:doneBlur];
        } else {
            applyBlur();
            doneBlur(YES);
        }
    } else if (wantBlurredLyricsOverlay) {
        // Ensure backdrop filter stays armed if view just moved onto window while already in Blurred Lyrics.
        [_lyricsFullBlur setBlurActive:YES];
        if (_lyricsFallbackBlur) _lyricsFallbackBlur.hidden = NO;
    }

    if (effectiveReady == _showingVideo) return;
    _showingVideo = effectiveReady;
    if (effectiveReady) self.hidden = NO;

    void (^apply)(void) = ^{
        self.alpha = effectiveReady ? 1.0 : 0.0;
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        (void)finished;
        if (!self->_showingVideo) {
            [self->_variableBlur setBlurActive:NO];
            if (self->_fallbackBlur) self->_fallbackBlur.hidden = YES;
            self.hidden = YES;
        }
    };
    if (self.window && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.32 delay:0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:apply completion:done];
    } else {
        apply();
        done(YES);
    }
}

@end

static void sweepStaleCanvasViewsIn(UIView *plane, SGRPlayerCanvasView *keep) {
    if (!plane) return;
    for (UIView *sub in [plane.subviews copy]) {
        if (sub == keep) continue;
        if ([sub isKindOfClass:SGRPlayerCanvasView.class]) {
            [(SGRPlayerCanvasView *)sub teardownAndDetach];
        } else if (sub.tag == kSGRCanvasBackdropTag) {
            [sub removeFromSuperview];
        }
    }
}

static SGRPlayerCanvasView *canvasViewIn(UIView *plane) {
    if (!plane) return nil;
    SGRPlayerCanvasView *view = objc_getAssociatedObject(plane, &kCanvasBackdropKey);
    if (!view) {
        view = [[SGRPlayerCanvasView alloc] initWithFrame:plane.bounds];
        objc_setAssociatedObject(plane, &kCanvasBackdropKey, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Enforce strict single-instance ownership process-wide: tear down any previous Now Playing
    // Canvas view belonging to an older/replaced NPVBackgroundViewController before attaching.
    SGRPlayerCanvasView *prev = sg_npCanvasView;
    if (prev && prev != view) {
        UIView *oldPlane = prev.superview;
        [prev teardownAndDetach];
        if (oldPlane && objc_getAssociatedObject(oldPlane, &kCanvasBackdropKey) == prev) {
            objc_setAssociatedObject(oldPlane, &kCanvasBackdropKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    sweepStaleCanvasViewsIn(plane, view);
    sg_npCanvasView = view;
    return view;
}

BOOL SGRPlayerCanvasSuppressesStaticCover(void) {
    if (sg_npCanvasView.showingVideo) return YES;
    if (sg_npPlaneOnScreen && !SGRPlayerLyricsOpen() && !SGRPlayerQueueOpen()
        && [[SGCanvasManager shared] hasCachedReadyCanvasForCurrentTrack]) {
        return YES;
    }
    if ((SGRPlayerLyricsOpen() || SGRPlayerQueueOpen()) && sg_npCanvasView.hasShownCurrentTrack) return YES;
    return NO;
}

void SGRPlayerCanvasRefreshLayout(void) {
    [sg_npCanvasView refreshTitleAlignmentIfNeeded];
}

void SGRPlayerCanvasRefreshVisibility(void) {
    BOOL inlineLyrics = SGRPlayerLyricsOpen();
    BOOL inlineQueue = SGRPlayerQueueOpen();
    BOOL blurredLyrics = inlineLyrics && (SGCanvasCurrentLyricsBackgroundMode() == SGCanvasLyricsBackgroundBlurredCanvas);
    BOOL wantVisible = sg_npPlaneOnScreen
                    && sg_npPlane.window != nil
                    && !inlineQueue
                    && (!inlineLyrics || blurredLyrics);
    [[SGCanvasManager shared] setSurfaceVisible:wantVisible role:SGCanvasSurfaceNowPlaying];
    [sg_npCanvasView syncActiveVisualState];
    if (!wantVisible && !SGRPlayerCanvasSuppressesStaticCover()) {
        SGRPlayerSetCoverHiddenForCanvas(NO);
    }
}

%hook _TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    sg_npPlaneOnScreen = YES;
    UIView *plane = ((UIViewController *)self).viewIfLoaded;
    sg_npPlane = plane;
    if (plane) {
        [UIView performWithoutAnimation:^{
            SGRPlayerCanvasView *cv = canvasViewIn(plane);
            if (cv.superview != plane) [plane addSubview:cv];
            [plane bringSubviewToFront:cv];
            cv.frame = plane.bounds;
            [cv setBaseTintColor:SGRPlayerField().fieldColor];
            [cv prepareForSeamlessReopen];
            [cv layoutIfNeeded];
        }];
    }
    SGRPlayerCanvasRefreshVisibility();
}

- (void)viewDidLayoutSubviews {
    %orig;
    UIView *plane = ((UIViewController *)self).viewIfLoaded;
    if (!plane || !plane.window || plane.bounds.size.height < 200) return;
    sg_npPlane = plane;
    sg_npPlaneOnScreen = YES;
    SGRPlayerCanvasView *cv = canvasViewIn(plane);
    if (cv.superview != plane) [plane addSubview:cv];
    else if (plane.subviews.lastObject != cv) [plane bringSubviewToFront:cv];
    if (!CGRectEqualToRect(cv.frame, plane.bounds)) cv.frame = plane.bounds;
    SGRPlayerCanvasRefreshVisibility();
}

- (void)viewWillDisappear:(BOOL)animated {
    sg_npPlaneOnScreen = NO;
    SGRPlayerCanvasRefreshVisibility();
    %orig;
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    UIView *plane = ((UIViewController *)self).viewIfLoaded;
    SGRPlayerCanvasView *cv = plane ? objc_getAssociatedObject(plane, &kCanvasBackdropKey) : nil;
    if (plane == sg_npPlane || !sg_npPlane) {
        sg_npPlaneOnScreen = NO;
    }
    if (cv) {
        [cv teardownAndDetach];
    }
    SGRPlayerCanvasRefreshVisibility();
}
%end

static id sg_canvasTransitionToken;

%ctor {
    if (!SGRedesignedUI()) return;
    %init;

    sg_canvasTransitionToken = [NSObject new];
    SGRObservePlayerTransition(sg_canvasTransitionToken, ^(__unused id owner) {
        [[SGCanvasManager shared] setPlayerTransitioning:YES];
        [sg_npCanvasView syncActiveVisualState];
    }, ^(__unused id owner) {
        [[SGCanvasManager shared] setPlayerTransitioning:NO];
        if (sg_npPlane && sg_npPlane.window) {
            sg_npPlaneOnScreen = YES;
        }
        SGRPlayerCanvasRefreshVisibility();
    });

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:SGCanvasDidUpdateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        [sg_npCanvasView syncActiveVisualState];
    }];
    [nc addObserverForName:SGCanvasSettingsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        SGRPlayerCanvasRefreshVisibility();
    }];
    [nc addObserverForName:SGRFieldColorDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (note.object == SGRPlayerField()) {
            UIColor *c = note.userInfo[@"color"];
            if ([c isKindOfClass:UIColor.class]) [sg_npCanvasView setBaseTintColor:c];
        }
    }];
    [nc addObserverForName:SGRNowPlayingArtworkDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        UIImage *img = note.userInfo[@"image"];
        NSString *uri = note.userInfo[@"trackURI"];
        if ([img isKindOfClass:UIImage.class] && [uri isKindOfClass:NSString.class] && uri.length) {
            [[SGCanvasManager shared] provideStaticCoverImage:img forTrackURI:uri];
            [sg_npCanvasView updateLuminanceFromCover:img trackURI:uri];
        }
    }];

    SGRequireClasses(@[@"_TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController"]);
}

// Redesigned Now Playing Animated Artwork / Canvas backdrop:
//   - Upper section (~top 62%): unobstructed, full-bleed sharp animated artwork/canvas.
//   - Lower controls section: vertically mirrored & stretched bottom edge of the live video
//     referencing the EXACT same single AVQueuePlayer (companion AVPlayerLayer, zero second decoder),
//     so live canvas colors flow seamlessly behind all controls with zero dark dead gap.
//   - Layered progressive native blur (thin pre-feather + thick frosted lower controls blur) with
//     multi-stop vertical alpha masks so the upper portion stays sharp while controls sit over
//     strong frosted blur with zero harsh cut line.
//   - Adaptive luminance-aware contrast scrim sampling dominant palette & cover bottom luminance so
//     bright/vivid/white canvases never wash out white titles, scrubber, audio badge, or icons.
//   - Inline Lyrics Blurred Canvas mode: smoothly blurs the live full-screen canvas behind inline
//     lyrics while keeping SGRFluidArtwork's Metal shader strictly paused (zero dual GPU/decoder load).
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <string.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Canvas/Canvas.h"
#import "Player.h"

static char kCanvasBackdropKey;
static const CGFloat kBottomBleed = 320.0;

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

@interface SGRPlayerCanvasView : UIView
@property (nonatomic, readonly) AVPlayerLayer *playerLayer;
@property (nonatomic, readonly) BOOL showingVideo;
@property (nonatomic, readonly) BOOL hasShownCurrentTrack;
- (void)setBaseTintColor:(UIColor *)color;
- (void)updateLuminanceFromCover:(UIImage *)image trackURI:(NSString *)uri;
- (void)prepareForSeamlessReopen;
- (void)refreshTitleAlignmentIfNeeded;
- (void)syncActiveVisualState;
@end

@implementation SGRPlayerCanvasView {
    UIView *_videoHost;
    AVPlayerLayer *_playerLayer;
    UIView *_mirrorHost;
    AVPlayerLayer *_mirrorPlayerLayer;
    CAGradientLayer *_topScrim;

    // Progressive dual-stage frosted blur over the lower controls region (sharp upper canvas -> heavy blur below).
    UIVisualEffectView *_lowerBlurSoft;
    CAGradientLayer *_lowerBlurSoftMask;
    UIVisualEffectView *_lowerBlurStrong;
    CAGradientLayer *_lowerBlurStrongMask;
    CAGradientLayer *_lowerGradient;

    // Full-screen blur + dark contrast scrim shown smoothly when Inline Lyrics uses Blurred Canvas mode.
    UIVisualEffectView *_lyricsFullBlur;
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

    // 4a. Gentle saturation-preserving pre-feather blur starting tightly above the song title.
    _lowerBlurSoft = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _lowerBlurSoft.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _lowerBlurSoft.userInteractionEnabled = NO;
    _lowerBlurSoft.contentView.userInteractionEnabled = NO;
    _lowerBlurSoftMask = [CAGradientLayer layer];
    _lowerBlurSoftMask.colors = @[
        (id)[UIColor colorWithWhite:0 alpha:0.00].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.28].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.78].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:1.00].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:1.00].CGColor,
    ];
    _lowerBlurSoftMask.locations = @[@0.00, @0.16, @0.38, @0.60, @1.00];
    _lowerBlurSoft.layer.mask = _lowerBlurSoftMask;
    [self addSubview:_lowerBlurSoft];

    // 4b. Secondary saturation-preserving frosted blur layer (UltraThinDark preserves vibrant
    //     canvas hues cleanly without UIBlurEffectStyleDark's heavy charcoal/muddy wash).
    _lowerBlurStrong = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _lowerBlurStrong.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _lowerBlurStrong.userInteractionEnabled = NO;
    _lowerBlurStrong.contentView.userInteractionEnabled = NO;
    _lowerBlurStrongMask = [CAGradientLayer layer];
    _lowerBlurStrongMask.colors = @[
        (id)[UIColor colorWithWhite:0 alpha:0.00].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.22].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.70].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.95].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:1.00].CGColor,
    ];
    _lowerBlurStrongMask.locations = @[@0.00, @0.14, @0.32, @0.50, @0.66];
    _lowerBlurStrong.layer.mask = _lowerBlurStrongMask;
    [self addSubview:_lowerBlurStrong];

    // 5. Adaptive luminance-aware contrast scrim over the blur so white icons & text stay ultra-crisp.
    _lowerGradient = [CAGradientLayer layer];
    [self.layer addSublayer:_lowerGradient];

    // 6. Full-screen blur + dark contrast scrim for Inline Lyrics Blurred Canvas mode.
    _lyricsFullBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterialDark]];
    _lyricsFullBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _lyricsFullBlur.userInteractionEnabled = NO;
    _lyricsFullBlur.contentView.userInteractionEnabled = NO;
    _lyricsFullBlur.alpha = 0.0;
    [self addSubview:_lyricsFullBlur];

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
    SGCanvasManager *mgr = [SGCanvasManager shared];
    [mgr unregisterCompanionLayerForRole:SGCanvasSurfaceNowPlaying];
    [mgr unregisterSurfaceForRole:SGCanvasSurfaceNowPlaying];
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

    // Gentle, luminance-adaptive translucent tint: lets vivid canvas hues glow cleanly through the
    // frosted blur on colorful tracks, adding contrast ONLY where bright white frames need it.
    CGFloat a1 = 0.02 + 0.08 * boost;  // whisper-light entry above title
    CGFloat a2 = 0.06 + 0.16 * boost;  // song title, artist, star & ... row
    CGFloat a3 = 0.10 + 0.18 * boost;  // scrubber + audio badge zone
    CGFloat a4 = 0.14 + 0.18 * boost;  // transport controls zone
    CGFloat a5 = 0.18 + 0.18 * boost;  // footer & bottom safe area (max ~0.36 on snow-white art)

    // Hue-preserving deep tint (never muddy charcoal or flat black).
    CGFloat h = 0, s = 0, b = 0, al = 1;
    UIColor *deepHue = [UIColor colorWithRed:0.05 green:0.06 blue:0.09 alpha:1.0];
    if ([tint getHue:&h saturation:&s brightness:&b alpha:&al]) {
        deepHue = [UIColor colorWithHue:h saturation:MIN(0.75, MAX(0.25, s * 0.85)) brightness:0.16 alpha:1.0];
    }

    _lowerGradient.colors = @[
        (id)[tint colorWithAlphaComponent:0.00].CGColor,
        (id)[tint colorWithAlphaComponent:a1].CGColor,
        (id)[deepHue colorWithAlphaComponent:a2].CGColor,
        (id)[deepHue colorWithAlphaComponent:a3].CGColor,
        (id)[deepHue colorWithAlphaComponent:a4].CGColor,
        (id)[deepHue colorWithAlphaComponent:a5].CGColor,
    ];
    if (!_lowerGradient.locations.count) {
        _lowerGradient.locations = @[@0.00, @0.14, @0.28, @0.45, @0.64, @1.00];
    }

    CGFloat topBoost = MIN(1.0, MAX(0.0, (topLuma - 0.20) / 0.55));
    _topScrim.colors = @[
        (id)[UIColor colorWithWhite:0 alpha:0.30 + 0.22 * topBoost].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.10 + 0.12 * topBoost].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.00].CGColor,
    ];
    _topScrim.locations = @[@0.0, @0.46, @1.0];

    CGFloat lyricsAlpha = 0.42 + 0.18 * boost;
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

    // Pull the sharp Canvas video lower down so it fills the entire upper-to-middle area cleanly
    // right down to the song title / star / ... row, and start the progressive blur & contrast
    // scrim tightly ~16-24pt above the song title (zero empty blurry dark gap above the controls).
    CGFloat liveTitleY = SGRPlayerInfoRowTopYIn(self);
    CGFloat titleTopY = (liveTitleY > 100.0) ? round(liveTitleY) : round(screenH * 0.64);
    _lastTitleTopY = titleTopY;

    CGFloat videoH = round(MIN(screenH * 0.74, titleTopY + 26.0));
    CGFloat totalH = MAX(b.size.height, screenH) + kBottomBleed;
    CGFloat mirrorH = MAX(1.0, totalH - videoH);

    CGFloat softBlurTop = round(MAX(screenH * 0.44, titleTopY - 24.0));
    CGFloat strongBlurTop = round(MAX(screenH * 0.46, titleTopY - 16.0));
    CGFloat gradTop = round(MAX(screenH * 0.45, titleTopY - 20.0));

    CGFloat softH = MAX(1.0, totalH - softBlurTop);
    CGFloat strongH = MAX(1.0, totalH - strongBlurTop);
    CGFloat gradH = MAX(1.0, totalH - gradTop);

    _videoHost.frame = CGRectMake(0, 0, w, videoH);
    _mirrorHost.frame = CGRectMake(0, videoH, w, mirrorH);
    _lowerBlurSoft.frame = CGRectMake(0, softBlurTop, w, softH);
    _lowerBlurStrong.frame = CGRectMake(0, strongBlurTop, w, strongH);
    _lyricsFullBlur.frame = CGRectMake(0, 0, w, totalH);
    _lyricsFullScrim.frame = CGRectMake(0, 0, w, totalH);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _playerLayer.frame = _videoHost.bounds;

    // Full-bleed mirrored & zoomed lower video extension: fill the ENTIRE lower controls zone
    // with the vibrant mid-lower body of the live Canvas (both 1:1 Apple Music art and 9:16 Spotify
    // Canvas), pulling slightly into the colorful body so dark bottom vignettes never stretch into
    // a pure-black slab underneath the blur.
    CGFloat extH = MAX(videoH, mirrorH);
    _mirrorPlayerLayer.bounds = CGRectMake(0, 0, w, extH);
    _mirrorPlayerLayer.transform = CATransform3DMakeScale(1.16, -1.16, 1.0);
    _mirrorPlayerLayer.position = CGPointMake(w * 0.5, mirrorH * 0.5);

    _topScrim.frame = CGRectMake(0, 0, w, round(screenH * 0.14));
    _lowerBlurSoftMask.frame = _lowerBlurSoft.bounds;
    _lowerBlurStrongMask.frame = _lowerBlurStrong.bounds;
    _lowerGradient.frame = CGRectMake(0, gradTop, w, gradH);

    CGFloat (^normPt)(CGFloat, CGFloat, CGFloat) = ^CGFloat(CGFloat targetY, CGFloat topY, CGFloat layerH) {
        return MIN(1.0, MAX(0.0, (targetY - topY) / layerH));
    };
    _lowerBlurSoftMask.locations = @[
        @0.00,
        @(normPt(titleTopY - 6.0, softBlurTop, softH)),
        @(normPt(titleTopY + 14.0, softBlurTop, softH)),
        @(normPt(titleTopY + 32.0, softBlurTop, softH)),
        @1.00,
    ];
    _lowerBlurStrongMask.locations = @[
        @0.00,
        @(normPt(titleTopY + 0.0, strongBlurTop, strongH)),
        @(normPt(titleTopY + 22.0, strongBlurTop, strongH)),
        @(normPt(titleTopY + 42.0, strongBlurTop, strongH)),
        @(normPt(titleTopY + 58.0, strongBlurTop, strongH)),
    ];
    _lowerGradient.locations = @[
        @0.00,
        @(normPt(titleTopY + 4.0, gradTop, gradH)),
        @(normPt(titleTopY + 32.0, gradTop, gradH)),
        @(normPt(titleTopY + 84.0, gradTop, gradH)),
        @(normPt(titleTopY + 150.0, gradTop, gradH)),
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

    // Attach the shared AVPlayerLayer and hide the static cover BEFORE the first rendered frame
    // so reopening Now Playing transitions straight into Canvas with zero static-cover flash.
    [mgr prepareNowPlayingSurfaceForPresentation];
    SGRPlayerSetCoverHiddenForCanvasImmediate(YES);

    _showingVideo = YES;
    self.hidden = NO;
    self.alpha = 1.0;

    // Safety fallback: if AVPlayerLayer hasn't signaled readyForDisplay within 1.5s, restore static cover.
    NSUInteger gen = ++_reopenFallbackGen;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SGRPlayerCanvasView *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_reopenFallbackGen != gen) return;
        if (![[SGCanvasManager shared] isRoleActiveAndReady:SGCanvasSurfaceNowPlaying]) {
            strongSelf->_showingVideo = NO;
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
    if (wantBlurredLyricsOverlay != _showingBlurredLyrics) {
        _showingBlurredLyrics = wantBlurredLyricsOverlay;
        void (^applyBlur)(void) = ^{
            self->_lyricsFullBlur.alpha = wantBlurredLyricsOverlay ? 1.0 : 0.0;
            self->_lyricsFullScrim.alpha = wantBlurredLyricsOverlay ? 1.0 : 0.0;
        };
        if (self.window && !SGRReduceMotion()) {
            [UIView animateWithDuration:0.34 delay:0
                                options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                             animations:applyBlur completion:nil];
        } else {
            applyBlur();
        }
    }

    if (effectiveReady == _showingVideo) return;
    _showingVideo = effectiveReady;
    if (effectiveReady) self.hidden = NO;

    void (^apply)(void) = ^{
        self.alpha = effectiveReady ? 1.0 : 0.0;
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        (void)finished;
        if (!self->_showingVideo) self.hidden = YES;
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

static __weak UIView *sg_npPlane;
static __weak SGRPlayerCanvasView *sg_npCanvasView;
static BOOL sg_npPlaneOnScreen;

static SGRPlayerCanvasView *canvasViewIn(UIView *plane) {
    if (!plane) return nil;
    SGRPlayerCanvasView *view = objc_getAssociatedObject(plane, &kCanvasBackdropKey);
    if (!view) {
        view = [[SGRPlayerCanvasView alloc] initWithFrame:plane.bounds];
        objc_setAssociatedObject(plane, &kCanvasBackdropKey, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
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
        SGRPlayerCanvasView *cv = canvasViewIn(plane);
        if (cv.superview != plane) [plane addSubview:cv];
        [plane bringSubviewToFront:cv];
        cv.frame = plane.bounds;
        [cv setBaseTintColor:SGRPlayerField().fieldColor];
        [cv prepareForSeamlessReopen];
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
    sg_npPlaneOnScreen = NO;
    SGRPlayerCanvasRefreshVisibility();
    if (sg_npCanvasView && !sg_npCanvasView.showingVideo) {
        sg_npCanvasView.hidden = YES;
    }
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

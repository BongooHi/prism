// The redesign's full screen lyrics page, on glass over the redesigned player, which shows through it:
// supports both Moving Background (SGRFluidArtworkView Metal shader) and Blurred Canvas (active
// single shared AVQueuePlayer with full-screen frosted blur + dark contrast scrim, automatically
// pausing SGRFluidArtworkView so GPU shader and video decoder never run simultaneously).
#import <AVFoundation/AVFoundation.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Canvas/Canvas.h"

static char kPageGlassKey, kPageFluidKey, kPageCanvasKey;
static NSHashTable<SGRFluidArtworkView *> *sg_lyricsFluids;
static NSHashTable<UIView *> *sg_lyricsPages;

@interface SGRLyricsCanvasBackdropView : UIView
- (void)syncVisibilityAnimated:(BOOL)animated;
@property (nonatomic, readonly) BOOL showingCanvas;
@end

@implementation SGRLyricsCanvasBackdropView {
    AVPlayerLayer *_playerLayer;
    UIVisualEffectView *_blurView;
    UIView *_scrimView;
    BOOL _showingCanvas;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.clipsToBounds = YES;
    self.alpha = 0.0;
    self.layer.zPosition = -1.5;

    _playerLayer = [AVPlayerLayer layer];
    _playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [self.layer addSublayer:_playerLayer];

    _blurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterialDark]];
    _blurView.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _blurView.userInteractionEnabled = NO;
    _blurView.contentView.userInteractionEnabled = NO;
    [self addSubview:_blurView];

    _scrimView = [[UIView alloc] initWithFrame:CGRectZero];
    _scrimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.50];
    _scrimView.userInteractionEnabled = NO;
    [self addSubview:_scrimView];

    [[SGCanvasManager shared] registerSurface:_playerLayer role:SGCanvasSurfaceFullscreenLyrics];
    return self;
}

- (void)dealloc {
    [[SGCanvasManager shared] unregisterSurfaceForRole:SGCanvasSurfaceFullscreenLyrics];
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return NO;
}

- (BOOL)showingCanvas {
    return _showingCanvas;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!CGRectEqualToRect(_playerLayer.frame, b)) _playerLayer.frame = b;
    [CATransaction commit];
    if (!CGRectEqualToRect(_blurView.frame, b)) _blurView.frame = b;
    if (!CGRectEqualToRect(_scrimView.frame, b)) _scrimView.frame = b;
}

- (void)syncVisibilityAnimated:(BOOL)animated {
    BOOL want = (self.window != nil && !self.hidden)
             && (SGCanvasCurrentLyricsBackgroundMode() == SGCanvasLyricsBackgroundBlurredCanvas)
             && [[SGCanvasManager shared] isRoleActiveAndReady:SGCanvasSurfaceFullscreenLyrics];
    if (want == _showingCanvas) return;
    _showingCanvas = want;
    void (^apply)(void) = ^{
        self.alpha = want ? 1.0 : 0.0;
    };
    if (animated && self.window && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.32 delay:0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

@end

static void syncLyricsPageBackdrops(UIView *page, BOOL animated) {
    if (!page) return;
    SGRLyricsCanvasBackdropView *canvas = objc_getAssociatedObject(page, &kPageCanvasKey);
    SGRFluidArtworkView *fluid = objc_getAssociatedObject(page, &kPageFluidKey);

    BOOL pageVisible = (page.window != nil && !page.hidden);
    BOOL wantsCanvas = pageVisible
                    && SGCanvasEnabled()
                    && (SGCanvasCurrentLyricsBackgroundMode() == SGCanvasLyricsBackgroundBlurredCanvas);
    [[SGCanvasManager shared] setSurfaceVisible:wantsCanvas role:SGCanvasSurfaceFullscreenLyrics];
    [canvas syncVisibilityAnimated:animated];

    BOOL canvasActive = canvas && canvas.showingCanvas;
    if (canvasActive) {
        if (fluid) {
            fluid.hidden = YES;
            [fluid releaseDrawableResources];
        }
    } else if (fluid) {
        BOOL motionOn = SGEnabled(SGRKeyPlayerMotion) && [SGRFluidArtworkView isSupported];
        fluid.hidden = !motionOn;
        if (motionOn) {
            [fluid setLyricsReadabilityActive:YES animated:(animated && fluid.superview != nil)];
            fluid.motionHeld = SGPlayerState().isPaused;
        } else {
            [fluid releaseDrawableResources];
        }
    }
}

@interface SGRLyricsFluidWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRLyricsFluidWatcher
- (void)playerStateDidChange:(SPTPlayerState *)state {
    for (SGRFluidArtworkView *fluid in sg_lyricsFluids.allObjects) {
        fluid.motionHeld = state.isPaused;
    }
}
@end

static SGRLyricsFluidWatcher *sg_lyricsWatcher;

// Up to the presentation: the template views in between paint themselves opaque once, at setup.
// Only the chain is cleared, not the subtree -- nothing else on the page is painted.
static UIView *clearAncestors(UIView *view) {
    UIView *top = view;
    for (UIView *v = view; v && ![v isKindOfClass:UIWindow.class]
            && ![NSStringFromClass(v.class) hasPrefix:@"UITransition"]; v = v.superview) {
        v.layer.backgroundColor = NULL;
        top = v;
    }
    return top;
}

%hook _TtC32Lyrics_FullscreenElementPageImpl14FullscreenView
- (void)didMoveToWindow {
    %orig;
    UIView *page = (UIView *)self;
    BOOL visible = (page.window != nil && !page.hidden);
    [[SGCanvasManager shared] setFullscreenLyricsOccluding:visible];
    syncLyricsPageBackdrops(page, NO);
}

- (void)setHidden:(BOOL)hidden {
    %orig;
    UIView *page = (UIView *)self;
    BOOL visible = (page.window != nil && !hidden);
    [[SGCanvasManager shared] setFullscreenLyricsOccluding:visible];
    syncLyricsPageBackdrops(page, NO);
}

// A colour kept here is re-applied whenever UIKit feels like it, so it is refused outright.
- (void)setBackgroundColor:(UIColor *)color {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"lyrics page paints itself %@ through UIView", color); });
    %orig(nil);
}

- (void)layoutSubviews {
    %orig;
    UIView *page = (UIView *)self;
    if (page.bounds.size.height < 200) return;

    [sg_lyricsPages addObject:page];
    page.layer.backgroundColor = NULL;
    sgr_lyricsPageRoot = clearAncestors(page);

    UIVisualEffectView *glass = SGGlassFor(page, &kPageGlassKey);
    // Dark whatever the system is set to: the page is presented outside the navigation stacks Spotify
    // makes dark, and would be light glass under white lyrics on a phone in light mode.
    if (glass.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    if (!CGRectEqualToRect(glass.frame, page.bounds)) glass.frame = page.bounds;
    glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // Full bleed, so the shape is spelled out: a fresh pane does not promise square corners.
    SGShapeGlass(glass, 0, NO);

    SGRLyricsCanvasBackdropView *canvas = objc_getAssociatedObject(page, &kPageCanvasKey);
    if (!canvas) {
        canvas = [[SGRLyricsCanvasBackdropView alloc] initWithFrame:page.bounds];
        canvas.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(page, &kPageCanvasKey, canvas, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!CGRectEqualToRect(canvas.frame, page.bounds)) canvas.frame = page.bounds;
    if (canvas.superview != page) [page insertSubview:canvas atIndex:0];

    SGRFluidArtworkView *fluid = objc_getAssociatedObject(page, &kPageFluidKey);
    if (SGEnabled(SGRKeyPlayerMotion) && [SGRFluidArtworkView isSupported]) {
        if (!fluid) {
            fluid = [[SGRFluidArtworkView alloc] initWithFrame:page.bounds];
            fluid.tracksNowPlayingArtwork = YES;
            fluid.isFullscreenOverlay = YES;
            fluid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            fluid.layer.zPosition = -2;
            objc_setAssociatedObject(page, &kPageFluidKey, fluid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!CGRectEqualToRect(fluid.frame, page.bounds)) fluid.frame = page.bounds;
        if (fluid.superview != page) [page insertSubview:fluid atIndex:0];
        [sg_lyricsFluids addObject:fluid];
    } else if (fluid) {
        fluid.hidden = YES;
        [fluid releaseDrawableResources];
    }

    syncLyricsPageBackdrops(page, NO);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    sg_lyricsFluids = [NSHashTable weakObjectsHashTable];
    sg_lyricsPages = [NSHashTable weakObjectsHashTable];
    %init;
    sg_lyricsWatcher = [SGRLyricsFluidWatcher new];
    SGAddPlayerStateObserver(sg_lyricsWatcher);
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:SGRFluidArtworkSettingsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        for (UIView *page in sg_lyricsPages.allObjects) syncLyricsPageBackdrops(page, YES);
    }];
    [nc addObserverForName:SGCanvasDidUpdateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        for (UIView *page in sg_lyricsPages.allObjects) syncLyricsPageBackdrops(page, YES);
    }];
    [nc addObserverForName:SGCanvasSettingsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        for (UIView *page in sg_lyricsPages.allObjects) syncLyricsPageBackdrops(page, YES);
    }];
    SGRequireClasses(@[@"_TtC32Lyrics_FullscreenElementPageImpl14FullscreenView"]);
}

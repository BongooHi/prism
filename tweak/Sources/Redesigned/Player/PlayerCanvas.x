// Redesigned Now Playing Animated Artwork / Canvas backdrop:
//   - Upper section (~top 62%): unobstructed, full-bleed animated artwork/canvas.
//   - Lower controls section: smooth progressive gradient + native frosted blur (masked with a
//     multi-stop vertical alpha gradient) so title, scrubber, playback buttons, and footer remain
//     crisp and readable with zero harsh cut line.
//   - Shares the single process-wide AVQueuePlayer from Shared/Canvas/Canvas.h and automatically
//     pauses SGRFluidArtwork's Metal shader while full-bleed video is actively rendering.
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Canvas/Canvas.h"
#import "Player.h"

static char kCanvasBackdropKey;
static const CGFloat kBottomBleed = 320.0;

static UIColor *deepControlBackdropTint(UIColor *raw) {
    if (!raw) return [UIColor colorWithRed:0.05 green:0.06 blue:0.08 alpha:1.0];
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([raw getHue:&h saturation:&s brightness:&b alpha:&a]) {
        return [UIColor colorWithHue:h saturation:MIN(0.65, s * 0.85) brightness:MIN(0.16, MAX(0.05, b * 0.42)) alpha:1.0];
    }
    return [UIColor colorWithRed:0.05 green:0.06 blue:0.08 alpha:1.0];
}

@interface SGRPlayerCanvasView : UIView
@property (nonatomic, readonly) AVPlayerLayer *playerLayer;
- (void)setBaseTintColor:(UIColor *)color;
- (void)syncActiveVisualState;
@end

@implementation SGRPlayerCanvasView {
    UIView *_videoHost;
    AVPlayerLayer *_playerLayer;
    CAGradientLayer *_topScrim;
    UIVisualEffectView *_lowerBlur;
    CAGradientLayer *_lowerBlurMask;
    CAGradientLayer *_lowerGradient;
    UIColor *_tintColor;
    BOOL _showingVideo;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.clipsToBounds = NO;
    self.alpha = 0.0;
    self.layer.zPosition = 2.0;

    _tintColor = deepControlBackdropTint(nil);

    // Upper full-bleed video plane (extends into the progressive blur zone so the blur samples real canvas colors).
    _videoHost = [[UIView alloc] initWithFrame:CGRectZero];
    _videoHost.clipsToBounds = YES;
    _videoHost.userInteractionEnabled = NO;
    [self addSubview:_videoHost];

    _playerLayer = [AVPlayerLayer layer];
    _playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [_videoHost.layer addSublayer:_playerLayer];

    // Whisper-subtle top scrim so status bar & pull-down grabber remain legible over bright frames.
    _topScrim = [CAGradientLayer layer];
    _topScrim.colors = @[
        (id)[UIColor colorWithWhite:0 alpha:0.34].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.12].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.00].CGColor,
    ];
    _topScrim.locations = @[@0.0, @0.45, @1.0];
    [self.layer addSublayer:_topScrim];

    // Native frosted blur seated under lower controls with a smooth vertical fade-in mask (no hard seam).
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    _lowerBlur = [[UIVisualEffectView alloc] initWithEffect:blur];
    _lowerBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _lowerBlur.userInteractionEnabled = NO;
    _lowerBlurMask = [CAGradientLayer layer];
    _lowerBlurMask.colors = @[
        (id)[UIColor colorWithWhite:0 alpha:0.00].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.12].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.50].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.90].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:1.00].CGColor,
    ];
    _lowerBlurMask.locations = @[@0.0, @0.16, @0.38, @0.62, @0.84];
    _lowerBlur.layer.mask = _lowerBlurMask;
    [self addSubview:_lowerBlur];

    // Progressive color-matched scrim over the blur so controls stay ultra-crisp against any canvas brightness.
    _lowerGradient = [CAGradientLayer layer];
    [self applyGradientColors];
    [self.layer addSublayer:_lowerGradient];

    [[SGCanvasManager shared] registerSurface:_playerLayer role:SGCanvasSurfaceNowPlaying];
    return self;
}

- (void)dealloc {
    [[SGCanvasManager shared] unregisterSurfaceForRole:SGCanvasSurfaceNowPlaying];
}

- (AVPlayerLayer *)playerLayer {
    return _playerLayer;
}

- (void)applyGradientColors {
    UIColor *c = _tintColor ?: deepControlBackdropTint(nil);
    _lowerGradient.colors = @[
        (id)[c colorWithAlphaComponent:0.00].CGColor,
        (id)[c colorWithAlphaComponent:0.18].CGColor,
        (id)[c colorWithAlphaComponent:0.56].CGColor,
        (id)[c colorWithAlphaComponent:0.84].CGColor,
        (id)[c colorWithAlphaComponent:0.95].CGColor,
        (id)[c colorWithAlphaComponent:0.98].CGColor,
    ];
    _lowerGradient.locations = @[@0.00, @0.16, @0.36, @0.56, @0.76, @1.00];
}

- (void)setBaseTintColor:(UIColor *)color {
    UIColor *deep = deepControlBackdropTint(color);
    if (_tintColor && CGColorEqualToColor(_tintColor.CGColor, deep.CGColor)) return;
    _tintColor = deep;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self applyGradientColors];
    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat w = b.size.width;
    CGFloat screenH = self.window ? self.window.bounds.size.height : b.size.height;
    if (w < 100 || screenH < 200) return;

    // Video spans full width across upper ~76% so the progressive blur zone samples real canvas edges
    // seamlessly, while upper ~56% stays completely unobstructed pure canvas.
    CGFloat videoH = round(screenH * 0.76);
    CGFloat blurTop = round(screenH * 0.44);
    CGFloat gradTop = round(screenH * 0.40);
    CGFloat totalH = MAX(b.size.height, screenH) + kBottomBleed;

    _videoHost.frame = CGRectMake(0, 0, w, videoH);
    _lowerBlur.frame = CGRectMake(0, blurTop, w, totalH - blurTop);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _playerLayer.frame = _videoHost.bounds;
    _topScrim.frame = CGRectMake(0, 0, w, round(screenH * 0.13));
    _lowerBlurMask.frame = _lowerBlur.bounds;
    _lowerGradient.frame = CGRectMake(0, gradTop, w, totalH - gradTop);
    [CATransaction commit];
}

- (void)syncActiveVisualState {
    SGCanvasManager *mgr = [SGCanvasManager shared];
    BOOL ready = [mgr isRoleActiveAndReady:SGCanvasSurfaceNowPlaying]
              && !SGRPlayerLyricsOpen()
              && !SGRPlayerQueueOpen()
              && self.window != nil;

    if (mgr.currentAsset.bgColor) {
        [self setBaseTintColor:mgr.currentAsset.bgColor];
    } else if (SGRPlayerField().fieldColor) {
        [self setBaseTintColor:SGRPlayerField().fieldColor];
    }

    if (ready == _showingVideo) return;
    _showingVideo = ready;

    SGRPlayerSetCoverHiddenForCanvas(ready);

    void (^apply)(void) = ^{
        self.alpha = ready ? 1.0 : 0.0;
    };
    if (self.window && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.36 delay:0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:apply completion:nil];
    } else {
        apply();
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

void SGRPlayerCanvasRefreshVisibility(void) {
    BOOL wantVisible = sg_npPlaneOnScreen
                    && sg_npPlane.window != nil
                    && !SGRPlayerLyricsOpen()
                    && !SGRPlayerQueueOpen();
    [[SGCanvasManager shared] setSurfaceVisible:wantVisible role:SGCanvasSurfaceNowPlaying];
    [sg_npCanvasView syncActiveVisualState];
    if (!wantVisible) {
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
        }
    }];

    SGRequireClasses(@[@"_TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController"]);
}

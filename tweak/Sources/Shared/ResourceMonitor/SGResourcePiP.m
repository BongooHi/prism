// Shrinkable Floating Resource Monitor PiP Overlay:
//   - Compact mini PiP pill (CPU %, RAM MB, FPS, thermal dot) <-> Expanded subsystem + thread card.
//   - Draggable with velocity-projected spring snapping to the 4 screen corners.
//   - Tap to expand/collapse; long-press or close button hides the PiP cleanly.
//   - Zero window/view allocation while Resource Monitor or PiP is OFF.
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Shared/Haptics/Haptics.h"
#import "ResourceMonitor.h"
#import "SGResourceSampler.h"
#import "SGResourcePiP.h"

static const CGSize kPillSize = {234.0, 32.0};
static const CGSize kCardSize = {284.0, 290.0};
static const CGFloat kEdgeMargin = 10.0;

static NSString *pipTruncateSafe(NSString *raw, NSUInteger maxChars) {
    if (!raw.length || maxChars == 0) return @"";
    if (raw.length <= maxChars) return raw;
    if (maxChars <= 1) return @"…";
    NSRange seq = [raw rangeOfComposedCharacterSequenceAtIndex:maxChars - 1];
    NSUInteger cut = seq.location > 0 ? seq.location : (maxChars - 1);
    return [[raw substringToIndex:cut] stringByAppendingString:@"…"];
}

static NSString *pipFormatCacheBytes(unsigned long long bytes) {
    if (bytes == 0) return @"0 KB";
    if (bytes < 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%llu KB", MAX(1ULL, bytes / 1024ULL)];
    }
    return [NSString stringWithFormat:@"%.1f MB", (double)bytes / (1024.0 * 1024.0)];
}

static UIColor *thermalBadgeColor(NSProcessInfoThermalState state) {
    switch (state) {
        case NSProcessInfoThermalStateNominal:  return [UIColor colorWithRed:0.20 green:0.84 blue:0.44 alpha:1.0];
        case NSProcessInfoThermalStateFair:     return [UIColor colorWithRed:0.98 green:0.80 blue:0.20 alpha:1.0];
        case NSProcessInfoThermalStateSerious:  return [UIColor colorWithRed:1.00 green:0.56 blue:0.18 alpha:1.0];
        case NSProcessInfoThermalStateCritical: return [UIColor colorWithRed:1.00 green:0.27 blue:0.27 alpha:1.0];
    }
    return [UIColor colorWithRed:0.20 green:0.84 blue:0.44 alpha:1.0];
}

// Passthrough overlay window so Spotify remains 100% interactive everywhere outside the PiP pill/card.
@interface SGResourcePiPWindow : UIWindow
@property (nonatomic, weak) UIView *interactiveCard;
@end

@implementation SGResourcePiPWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *card = self.interactiveCard;
    if (!card || card.hidden || card.alpha < 0.01) return nil;
    CGPoint pt = [card convertPoint:point fromView:self];
    if (![card pointInside:pt withEvent:event]) return nil;
    return [card hitTest:pt withEvent:event];
}
@end

@interface SGResourcePiPRootVC : UIViewController
@end

@implementation SGResourcePiPRootVC
- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}
@end

@implementation SGResourcePiPController {
    SGResourcePiPWindow *_window;
    UIView *_container;
    UIVisualEffectView *_backdrop;

    // Compact Mini PiP Pill views
    UIView *_pillView;
    UIView *_pillDot;
    UILabel *_pillLabel;

    // Expanded Breakdown Card views
    UIView *_cardView;
    UIView *_cardDot;
    UILabel *_cardTitle;
    UILabel *_cardThermalPill;
    UIButton *_collapseButton;
    UIButton *_closeButton;
    UILabel *_metricsLabel;
    UILabel *_subsystemsLabel;
    UILabel *_threadsLabel;

    BOOL _visible;
    BOOL _expanded;
    NSInteger _corner; // 0=TL, 1=TR, 2=BL, 3=BR
    CGPoint _dragStartCenter;
}

+ (instancetype)shared {
    static SGResourcePiPController *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SGResourcePiPController new]; });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _expanded = SGFlag(SGKeyResourceMonitorPiPExpanded, NO);
    _corner = SGInt(SGKeyResourceMonitorPiPCorner, 1);
    if (_corner < 0 || _corner > 3) _corner = 1;
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleSnapshot:)
                                               name:SGResourceSnapshotDidUpdateNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleStateChanged)
                                               name:SGResourceMonitorStateDidChangeNotification
                                             object:nil];
    return self;
}

- (void)handleStateChanged {
    if (_visible && _container) {
        [self renderSnapshot:[SGResourceSampler shared].latestSnapshot];
    }
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self teardownWindow];
}

- (BOOL)isVisible { return _visible; }
- (BOOL)isExpanded { return _expanded; }

- (UIWindowScene *)activeWindowScene {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) return (UIWindowScene *)scene;
    }
    return nil;
}

- (void)syncVisibility {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self syncVisibility]; });
        return;
    }
    BOOL want = SGResourceMonitorEnabled() && SGResourceMonitorPiPEnabled();
    if (want) {
        [self showWindowIfNeeded];
    } else {
        [self teardownWindow];
    }
}

- (void)showWindowIfNeeded {
    if (_visible && _window) {
        _window.hidden = NO;
        [[SGResourceSampler shared] setPiPExpanded:_expanded];
        [[SGResourceSampler shared] setPiPVisible:YES];
        return;
    }
    UIWindowScene *scene = [self activeWindowScene];
    if (!scene) {
        // Retry once after scene activates during cold launch.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (SGResourceMonitorEnabled() && SGResourceMonitorPiPEnabled() && !self->_visible) {
                [self showWindowIfNeeded];
            }
        });
        return;
    }

    _window = [[SGResourcePiPWindow alloc] initWithWindowScene:scene];
    _window.frame = scene.coordinateSpace.bounds;
    _window.windowLevel = UIWindowLevelStatusBar + 50.0;
    _window.backgroundColor = UIColor.clearColor;
    _window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    SGResourcePiPRootVC *root = [SGResourcePiPRootVC new];
    root.view.backgroundColor = UIColor.clearColor;
    root.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _window.rootViewController = root;

    _container = [[UIView alloc] initWithFrame:CGRectZero];
    _container.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _container.backgroundColor = UIColor.clearColor;
    _container.layer.shadowColor = UIColor.blackColor.CGColor;
    _container.layer.shadowOpacity = 0.45f;
    _container.layer.shadowRadius = 14.0f;
    _container.layer.shadowOffset = CGSizeMake(0, 6);
    [root.view addSubview:_container];
    _window.interactiveCard = _container;

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    _backdrop = [[UIVisualEffectView alloc] initWithEffect:blur];
    _backdrop.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _backdrop.clipsToBounds = YES;
    _backdrop.layer.cornerCurve = kCACornerCurveContinuous;
    _backdrop.layer.borderWidth = 0.75;
    _backdrop.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    _backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_container addSubview:_backdrop];

    // Dark tint veil inside backdrop for crisp legibility over bright album art or light pages.
    UIView *veil = [[UIView alloc] initWithFrame:_backdrop.contentView.bounds];
    veil.backgroundColor = [UIColor colorWithWhite:0.04 alpha:0.52];
    veil.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    veil.userInteractionEnabled = NO;
    [_backdrop.contentView addSubview:veil];

    [self buildPillViewsIn:_backdrop.contentView];
    [self buildCardViewsIn:_backdrop.contentView];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
    tap.cancelsTouchesInView = NO;
    [_container addGestureRecognizer:tap];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [_container addGestureRecognizer:pan];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    lp.minimumPressDuration = 0.65;
    [_container addGestureRecognizer:lp];

    _visible = YES;
    _window.hidden = NO;
    [self applyLayoutForExpanded:_expanded corner:_corner animated:NO];
    [self renderSnapshot:[SGResourceSampler shared].latestSnapshot];
    [[SGResourceSampler shared] setPiPExpanded:_expanded];
    [[SGResourceSampler shared] setPiPVisible:YES];
}

- (void)buildPillViewsIn:(UIView *)host {
    _pillView = [[UIView alloc] initWithFrame:CGRectZero];
    _pillView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _pillView.userInteractionEnabled = NO;
    [host addSubview:_pillView];

    _pillDot = [[UIView alloc] initWithFrame:CGRectMake(11, 12, 8, 8)];
    _pillDot.layer.cornerRadius = 4.0;
    _pillDot.backgroundColor = thermalBadgeColor(NSProcessInfoThermalStateNominal);
    [_pillView addSubview:_pillDot];

    _pillLabel = [[UILabel alloc] initWithFrame:CGRectMake(24, 0, kPillSize.width - 32, kPillSize.height)];
    _pillLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
    _pillLabel.textColor = UIColor.whiteColor;
    _pillLabel.adjustsFontSizeToFitWidth = YES;
    _pillLabel.minimumScaleFactor = 0.80;
    _pillLabel.text = @"CPU --% · --M";
    [_pillView addSubview:_pillLabel];
}

- (void)buildCardViewsIn:(UIView *)host {
    _cardView = [[UIView alloc] initWithFrame:CGRectZero];
    _cardView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [host addSubview:_cardView];

    _cardDot = [[UIView alloc] initWithFrame:CGRectMake(12, 13, 8, 8)];
    _cardDot.layer.cornerRadius = 4.0;
    _cardDot.backgroundColor = thermalBadgeColor(NSProcessInfoThermalStateNominal);
    [_cardView addSubview:_cardDot];

    _cardTitle = [[UILabel alloc] initWithFrame:CGRectMake(25, 8, 92, 18)];
    _cardTitle.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
    _cardTitle.textColor = UIColor.whiteColor;
    _cardTitle.text = @"Prism Monitor";
    [_cardView addSubview:_cardTitle];

    _cardThermalPill = [[UILabel alloc] initWithFrame:CGRectMake(120, 9, 102, 16)];
    _cardThermalPill.font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightBold];
    _cardThermalPill.textColor = UIColor.blackColor;
    _cardThermalPill.backgroundColor = thermalBadgeColor(NSProcessInfoThermalStateNominal);
    _cardThermalPill.textAlignment = NSTextAlignmentCenter;
    _cardThermalPill.adjustsFontSizeToFitWidth = YES;
    _cardThermalPill.minimumScaleFactor = 0.75;
    _cardThermalPill.layer.cornerRadius = 8.0;
    _cardThermalPill.clipsToBounds = YES;
    _cardThermalPill.text = @"NOMINAL";
    [_cardView addSubview:_cardThermalPill];

    UIImageSymbolConfiguration *btnCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightBold];
    _collapseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _collapseButton.frame = CGRectMake(kCardSize.width - 54, 4, 24, 26);
    _collapseButton.tintColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    [_collapseButton setImage:[UIImage systemImageNamed:@"arrow.down.right.and.arrow.up.left" withConfiguration:btnCfg] forState:UIControlStateNormal];
    [_collapseButton addTarget:self action:@selector(tapCollapse) forControlEvents:UIControlEventTouchUpInside];
    [_cardView addSubview:_collapseButton];

    _closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _closeButton.frame = CGRectMake(kCardSize.width - 28, 4, 24, 26);
    _closeButton.tintColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    [_closeButton setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:btnCfg] forState:UIControlStateNormal];
    [_closeButton addTarget:self action:@selector(tapClose) forControlEvents:UIControlEventTouchUpInside];
    [_cardView addSubview:_closeButton];

    UIView *div1 = [[UIView alloc] initWithFrame:CGRectMake(10, 32, kCardSize.width - 20, 0.5)];
    div1.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    [_cardView addSubview:div1];

    _metricsLabel = [[UILabel alloc] initWithFrame:CGRectMake(11, 36, kCardSize.width - 22, 32)];
    _metricsLabel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    _metricsLabel.textColor = UIColor.whiteColor;
    _metricsLabel.numberOfLines = 2;
    _metricsLabel.text = @"CPU --%  ·  RAM -- MB\nFPS --  ·  Cache -- MB";
    [_cardView addSubview:_metricsLabel];

    UIView *div2 = [[UIView alloc] initWithFrame:CGRectMake(10, 72, kCardSize.width - 20, 0.5)];
    div2.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    [_cardView addSubview:div2];

    _subsystemsLabel = [[UILabel alloc] initWithFrame:CGRectMake(11, 76, kCardSize.width - 22, 92)];
    _subsystemsLabel.font = [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightRegular];
    _subsystemsLabel.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    _subsystemsLabel.numberOfLines = 6;
    _subsystemsLabel.text = @"Sampling subsystems...";
    [_cardView addSubview:_subsystemsLabel];

    UIView *div3 = [[UIView alloc] initWithFrame:CGRectMake(10, 171, kCardSize.width - 20, 0.5)];
    div3.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    [_cardView addSubview:div3];

    _threadsLabel = [[UILabel alloc] initWithFrame:CGRectMake(11, 175, kCardSize.width - 22, 102)];
    _threadsLabel.font = [UIFont monospacedSystemFontOfSize:9.6 weight:UIFontWeightRegular];
    _threadsLabel.textColor = [UIColor colorWithWhite:0.80 alpha:1.0];
    _threadsLabel.numberOfLines = 7;
    _threadsLabel.text = @"Top consumers...";
    [_cardView addSubview:_threadsLabel];
}

- (void)teardownWindow {
    if (!_visible && !_window) return;
    _visible = NO;
    [[SGResourceSampler shared] setPiPVisible:NO];
    _window.hidden = YES;
    _window.rootViewController = nil;
    _window.windowScene = nil;
    _window = nil;
    _container = nil;
    _backdrop = nil;
    _pillView = nil;
    _cardView = nil;
}

- (CGRect)targetFrameForExpanded:(BOOL)expanded corner:(NSInteger)corner {
    CGRect bounds = _window ? _window.bounds : UIScreen.mainScreen.bounds;
    UIEdgeInsets safe = _window ? _window.safeAreaInsets : UIEdgeInsetsMake(54, 0, 34, 0);
    if (safe.top < 20) safe.top = 50;
    if (safe.bottom < 16) safe.bottom = 34;

    CGSize sz = expanded ? kCardSize : kPillSize;
    CGFloat minX = safe.left + kEdgeMargin;
    CGFloat maxX = MAX(minX, bounds.size.width - safe.right - kEdgeMargin - sz.width);
    CGFloat minY = safe.top + 6.0;
    CGFloat maxY = MAX(minY, bounds.size.height - safe.bottom - 92.0 - sz.height);

    CGFloat x = (corner == 0 || corner == 2) ? minX : maxX;
    CGFloat y = (corner == 0 || corner == 1) ? minY : maxY;
    return CGRectMake(round(x), round(y), sz.width, sz.height);
}

- (void)applyLayoutForExpanded:(BOOL)expanded corner:(NSInteger)corner animated:(BOOL)animated {
    if (!_container) return;
    CGRect frame = [self targetFrameForExpanded:expanded corner:corner];
    CGFloat radius = expanded ? 18.0 : (kPillSize.height / 2.0);
    void (^apply)(void) = ^{
        self->_container.frame = frame;
        self->_backdrop.frame = self->_container.bounds;
        self->_backdrop.layer.cornerRadius = radius;
        self->_pillView.alpha = expanded ? 0.0 : 1.0;
        self->_cardView.alpha = expanded ? 1.0 : 0.0;
    };
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0.3
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated {
    _expanded = expanded;
    SGSetEnabled(SGKeyResourceMonitorPiPExpanded, expanded);
    [[SGResourceSampler shared] setPiPExpanded:expanded];
    [self applyLayoutForExpanded:expanded corner:_corner animated:animated];
}

- (void)handleTap:(UITapGestureRecognizer *)tap {
    CGPoint pt = [tap locationInView:_container];
    if (_expanded) {
        if (CGRectContainsPoint(CGRectInset(_closeButton.frame, -6, -6), pt)) return;
        if (CGRectContainsPoint(CGRectInset(_collapseButton.frame, -6, -6), pt)) return;
    }
    SGPlayFeedback(SGFeedbackToggle);
    [self setExpanded:!_expanded animated:YES];
}

- (void)tapCollapse {
    SGPlayFeedback(SGFeedbackToggle);
    [self setExpanded:NO animated:YES];
}

- (void)tapClose {
    SGPlayFeedback(SGFeedbackToggle);
    SGSetResourceMonitorPiPEnabled(NO);
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)lp {
    if (lp.state != UIGestureRecognizerStateBegan) return;
    SGPlayFeedback(SGFeedbackAdd);
    SGSetResourceMonitorPiPEnabled(NO);
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (!_window || !_container) return;
    if (pan.state == UIGestureRecognizerStateBegan) {
        _dragStartCenter = _container.center;
        return;
    }
    CGPoint delta = [pan translationInView:_window];
    if (pan.state == UIGestureRecognizerStateChanged) {
        _container.center = CGPointMake(_dragStartCenter.x + delta.x, _dragStartCenter.y + delta.y);
        return;
    }
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        CGPoint vel = [pan velocityInView:_window];
        CGPoint projected = CGPointMake(_container.center.x + vel.x * 0.12,
                                        _container.center.y + vel.y * 0.12);
        CGRect b = _window.bounds;
        BOOL right = projected.x >= CGRectGetMidX(b);
        BOOL bottom = projected.y >= CGRectGetMidY(b);
        _corner = (bottom ? 2 : 0) + (right ? 1 : 0);
        SGSetInt(SGKeyResourceMonitorPiPCorner, _corner);
        [self applyLayoutForExpanded:_expanded corner:_corner animated:YES];
    }
}

- (void)handleSnapshot:(NSNotification *)note {
    if (!_visible || !_container) return;
    SGResourceSnapshot *snap = [note.object isKindOfClass:SGResourceSnapshot.class] ? note.object : nil;
    if (snap) [self renderSnapshot:snap];
}

- (void)renderSnapshot:(SGResourceSnapshot *)snap {
    if (!snap || !_container) return;
    UIColor *tColor = thermalBadgeColor(snap.thermalState);
    _pillDot.backgroundColor = tColor;
    _cardDot.backgroundColor = tColor;
    _cardThermalPill.backgroundColor = tColor;
    NSString *badge = [snap thermalShortBadge];
    _cardThermalPill.text = badge;

    BOOL normMode = SGResourceMonitorNormalizedCPU();
    double shownCPU = normMode ? snap.normalizedCPUPercent : snap.totalCPUPercent;
    NSString *fpsBit = snap.fps >= 0 ? [NSString stringWithFormat:@" · %.0ff", snap.fps] : @"";
    _pillLabel.text = [NSString stringWithFormat:@"CPU %.0f%% · %.0fM · %@%@", shownCPU, snap.physFootprintMB, badge, fpsBit];

    unsigned long long totalCacheBytes = snap.cacheRAMBytes + snap.mediaCacheRAMBytes;
    NSString *fpsStr = snap.fps >= 0 ? [NSString stringWithFormat:@"%.0f", snap.fps] : @"--";
    NSString *cpuTag = normMode
        ? [NSString stringWithFormat:@"%.1f%% chip (%.0f%%)", snap.normalizedCPUPercent, snap.totalCPUPercent]
        : [NSString stringWithFormat:@"%.1f%% (%.0f%% chip)", snap.totalCPUPercent, snap.normalizedCPUPercent];
    _metricsLabel.text = [NSString stringWithFormat:@"CPU %@ · %.0f MB\nFPS %@ · Cache %@ · Mon %.1f%%",
                          cpuTag,
                          snap.physFootprintMB,
                          fpsStr,
                          pipFormatCacheBytes(totalCacheBytes),
                          snap.samplerSelfCPUPercent];

    SGSubsystemTelemetry sub = snap.subsystem;
    NSString *fluid = sub.fluidPausedForCanvas
        ? @"Paused(Canvas)"
        : (sub.fluidActiveViews > 0 ? [NSString stringWithFormat:@"%.0f/%dfps", snap.fluidMeasuredFPS, sub.fluidTargetFPS] : @"Idle");
    int32_t shortEdge = (sub.canvasVideoWidth > 0 && sub.canvasVideoHeight > 0)
        ? MIN(sub.canvasVideoWidth, sub.canvasVideoHeight)
        : MAX(sub.canvasVideoWidth, sub.canvasVideoHeight);
    NSString *canvas = sub.canvasActive
        ? [NSString stringWithFormat:@"%@ %dp (%ds)",
           sub.canvasSource == SGTelemetryCanvasSourceAppleMusic ? @"AM" : @"SP",
           shortEdge,
           sub.canvasAttachedSurfaces]
        : @"Idle";
    NSString *spicy = sub.spicyDisplayLinkActive ? [NSString stringWithFormat:@"%.0ffps", snap.spicyMeasuredFPS] : @"Idle";
    NSString *haptics = @"Off";
    if (sub.hapticsMode == SGTelemetryHapticsCustom5Band) haptics = [NSString stringWithFormat:@"5-Band %.0f/s", snap.hapticsSendsPerSec];
    else if (sub.hapticsMode == SGTelemetryHapticsAppleNative) haptics = @"AppleYield";
    else if (sub.hapticsMode == SGTelemetryHapticsIdle) haptics = @"Idle";

    _subsystemsLabel.text = [NSString stringWithFormat:
        @"Main: %4.1f%%  Audio: %4.1f%%\n"
         "Fluid: %@  Spicy: %@\n"
         "Canvas: %@\n"
         "Haptics: %@\n"
         "Lyrics: %d net · %llu SQL",
        snap.mainThreadCPUPercent, snap.audioCPUPercent,
        pipTruncateSafe(fluid, 14), spicy,
        canvas,
        haptics,
        sub.lyricsNetInFlight, (unsigned long long)sub.lyricsSQLiteOpsTotal];

    NSMutableString *thStr = [NSMutableString stringWithString:@"TOP CONSUMERS (EMA)\n"];
    NSUInteger shown = MIN((NSUInteger)5, snap.topSubsystems.count);
    for (NSUInteger i = 0; i < shown; i++) {
        SGSubsystemCPUSample *g = snap.topSubsystems[i];
        NSString *subShort = pipTruncateSafe(g.subsystem, 18);
        NSString *det = (g.topDetail.length && ![g.topDetail isEqualToString:g.subsystem])
            ? [NSString stringWithFormat:@" (%@)", pipTruncateSafe(g.topDetail, 12)]
            : @"";
        [thStr appendFormat:@"%4.1f%% %@%@%s", g.smoothedCPUPercent, subShort, det, (i + 1 < shown) ? "\n" : ""];
    }
    _threadsLabel.text = thStr;
}

@end

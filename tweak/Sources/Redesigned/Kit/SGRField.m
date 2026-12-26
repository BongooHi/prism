#import "Core/SGCore.h"
#import "SGRField.h"
#import "SGRFlow.h"
#import "SGRFluidArtwork.h"
#import "SGRBridges.h"
#import "SGRPalette.h"
#import "SGRTokens.h"

NSNotificationName const SGRFieldColorDidChangeNotification = @"spotifyglass.redesign.fieldColorDidChange";

static const CGFloat kFallbackHeight = 874;   // a window-less field sizes for an iPhone 17 Pro

// Where the colour starts fading to black and where it is black, as shares of the window's height:
// the redesign is AMOLED throughout (SGRAmoled.x).
static const CGFloat kBlackFrom = 0.55, kBlackTo = 1;

static CGFloat windowHeight(UIView *view) {
    CGFloat height = view.window.bounds.size.height;
    return height > 0 ? height : kFallbackHeight;
}

// The field paints on sublayers of its own rather than on the view's layer: a repaint hook only clears
// the paint of a view's own layer, so the neutral colour cannot be taken for Spotify's base surface.
static NSDictionary *noActions(void) {
    static NSDictionary *none;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNull *off = NSNull.null;
        none = @{@"bounds": off, @"position": off, @"frame": off, @"contents": off, @"backgroundColor": off, @"hidden": off, @"locations": off};
    });
    return none;
}

@implementation SGRArtworkField {
    CALayer *_solid;
    CAGradientLayer *_black;
    CALayer *_backdrop;
    CALayer *_fallbackScrim;
    SGRFlowLayer *_flow;
    SGRFluidArtworkView *_fluid;
    BOOL _watching;
    UIColor *_color;
    UIColor *_preferred;   // the page's own colour, made fit; wins over the artwork's
    __weak UIImage *_image;
    NSString *_identity;
    NSUInteger _generation;
    BOOL _read;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.clipsToBounds = NO;
    self.accessibilityElementsHidden = YES;
    _color = SGRNeutralField();

    _solid = [CALayer layer];
    _solid.actions = noActions();
    _solid.backgroundColor = _color.CGColor;
    [self.layer addSublayer:_solid];

    _black = [CAGradientLayer layer];
    _black.actions = noActions();
    _black.colors = @[(id)[UIColor colorWithWhite:0 alpha:0].CGColor, (id)UIColor.blackColor.CGColor];
    [self.layer addSublayer:_black];

    _backdrop = [CALayer layer];
    _backdrop.actions = noActions();
    _backdrop.contentsGravity = kCAGravityResize;
    _backdrop.hidden = YES;
    [self.layer addSublayer:_backdrop];

    _fallbackScrim = [CALayer layer];
    _fallbackScrim.actions = noActions();
    _fallbackScrim.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.36].CGColor;
    _fallbackScrim.opacity = 0.0f;
    [self.layer addSublayer:_fallbackScrim];
    return self;
}

- (UIColor *)fieldColor {
    return _color;
}

- (CGFloat)backdropHeightNow {
    return _backdropHeight > 0 ? _backdropHeight : windowHeight(self);
}

- (void)setBleed:(UIEdgeInsets)bleed {
    _bleed = bleed;
    [self setNeedsLayout];
}

- (void)setBackdropHeight:(CGFloat)height {
    _backdropHeight = height;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    UIEdgeInsets bleed = _bleed;
    CGRect painted = CGRectMake(-bleed.left, -bleed.top, bounds.size.width + bleed.left + bleed.right, bounds.size.height + bleed.top + bleed.bottom);
    CGFloat backdropH = [self backdropHeightNow];
    CGRect backdropFrame = CGRectMake(0, 0, bounds.size.width, backdropH);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!CGRectEqualToRect(_solid.frame, painted)) _solid.frame = painted;
    CGFloat height = windowHeight(self), total = MAX(1, painted.size.height);
    CGFloat from = height * kBlackFrom + bleed.top;
    CGFloat to = MAX(from + 1, height * kBlackTo + bleed.top);
    if (!CGRectEqualToRect(_black.frame, painted)) {
        _black.frame = painted;
        _black.locations = @[@(MIN(1, from / total)), @(MIN(1, to / total))];
    }
    if (!CGRectEqualToRect(_backdrop.frame, backdropFrame)) _backdrop.frame = backdropFrame;
    if (_flow && !CGRectEqualToRect(_flow.frame, backdropFrame)) _flow.frame = backdropFrame;
    if (!CGRectEqualToRect(_fallbackScrim.frame, painted)) _fallbackScrim.frame = painted;
    if (_fluid) {
        CGRect fluidFrame = CGRectMake(0, -bleed.top, bounds.size.width, MAX(bounds.size.height, backdropH) + bleed.top);
        if (!CGRectEqualToRect(_fluid.frame, fluidFrame)) _fluid.frame = fluidFrame;
    }
    [CATransaction commit];
}

#pragma mark - the moving field

- (void)setFlows:(BOOL)flows {
    if (flows == _flows) return;
    _flows = flows;
    if (flows) {
        if ([SGRFluidArtworkView isSupported]) {
            if (!_fluid) {
                _fluid = [[SGRFluidArtworkView alloc] initWithFrame:self.bounds];
                _fluid.motionHeld = _motionHeld;
                _fluid.renderingSuspended = _renderingSuspended;
                [_fluid setLyricsReadabilityActive:_lyricsReadabilityActive animated:NO];
                [self addSubview:_fluid];
            }
            _fluid.hidden = NO;
            _flow.hidden = YES;
            _fallbackScrim.opacity = 0.0f;
            if (_image) [_fluid setArtwork:_image identity:_identity animated:NO];
        } else if (!_flow) {
            _flow = [SGRFlowLayer layer];
            _flow.hidden = YES;
            [self.layer insertSublayer:_flow above:_solid];
        }
    }
    // The moving field is the whole picture: no still backdrop over it, no fade to black under it.
    _black.hidden = flows;
    if (flows) {
        _backdrop.hidden = YES;
    } else {
        _flow.hidden = YES;
        _fluid.hidden = YES;
        [_fluid releaseDrawableResources];
        _fallbackScrim.opacity = _lyricsReadabilityActive ? 1.0f : 0.0f;
        UIImage *img = _image ?: SGRNowPlayingArtwork(NULL, NULL);
        if (img && _showsBackdrop) {
            NSString *ident = _identity;
            _image = nil;
            _identity = nil;
            [self setArtwork:img identity:ident animated:NO];
        }
    }
    [self watch];
    [self updateMotion];
    [self setNeedsLayout];
}

static BOOL fieldHierarchyIsVisible(UIView *view) {
    if (!view || !view.window) return NO;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden || v.alpha <= 0.01) return NO;
    }
    return YES;
}

- (void)setMotionHeld:(BOOL)held {
    if (held == _motionHeld) return;
    _motionHeld = held;
    _fluid.motionHeld = held;
    [self updateMotion];
}

- (void)setRenderingSuspended:(BOOL)suspended {
    if (suspended == _renderingSuspended) return;
    _renderingSuspended = suspended;
    _fluid.renderingSuspended = suspended;
    if (suspended && _flow.moving) _flow.moving = NO;
    else [self updateMotion];
}

- (void)setLyricsReadabilityActive:(BOOL)lyricsReadabilityActive {
    [self setLyricsReadabilityActive:lyricsReadabilityActive animated:NO];
}

- (void)setLyricsReadabilityActive:(BOOL)active animated:(BOOL)animated {
    if (_lyricsReadabilityActive == active) return;
    _lyricsReadabilityActive = active;
    if (_fluid) [_fluid setLyricsReadabilityActive:active animated:animated];

    BOOL useFallback = !(_flows && _fluid && !_fluid.hidden);
    float targetOpacity = (useFallback && active) ? 1.0f : 0.0f;
    if (animated && useFallback && self.window != nil && !SGRReduceMotion()) {
        float from = ((CALayer *)(_fallbackScrim.presentationLayer ?: _fallbackScrim)).opacity;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _fallbackScrim.opacity = targetOpacity;
        [CATransaction commit];
        CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"opacity"];
        anim.fromValue = @(from);
        anim.toValue = @(targetOpacity);
        anim.duration = 0.48;
        anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [_fallbackScrim addAnimation:anim forKey:@"opacity"];
    } else {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _fallbackScrim.opacity = targetOpacity;
        [CATransaction commit];
    }
}

- (void)watch {
    if (_watching || !_flows) return;
    _watching = YES;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIApplicationDidBecomeActiveNotification, UIApplicationWillResignActiveNotification,
                                      UIApplicationDidEnterBackgroundNotification, UIApplicationWillEnterForegroundNotification,
                                      NSProcessInfoPowerStateDidChangeNotification, UIAccessibilityReduceMotionStatusDidChangeNotification,
                                      SGPowerThrottleDidChangeNotification, SGCanvasFullScreenStateDidChangeNotification]) {
        [center addObserver:self selector:@selector(updateMotionSoon:) name:name object:nil];
    }
    SGRObservePlayerTransition(self, ^(id owner) { [owner updateMotion]; }, ^(id owner) { [owner updateMotion]; });
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

// The power state is reported off the main thread; lifecycle notifications fire on main and pause immediately.
- (void)updateMotionSoon:(NSNotification *)note {
    if (note.name == UIApplicationDidEnterBackgroundNotification || note.name == UIApplicationWillResignActiveNotification) {
        void (^pauseNow)(void) = ^{
            if (self->_flow.moving) self->_flow.moving = NO;
        };
        if (NSThread.isMainThread) pauseNow();
        else dispatch_async(dispatch_get_main_queue(), pauseNow);
        return;
    }
    if (NSThread.isMainThread) {
        [self updateMotion];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [self updateMotion]; });
    }
}

- (void)setHidden:(BOOL)hidden {
    [super setHidden:hidden];
    [self updateMotion];
}

- (void)setAlpha:(CGFloat)alpha {
    [super setAlpha:alpha];
    [self updateMotion];
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    [super willMoveToWindow:newWindow];
    if (!newWindow) {
        if (_flow.moving) _flow.moving = NO;
    }
}

- (void)updateMotion {
    if (!_flow) return;
    // A locked phone keeps the player in its window, so being in front counts as much as being in one.
    BOOL front = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    BOOL visible = fieldHierarchyIsVisible(self) && !_renderingSuspended;
    BOOL moving = _flows && !_flow.hidden && visible && front && !SGTelemetryCanvasIsFullScreenActive()
               && !SGRPlayerIsTransitioning() && !SGRReduceMotion()
               && !SGPowerIsThrottled() && !NSProcessInfo.processInfo.lowPowerModeEnabled && !_motionHeld;
    if (moving == _flow.moving) return;
    _flow.moving = moving;
    static NSUInteger logged;
    if (logged++ < 6) SGLog(@"redesign kit: moving field %@", moving ? @"moves" : @"holds still");
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updateMotion];
}

- (void)applyColor:(UIColor *)color animated:(BOOL)animated {
    if (!color || CGColorEqualToColor(color.CGColor, _color.CGColor)) return;
    CALayer *shown = _solid.presentationLayer ?: _solid;
    id from = (__bridge id)shown.backgroundColor;
    _color = color;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _solid.backgroundColor = color.CGColor;
    [CATransaction commit];
    if (animated && from) {
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"backgroundColor"];
        fade.fromValue = from;
        // Read back rather than the colour asked for: SGRAmoled.x may have swapped it for black.
        fade.toValue = (__bridge id)_solid.backgroundColor;
        fade.duration = SGRCrossfade;
        fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [_solid addAnimation:fade forKey:@"backgroundColor"];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:SGRFieldColorDidChangeNotification object:self userInfo:@{@"color": color}];
}

- (void)setProvisionalColor:(UIColor *)color {
    if (_read || !color) return;
    [self applyColor:SGRFieldColorFor(color) animated:self.window != nil];
}

- (void)setPreferredColor:(UIColor *)color {
    if (!color) return;
    UIColor *fit = SGRFieldColorFor(color);
    if (_preferred && CGColorEqualToColor(fit.CGColor, _preferred.CGColor)) return;
    _preferred = fit;
    [self applyColor:fit animated:self.window != nil];
}

- (void)setArtwork:(UIImage *)image identity:(NSString *)identity animated:(BOOL)animated {
    if (!image || image == _image || (identity && [identity isEqualToString:_identity])) return;
    _image = image;
    _identity = [identity copy];
    if (_flows && _fluid) {
        [_fluid setArtwork:image identity:identity animated:animated && self.window != nil];
    }
    NSUInteger generation = ++_generation;
    SGRPaletteRequest request = {CGSizeZero, NO, YES, _flows && !_fluid};
    if (_showsBackdrop && !_flows) request.backdropSize = CGSizeMake(self.bounds.size.width > 0 ? self.bounds.size.width : 402, [self backdropHeightNow]);
    __weak SGRArtworkField *weakSelf = self;
    [SGRPalette paletteForImage:image identity:identity request:request completion:^(SGRPalette *palette) {
        SGRArtworkField *field = weakSelf;
        if (!field || !palette || generation != field->_generation) return;
        [field applyPalette:palette animated:animated && field.window != nil];
    }];
}

- (void)applyPalette:(SGRPalette *)palette animated:(BOOL)animated {
    _read = YES;
    if (_flows && _fluid) {
        [self applyColor:_preferred ?: palette.fieldColor animated:animated];
        return;
    }
    if (_flows && palette.flowColors) {
        [_flow setColors:palette.flowColors animated:animated && !_flow.hidden];
        _flow.hidden = NO;
        [self updateMotion];
        // Past the moving field's edges (the pull that dismisses the player) the colour under it goes on.
        [self applyColor:_preferred ?: _flow.baseColor animated:animated];
        return;
    }
    if (_showsBackdrop && !_flows && palette.backdrop) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (animated) {
            CATransition *fade = [CATransition animation];
            fade.type = kCATransitionFade;
            fade.duration = SGRCrossfade;
            [_backdrop addAnimation:fade forKey:@"contents"];
        }
        _backdrop.contents = (__bridge id)palette.backdrop.CGImage;
        _backdrop.hidden = NO;
        [CATransaction commit];
    }
    [self applyColor:_preferred ?: palette.fieldColor animated:animated];
}

@end

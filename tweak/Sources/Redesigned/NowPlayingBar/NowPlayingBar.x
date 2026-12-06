// The redesign's now playing bar:
//   - Apple Music mode (default): renders a crisp high-res Apple Music Liquid Glass miniplayer pill
//     (high-res circular artwork, clean title/artist, Play/Pause + Next glyphs) that smoothly morphs
//     its REAL frame (zero stretching!) down between the left & right compact tab circles on scroll.
//   - Spotify mode: keeps Spotify's own full-width glass bar, progress line, and controls.
#import <objc/message.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Redesigned/Kit/SGRRepaint.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Player/PlayerState.h"
#import "NowPlayingBar.h"

static const CGFloat kCardRadius = 26;
static char kGlassKey, kAppleBarKey, kBarBlurKey, kBarBlurMaskKey, kBarScrimKey, kBarScrimGradKey;
static __weak UIVisualEffectView *sg_cardGlass;
static __weak UIView *sg_cardArtwork;
static __weak UIView *sg_barContainerView;
static __weak UIView *sg_appleMiniBar;
static __weak UIView *sg_barBackdropBlur;
static __weak UIView *sg_barBackdropScrim;
static UIViewPropertyAnimator *sg_barCollapseAnim;
static BOOL sg_barCollapsed;

BOOL SGRUsesAppleMusicBars(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:SGRKeyAppleMusicStyle] != nil) {
        return [ud boolForKey:SGRKeyAppleMusicStyle];
    }
    return SGInt(SGRKeyBarStyle, 0) == 0;
}

static NSURL *highResArtURLForTrack(SPTPlayerTrack *track) {
    NSDictionary *meta = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    NSString *raw = meta[@"image_large_url"] ?: meta[@"image_url"] ?: meta[@"image_xlarge_url"];
    if (![raw isKindOfClass:NSString.class] || !raw.length) return nil;
    if ([raw hasPrefix:@"spotify:image:"]) {
        NSString *hash = [raw substringFromIndex:@"spotify:image:".length];
        return [NSURL URLWithString:[@"https://i.scdn.co/image/" stringByAppendingString:hash]];
    }
    return [NSURL URLWithString:raw];
}

static void triggerSpotifyBarOpen(UIView *root) {
    if (!root) return;
    __block BOOL fired = NO;
    // Replay Spotify's tap gesture recognizers on the hidden bar to open Now Playing with full morph.
    Ivar targetsIvar = class_getInstanceVariable(UIGestureRecognizer.class, "_targets");
    SGForEachView(root, ^(UIView *v) {
        if (fired || !targetsIvar) return;
        for (UIGestureRecognizer *r in v.gestureRecognizers) {
            if (![r isKindOfClass:UITapGestureRecognizer.class] || !r.enabled) continue;
            for (id pair in object_getIvar(r, targetsIvar)) {
                Ivar tIvar = class_getInstanceVariable([pair class], "_target");
                Ivar aIvar = class_getInstanceVariable([pair class], "_action");
                if (!tIvar || !aIvar) continue;
                id target = object_getIvar(pair, tIvar);
                SEL action = *(SEL *)((char *)(__bridge void *)pair + ivar_getOffset(aIvar));
                if (!target || !action || ![target respondsToSelector:action]) continue;
                ((void (*)(id, SEL, id))objc_msgSend)(target, action, r);
                fired = YES;
                return;
            }
        }
    });
}

#pragma mark - Crisp Native Apple Music Miniplayer Pill

@interface SGRAppleMiniBar : UIView <SGPlayerStateObserver, UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *spotifyBarView;
@property (nonatomic) BOOL compact;
@property (nonatomic, readonly) UIVisualEffectView *glassView;
@property (nonatomic, readonly) UIImageView *artworkView;
- (void)syncFromState:(SPTPlayerState *)state;
@end

@implementation SGRAppleMiniBar {
    UIVisualEffectView *_glassView;
    UIImageView *_artworkView;
    UIView *_textWrap;
    CAGradientLayer *_textFadeMask;
    UILabel *_titleLabel;
    UILabel *_artistLabel;
    UIButton *_playButton;
    UIButton *_nextButton;
    NSString *_lastTrackURI;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.clipsToBounds = NO;

    // Pure iOS 26 interactive Liquid Glass capsule (zero opaque grey blur slab inside).
    _glassView = [[UIVisualEffectView alloc] initWithEffect:SGInteractiveGlassEffect()];
    _glassView.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glassView.userInteractionEnabled = YES;
    SGShapeGlass(_glassView, kCardRadius, YES);
    [self addSubview:_glassView];

    UITapGestureRecognizer *openTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openFullPlayer)];
    openTap.cancelsTouchesInView = NO;
    openTap.delegate = self;
    [_glassView addGestureRecognizer:openTap];

    _artworkView = [UIImageView new];
    _artworkView.contentMode = UIViewContentModeScaleAspectFill;
    _artworkView.clipsToBounds = YES;
    _artworkView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    _artworkView.userInteractionEnabled = NO;
    [_glassView.contentView addSubview:_artworkView];

    _textWrap = [UIView new];
    _textWrap.userInteractionEnabled = NO;
    _textFadeMask = [CAGradientLayer layer];
    _textFadeMask.colors = @[(id)UIColor.whiteColor.CGColor, (id)UIColor.whiteColor.CGColor, (id)UIColor.clearColor.CGColor];
    _textFadeMask.startPoint = CGPointMake(0, 0.5);
    _textFadeMask.endPoint = CGPointMake(1, 0.5);
    _textFadeMask.locations = @[@0.0, @0.88, @1.0];
    _textWrap.layer.mask = _textFadeMask;
    [_glassView.contentView addSubview:_textWrap];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.lineBreakMode = NSLineBreakByClipping;
    [_textWrap addSubview:_titleLabel];

    _artistLabel = [UILabel new];
    _artistLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    _artistLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.68];
    _artistLabel.lineBreakMode = NSLineBreakByClipping;
    [_textWrap addSubview:_artistLabel];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightBold];
    _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _playButton.tintColor = UIColor.whiteColor;
    _playButton.accessibilityLabel = @"Play or Pause";
    [_playButton setImage:[UIImage systemImageNamed:@"play.fill" withConfiguration:cfg] forState:UIControlStateNormal];
    [_playButton addTarget:self action:@selector(tapPlayPause) forControlEvents:UIControlEventTouchUpInside];
    [_glassView.contentView addSubview:_playButton];

    _nextButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _nextButton.tintColor = UIColor.whiteColor;
    _nextButton.accessibilityLabel = @"Next track";
    [_nextButton setImage:[UIImage systemImageNamed:@"forward.fill" withConfiguration:cfg] forState:UIControlStateNormal];
    [_nextButton addTarget:self action:@selector(tapNext) forControlEvents:UIControlEventTouchUpInside];
    [_glassView.contentView addSubview:_nextButton];

    SGAddPlayerStateObserver(self);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(artworkUpdated)
                                               name:SGRNowPlayingArtworkDidChangeNotification object:nil];
    [self syncFromState:SGPlayerState()];
    return self;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    UIView *v = touch.view;
    if ([v isDescendantOfView:_playButton] || [v isDescendantOfView:_nextButton]) return NO;
    return YES;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)artworkUpdated {
    dispatch_block_t run = ^{
        UIImage *hd = SGRNowPlayingArtwork(NULL, NULL);
        if (hd) _artworkView.image = hd;
    };
    if (NSThread.isMainThread) run();
    else dispatch_async(dispatch_get_main_queue(), run);
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (NSThread.isMainThread) [self syncFromState:state];
    else dispatch_async(dispatch_get_main_queue(), ^{ [self syncFromState:state]; });
}

- (void)syncFromState:(SPTPlayerState *)state {
    SPTPlayerTrack *track = state.track;
    NSString *title = track.trackTitle;
    if (title.length) {
        _titleLabel.text = title;
        _artistLabel.text = track.artistName ?: @"";
    } else if (!_titleLabel.text.length && self.spotifyBarView) {
        NSMutableArray<NSString *> *texts = [NSMutableArray array];
        SGForEachView(self.spotifyBarView, ^(UIView *v) {
            if ([v isKindOfClass:UILabel.class]) {
                NSString *t = ((UILabel *)v).text;
                if (t.length && ![texts containsObject:t]) [texts addObject:t];
            }
        });
        if (texts.count > 0) _titleLabel.text = texts[0];
        if (texts.count > 1) _artistLabel.text = texts[1];
    }
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:_compact ? 16 : 18 weight:UIImageSymbolWeightBold];
    [_playButton setImage:[UIImage systemImageNamed:state.isPaused ? @"play.fill" : @"pause.fill" withConfiguration:cfg]
                 forState:UIControlStateNormal];
    [_nextButton setImage:[UIImage systemImageNamed:@"forward.fill" withConfiguration:cfg]
                 forState:UIControlStateNormal];

    // Always prefer high-resolution artwork (never Spotify's blurry 40px bar thumbnail).
    UIImage *hd = SGRNowPlayingArtwork(NULL, NULL);
    if (hd) {
        _artworkView.image = hd;
    }
    NSString *uri = SGURIString(track.URI);
    if (uri.length && ![uri isEqualToString:_lastTrackURI]) {
        _lastTrackURI = [uri copy];
        NSURL *url = highResArtURLForTrack(track);
        if (url && !SGAppIsBackgrounded()) {
            __weak typeof(self) weakSelf = self;
            SGCacheFetchArtwork(url, ^(UIImage *img) {
                __strong typeof(self) strong = weakSelf;
                if (strong && img && [strong->_lastTrackURI isEqualToString:uri]) {
                    strong->_artworkView.image = img;
                }
            });
        }
    }
}

- (void)tapPlayPause {
    id<SPTPlayer> player = SGPlayer();
    if (SGPlayerState().isPaused) {
        if ([player respondsToSelector:@selector(resume:)]) [player resume:nil];
        SGPlayFeedback(SGFeedbackPlay);
    } else {
        if ([player respondsToSelector:@selector(pause:)]) [player pause:nil];
        SGPlayFeedback(SGFeedbackPause);
    }
}

- (void)tapNext {
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(skipToNextTrackWithOptions:)]) [player skipToNextTrackWithOptions:nil];
    else if ([player respondsToSelector:@selector(skipToNextTrack)]) [player skipToNextTrack];
    SGPlayFeedback(SGFeedbackSkip);
}

- (void)openFullPlayer {
    triggerSpotifyBarOpen(self.spotifyBarView);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (b.size.width < 60 || b.size.height < 30) return;

    CGFloat r = b.size.height / 2.0;
    _glassView.frame = b;
    SGShapeGlass(_glassView, r, YES);

    CGFloat artSide = _compact ? 32.0 : 38.0;
    CGFloat artX = _compact ? 8.0 : 7.0;
    _artworkView.frame = CGRectMake(artX, round((b.size.height - artSide) / 2.0), artSide, artSide);
    _artworkView.layer.cornerRadius = artSide / 2.0;

    CGFloat btnW = _compact ? 28.0 : 34.0;
    CGFloat rightPad = _compact ? 8.0 : 14.0;
    CGFloat btnGap = _compact ? 1.0 : 2.0;
    _nextButton.frame = CGRectMake(b.size.width - rightPad - btnW, round((b.size.height - 36.0) / 2.0), btnW, 36.0);
    _playButton.frame = CGRectMake(CGRectGetMinX(_nextButton.frame) - btnGap - btnW, round((b.size.height - 36.0) / 2.0), btnW, 36.0);

    CGFloat tx = CGRectGetMaxX(_artworkView.frame) + (_compact ? 8.0 : 11.0);
    CGFloat tw = MAX(20.0, CGRectGetMinX(_playButton.frame) - tx - 6.0);
    _textWrap.frame = CGRectMake(tx, 0, tw, b.size.height);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _textFadeMask.frame = _textWrap.bounds;
    [CATransaction commit];

    if (_compact) {
        _artistLabel.alpha = 0;
        _titleLabel.frame = CGRectMake(0, round((b.size.height - 19.0) / 2.0), tw, 19.0);
    } else {
        _artistLabel.alpha = 1;
        _titleLabel.frame = CGRectMake(0, round(b.size.height / 2.0) - 17.0, tw, 18.0);
        _artistLabel.frame = CGRectMake(0, round(b.size.height / 2.0) + 1.0, tw, 16.0);
    }
}

@end

static CGRect appleBarTargetFrame(UIView *container, BOOL collapsed) {
    CGFloat w = container.bounds.size.width;
    if (collapsed) {
        // Mathematically exact pixel-aligned slot between the 48pt left & right Liquid Glass tab circles.
        CGRect exact = SGRTabBarCompactCenterSlotIn(container);
        if (!CGRectIsNull(exact) && exact.size.width >= 100.0) return exact;
        CGFloat sideInset = 16.0 + 48.0 + 10.0;
        return CGRectMake(sideInset, 58.0, MAX(120.0, w - sideInset * 2.0), 48.0);
    }
    CGFloat inset = SGRTabBarExpandedHorizontalInset();
    CGFloat pillH = 52.0;
    CGFloat y = MAX(0.0, round(container.bounds.size.height - pillH - 6.0));
    return CGRectMake(inset, y, MAX(140.0, w - inset * 2.0), pillH);
}

static void updateMiniBarBackdrop(UIView *container, BOOL active, BOOL collapsed) {
    UIVisualEffectView *blur = objc_getAssociatedObject(container, &kBarBlurKey);
    UIView *scrim = objc_getAssociatedObject(container, &kBarScrimKey);
    if (!active) {
        [blur removeFromSuperview];
        [scrim removeFromSuperview];
        objc_setAssociatedObject(container, &kBarBlurKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(container, &kBarBlurMaskKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(container, &kBarScrimKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(container, &kBarScrimGradKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    if (!scrim) {
        scrim = [UIView new];
        scrim.userInteractionEnabled = NO;
        scrim.layer.zPosition = -11;
        CAGradientLayer *g = [CAGradientLayer layer];
        g.colors = @[
            (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:0.0 alpha:0.08].CGColor,
        ];
        g.locations = @[@0.0, @1.0];
        [scrim.layer addSublayer:g];
        objc_setAssociatedObject(container, &kBarScrimKey, scrim, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(container, &kBarScrimGradKey, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!blur) {
        blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        blur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        blur.userInteractionEnabled = NO;
        blur.layer.zPosition = -10;
        CAGradientLayer *mask = [CAGradientLayer layer];
        mask.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.86].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
        ];
        mask.locations = @[@0.0, @0.38, @1.0];
        blur.layer.mask = mask;
        objc_setAssociatedObject(container, &kBarBlurKey, blur, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(container, &kBarBlurMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if (scrim.superview != container) [container insertSubview:scrim atIndex:0];
    if (blur.superview != container) [container insertSubview:blur aboveSubview:scrim];

    // Extend 22pt above the miniplayer so the soft blur feathers gently into the feed above,
    // meeting SGRAppleTabBar's bottom blur seamlessly at y = container.bounds.size.height.
    CGRect frame = CGRectMake(0, -22.0, container.bounds.size.width, container.bounds.size.height + 22.0);
    scrim.frame = frame;
    blur.frame = frame;
    CAGradientLayer *scrimGrad = objc_getAssociatedObject(container, &kBarScrimGradKey);
    CAGradientLayer *blurMask = objc_getAssociatedObject(container, &kBarBlurMaskKey);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    scrimGrad.frame = scrim.bounds;
    blurMask.frame = blur.bounds;
    [CATransaction commit];

    if (!sg_barCollapseAnim || sg_barCollapseAnim.state != UIViewAnimatingStateActive) {
        blur.alpha = collapsed ? 0.0 : 1.0;
        scrim.alpha = collapsed ? 0.0 : 1.0;
    }
    sg_barBackdropBlur = blur;
    sg_barBackdropScrim = scrim;
}

void SGRNowPlayingBarSetCollapsed(BOOL collapsed, BOOL animated) {
    if (!SGRUsesAppleMusicBars()) collapsed = NO;
    if (sg_barCollapsed == collapsed) return;
    sg_barCollapsed = collapsed;
    UIView *container = sg_barContainerView;
    SGRAppleMiniBar *mini = (SGRAppleMiniBar *)sg_appleMiniBar;
    if (!container || !mini) return;

    CGRect targetFrame = appleBarTargetFrame(container, collapsed);
    UIView *backdropBlur = sg_barBackdropBlur;
    UIView *backdropScrim = sg_barBackdropScrim;
    if (!animated || UIAccessibilityIsReduceMotionEnabled() || SGPowerIsThrottled() || SGAppIsBackgrounded()) {
        mini.compact = collapsed;
        mini.frame = targetFrame;
        backdropBlur.alpha = collapsed ? 0.0 : 1.0;
        backdropScrim.alpha = collapsed ? 0.0 : 1.0;
        [mini syncFromState:SGPlayerState()];
        [mini layoutIfNeeded];
        return;
    }
    [sg_barCollapseAnim stopAnimation:YES];
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.84 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.46 timingParameters:timing];
    [anim addAnimations:^{
        mini.compact = collapsed;
        mini.frame = targetFrame;
        backdropBlur.alpha = collapsed ? 0.0 : 1.0;
        backdropScrim.alpha = collapsed ? 0.0 : 1.0;
        [mini layoutIfNeeded];
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        [mini syncFromState:SGPlayerState()];
    }];
    sg_barCollapseAnim = anim;
    [anim startAnimation];
}

CGRect SGRNowPlayingCardFrameIn(UIView *host, CGFloat *radius) {
    UIVisualEffectView *glass = sg_cardGlass;
    if (!glass.superview || !glass.window || !host) return CGRectNull;
    if (radius) *radius = MIN(kCardRadius, glass.bounds.size.height / 2);
    return [host convertRect:glass.bounds fromView:glass];
}

CGRect SGRNowPlayingArtworkFrameIn(UIView *host) {
    UIView *artwork = sg_cardArtwork;
    if (!artwork.window || !host) return CGRectNull;
    return [host convertRect:artwork.bounds fromView:artwork];
}

#pragma mark - Classic Spotify Glass Styling (when Bar style == Spotify)

static UIView *detectColoredCard(UIView *bar) {
    __block UIView *best = nil;
    __block CGFloat bestArea = 0;
    SGForEachView(bar, ^(UIView *v) {
        if ([v isKindOfClass:UIVisualEffectView.class] || SGKeepsColor(v) || !SGLooksLikeCard(v, v.layer.backgroundColor)) return;
        CGFloat area = v.bounds.size.width * v.bounds.size.height;
        if (area > bestArea) { bestArea = area; best = v; }
    });
    return best;
}

static CGRect contentBounds(UIView *bar, UIView *target) {
    __block CGRect box = CGRectNull;
    SGForEachView(bar, ^(UIView *v) {
        if (v.hidden || v.alpha == 0) return;
        CGFloat width = v.bounds.size.width;
        BOOL content = ([v isKindOfClass:UIImageView.class] && width >= 20 && width <= 120)
            || [v isKindOfClass:UILabel.class]
            || ([v isKindOfClass:UIControl.class] && width <= 100);
        if (content) box = CGRectUnion(box, SGFrameIn(v, target));
    });
    return CGRectIsNull(box) ? box : CGRectInset(box, -10, -8);
}

static void roundView(UIView *view, CGFloat radius) {
    view.layer.cornerRadius = radius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
}

static void restyleSpotifyCardContent(UIView *card) {
    SGForEachView(card, ^(UIView *v) {
        CGSize size = v.bounds.size;
        BOOL square = size.width >= 36 && size.width <= 48 && fabs(size.width - size.height) < 1;
        if (!square || v.layer.cornerRadius <= 0) return;
        if (v.layer.cornerRadius >= size.width / 2) {
            if (!sg_cardArtwork) sg_cardArtwork = v;
            return;
        }
        UIView *outer = v;
        for (UIView *u = v; u && u != card && CGSizeEqualToSize(u.bounds.size, size); u = u.superview) {
            roundView(u, size.width / 2);
            u.clipsToBounds = YES;
            outer = u;
        }
        sg_cardArtwork = outer;
    });
    SGForEachView(card, ^(UIView *v) {
        CGRect f = v.frame;
        if (f.size.height > 3 || f.size.width < 200 || v.superview.bounds.size.height < 40) return;
        if (v.alpha != 1) v.alpha = 1;
        CGRect target = CGRectMake(52, card.bounds.size.height - 6, 226, 2);
        if (CGRectEqualToRect(f, target)) return;
        v.frame = target;
        [v setNeedsLayout];
        [v layoutIfNeeded];
    });
}

static void styleNowPlayingBar(UIViewController *container) {
    UIViewController *barVC = container.childViewControllers.firstObject;
    UIView *bar = barVC.viewIfLoaded ?: container.view;
    sgr_nowPlayingRoot = bar;
    sg_barContainerView = container.view;
    container.view.clipsToBounds = NO;

    BOOL appleStyle = SGRUsesAppleMusicBars();
    SGRAppleMiniBar *mini = objc_getAssociatedObject(container.view, &kAppleBarKey);

    if (appleStyle) {
        container.view.layer.backgroundColor = NULL;
        if (bar != container.view) {
            if (bar.alpha != 0.0) bar.alpha = 0.0;
            if (!bar.layer.mask) bar.layer.mask = [CALayer layer];
            bar.userInteractionEnabled = NO;
            bar.accessibilityElementsHidden = YES;
        }
        UIVisualEffectView *oldGlass = objc_getAssociatedObject(container.view, &kGlassKey);
        if (oldGlass) {
            [oldGlass removeFromSuperview];
            objc_setAssociatedObject(container.view, &kGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        updateMiniBarBackdrop(container.view, YES, sg_barCollapsed);

        BOOL created = NO;
        if (!mini) {
            mini = [[SGRAppleMiniBar alloc] initWithFrame:CGRectZero];
            objc_setAssociatedObject(container.view, &kAppleBarKey, mini, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            created = YES;
        }
        mini.spotifyBarView = bar;
        if (created || !mini.artworkView.image) [mini syncFromState:SGPlayerState()];
        mini.hidden = NO;
        if (mini.superview != container.view) [container.view addSubview:mini];
        sg_appleMiniBar = mini;
        sg_cardGlass = mini.glassView;
        sg_cardArtwork = mini.artworkView;
        if (!sg_barCollapseAnim || sg_barCollapseAnim.state != UIViewAnimatingStateActive) {
            mini.compact = sg_barCollapsed;
            CGRect target = appleBarTargetFrame(container.view, sg_barCollapsed);
            if (!CGRectEqualToRect(mini.frame, target)) mini.frame = target;
        }
        return;
    }

    // Spotify Classic glass bar style
    updateMiniBarBackdrop(container.view, NO, NO);
    if (mini) {
        mini.hidden = YES;
        [mini removeFromSuperview];
    }
    if (bar != container.view) {
        if (bar.layer.mask) bar.layer.mask = nil;
        bar.alpha = 1.0;
        bar.userInteractionEnabled = YES;
        bar.accessibilityElementsHidden = NO;
    }
    UIView *card = sgr_nowPlayingCard;
    if (!card || !SGIsInside(card, bar)) card = sgr_nowPlayingCard = detectColoredCard(bar);

    container.view.layer.backgroundColor = NULL;
    SGStripBackgrounds(bar);

    CGRect frame = card ? SGFrameIn(card, container.view) : contentBounds(bar, container.view);
    if (CGRectIsNull(frame)) return;
    frame.size.height = MIN(frame.size.height, 80);
    if (frame.size.height < 30 || frame.size.width < 100) return;

    CGFloat radius = MIN(kCardRadius, frame.size.height / 2);
    if (card) {
        roundView(card, radius);
        restyleSpotifyCardContent(card);
    }

    UIVisualEffectView *glass = SGGlassFor(container.view, &kGlassKey);
    glass.hidden = NO;
    if (glass.overrideUserInterfaceStyle != UIUserInterfaceStyleDark) glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    sg_cardGlass = glass;
    glass.frame = frame;
    SGShapeGlass(glass, radius, NO);
}

%hook _TtC18NowPlaying_BarImpl36NowPlayingBarContainerViewController
- (void)viewDidLayoutSubviews {
    %orig;
    styleNowPlayingBar((UIViewController *)self);
}
%end

%hook _TtC18NowPlaying_BarImpl27NowPlayingBarViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIViewController *parent = ((UIViewController *)self).parentViewController;
    if ([NSStringFromClass(parent.class) containsString:@"NowPlayingBarContainer"]) styleNowPlayingBar(parent);
}
%end

// Ensure taps reach the contracted miniplayer pill even when it drops slightly below container bounds.
%hook UIView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self == sg_barContainerView && sg_barCollapsed && sg_appleMiniBar && !sg_appleMiniBar.hidden) {
        CGPoint pt = [sg_appleMiniBar convertPoint:point fromView:self];
        if ([sg_appleMiniBar pointInside:pt withEvent:event]) {
            UIView *hit = [sg_appleMiniBar hitTest:pt withEvent:event];
            if (hit) return hit;
        }
    }
    return %orig;
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[
        @"_TtC18NowPlaying_BarImpl36NowPlayingBarContainerViewController",
        @"_TtC18NowPlaying_BarImpl27NowPlayingBarViewController",
    ]);
}

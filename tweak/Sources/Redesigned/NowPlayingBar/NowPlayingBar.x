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
#import "Shared/Canvas/Canvas.h"
#import "NowPlayingBar.h"

static const CGFloat kCardRadius = 26;
static char kGlassKey, kAppleBarKey, kHiddenNativeKey;
static __weak UIVisualEffectView *sg_cardGlass;
static __weak UIView *sg_cardArtwork;
static __weak UIView *sg_barContainerView;
static __weak UIView *sg_appleMiniBar;
static UIViewPropertyAnimator *sg_barCollapseAnim;
static BOOL sg_barCollapsed;
static BOOL sg_inCoordinatedMorph;

static int sg_cachedAppleBars = -1;

static BOOL readAppleMusicBarsFromDefaults(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:SGRKeyAppleMusicStyle] != nil) {
        return [ud boolForKey:SGRKeyAppleMusicStyle];
    }
    return SGInt(SGRKeyBarStyle, 0) == 0;
}

BOOL SGRUsesAppleMusicBars(void) {
    if (sg_cachedAppleBars < 0) {
        sg_cachedAppleBars = readAppleMusicBarsFromDefaults() ? 1 : 0;
    }
    return sg_cachedAppleBars == 1;
}

static NSURL *highResArtURLForTrack(SPTPlayerTrack *track) {
    NSDictionary *meta = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    // 300px image_url is crisp for a 32-38pt mini bar circle without decoding 640-1000px bitmaps.
    NSString *raw = meta[@"image_url"] ?: meta[@"image_large_url"] ?: meta[@"image_xlarge_url"];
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

// UIView-backed gradient mask so UIKit animates its bounds/position with the exact same
// UIViewPropertyAnimator spring as _textWrap (zero unmasked text during expand or late pop-in).
@interface SGRMiniBarFadeMaskView : UIView
@end

@implementation SGRMiniBarFadeMaskView
+ (Class)layerClass { return CAGradientLayer.class; }
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    CAGradientLayer *g = (CAGradientLayer *)self.layer;
    g.colors = @[(id)UIColor.whiteColor.CGColor, (id)UIColor.whiteColor.CGColor, (id)UIColor.clearColor.CGColor];
    g.startPoint = CGPointMake(0.0, 0.5);
    g.endPoint = CGPointMake(1.0, 0.5);
    g.locations = @[@0.0, @0.84, @1.0];
    return self;
}
@end

@implementation SGRAppleMiniBar {
    UIVisualEffectView *_glassView;
    UIView *_trackClipHost;
    UIView *_outgoingSnapshot;
    UIImageView *_artworkView;
    AVPlayerLayer *_miniCanvasLayer;
    UIView *_textWrap;
    UIView *_textInner;
    SGRMiniBarFadeMaskView *_textFadeMaskView;
    UILabel *_titleLabel;
    UILabel *_artistLabel;
    UIButton *_playButton;
    UIButton *_nextButton;
    UITapGestureRecognizer *_openTap;
    UIPanGestureRecognizer *_swipePan;
    NSString *_lastTrackURI;
    NSInteger _lastPausedState;
    NSInteger _pendingSlideDir;
    CFTimeInterval _pendingSlideAt;
    BOOL _swipeCommitted;
    NSUInteger _trackTransitionGen;
    UIViewPropertyAnimator *_trackTransitionAnim;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.clipsToBounds = NO;

    // Unified iOS 26 Regular Interactive Liquid Glass capsule (UIGlassEffectStyleRegular, untinted)
    // matching the Home/Search pill and Library circle with adaptive frosted blur over bright covers.
    _glassView = [[UIVisualEffectView alloc] initWithEffect:SGInteractiveGlassEffect()];
    _glassView.frame = self.bounds;
    _glassView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _glassView.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glassView.backgroundColor = UIColor.clearColor;
    _glassView.contentView.backgroundColor = UIColor.clearColor;
    _glassView.alpha = 1.0;
    _glassView.userInteractionEnabled = YES;
    _glassView.contentView.clipsToBounds = YES;
    SGShapeGlass(_glassView, kCardRadius, YES);
    [self addSubview:_glassView];

    _openTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openFullPlayer)];
    _openTap.cancelsTouchesInView = NO;
    _openTap.delegate = self;
    [_glassView addGestureRecognizer:_openTap];

    _swipePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleCapsuleSwipe:)];
    _swipePan.maximumNumberOfTouches = 1;
    _swipePan.cancelsTouchesInView = YES;
    _swipePan.delaysTouchesBegan = NO;
    _swipePan.delegate = self;
    [_glassView addGestureRecognizer:_swipePan];
    [_openTap requireGestureRecognizerToFail:_swipePan];

    // Clipped track content host (artwork + title + artist) anchored left of Play/Pause & Next
    // so directional slide + crossfade track transitions stay neatly clipped inside the pill.
    _trackClipHost = [UIView new];
    _trackClipHost.backgroundColor = UIColor.clearColor;
    _trackClipHost.clipsToBounds = YES;
    _trackClipHost.userInteractionEnabled = NO;
    [_glassView.contentView addSubview:_trackClipHost];

    _artworkView = [UIImageView new];
    _artworkView.contentMode = UIViewContentModeScaleAspectFill;
    _artworkView.clipsToBounds = YES;
    _artworkView.backgroundColor = UIColor.clearColor;
    _artworkView.userInteractionEnabled = NO;
    _miniCanvasLayer = [AVPlayerLayer layer];
    _miniCanvasLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    _miniCanvasLayer.opacity = 0.0f;
    [_artworkView.layer addSublayer:_miniCanvasLayer];
    [_trackClipHost addSubview:_artworkView];

    _textWrap = [UIView new];
    _textWrap.userInteractionEnabled = NO;
    _textWrap.clipsToBounds = YES;
    _textFadeMaskView = [[SGRMiniBarFadeMaskView alloc] initWithFrame:CGRectZero];
    _textWrap.maskView = _textFadeMaskView;
    [_trackClipHost addSubview:_textWrap];

    _textInner = [UIView new];
    _textInner.userInteractionEnabled = NO;
    _textInner.backgroundColor = UIColor.clearColor;
    [_textWrap addSubview:_textInner];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.lineBreakMode = NSLineBreakByClipping;
    _titleLabel.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.45].CGColor;
    _titleLabel.layer.shadowOpacity = 1.0f;
    _titleLabel.layer.shadowRadius = 2.5;
    _titleLabel.layer.shadowOffset = CGSizeMake(0.0, 0.5);
    [_textInner addSubview:_titleLabel];

    _artistLabel = [UILabel new];
    _artistLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    _artistLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    _artistLabel.lineBreakMode = NSLineBreakByClipping;
    _artistLabel.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.42].CGColor;
    _artistLabel.layer.shadowOpacity = 1.0f;
    _artistLabel.layer.shadowRadius = 2.0;
    _artistLabel.layer.shadowOffset = CGSizeMake(0.0, 0.5);
    [_textInner addSubview:_artistLabel];

    // Constant 17pt glyph configuration across compact & expanded so buttons never blur/rescale mid-morph.
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightBold];
    _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _playButton.tintColor = UIColor.whiteColor;
    _playButton.imageView.contentMode = UIViewContentModeCenter;
    _playButton.accessibilityLabel = @"Play or Pause";
    _playButton.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.45].CGColor;
    _playButton.layer.shadowOpacity = 1.0f;
    _playButton.layer.shadowRadius = 2.5;
    _playButton.layer.shadowOffset = CGSizeMake(0.0, 0.5);
    [_playButton setImage:[UIImage systemImageNamed:@"play.fill" withConfiguration:cfg] forState:UIControlStateNormal];
    [_playButton addTarget:self action:@selector(tapPlayPause) forControlEvents:UIControlEventTouchUpInside];
    [_glassView.contentView addSubview:_playButton];

    _nextButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _nextButton.tintColor = UIColor.whiteColor;
    _nextButton.imageView.contentMode = UIViewContentModeCenter;
    _nextButton.accessibilityLabel = @"Next track";
    _nextButton.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.45].CGColor;
    _nextButton.layer.shadowOpacity = 1.0f;
    _nextButton.layer.shadowRadius = 2.5;
    _nextButton.layer.shadowOffset = CGSizeMake(0.0, 0.5);
    [_nextButton setImage:[UIImage systemImageNamed:@"forward.fill" withConfiguration:cfg] forState:UIControlStateNormal];
    [_nextButton addTarget:self action:@selector(tapNext) forControlEvents:UIControlEventTouchUpInside];
    [_glassView.contentView addSubview:_nextButton];

    SGAddPlayerStateObserver(self);
    [[SGCanvasManager shared] registerSurface:_miniCanvasLayer role:SGCanvasSurfaceMiniBar];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(artworkUpdated)
                                               name:SGRNowPlayingArtworkDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(syncMiniBarCanvas)
                                               name:SGCanvasDidUpdateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(syncMiniBarCanvas)
                                               name:SGCanvasCacheDidUpdateNotification object:nil];
    [self syncFromState:SGPlayerState()];
    return self;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _swipePan) {
        CGPoint v = [_swipePan velocityInView:self];
        CGPoint t = [_swipePan translationInView:self];
        CGFloat ax = fabs(v.x) > 1.0 ? fabs(v.x) : fabs(t.x);
        CGFloat ay = fabs(v.y) > 1.0 ? fabs(v.y) : fabs(t.y);
        return ax > ay * 1.15 && ax > 0.0;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer == _openTap) {
        UIView *v = touch.view;
        if ([v isDescendantOfView:_playButton] || [v isDescendantOfView:_nextButton]) return NO;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    if (gestureRecognizer == _swipePan || other == _swipePan) return NO;
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    if (gestureRecognizer == _swipePan && other != _openTap && [other isKindOfClass:UIPanGestureRecognizer.class]) {
        return YES;
    }
    return NO;
}

- (void)dealloc {
    [self cancelTrackTransitionCleanup];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [[SGCanvasManager shared] unregisterSurfaceForRole:SGCanvasSurfaceMiniBar];
}

- (void)syncMiniBarCanvas {
    BOOL visible = (self.window != nil && !self.hidden && self.alpha > 0.01);
    [[SGCanvasManager shared] setSurfaceVisible:visible role:SGCanvasSurfaceMiniBar];
    SGCanvasLayoutSquareLayer(_miniCanvasLayer, _artworkView, _artworkView.layer.cornerRadius);
    BOOL show = visible && [[SGCanvasManager shared] isRoleActiveAndReady:SGCanvasSurfaceMiniBar];
    float target = show ? 1.0f : 0.0f;
    if (fabsf(_miniCanvasLayer.opacity - target) > 0.01f) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _miniCanvasLayer.opacity = target;
        [CATransaction commit];
    }
}

- (void)artworkUpdated {
    dispatch_block_t run = ^{
        NSString *uri = nil;
        UIImage *hd = SGRNowPlayingArtwork(&uri, NULL);
        if (hd) {
            _artworkView.image = hd;
            if (uri.length) [[SGCanvasManager shared] provideStaticCoverImage:hd forTrackURI:uri];
        }
    };
    if (NSThread.isMainThread) run();
    else dispatch_async(dispatch_get_main_queue(), run);
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && !SGAppIsBackgrounded()) {
        [self syncFromState:SGPlayerState()];
    }
    [self syncMiniBarCanvas];
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (SGAppIsBackgrounded()) return;
    if (NSThread.isMainThread) [self syncFromState:state];
    else dispatch_async(dispatch_get_main_queue(), ^{ [self syncFromState:state]; });
}

- (UIView *)buildOutgoingTrackSnapshot {
    CGRect clipBounds = _trackClipHost.bounds;
    if (clipBounds.size.width < 20.0 || clipBounds.size.height < 20.0) return nil;
    UIView *snap = [[UIView alloc] initWithFrame:clipBounds];
    snap.backgroundColor = UIColor.clearColor;
    snap.userInteractionEnabled = NO;
    snap.clipsToBounds = YES;

    if (_artworkView.image) {
        UIImageView *artCopy = [[UIImageView alloc] initWithFrame:_artworkView.frame];
        artCopy.image = _artworkView.image;
        artCopy.contentMode = UIViewContentModeScaleAspectFill;
        artCopy.clipsToBounds = YES;
        artCopy.layer.cornerRadius = _artworkView.layer.cornerRadius;
        artCopy.alpha = _artworkView.alpha;
        [snap addSubview:artCopy];
    }

    UIView *textWrapCopy = [[UIView alloc] initWithFrame:_textWrap.frame];
    textWrapCopy.backgroundColor = UIColor.clearColor;
    textWrapCopy.clipsToBounds = YES;
    SGRMiniBarFadeMaskView *maskCopy = [[SGRMiniBarFadeMaskView alloc] initWithFrame:textWrapCopy.bounds];
    textWrapCopy.maskView = maskCopy;

    UILabel *tCopy = [[UILabel alloc] initWithFrame:_titleLabel.frame];
    tCopy.text = _titleLabel.text;
    tCopy.font = _titleLabel.font;
    tCopy.textColor = _titleLabel.textColor;
    tCopy.lineBreakMode = NSLineBreakByClipping;
    tCopy.alpha = _textInner.alpha;
    [textWrapCopy addSubview:tCopy];

    if (!_compact && _artistLabel.text.length) {
        UILabel *aCopy = [[UILabel alloc] initWithFrame:_artistLabel.frame];
        aCopy.text = _artistLabel.text;
        aCopy.font = _artistLabel.font;
        aCopy.textColor = _artistLabel.textColor;
        aCopy.lineBreakMode = NSLineBreakByClipping;
        aCopy.alpha = _artistLabel.alpha * _textInner.alpha;
        [textWrapCopy addSubview:aCopy];
    }
    [snap addSubview:textWrapCopy];
    return snap;
}

- (void)cancelTrackTransitionCleanup {
    if (_trackTransitionAnim) {
        [_trackTransitionAnim stopAnimation:YES];
        _trackTransitionAnim = nil;
    }
    if (_outgoingSnapshot) {
        [_outgoingSnapshot removeFromSuperview];
        _outgoingSnapshot = nil;
    }
}

- (void)runIncomingTrackSlideWithDirection:(NSInteger)dir outgoingSnapshot:(UIView *)outgoing {
    [self cancelTrackTransitionCleanup];
    NSUInteger gen = ++_trackTransitionGen;
    _swipeCommitted = NO;

    CGFloat slide = _compact ? 22.0 : 28.0;
    if (outgoing) {
        _outgoingSnapshot = outgoing;
        [_trackClipHost insertSubview:outgoing belowSubview:_artworkView];
    }

    CGAffineTransform inStart = CGAffineTransformMakeTranslation(-dir * slide, 0);
    _artworkView.transform = inStart;
    _textInner.transform = inStart;
    _artworkView.alpha = 0.0;
    _textInner.alpha = 0.0;

    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.86 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.32 timingParameters:timing];
    __weak typeof(self) weakSelf = self;
    [anim addAnimations:^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong) return;
        if (strong->_outgoingSnapshot) {
            strong->_outgoingSnapshot.transform = CGAffineTransformMakeTranslation(dir * slide, 0);
            strong->_outgoingSnapshot.alpha = 0.0;
        }
        strong->_artworkView.transform = CGAffineTransformIdentity;
        strong->_textInner.transform = CGAffineTransformIdentity;
        strong->_artworkView.alpha = 1.0;
        strong->_textInner.alpha = 1.0;
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong->_trackTransitionGen != gen) return;
        strong->_trackTransitionAnim = nil;
        if (strong->_outgoingSnapshot) {
            [strong->_outgoingSnapshot removeFromSuperview];
            strong->_outgoingSnapshot = nil;
        }
        strong->_artworkView.transform = CGAffineTransformIdentity;
        strong->_textInner.transform = CGAffineTransformIdentity;
        strong->_artworkView.alpha = 1.0;
        strong->_textInner.alpha = 1.0;
    }];
    _trackTransitionAnim = anim;
    [anim startAnimation];
}

- (void)syncFromState:(SPTPlayerState *)state {
    if (SGAppIsBackgrounded()) return;
    SPTPlayerTrack *track = state.track;
    NSString *uri = SGURIString(track.URI);
    BOOL trackChanged = (uri.length > 0 && _lastTrackURI.length > 0 && ![uri isEqualToString:_lastTrackURI]);

    // Capture outgoing visual snapshot BEFORE mutating labels/artwork so non-swipe skips & clicks
    // animate cleanly with a directional slide + crossfade (rapid skips coalesce cleanly).
    BOOL shouldAnimateSwap = trackChanged && self.window != nil && !self.hidden && self.alpha > 0.01 && !SGRReduceMotion();
    NSInteger slideDir = -1;
    UIView *outgoingSnap = nil;
    if (shouldAnimateSwap) {
        CFTimeInterval now = CACurrentMediaTime();
        if (_pendingSlideDir != 0 && (now - _pendingSlideAt) < 1.2) {
            slideDir = _pendingSlideDir;
        }
        _pendingSlideDir = 0;
        if (!_swipeCommitted) {
            outgoingSnap = [self buildOutgoingTrackSnapshot];
        }
    }

    NSString *title = track.trackTitle;
    if (title.length) {
        if (![_titleLabel.text isEqualToString:title]) _titleLabel.text = title;
        NSString *artist = track.artistName ?: @"";
        if (![_artistLabel.text isEqualToString:artist]) _artistLabel.text = artist;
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
    NSInteger pausedState = state.isPaused ? 1 : 0;
    if (_lastPausedState != pausedState + 1) {
        _lastPausedState = pausedState + 1;
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightBold];
        [_playButton setImage:[UIImage systemImageNamed:state.isPaused ? @"play.fill" : @"pause.fill" withConfiguration:cfg]
                     forState:UIControlStateNormal];
        [_nextButton setImage:[UIImage systemImageNamed:@"forward.fill" withConfiguration:cfg]
                     forState:UIControlStateNormal];
    }

    // Reuse SGRNowPlayingArtwork (already fetched by SGRBridges) to avoid duplicate full-res downloads.
    NSString *artURI = nil;
    UIImage *hd = SGRNowPlayingArtwork(&artURI, NULL);
    if (hd && (!uri.length || [artURI isEqualToString:uri]) && _artworkView.image != hd) {
        _artworkView.image = hd;
    }
    if (uri.length && ![uri isEqualToString:_lastTrackURI]) {
        _lastTrackURI = [uri copy];
        if (!(hd && [artURI isEqualToString:uri])) {
            NSURL *url = highResArtURLForTrack(track);
            if (url && !SGAppIsBackgrounded()) {
                __weak typeof(self) weakSelf = self;
                SGCacheFetchArtwork(url, ^(UIImage *img) {
                    __strong typeof(self) strong = weakSelf;
                    if (strong && img && [strong->_lastTrackURI isEqualToString:uri]) {
                        strong->_artworkView.image = img;
                        [[SGCanvasManager shared] provideStaticCoverImage:img forTrackURI:uri];
                    }
                });
            }
        }
    }

    if (shouldAnimateSwap) {
        [self runIncomingTrackSlideWithDirection:slideDir outgoingSnapshot:outgoingSnap];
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
    _pendingSlideDir = -1;
    _pendingSlideAt = CACurrentMediaTime();
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(skipToNextTrackWithOptions:)]) [player skipToNextTrackWithOptions:nil];
    else if ([player respondsToSelector:@selector(skipToNextTrack)]) [player skipToNextTrack];
    SGPlayFeedback(SGFeedbackSkip);
}

- (void)tapPrevious {
    _pendingSlideDir = 1;
    _pendingSlideAt = CACurrentMediaTime();
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(skipToPreviousTrackWithOptions:)]) [player skipToPreviousTrackWithOptions:nil];
    SGPlayFeedback(SGFeedbackSkip);
}

- (void)animateTrackContentResetWithDirection:(NSInteger)dir {
    __weak typeof(self) weakSelf = self;
    if (dir != 0) {
        [self cancelTrackTransitionCleanup];
        NSUInteger gen = ++_trackTransitionGen;
        _swipeCommitted = YES;
        CGFloat slide = _compact ? 22.0 : 28.0;
        [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionAllowUserInteraction animations:^{
            __strong typeof(weakSelf) strong = weakSelf;
            if (!strong) return;
            CGAffineTransform outTx = CGAffineTransformMakeTranslation(dir * slide, 0);
            strong->_artworkView.transform = outTx;
            strong->_textInner.transform = outTx;
            strong->_artworkView.alpha = 0.0;
            strong->_textInner.alpha = 0.0;
        } completion:nil];
        // Safety fallback if Spotify rejects the skip (e.g. end of queue or restart-track on Prev):
        // smoothly spring the current track back into place so the capsule can never stay blank.
        NSString *uriBefore = [_lastTrackURI copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strong = weakSelf;
            if (!strong || strong->_trackTransitionGen != gen) return;
            if ([strong->_lastTrackURI isEqualToString:uriBefore]) {
                [strong runIncomingTrackSlideWithDirection:dir outgoingSnapshot:nil];
            }
        });
        return;
    }
    _swipeCommitted = NO;
    [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong) return;
        strong->_artworkView.transform = CGAffineTransformIdentity;
        strong->_textInner.transform = CGAffineTransformIdentity;
        strong->_artworkView.alpha = 1.0;
        strong->_textInner.alpha = 1.0;
    } completion:nil];
}

- (void)handleCapsuleSwipe:(UIPanGestureRecognizer *)pan {
    CGPoint t = [pan translationInView:self];
    CGPoint v = [pan velocityInView:self];
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        CGFloat maxShift = _compact ? 22.0 : 30.0;
        CGFloat dx = t.x * 0.45;
        if (dx > maxShift) dx = maxShift + (dx - maxShift) * 0.2;
        else if (dx < -maxShift) dx = -maxShift + (dx + maxShift) * 0.2;
        CGFloat fade = 1.0 - MIN(0.45, fabs(dx) / (maxShift * 1.6));
        CGAffineTransform tx = CGAffineTransformMakeTranslation(dx, 0);
        _artworkView.transform = tx;
        _textInner.transform = tx;
        _artworkView.alpha = fade;
        _textInner.alpha = fade;
        return;
    }

    if (pan.state == UIGestureRecognizerStateEnded) {
        CGFloat throwX = t.x + v.x * 0.14;
        CGFloat threshold = _compact ? 24.0 : 32.0;
        if (throwX <= -threshold) {
            [self tapNext];
            [self animateTrackContentResetWithDirection:-1];
            return;
        }
        if (throwX >= threshold) {
            [self tapPrevious];
            [self animateTrackContentResetWithDirection:1];
            return;
        }
    }
    [self animateTrackContentResetWithDirection:0];
}

- (void)openFullPlayer {
    SGPlayFeedback(SGFeedbackGrab);
    triggerSpotifyBarOpen(self.spotifyBarView);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (b.size.width < 60 || b.size.height < 30) return;

    // Keep the initial UIGlassEffect + capsule UICornerConfiguration untouched across layout passes;
    // _glassView resizes via autoresizingMask during animations to avoid conflicting bounds writes.
    if (UIView.inheritedAnimationDuration <= 0.0 && !CGRectEqualToRect(_glassView.frame, b)) {
        _glassView.frame = b;
    }

    // Keep content comfortably inset from the curved Liquid Glass lens rim, and keep button
    // bounds constant across compact/expanded so glyphs never reshape or blur mid-spring.
    CGFloat artSide = _compact ? 32.0 : 36.0;
    CGFloat artX = _compact ? 9.0 : 8.0;
    CGFloat artMidY = round((b.size.height - artSide) / 2.0) + artSide / 2.0;
    _artworkView.bounds = CGRectMake(0, 0, artSide, artSide);
    _artworkView.center = CGPointMake(artX + artSide / 2.0, artMidY);
    CGFloat artRadius = artSide / 2.0;
    if (fabs(_artworkView.layer.cornerRadius - artRadius) > 0.01) {
        _artworkView.layer.cornerRadius = artRadius;
    }
    SGCanvasLayoutSquareLayer(_miniCanvasLayer, _artworkView, artRadius);
    [self syncMiniBarCanvas];

    static const CGFloat kBtnW = 32.0;
    static const CGFloat kBtnH = 40.0;
    CGFloat rightPad = _compact ? 10.0 : 14.0;
    CGFloat btnGap = 2.0;
    CGFloat midY = b.size.height / 2.0;
    CGRect btnBounds = CGRectMake(0, 0, kBtnW, kBtnH);
    if (!CGRectEqualToRect(_nextButton.bounds, btnBounds)) _nextButton.bounds = btnBounds;
    if (!CGRectEqualToRect(_playButton.bounds, btnBounds)) _playButton.bounds = btnBounds;
    _nextButton.center = CGPointMake(b.size.width - rightPad - kBtnW / 2.0, midY);
    _playButton.center = CGPointMake(b.size.width - rightPad - kBtnW - btnGap - kBtnW / 2.0, midY);

    CGFloat tx = artX + artSide + (_compact ? 8.0 : 11.0);
    CGFloat playLeft = b.size.width - rightPad - kBtnW * 2.0 - btnGap;
    CGRect clipFrame = CGRectMake(0.0, 0.0, MAX(40.0, playLeft - 2.0), b.size.height);
    if (!CGRectEqualToRect(_trackClipHost.frame, clipFrame)) _trackClipHost.frame = clipFrame;
    CGFloat tw = MAX(20.0, playLeft - tx - 6.0);
    _textWrap.bounds = CGRectMake(0, 0, tw, b.size.height);
    _textWrap.center = CGPointMake(tx + tw / 2.0, midY);
    _textInner.bounds = _textWrap.bounds;
    _textInner.center = CGPointMake(tw / 2.0, midY);

    // Keep _textFadeMaskView attached as _textWrap.maskView and sized directly via UIView frame/bounds
    // (NO setDisableActions:YES) so it interpolates with the exact same spring as _textWrap on every frame.
    if (_textWrap.maskView != _textFadeMaskView) _textWrap.maskView = _textFadeMaskView;
    if (!CGRectEqualToRect(_textFadeMaskView.frame, _textWrap.bounds)) {
        _textFadeMaskView.frame = _textWrap.bounds;
    }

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
    // Anchor strictly to the live window-locked Tab Bar top minus a fixed 6pt gap so the
    // Mini Player and Tab Bar move as one rigid unit and can never drift apart or hit the pill.
    CGRect tabFrame = SGRTabBarExpandedPillFrameIn(container);
    if (!CGRectIsNull(tabFrame) && tabFrame.size.height >= 40.0) {
        CGFloat y = round(CGRectGetMinY(tabFrame) - pillH - 6.0);
        return CGRectMake(inset, y, MAX(140.0, w - inset * 2.0), pillH);
    }
    CGFloat y = MAX(0.0, round(container.bounds.size.height - pillH - 6.0));
    return CGRectMake(inset, y, MAX(140.0, w - inset * 2.0), pillH);
}

void SGRNowPlayingBarApplyCoordinatedState(BOOL collapsed) {
    if (!SGRUsesAppleMusicBars()) collapsed = NO;
    sg_barCollapsed = collapsed;
    sg_inCoordinatedMorph = YES;
    UIView *container = sg_barContainerView;
    SGRAppleMiniBar *mini = (SGRAppleMiniBar *)sg_appleMiniBar;
    if (!container || !mini) return;
    CGRect target = appleBarTargetFrame(container, collapsed);
    if (!CGAffineTransformIsIdentity(mini.transform)) mini.transform = CGAffineTransformIdentity;
    mini.compact = collapsed;
    mini.frame = target;
    [mini layoutIfNeeded];
}

void SGRNowPlayingBarFinishCoordinatedState(BOOL collapsed) {
    if (!SGRUsesAppleMusicBars()) collapsed = NO;
    sg_barCollapsed = collapsed;
    sg_inCoordinatedMorph = NO;
    UIView *container = sg_barContainerView;
    SGRAppleMiniBar *mini = (SGRAppleMiniBar *)sg_appleMiniBar;
    if (!container || !mini) return;
    if (!CGAffineTransformIsIdentity(mini.transform)) mini.transform = CGAffineTransformIdentity;
    CGRect target = appleBarTargetFrame(container, collapsed);
    BOOL needsUpdate = (mini.compact != collapsed) || !CGRectEqualToRect(mini.frame, target);
    if (needsUpdate) {
        [UIView performWithoutAnimation:^{
            mini.compact = collapsed;
            mini.frame = target;
            [mini layoutIfNeeded];
        }];
    }
}

void SGRNowPlayingBarSetCollapsed(BOOL collapsed, BOOL animated) {
    if (!SGRUsesAppleMusicBars()) collapsed = NO;
    if (sg_barCollapsed == collapsed) return;
    sg_barCollapsed = collapsed;
    UIView *container = sg_barContainerView;
    SGRAppleMiniBar *mini = (SGRAppleMiniBar *)sg_appleMiniBar;
    if (!container || !mini) return;

    CGRect targetFrame = appleBarTargetFrame(container, collapsed);
    if (!animated || UIAccessibilityIsReduceMotionEnabled() || SGPowerIsThrottled() || SGAppIsBackgrounded()) {
        SGRNowPlayingBarFinishCoordinatedState(collapsed);
        return;
    }
    [sg_barCollapseAnim stopAnimation:YES];
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.90 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.36 timingParameters:timing];
    [anim addAnimations:^{
        if (!CGAffineTransformIsIdentity(mini.transform)) mini.transform = CGAffineTransformIdentity;
        mini.compact = collapsed;
        mini.frame = targetFrame;
        [mini layoutIfNeeded];
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        if (sg_barCollapseAnim == anim) sg_barCollapseAnim = nil;
        SGRNowPlayingBarFinishCoordinatedState(sg_barCollapsed);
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

static char kClassicCanvasLayerKey;

static void syncClassicBarCanvas(UIView *artView) {
    if (!artView || SGRUsesAppleMusicBars()) return;
    AVPlayerLayer *layer = objc_getAssociatedObject(artView, &kClassicCanvasLayerKey);
    if (!layer) {
        layer = [AVPlayerLayer layer];
        layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        layer.opacity = 0.0f;
        [artView.layer addSublayer:layer];
        objc_setAssociatedObject(artView, &kClassicCanvasLayerKey, layer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [[SGCanvasManager shared] registerSurface:layer role:SGCanvasSurfaceMiniBar];
    } else if (layer.superlayer != artView.layer) {
        [artView.layer addSublayer:layer];
    }
    SGCanvasLayoutSquareLayer(layer, artView, artView.layer.cornerRadius);
    BOOL visible = (artView.window != nil && !artView.hidden && artView.alpha > 0.01);
    [[SGCanvasManager shared] setSurfaceVisible:visible role:SGCanvasSurfaceMiniBar];
    BOOL show = visible && [[SGCanvasManager shared] isRoleActiveAndReady:SGCanvasSurfaceMiniBar];
    float target = show ? 1.0f : 0.0f;
    if (fabsf(layer.opacity - target) > 0.01f) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.opacity = target;
        [CATransaction commit];
    }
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
    if (sg_cardArtwork) syncClassicBarCanvas(sg_cardArtwork);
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

static void hideNativeContainerSubview(UIView *sub) {
    if (!sub) return;
    if (sub.alpha != 0.0) sub.alpha = 0.0;
    if (!sub.layer.mask) sub.layer.mask = [CALayer layer];
    sub.userInteractionEnabled = NO;
    sub.accessibilityElementsHidden = YES;
    objc_setAssociatedObject(sub, &kHiddenNativeKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void restoreNativeContainerSubview(UIView *sub) {
    if (!sub || ![objc_getAssociatedObject(sub, &kHiddenNativeKey) boolValue]) return;
    if (sub.layer.mask) sub.layer.mask = nil;
    sub.alpha = 1.0;
    sub.userInteractionEnabled = YES;
    sub.accessibilityElementsHidden = NO;
    objc_setAssociatedObject(sub, &kHiddenNativeKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void styleNowPlayingBar(UIViewController *container) {
    UIViewController *barVC = container.childViewControllers.firstObject;
    UIView *bar = barVC.viewIfLoaded ?: container.view;
    BOOL appleStyle = SGRUsesAppleMusicBars();
    sgr_nowPlayingRoot = appleStyle ? nil : bar;
    sgr_stripNowPlayingRoot = !appleStyle;
    sg_barContainerView = container.view;
    container.view.clipsToBounds = NO;

    SGRAppleMiniBar *mini = objc_getAssociatedObject(container.view, &kAppleBarKey);

    if (appleStyle) {
        container.view.backgroundColor = UIColor.clearColor;
        container.view.layer.backgroundColor = NULL;
        UIVisualEffectView *oldGlass = objc_getAssociatedObject(container.view, &kGlassKey);
        if (oldGlass) {
            [oldGlass removeFromSuperview];
            objc_setAssociatedObject(container.view, &kGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        BOOL created = NO;
        if (!mini) {
            CGRect initialFrame = appleBarTargetFrame(container.view, sg_barCollapsed);
            mini = [[SGRAppleMiniBar alloc] initWithFrame:initialFrame];
            mini.compact = sg_barCollapsed;
            objc_setAssociatedObject(container.view, &kAppleBarKey, mini, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            created = YES;
        }
        // Hide all native Spotify background/container subviews so no square-cornered card bleeds through.
        for (UIView *sub in container.view.subviews) {
            if (sub == mini || [sub isKindOfClass:SGRAppleMiniBar.class]) continue;
            hideNativeContainerSubview(sub);
        }
        if (bar != container.view && bar != mini) hideNativeContainerSubview(bar);

        mini.spotifyBarView = bar;
        if (created || !mini.artworkView.image) [mini syncFromState:SGPlayerState()];
        mini.hidden = NO;
        if (mini.superview != container.view) [container.view addSubview:mini];
        else if (container.view.subviews.lastObject != mini) [container.view bringSubviewToFront:mini];
        [mini syncMiniBarCanvas];
        sg_appleMiniBar = mini;
        sg_cardGlass = mini.glassView;
        sg_cardArtwork = mini.artworkView;
        if (!sg_inCoordinatedMorph && (!sg_barCollapseAnim || sg_barCollapseAnim.state != UIViewAnimatingStateActive)) {
            mini.compact = sg_barCollapsed;
            CGRect target = appleBarTargetFrame(container.view, sg_barCollapsed);
            BOOL frameChanged = !CGRectEqualToRect(mini.frame, target);
            if (frameChanged && CGAffineTransformIsIdentity(mini.transform)) mini.frame = target;
            if (created || frameChanged) SGRRefreshTabBarBackdrop();
        }
        return;
    }

    // Spotify Classic glass bar style
    if (mini) {
        mini.hidden = YES;
        [mini removeFromSuperview];
    }
    for (UIView *sub in container.view.subviews) {
        if (sub == mini || [sub isKindOfClass:SGRAppleMiniBar.class]) continue;
        restoreNativeContainerSubview(sub);
    }
    if (bar != container.view) {
        restoreNativeContainerSubview(bar);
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
    static char kRegularClassicBarKey;
    if (!objc_getAssociatedObject(glass, &kRegularClassicBarKey)) {
        glass.effect = SGGlassEffect();
        glass.backgroundColor = UIColor.clearColor;
        glass.contentView.backgroundColor = UIColor.clearColor;
        objc_setAssociatedObject(glass, &kRegularClassicBarKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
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

UIView *SGRNowPlayingBarHitTest(UIView *fromView, CGPoint point, UIEvent *event) {
    SGRAppleMiniBar *mini = (SGRAppleMiniBar *)sg_appleMiniBar;
    UIView *container = sg_barContainerView;
    if (!fromView || !mini || !mini.window || mini.hidden || mini.alpha <= 0.01 || !mini.userInteractionEnabled) return nil;
    for (UIView *v = container; v && ![v isKindOfClass:UIWindow.class]; v = v.superview) {
        if (v.hidden || v.alpha <= 0.01) return nil;
    }
    CGPoint pt = [mini convertPoint:point fromView:fromView];
    if (![mini pointInside:pt withEvent:event]) return nil;
    return [mini hitTest:pt withEvent:event];
}

// Ensure taps & swipes reach the window-anchored Apple Music miniplayer pill in both
// expanded and contracted states even if Spotify's container bounds shift slightly.
%hook UIView
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (%orig) return YES;
    if (SGRUsesAppleMusicBars() && self == sg_barContainerView && SGRNowPlayingBarHitTest(self, point, event) != nil) {
        return YES;
    }
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (SGRUsesAppleMusicBars() && self == sg_barContainerView) {
        UIView *hit = SGRNowPlayingBarHitTest(self, point, event);
        if (hit) return hit;
    }
    return %orig;
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(__unused NSNotification *note) {
        sg_cachedAppleBars = readAppleMusicBarsFromDefaults() ? 1 : 0;
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:SGCanvasDidUpdateNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        if (!SGRUsesAppleMusicBars() && sg_cardArtwork) syncClassicBarCanvas(sg_cardArtwork);
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:SGCanvasCacheDidUpdateNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        if (!SGRUsesAppleMusicBars() && sg_cardArtwork) syncClassicBarCanvas(sg_cardArtwork);
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillEnterForegroundNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        SGRAppleMiniBar *mini = (SGRAppleMiniBar *)sg_appleMiniBar;
        if (mini && mini.window) [mini syncFromState:SGPlayerState()];
    }];
    %init;
    SGRequireClasses(@[
        @"_TtC18NowPlaying_BarImpl36NowPlayingBarContainerViewController",
        @"_TtC18NowPlaying_BarImpl27NowPlayingBarViewController",
    ]);
}

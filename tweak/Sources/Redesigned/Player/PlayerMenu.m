#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/AudioEffects/AudioEffectsPage.h"
#import "Shared/Canvas/Canvas.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Player.h"
#import "PlayerLyricsTools.h"
#import "PlayerQueue.h"
#import "PlayerMenu.h"

static void fireNativeMore(UIView *nativeBtn) {
    if (!nativeBtn) return;
    if ([nativeBtn isKindOfClass:UIControl.class]) {
        [(UIControl *)nativeBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
        return;
    }
    SGForEachView(nativeBtn, ^(UIView *v) {
        if ([v isKindOfClass:UIControl.class]) {
            [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
    });
}

@interface SGRGlassMenuItem : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL highlightedTint;
@property (nonatomic) BOOL separatorAbove;
@property (nonatomic) BOOL swipeable;
@property (nonatomic, copy) void (^action)(void);
@property (nonatomic, copy) void (^onSwipe)(NSInteger direction); // +1 = swipe right (next), -1 = swipe left (prev)
@end

@implementation SGRGlassMenuItem
@end

@interface SGRGlassQuickAction : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic) BOOL active;
@property (nonatomic, copy) void (^action)(void);
@end

@implementation SGRGlassQuickAction
@end

@interface SGRGlassQuickTile : UIControl
@property (nonatomic, strong) SGRGlassQuickAction *quickAction;
@end

@implementation SGRGlassQuickTile {
    UIImageView *_icon;
    UILabel *_label;
}

- (instancetype)initWithQuickAction:(SGRGlassQuickAction *)qa {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _quickAction = qa;
    self.layer.cornerRadius = 14.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.backgroundColor = qa.active ? [UIColor colorWithWhite:1 alpha:0.20] : [UIColor colorWithWhite:1 alpha:0.08];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightMedium];
    _icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:qa.symbol withConfiguration:cfg]];
    _icon.contentMode = UIViewContentModeCenter;
    _icon.tintColor = qa.active ? SGRAccent() : UIColor.whiteColor;
    _icon.userInteractionEnabled = NO;
    [self addSubview:_icon];

    _label = [UILabel new];
    _label.text = qa.title;
    _label.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    _label.textColor = qa.active ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.84];
    _label.textAlignment = NSTextAlignmentCenter;
    _label.userInteractionEnabled = NO;
    [self addSubview:_label];
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    if (highlighted) {
        self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.26];
    } else {
        self.backgroundColor = _quickAction.active ? [UIColor colorWithWhite:1 alpha:0.20] : [UIColor colorWithWhite:1 alpha:0.08];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _icon.frame = CGRectMake(0, 7, b.size.width, 22);
    _label.frame = CGRectMake(4, 31, b.size.width - 8, 15);
}

@end

@interface SGRGlassMenuRow : UIControl <UIGestureRecognizerDelegate>
@property (nonatomic, strong) SGRGlassMenuItem *item;
@property (nonatomic, readonly) UIPanGestureRecognizer *swipePan;
- (void)setDetailText:(NSString *)text animatedDirection:(NSInteger)direction;
@end

@implementation SGRGlassMenuRow {
    UIImageView *_icon;
    UIImageView *_swipeHint;
    UIView *_textContainer;
    UILabel *_title;
    UIView *_detailClip;
    UILabel *_detail;
    UILabel *_outgoingDetail;
    UIView *_sep;
    UIPanGestureRecognizer *_swipePan;
    UIImpactFeedbackGenerator *_swipeHaptic;
}

- (instancetype)initWithItem:(SGRGlassMenuItem *)item {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _item = item;
    self.enabled = item.enabled;

    if (item.separatorAbove) {
        _sep = [UIView new];
        _sep.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
        _sep.userInteractionEnabled = NO;
        [self addSubview:_sep];
    }

    _textContainer = [UIView new];
    _textContainer.backgroundColor = UIColor.clearColor;
    _textContainer.userInteractionEnabled = NO;
    [self addSubview:_textContainer];

    _title = [UILabel new];
    _title.text = item.title;
    _title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _title.textColor = item.enabled ? UIColor.whiteColor : SGRTertiary();
    _title.lineBreakMode = NSLineBreakByTruncatingTail;
    _title.userInteractionEnabled = NO;
    [_textContainer addSubview:_title];

    if (item.detail.length || item.swipeable) {
        _detailClip = [UIView new];
        _detailClip.backgroundColor = UIColor.clearColor;
        _detailClip.clipsToBounds = YES;
        _detailClip.userInteractionEnabled = NO;
        [_textContainer addSubview:_detailClip];

        _detail = [UILabel new];
        _detail.text = item.detail;
        _detail.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
        _detail.textColor = item.highlightedTint ? SGRAccent() : [UIColor colorWithWhite:1 alpha:0.62];
        _detail.lineBreakMode = NSLineBreakByTruncatingTail;
        _detail.userInteractionEnabled = NO;
        [_detailClip addSubview:_detail];
    }

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.5 weight:UIImageSymbolWeightMedium];
    _icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:item.symbol withConfiguration:cfg]];
    _icon.contentMode = UIViewContentModeCenter;
    _icon.tintColor = item.highlightedTint ? SGRAccent() : (item.enabled ? [UIColor colorWithWhite:1 alpha:0.90] : SGRTertiary());
    _icon.userInteractionEnabled = NO;
    [self addSubview:_icon];

    if (item.swipeable) {
        UIImageSymbolConfiguration *hintCfg = [UIImageSymbolConfiguration configurationWithPointSize:10.5 weight:UIImageSymbolWeightSemibold];
        _swipeHint = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.left.arrow.right" withConfiguration:hintCfg]];
        _swipeHint.contentMode = UIViewContentModeCenter;
        _swipeHint.tintColor = [UIColor colorWithWhite:1 alpha:0.38];
        _swipeHint.userInteractionEnabled = NO;
        [self addSubview:_swipeHint];

        _swipePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipePan:)];
        _swipePan.maximumNumberOfTouches = 1;
        _swipePan.cancelsTouchesInView = YES;
        _swipePan.delegate = self;
        [self addGestureRecognizer:_swipePan];
    }
    return self;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _swipePan) {
        CGPoint v = [_swipePan velocityInView:self];
        // Strictly gate to mostly-horizontal gestures so vertical scrolling of the menu
        // UIScrollView is NEVER hijacked or delayed.
        return fabs(v.x) > fabs(v.y) * 1.45 && fabs(v.x) > 20.0;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    if (gestureRecognizer == _swipePan) return NO;
    return NO;
}

- (void)handleSwipePan:(UIPanGestureRecognizer *)pan {
    CGPoint trans = [pan translationInView:self];
    CGPoint vel = [pan velocityInView:self];
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            self.highlighted = NO;
            _swipeHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_swipeHaptic prepare];
            break;
        case UIGestureRecognizerStateChanged: {
            self.highlighted = NO;
            CGFloat tx = MAX(-22.0, MIN(22.0, trans.x * 0.28));
            _textContainer.transform = CGAffineTransformMakeTranslation(tx, 0);
            break;
        }
        case UIGestureRecognizerStateEnded: {
            NSInteger dir = 0;
            if (trans.x >= 26.0 || (vel.x >= 220.0 && trans.x > 6.0)) {
                dir = +1; // Swipe Right -> next enabled provider
            } else if (trans.x <= -26.0 || (vel.x <= -220.0 && trans.x < -6.0)) {
                dir = -1; // Swipe Left -> previous enabled provider
            }
            [UIView animateWithDuration:0.26
                                  delay:0
                 usingSpringWithDamping:0.82
                  initialSpringVelocity:0.4
                                options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                self->_textContainer.transform = CGAffineTransformIdentity;
            } completion:nil];
            if (dir != 0) {
                [_swipeHaptic impactOccurred];
                if (_item.onSwipe) _item.onSwipe(dir);
            }
            _swipeHaptic = nil;
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            [UIView animateWithDuration:0.22
                                  delay:0
                 usingSpringWithDamping:0.86
                  initialSpringVelocity:0
                                options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                self->_textContainer.transform = CGAffineTransformIdentity;
            } completion:nil];
            _swipeHaptic = nil;
            break;
        }
        default:
            break;
    }
}

- (void)setDetailText:(NSString *)text animatedDirection:(NSInteger)direction {
    if (!_detail || !_detailClip) return;
    NSString *nextText = text ?: @"";
    if (direction == 0 && [nextText isEqualToString:(_detail.text ?: @"")]) return;
    _item.detail = nextText;

    if (direction == 0 || SGRReduceMotion() || _detailClip.bounds.size.width < 10.0) {
        if (_outgoingDetail) {
            [_outgoingDetail removeFromSuperview];
            _outgoingDetail = nil;
        }
        [UIView transitionWithView:_detail
                          duration:(SGRReduceMotion() ? 0.0 : 0.18)
                           options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                        animations:^{
            self->_detail.text = nextText;
            self->_detail.alpha = 1.0;
            self->_detail.transform = CGAffineTransformIdentity;
        } completion:nil];
        return;
    }

    // Cancel any in-flight outgoing label from a rapid previous flick cleanly.
    if (_outgoingDetail) {
        [_outgoingDetail.layer removeAllAnimations];
        [_outgoingDetail removeFromSuperview];
        _outgoingDetail = nil;
    }

    UILabel *outgoing = [[UILabel alloc] initWithFrame:_detail.frame];
    outgoing.text = _detail.text;
    outgoing.font = _detail.font;
    outgoing.textColor = _detail.textColor;
    outgoing.lineBreakMode = _detail.lineBreakMode;
    outgoing.userInteractionEnabled = NO;
    [_detailClip addSubview:outgoing];
    _outgoingDetail = outgoing;

    CGFloat slideDist = 28.0;
    // Direction +1 (swipe right) slides old out to the right and new in from the left;
    // Direction -1 (swipe left) slides old out to the left and new in from the right.
    CGFloat outShift = (direction > 0) ? slideDist : -slideDist;
    CGFloat inStart = -outShift;

    [_detail.layer removeAllAnimations];
    _detail.text = nextText;
    _detail.transform = CGAffineTransformMakeTranslation(inStart, 0);
    _detail.alpha = 0.0;

    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.24
                          delay:0
         usingSpringWithDamping:0.88
          initialSpringVelocity:0.35
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        outgoing.transform = CGAffineTransformMakeTranslation(outShift, 0);
        outgoing.alpha = 0.0;
        self->_detail.transform = CGAffineTransformIdentity;
        self->_detail.alpha = 1.0;
    } completion:^(__unused BOOL finished) {
        [outgoing removeFromSuperview];
        __strong typeof(weakSelf) strong = weakSelf;
        if (strong && strong->_outgoingDetail == outgoing) strong->_outgoingDetail = nil;
    }];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? [UIColor colorWithWhite:1 alpha:0.12] : UIColor.clearColor;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (_sep) _sep.frame = CGRectMake(16, 0, b.size.width - 32, 0.5);
    CGFloat rightEdge = b.size.width - 16.0;
    _icon.frame = CGRectMake(rightEdge - 24.0, round((b.size.height - 24.0) / 2.0), 24.0, 24.0);
    CGFloat trailingStop = CGRectGetMinX(_icon.frame) - 8.0;
    if (_swipeHint) {
        _swipeHint.frame = CGRectMake(trailingStop - 16.0, round((b.size.height - 16.0) / 2.0), 16.0, 16.0);
        trailingStop = CGRectGetMinX(_swipeHint.frame) - 6.0;
    }
    CGFloat tx = 16.0;
    CGFloat tw = MAX(40.0, trailingStop - tx);
    if (!CGRectEqualToRect(_textContainer.bounds, CGRectMake(0, 0, tw, b.size.height))) {
        _textContainer.bounds = CGRectMake(0, 0, tw, b.size.height);
    }
    _textContainer.center = CGPointMake(tx + tw / 2.0, b.size.height / 2.0);

    if (_detailClip && _detail) {
        CGFloat totalH = 20.0 + 2.0 + 16.0;
        CGFloat topY = round((b.size.height - totalH) / 2.0);
        _title.frame = CGRectMake(0, topY, tw, 20.0);
        CGRect clipRect = CGRectMake(0, topY + 21.0, tw, 17.0);
        if (!CGRectEqualToRect(_detailClip.frame, clipRect)) {
            _detailClip.frame = clipRect;
        }
        if (CGAffineTransformIsIdentity(_detail.transform)) {
            _detail.frame = CGRectMake(0, 0, tw, 17.0);
        }
    } else {
        _title.frame = CGRectMake(0, round((b.size.height - 20.0) / 2.0), tw, 20.0);
    }
}

@end

@interface SGRGlassMenuOverlay : UIView
@property (nonatomic, weak) UIView *nativeMore;
@end

static __weak SGRGlassMenuOverlay *sg_activeMenu;

@implementation SGRGlassMenuOverlay {
    UIControl *_scrim;
    UIView *_panel;
    UIVisualEffectView *_glass;
    UIView *_quickHeader;
    UIView *_quickSep;
    UIScrollView *_scrollView;
    NSArray<SGRGlassMenuRow *> *_rows;
    __weak SGRGlassMenuRow *_lyricsSourceRow;
    NSString *_swipedTrackID;
    NSString *_swipedProviderKey;
    CGRect _anchorFrame;
    BOOL _dismissing;
}

- (instancetype)initWithFrame:(CGRect)frame
                       anchor:(CGRect)anchor
                 quickActions:(NSArray<SGRGlassQuickAction *> *)quickActions
                        items:(NSArray<SGRGlassMenuItem *> *)items {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _anchorFrame = anchor;
    _swipedTrackID = SGKaraokePlayingTrack();

    _scrim = [[UIControl alloc] initWithFrame:self.bounds];
    _scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // Ultra-light dimming scrim so live lyrics remain clearly visible behind the glass popover
    // while flicking through Lyrics Source providers.
    _scrim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.06];
    _scrim.alpha = 0;
    [_scrim addTarget:self action:@selector(dismiss) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_scrim];

    CGFloat panelW = MIN(288.0, frame.size.width - 28.0);
    CGFloat quickH = quickActions.count ? 64.0 : 0.0;
    CGFloat padV = 6.0;
    CGFloat contentH = padV;
    for (SGRGlassMenuItem *it in items) {
        contentH += (it.detail.length || it.swipeable) ? 54.0 : 46.0;
    }
    contentH += padV;

    UIEdgeInsets safe = UIEdgeInsetsZero;
    UIWindow *keyWin = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { keyWin = w; break; }
            }
            if (keyWin) break;
        }
    }
    if (keyWin) safe = keyWin.safeAreaInsets;
    CGFloat maxPanelH = MAX(220.0, frame.size.height - MAX(48.0, safe.top + 12.0) - MAX(28.0, safe.bottom + 12.0) - 24.0);
    CGFloat panelH = MIN(quickH + contentH, maxPanelH);

    CGFloat rightEdge = MIN(frame.size.width - 14.0, CGRectGetMaxX(anchor));
    CGFloat x = MAX(14.0, rightEdge - panelW);
    BOOL openUpward = (CGRectGetMidY(anchor) > frame.size.height * 0.48);
    CGFloat y = openUpward ? (CGRectGetMinY(anchor) - panelH - 8.0) : (CGRectGetMaxY(anchor) + 8.0);
    CGFloat minY = MAX(52.0, safe.top + 8.0);
    CGFloat maxY = MAX(minY, frame.size.height - MAX(24.0, safe.bottom + 10.0) - panelH);
    y = MAX(minY, MIN(maxY, y));

    _panel = [[UIView alloc] initWithFrame:CGRectMake(x, y, panelW, panelH)];
    _panel.layer.shadowColor = UIColor.blackColor.CGColor;
    _panel.layer.shadowOpacity = 0.40f;
    _panel.layer.shadowRadius = 26.0;
    _panel.layer.shadowOffset = CGSizeMake(0, 12);
    _panel.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_panel.bounds cornerRadius:24.0].CGPath;

    _glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.frame = _panel.bounds;
    _glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _glass.alpha = 1.0;
    SGShapeGlass(_glass, 24.0, NO);
    [_panel addSubview:_glass];

    if (quickActions.count) {
        _quickHeader = [[UIView alloc] initWithFrame:CGRectMake(0, 0, panelW, quickH)];
        _quickHeader.backgroundColor = UIColor.clearColor;
        CGFloat padH = 10.0;
        CGFloat gap = 6.0;
        CGFloat tileW = floor((panelW - padH * 2.0 - gap * (quickActions.count - 1)) / (CGFloat)quickActions.count);
        CGFloat tileH = 50.0;
        for (NSUInteger i = 0; i < quickActions.count; i++) {
            SGRGlassQuickTile *tile = [[SGRGlassQuickTile alloc] initWithQuickAction:quickActions[i]];
            tile.frame = CGRectMake(padH + i * (tileW + gap), 8.0, tileW, tileH);
            [tile addTarget:self action:@selector(quickTileTapped:) forControlEvents:UIControlEventTouchUpInside];
            [_quickHeader addSubview:tile];
        }
        [_glass.contentView addSubview:_quickHeader];

        _quickSep = [[UIView alloc] initWithFrame:CGRectMake(14.0, quickH - 0.5, panelW - 28.0, 0.5)];
        _quickSep.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
        [_glass.contentView addSubview:_quickSep];
    }

    CGFloat scrollH = MAX(40.0, panelH - quickH);
    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectMake(0, quickH, panelW, scrollH)];
    _scrollView.backgroundColor = UIColor.clearColor;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.alwaysBounceVertical = (contentH > scrollH + 1.0);
    _scrollView.scrollEnabled = (contentH > scrollH + 1.0);
    _scrollView.delaysContentTouches = NO;
    _scrollView.canCancelContentTouches = YES;
    _scrollView.contentSize = CGSizeMake(panelW, contentH);
    [_glass.contentView addSubview:_scrollView];

    NSMutableArray<SGRGlassMenuRow *> *built = [NSMutableArray arrayWithCapacity:items.count];
    CGFloat cursorY = padV;
    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < items.count; i++) {
        SGRGlassMenuItem *it = items[i];
        CGFloat rowH = (it.detail.length || it.swipeable) ? 54.0 : 46.0;
        if (it.swipeable && !it.onSwipe) {
            it.onSwipe = ^(NSInteger dir) {
                [weakSelf handleLyricsSourceSwipe:dir];
            };
        }
        SGRGlassMenuRow *row = [[SGRGlassMenuRow alloc] initWithItem:it];
        row.frame = CGRectMake(0, cursorY, panelW, rowH);
        [row addTarget:self action:@selector(rowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_scrollView addSubview:row];
        [built addObject:row];
        if (it.swipeable) {
            _lyricsSourceRow = row;
            if (row.swipePan) {
                [_scrollView.panGestureRecognizer requireGestureRecognizerToFail:row.swipePan];
            }
        }
        cursorY += rowH;
    }
    _rows = built;
    [self addSubview:_panel];

    // Anchor right at the ⋯ button corner (bottom-right when opening up, top-right when opening down).
    CGRect f = _panel.frame;
    _panel.layer.anchorPoint = CGPointMake(0.90, openUpward ? 0.96 : 0.04);
    _panel.frame = f;

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleLiveLyricsStatusUpdate)
                                               name:SGLyricsStatusDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleLiveLyricsStatusUpdate)
                                               name:@"spotifyglass.spicy.playerStateDidChange"
                                             object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (NSString *)resolveCurrentProviderKeyForTrack:(NSString *)trackID enabled:(NSArray<NSString *> *)enabled {
    if (_swipedProviderKey.length && [trackID isEqualToString:_swipedTrackID]) {
        return _swipedProviderKey;
    }
    NSString *overrideKey = SGLyricsProviderOverrideForTrack(trackID);
    if (overrideKey.length) return overrideKey;
    SGSpicyLyricDocument *doc = SGSpicyDocumentForTrack(trackID);
    if (doc.sourceId.length) {
        if ([doc.sourceId isEqualToString:@"apple_music"] && [enabled containsObject:@"spicy"]) return @"spicy";
        return doc.sourceId;
    }
    NSString *credit = SGLyricsCreditFor(trackID);
    if (credit.length) {
        for (NSString *k in enabled) {
            if ([SGLyricsProviderFor(k).name isEqualToString:credit]) return k;
        }
    }
    return nil;
}

- (void)handleLyricsSourceSwipe:(NSInteger)direction {
    NSString *trackID = SGKaraokePlayingTrack();
    if (!trackID.length) return;
    NSArray<NSString *> *enabled = SGLyricsOrder();
    if (!enabled.count) return;

    if (![trackID isEqualToString:_swipedTrackID]) {
        _swipedTrackID = trackID;
        _swipedProviderKey = nil;
    }

    NSString *currentKey = [self resolveCurrentProviderKeyForTrack:trackID enabled:enabled];
    NSUInteger idx = currentKey.length ? [enabled indexOfObject:currentKey] : NSNotFound;
    NSUInteger nextIdx = 0;
    if (idx != NSNotFound) {
        if (direction > 0) {
            nextIdx = (idx + 1) % enabled.count;
        } else {
            nextIdx = (idx + enabled.count - 1) % enabled.count;
        }
    } else {
        nextIdx = (direction > 0) ? 0 : (enabled.count - 1);
    }

    NSString *targetKey = enabled[nextIdx];
    _swipedTrackID = trackID;
    _swipedProviderKey = targetKey;

    NSString *targetName = SGLyricsProviderFor(targetKey).name ?: targetKey;
    NSString *loadingText = [NSString stringWithFormat:@"%@ · Loading...", targetName];
    [_lyricsSourceRow setDetailText:loadingText animatedDirection:direction];

    // Switch immediately: cancels any in-flight prior fetch via monotonic requestToken, persists
    // the per-track override in SQLite, and refreshes live lyrics behind the open menu.
    SGLyricsSwitchProviderForTrack(trackID, targetKey);
}

- (void)handleLiveLyricsStatusUpdate {
    if (_dismissing || !_lyricsSourceRow) return;
    NSString *trackID = SGKaraokePlayingTrack();
    if (![trackID isEqualToString:_swipedTrackID]) {
        _swipedTrackID = trackID;
        _swipedProviderKey = nil;
    }
    NSString *summary = SGLyricsCurrentSourceSummary(trackID);
    [_lyricsSourceRow setDetailText:summary animatedDirection:0];
}

- (void)presentAnimated {
    if (SGRReduceMotion()) {
        _scrim.alpha = 1;
        _panel.alpha = 1;
        _panel.transform = CGAffineTransformIdentity;
        return;
    }
    _panel.alpha = 0;
    _panel.transform = CGAffineTransformMakeScale(0.84, 0.84);
    [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_scrim.alpha = 1;
        self->_panel.alpha = 1;
    } completion:nil];
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.84 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.34 timingParameters:timing];
    [anim addAnimations:^{
        self->_panel.transform = CGAffineTransformIdentity;
    }];
    [anim startAnimation];
}

- (void)dismissWithCompletion:(void (^)(void))done {
    if (_dismissing) return;
    _dismissing = YES;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (SGRReduceMotion()) {
        [self removeFromSuperview];
        if (done) done();
        return;
    }
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.92 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.22 timingParameters:timing];
    [anim addAnimations:^{
        self->_scrim.alpha = 0;
        self->_panel.alpha = 0;
        self->_panel.transform = CGAffineTransformMakeScale(0.86, 0.86);
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        [self removeFromSuperview];
        if (done) done();
    }];
    [anim startAnimation];
}

- (void)dismiss {
    [self dismissWithCompletion:nil];
}

- (void)quickTileTapped:(SGRGlassQuickTile *)tile {
    SGPlayFeedback(SGFeedbackToggle);
    void (^act)(void) = tile.quickAction.action;
    [self dismissWithCompletion:^{
        if (act) act();
    }];
}

- (void)rowTapped:(SGRGlassMenuRow *)row {
    SGPlayFeedback(SGFeedbackToggle);
    void (^act)(void) = row.item.action;
    [self dismissWithCompletion:^{
        if (act) act();
    }];
}

@end

static void presentModalNav(UIViewController *vc, BOOL sheetDetents) {
    UIViewController *top = SGTopController();
    if (!top || !vc) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.navigationBar.barStyle = UIBarStyleBlack;
    nav.navigationBar.tintColor = UIColor.whiteColor;
    if (sheetDetents) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        if (sheet) {
            sheet.detents = @[
                UISheetPresentationControllerDetent.mediumDetent,
                UISheetPresentationControllerDetent.largeDetent,
            ];
            sheet.prefersGrabberVisible = YES;
            sheet.prefersScrollingExpandsWhenScrolledToEdge = YES;
            sheet.preferredCornerRadius = 26.0;
        }
    }
    __weak UINavigationController *weakNav = nav;
    UIAction *close = [UIAction actionWithHandler:^(__unused UIAction *a) {
        [weakNav dismissViewControllerAnimated:YES completion:nil];
    }];
    vc.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone primaryAction:close];
    [top presentViewController:nav animated:YES completion:nil];
}

static SGRGlassMenuItem *makeItem(NSString *title, NSString *detail, NSString *symbol, BOOL enabled, BOOL tint, BOOL sep, void (^action)(void)) {
    SGRGlassMenuItem *it = [SGRGlassMenuItem new];
    it.title = title;
    it.detail = detail;
    it.symbol = symbol;
    it.enabled = enabled;
    it.highlightedTint = tint;
    it.separatorAbove = sep;
    it.action = action;
    return it;
}

static void shareCurrentTrack(UIView *anchor) {
    SPTPlayerTrack *track = SGPlayerState().track;
    NSString *uri = track ? SGURIString(track.URI) : nil;
    NSArray<NSString *> *parts = [uri componentsSeparatedByString:@":"];
    NSURL *url = (parts.count >= 3 && [parts[1] isEqualToString:@"track"])
        ? [NSURL URLWithString:[NSString stringWithFormat:@"https://open.spotify.com/track/%@", parts[2]]]
        : nil;
    NSMutableArray *activityItems = [NSMutableArray array];
    if (track.trackTitle.length && track.artistName.length) {
        [activityItems addObject:[NSString stringWithFormat:@"%@ — %@", track.trackTitle, track.artistName]];
    }
    if (url) [activityItems addObject:url];
    if (!activityItems.count) return;
    UIViewController *top = SGTopController();
    if (!top) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:activityItems applicationActivities:nil];
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    if (vc.popoverPresentationController && anchor) {
        vc.popoverPresentationController.sourceView = anchor;
        vc.popoverPresentationController.sourceRect = anchor.bounds;
    }
    [top presentViewController:vc animated:YES completion:nil];
}

UIMenu *SGRPlayerBuildMoreMenu(UIView *anchorButton, UIView *nativeMoreButton) {
    __weak UIView *weakAnchor = anchorButton;
    __weak UIView *weakNative = nativeMoreButton;

    UIDeferredMenuElement *provider = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        BOOL lyricsOpen = SGRPlayerLyricsOpen();
        BOOL queueOpen = SGRPlayerQueueOpen();
        NSString *hapticsStatus = SGMusicHapticsMenuStatus();
        BOOL musicHapticsOn = ![hapticsStatus isEqualToString:@"Off"];
        BOOL sleepOn = SGRSleepTimerActive();
        NSString *dspSummary = SGDSPSummary();
        NSString *playingTrackID = SGKaraokePlayingTrack();
        NSString *lyricsSourceStatus = SGLyricsCurrentSourceSummary(playingTrackID);
        NSString *lyricsTimingStatus = SGLyricsTimingOffsetMenuSummary(playingTrackID);
        BOOL timingAdjusted = (SGLyricsEffectiveTimingOffsetMs(playingTrackID) != 0);

        // Top inline icon row (Chroma / Apple Music compact quick actions).
        UIAction *quickLyrics = [UIAction actionWithTitle:@"Lyrics"
                                                    image:[UIImage systemImageNamed:(lyricsOpen ? @"quote.bubble.fill" : @"quote.bubble")]
                                               identifier:nil
                                                  handler:^(__unused UIAction *a) {
            SGRPlayerToggleLyrics();
        }];
        UIAction *quickQueue = [UIAction actionWithTitle:@"Queue"
                                                   image:[UIImage systemImageNamed:@"list.bullet"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            SGRPlayerToggleQueue();
        }];
        UIAction *quickShare = [UIAction actionWithTitle:@"Share"
                                                   image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            shareCurrentTrack(weakAnchor);
        }];
        UIMenu *quickRow = [UIMenu menuWithTitle:@""
                                           image:nil
                                      identifier:nil
                                         options:UIMenuOptionsDisplayInline
                                        children:@[quickLyrics, quickQueue, quickShare]];
        if (@available(iOS 16.0, *)) {
            quickRow.preferredElementSize = UIMenuElementSizeSmall;
        }

        // Standard vertical Prism / track options.
        UIAction *audioRoute = [UIAction actionWithTitle:@"Audio Route & Quality"
                                                   image:[UIImage systemImageNamed:@"hifispeaker.fill"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            SGRPlayerPresentAudioRoutePopover();
        }];
        UIAction *dsp = [UIAction actionWithTitle:@"Audio Effects"
                                            image:[UIImage systemImageNamed:@"waveform"]
                                       identifier:nil
                                          handler:^(__unused UIAction *a) {
            presentModalNav(SGDSPSettingsPage(), NO);
        }];
        dsp.subtitle = dspSummary;

        UIAction *haptics = [UIAction actionWithTitle:@"Music Haptics"
                                                image:[UIImage systemImageNamed:@"iphone.radiowaves.left.and.right"]
                                           identifier:nil
                                              handler:^(__unused UIAction *a) {
            SGPlayFeedback(SGFeedbackSheet);
            presentModalNav(SGMusicHapticsSettingsPage(), YES);
        }];
        haptics.subtitle = hapticsStatus;
        haptics.state = musicHapticsOn ? UIMenuElementStateOn : UIMenuElementStateOff;

        UIAction *lyricsSource = [UIAction actionWithTitle:@"Lyrics Source"
                                                     image:[UIImage systemImageNamed:@"text.quote"]
                                                identifier:nil
                                                   handler:^(__unused UIAction *a) {
            SGPlayFeedback(SGFeedbackSheet);
            SGRPlayerPresentLyricsSourceSheet();
        }];
        lyricsSource.subtitle = lyricsSourceStatus;

        UIAction *lyricsTiming = [UIAction actionWithTitle:@"Lyrics Timing"
                                                     image:[UIImage systemImageNamed:@"timer"]
                                                identifier:nil
                                                   handler:^(__unused UIAction *a) {
            SGRPlayerPresentLyricsTimingTray();
        }];
        lyricsTiming.subtitle = lyricsTimingStatus;
        lyricsTiming.state = timingAdjusted ? UIMenuElementStateOn : UIMenuElementStateOff;

        UIAction *sleep = [UIAction actionWithTitle:@"Sleep Timer"
                                              image:[UIImage systemImageNamed:@"moon.fill"]
                                         identifier:nil
                                            handler:^(__unused UIAction *a) {
            SGRPlayerPresentSleepTimerPicker(weakAnchor);
        }];
        sleep.subtitle = sleepOn ? SGRSleepTimerSummary() : @"Off";
        sleep.state = sleepOn ? UIMenuElementStateOn : UIMenuElementStateOff;

        if (lyricsOpen) quickLyrics.state = UIMenuElementStateOn;
        if (queueOpen) quickQueue.state = UIMenuElementStateOn;

        // Native Spotify track options fallback section.
        UIAction *native = [UIAction actionWithTitle:@"Spotify Track Options"
                                               image:[UIImage systemImageNamed:@"ellipsis.circle"]
                                          identifier:nil
                                             handler:^(__unused UIAction *a) {
            fireNativeMore(weakNative);
        }];
        native.subtitle = @"Add to Playlist, Queue & more";
        UIMenu *fallbackSection = [UIMenu menuWithTitle:@""
                                                  image:nil
                                             identifier:nil
                                                options:UIMenuOptionsDisplayInline
                                               children:@[native]];

        // Optional Pin / Download Animated Artwork action when current track has a Canvas.
        NSMutableArray<UIMenuElement *> *menuItems = [NSMutableArray arrayWithArray:@[quickRow, lyricsSource, lyricsTiming, audioRoute, dsp, haptics, sleep]];
        SGCanvasManager *cm = [SGCanvasManager shared];
        if (SGCanvasEnabled() && cm.currentAsset) {
            BOOL pinned = [cm isCurrentAssetPinned];
            UIAction *pinArt = [UIAction actionWithTitle:(pinned ? @"Unpin Animated Artwork" : @"Pin Animated Artwork")
                                                   image:[UIImage systemImageNamed:(pinned ? @"pin.slash.fill" : @"pin.fill")]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
                SGPlayFeedback(SGFeedbackAdd);
                [[SGCanvasManager shared] togglePinCurrentAssetWithCompletion:nil];
            }];
            pinArt.subtitle = pinned ? @"Saved permanently" : @"Save offline (exempt from cache limit)";
            if (pinned) pinArt.state = UIMenuElementStateOn;
            [menuItems addObject:pinArt];
        }
        [menuItems addObject:fallbackSection];

        completion(menuItems);
    }];

    return [UIMenu menuWithChildren:@[provider]];
}

static SGRGlassQuickAction *makeQuickAction(NSString *title, NSString *symbol, BOOL active, void (^action)(void)) {
    SGRGlassQuickAction *qa = [SGRGlassQuickAction new];
    qa.title = title;
    qa.symbol = symbol;
    qa.active = active;
    qa.action = action;
    return qa;
}

void SGRPlayerPresentGlassMenu(UIView *anchorButton, UIView *nativeMoreButton) {
    UIWindow *window = anchorButton.window;
    if (!window) {
        fireNativeMore(nativeMoreButton);
        return;
    }
    if (sg_activeMenu.superview) {
        [sg_activeMenu dismiss];
        return;
    }

    BOOL lyricsOpen = SGRPlayerLyricsOpen();
    BOOL queueOpen = SGRPlayerQueueOpen();
    NSString *hapticsStatus = SGMusicHapticsMenuStatus();
    BOOL musicHapticsOn = ![hapticsStatus isEqualToString:@"Off"];
    BOOL sleepOn = SGRSleepTimerActive();
    NSString *dspSummary = SGDSPSummary();
    NSString *playingTrackID = SGKaraokePlayingTrack();
    NSString *lyricsSourceStatus = SGLyricsCurrentSourceSummary(playingTrackID);
    NSString *lyricsTimingStatus = SGLyricsTimingOffsetMenuSummary(playingTrackID);
    BOOL timingAdjusted = (SGLyricsEffectiveTimingOffsetMs(playingTrackID) != 0);

    __weak UIView *weakAnchor = anchorButton;
    __weak UIView *weakNative = nativeMoreButton;

    NSArray<SGRGlassQuickAction *> *quickActions = @[
        makeQuickAction(@"Lyrics", lyricsOpen ? @"quote.bubble.fill" : @"quote.bubble", lyricsOpen, ^{
            SGRPlayerToggleLyrics();
        }),
        makeQuickAction(@"Queue", @"list.bullet", queueOpen, ^{
            SGRPlayerToggleQueue();
        }),
        makeQuickAction(@"Share", @"square.and.arrow.up", NO, ^{
            shareCurrentTrack(weakAnchor);
        }),
    ];

    SGRGlassMenuItem *lyricsSourceItem = makeItem(@"Lyrics Source", lyricsSourceStatus, @"text.quote", YES, NO, NO, ^{
        SGPlayFeedback(SGFeedbackSheet);
        SGRPlayerPresentLyricsSourceSheet();
    });
    lyricsSourceItem.swipeable = YES;

    NSMutableArray<SGRGlassMenuItem *> *items = [NSMutableArray arrayWithArray:@[
        lyricsSourceItem,
        makeItem(@"Lyrics Timing", lyricsTimingStatus, @"timer", YES, timingAdjusted, NO, ^{
            SGRPlayerPresentLyricsTimingTray();
        }),
        makeItem(@"Audio Route & Quality", nil, @"hifispeaker.fill", YES, NO, NO, ^{
            SGRPlayerPresentAudioRoutePopover();
        }),
        makeItem(@"Audio Effects", dspSummary, @"waveform", YES, ![dspSummary isEqualToString:@"Off"], NO, ^{
            presentModalNav(SGDSPSettingsPage(), NO);
        }),
        makeItem(@"Music Haptics", hapticsStatus, @"iphone.radiowaves.left.and.right",
                 YES, musicHapticsOn, NO, ^{
            SGPlayFeedback(SGFeedbackSheet);
            presentModalNav(SGMusicHapticsSettingsPage(), YES);
        }),
        makeItem(@"Sleep Timer", sleepOn ? SGRSleepTimerSummary() : @"Off", @"moon.fill",
                 YES, sleepOn, NO, ^{
            SGRPlayerPresentSleepTimerPicker(weakAnchor);
        }),
    ]];

    SGCanvasManager *cm = [SGCanvasManager shared];
    if (SGCanvasEnabled() && cm.currentAsset) {
        BOOL pinned = [cm isCurrentAssetPinned];
        [items addObject:makeItem(pinned ? @"Unpin Animated Artwork" : @"Pin Animated Artwork",
                                  pinned ? @"Saved permanently" : @"Save offline",
                                  pinned ? @"pin.slash.fill" : @"pin.fill",
                                  YES, pinned, NO, ^{
            SGPlayFeedback(SGFeedbackAdd);
            [[SGCanvasManager shared] togglePinCurrentAssetWithCompletion:nil];
        })];
    }

    [items addObject:makeItem(@"Spotify Track Options", @"Add to Playlist, Queue & more", @"ellipsis.circle", YES, NO, YES, ^{
        fireNativeMore(weakNative);
    })];

    CGRect anchorRect = [anchorButton convertRect:anchorButton.bounds toView:window];
    SGRGlassMenuOverlay *overlay = [[SGRGlassMenuOverlay alloc] initWithFrame:window.bounds
                                                                       anchor:anchorRect
                                                                 quickActions:quickActions
                                                                        items:items];
    overlay.nativeMore = nativeMoreButton;
    [window addSubview:overlay];
    sg_activeMenu = overlay;
    SGPlayFeedback(SGFeedbackToggle);
    [overlay presentAnimated];
}

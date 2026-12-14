// Player redesign: Apple Music top pull-down grabber handle, with the ⋯ action button moved down
// beside the song title & Add button (so it rides cleanly up beside the thumbnail when Lyrics or
// Inline Queue opens, matching Apple Music).
#import <objc/message.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"
#import "PlayerMenu.h"

static char kCloseKey, kMoreKey, kGrabberKey, kMovedMoreKey, kAddKey, kTitleLabelKey, kMaxWidthKey, kZeroWidthKey, kLastRoomKey, kLastOpenKey, kOrigLeftFadeKey, kLastMaskScrollingKey;
static __weak UIView *sg_nativeMoreButton;
static __weak UIView *sg_infoHost;
static __weak UIView *sg_titleElementRef;
static CGFloat sg_lastAllowedWidth;
static NSTimer *sg_marqueeTimer;

static void enforceZeroWidth(UIView *view) {
    if (!view) return;
    NSLayoutConstraint *zw = objc_getAssociatedObject(view, &kZeroWidthKey);
    if (!zw) {
        zw = [view.widthAnchor constraintEqualToConstant:0];
        zw.priority = UILayoutPriorityRequired - 1;
        objc_setAssociatedObject(view, &kZeroWidthKey, zw, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!zw.active) zw.active = YES;
}

static CGRect visualRectForButton(UIView *arranged, UIView *host) {
    if (!arranged || !host) return CGRectZero;
    CGRect outer = SGFrameIn(arranged, host);
    __block CGRect best = CGRectNull;
    SGForEachView(arranged, ^(UIView *v) {
        if (v == arranged || v.hidden || v.alpha < 0.01) return;
        CGFloat w = v.bounds.size.width, h = v.bounds.size.height;
        if (w < 8 || h < 8 || w >= arranged.bounds.size.width - 2.0) return;
        if ([v isKindOfClass:UIImageView.class] || v.subviews.count == 0) {
            CGRect r = SGFrameIn(v, host);
            if (CGRectIsNull(best) || r.size.width < best.size.width) best = r;
        }
    });
    if (!CGRectIsNull(best) && best.size.width > 0) return best;
    return outer.size.width >= 38.0 ? CGRectInset(outer, 10.0, 0.0) : outer;
}

static BOOL marqueeIsScrolling(UIView *marquee) {
    if (!marquee) return NO;
    __block BOOL scrolling = NO;
    SGForEachView(marquee, ^(UIView *child) {
        if (scrolling) return;
        if ([child isKindOfClass:UIScrollView.class]) {
            UIScrollView *sv = (UIScrollView *)child;
            CALayer *pres = sv.layer.presentationLayer ?: sv.layer;
            if (fabs(sv.contentOffset.x) > 1.0 || fabs(pres.bounds.origin.x) > 1.0) {
                scrolling = YES;
                return;
            }
        }
        CALayer *pres = child.layer.presentationLayer ?: child.layer;
        if (fabs(pres.affineTransform.tx) > 1.0 || fabs(child.transform.tx) > 1.0) {
            scrolling = YES;
            return;
        }
        if ([child isKindOfClass:UILabel.class] || child.layer.animationKeys.count > 0) {
            if (pres.frame.origin.x < -1.0 || fabs(pres.position.x - child.layer.position.x) > 1.0) {
                scrolling = YES;
            }
        }
    });
    return scrolling;
}

static void syncGradientLayerLeftFade(CAGradientLayer *grad, BOOL scrolling, BOOL isPaused) {
    if (!grad || grad.colors.count < 3) return;
    // Only touch horizontal gradients (startPoint.x != endPoint.x).
    if (fabs(grad.endPoint.x - grad.startPoint.x) < 0.25) return;
    BOOL wantLeftFade = scrolling && !isPaused;
    NSNumber *prev = objc_getAssociatedObject(grad, &kLastMaskScrollingKey);
    if (prev && prev.boolValue == wantLeftFade && grad.colors.count == 4) return;
    objc_setAssociatedObject(grad, &kLastMaskScrollingKey, @(wantLeftFade), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSNumber *origLeft = objc_getAssociatedObject(grad, &kOrigLeftFadeKey);
    if (!origLeft) {
        CGFloat saved = 0.06;
        if (grad.locations.count >= 4) {
            CGFloat loc1 = grad.locations[1].doubleValue;
            if (loc1 > 0.005 && loc1 < 0.35) saved = loc1;
        }
        origLeft = @(saved);
        objc_setAssociatedObject(grad, &kOrigLeftFadeKey, origLeft, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    CGFloat rightStop = 0.90;
    if (grad.locations.count >= 4) rightStop = grad.locations[2].doubleValue;
    else if (grad.locations.count == 3) rightStop = grad.locations[1].doubleValue;
    rightStop = MAX(0.0, MIN(1.0, rightStop));

    id opaque = (id)UIColor.whiteColor.CGColor;
    id clear = (id)UIColor.clearColor.CGColor;
    id rightColor = grad.colors.lastObject ?: clear;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (wantLeftFade) {
        CGFloat leftStop = MIN(rightStop, origLeft.doubleValue);
        grad.colors = @[clear, opaque, opaque, rightColor];
        grad.locations = @[@0.0, @(leftStop), @(rightStop), @1.0];
    } else {
        grad.colors = @[opaque, opaque, opaque, rightColor];
        grad.locations = @[@0.0, @0.0, @(rightStop), @1.0];
    }
    [CATransaction commit];
}

static void syncInternalMarqueeMasks(UIView *marquee, BOOL scrolling, BOOL isPaused) {
    if (!marquee) return;
    if ([marquee.layer.mask isKindOfClass:CAGradientLayer.class]) {
        syncGradientLayerLeftFade((CAGradientLayer *)marquee.layer.mask, scrolling, isPaused);
    }
    SGForEachView(marquee, ^(UIView *v) {
        if ([v.layer isKindOfClass:CAGradientLayer.class]) {
            syncGradientLayerLeftFade((CAGradientLayer *)v.layer, scrolling, isPaused);
        }
        if ([v.layer.mask isKindOfClass:CAGradientLayer.class]) {
            syncGradientLayerLeftFade((CAGradientLayer *)v.layer.mask, scrolling, isPaused);
        }
    });
}

void SGRPlayerResetMarquee(UIView *element, BOOL paused) {
    if (!element) return;
    SGForEachView(element, ^(UIView *v) {
        if (![NSStringFromClass(v.class) containsString:@"MarqueeLabel"]) return;
        [NSObject cancelPreviousPerformRequestsWithTarget:v];
        SEL shutdownSel = NSSelectorFromString(@"shutdownLabel");
        SEL pauseSel = NSSelectorFromString(@"pauseLabel");
        if (shutdownSel && [v respondsToSelector:shutdownSel]) {
            ((void (*)(id, SEL))objc_msgSend)(v, shutdownSel);
        } else if (paused && pauseSel && [v respondsToSelector:pauseSel]) {
            ((void (*)(id, SEL))objc_msgSend)(v, pauseSel);
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [v.layer removeAllAnimations];
        SGForEachView(v, ^(UIView *child) {
            [NSObject cancelPreviousPerformRequestsWithTarget:child];
            [child.layer removeAllAnimations];
            if ([child isKindOfClass:UIScrollView.class]) {
                UIScrollView *sv = (UIScrollView *)child;
                if (fabs(sv.contentOffset.x) > 0.1) {
                    [sv setContentOffset:CGPointMake(0, sv.contentOffset.y) animated:NO];
                }
            }
            if (!CGAffineTransformIsIdentity(child.transform)) {
                child.transform = CGAffineTransformIdentity;
            }
            if ([child isKindOfClass:UILabel.class] && child.frame.origin.x < -0.5) {
                CGRect f = child.frame;
                f.origin.x = 0;
                child.frame = f;
            }
        });
        [CATransaction commit];
        syncInternalMarqueeMasks(v, NO, paused);
        if (!paused) {
            [v setNeedsLayout];
            [v layoutIfNeeded];
        }
    });
}

void SGRPlayerApplyMarqueeMask(UIView *element, CGFloat allowedWidth, BOOL isPaused) {
    if (!element) return;
    sg_titleElementRef = element;
    sg_lastAllowedWidth = allowedWidth;

    __block BOOL anyScrolling = NO;
    SGForEachView(element, ^(UIView *v) {
        if (![NSStringFromClass(v.class) containsString:@"MarqueeLabel"]) return;
        BOOL scrolling = !isPaused && marqueeIsScrolling(v);
        if (scrolling) anyScrolling = YES;
        syncInternalMarqueeMasks(v, scrolling, isPaused);
    });

    CGRect bounds = element.bounds;
    if (allowedWidth >= bounds.size.width - 0.5 || bounds.size.height < 1) {
        if (element.layer.mask) element.layer.mask = nil;
        return;
    }

    CAGradientLayer *mask = [element.layer.mask isKindOfClass:CAGradientLayer.class] ? (CAGradientLayer *)element.layer.mask : nil;
    if (!mask) {
        mask = [CAGradientLayer layer];
        mask.startPoint = CGPointMake(0, 0.5);
        mask.endPoint = CGPointMake(1, 0.5);
        element.layer.mask = mask;
    }

    BOOL wantLeftFade = anyScrolling && !isPaused;
    CGFloat rightFade = MIN(16.0, allowedWidth);
    CGFloat rightStop = allowedWidth > 0 ? MAX(0.0, (allowedWidth - rightFade) / allowedWidth) : 0.0;
    CGFloat leftFade = MIN(14.0, allowedWidth * 0.15);
    CGFloat leftStop = (wantLeftFade && allowedWidth > 0) ? MIN(rightStop, leftFade / allowedWidth) : 0.0;

    CGRect frame = CGRectMake(0, 0, MAX(0, allowedWidth), bounds.size.height);
    NSNumber *prevLeft = objc_getAssociatedObject(mask, &kLastMaskScrollingKey);
    if (CGRectEqualToRect(frame, mask.frame) && prevLeft && prevLeft.boolValue == wantLeftFade) return;
    objc_setAssociatedObject(mask, &kLastMaskScrollingKey, @(wantLeftFade), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    id white = (id)UIColor.whiteColor.CGColor;
    id clear = (id)UIColor.clearColor.CGColor;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = frame;
    if (wantLeftFade) {
        mask.colors = @[clear, white, white, clear];
        mask.locations = @[@0.0, @(leftStop), @(rightStop), @1.0];
    } else {
        mask.colors = @[white, white, white, clear];
        mask.locations = @[@0.0, @0.0, @(rightStop), @1.0];
    }
    [CATransaction commit];
}

static void updateMarqueeTimer(void) {
    BOOL shouldRun = sg_infoHost.window != nil && sg_titleElementRef != nil && !SGPlayerState().isPaused;
    if (!shouldRun) {
        if (sg_marqueeTimer) {
            [sg_marqueeTimer invalidate];
            sg_marqueeTimer = nil;
        }
        return;
    }
    if (sg_marqueeTimer) return;
    sg_marqueeTimer = [NSTimer scheduledTimerWithTimeInterval:0.12 repeats:YES block:^(NSTimer *timer) {
        UIView *host = sg_infoHost;
        UIView *elem = sg_titleElementRef;
        if (!host || !host.window || !elem) {
            [timer invalidate];
            if (sg_marqueeTimer == timer) sg_marqueeTimer = nil;
            return;
        }
        BOOL paused = SGPlayerState().isPaused;
        if (paused) {
            SGRPlayerResetMarquee(elem, YES);
            SGRPlayerApplyMarqueeMask(elem, sg_lastAllowedWidth, YES);
            [timer invalidate];
            if (sg_marqueeTimer == timer) sg_marqueeTimer = nil;
            return;
        }
        SGRPlayerApplyMarqueeMask(elem, sg_lastAllowedWidth, NO);
    }];
}

static void resetMarqueeIfNeeded(UIView *element, CGFloat room, BOOL open) {
    NSNumber *prevRoom = objc_getAssociatedObject(element, &kLastRoomKey);
    NSNumber *prevOpen = objc_getAssociatedObject(element, &kLastOpenKey);
    BOOL changed = !prevRoom || fabs(prevRoom.doubleValue - room) > 2.0 || (prevOpen && prevOpen.boolValue != open);
    objc_setAssociatedObject(element, &kLastRoomKey, @(room), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(element, &kLastOpenKey, @(open), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!changed) return;
    SGRPlayerResetMarquee(element, SGPlayerState().isPaused);
}

// Clip Spotify's marquee title/artist element cleanly with a right-edge fade 12pt before the Liked
// checkmark glyph — capping `element` via a <= constraint so MarqueeLabel knows its true visible
// width, starts at x=0 with an initial pause, and disables left-edge fade whenever at rest or paused.
static void clipTitleBeforeControls(UIView *host, CGFloat rightLimit) {
    UIView *label = SGRFindByIdentifier(host, @"now-playing-title-label", &kTitleLabelKey);
    if (!label) return;
    UIView *element = nil;
    for (UIView *v = label; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class] &&
            ((UIStackView *)v.superview).axis == UILayoutConstraintAxisHorizontal) {
            element = v;
            break;
        }
    }
    if (!element || element.bounds.size.height < 1) return;

    BOOL open = SGRPlayerLyricsOpen() || SGRPlayerQueueOpen();
    NSLayoutConstraint *maxW = objc_getAssociatedObject(element, &kMaxWidthKey);
    if (open) {
        if (maxW && maxW.active) maxW.active = NO;
        return;
    }

    CGRect elemFrame = SGFrameIn(element, host);
    CGFloat elemLeft = elemFrame.origin.x - element.transform.tx;
    CGFloat allowed = MAX(120.0, rightLimit - 12.0 - elemLeft);
    if (!maxW) {
        maxW = [element.widthAnchor constraintLessThanOrEqualToConstant:allowed];
        maxW.priority = UILayoutPriorityRequired - 1;
        objc_setAssociatedObject(element, &kMaxWidthKey, maxW, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (fabs(maxW.constant - allowed) > 0.5) maxW.constant = allowed;
    if (!maxW.active) maxW.active = YES;

    BOOL paused = SGPlayerState().isPaused;
    resetMarqueeIfNeeded(element, allowed, NO);
    if (paused) SGRPlayerResetMarquee(element, YES);
    SGRPlayerApplyMarqueeMask(element, allowed, paused);
    updateMarqueeTimer();
}

static void fireNativeMoreDirectly(UIView *nativeBtn) {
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

static void styleTopGrabber(UIViewController *unit) {
    UIView *host = unit.viewIfLoaded;
    if (!host) return;

    UIView *more = SGRFindByIdentifier(host, @"Context menu", &kMoreKey);
    if (more) {
        SGPlayerMenuWatchMoreButton(more);
        sg_nativeMoreButton = more;
    }
    UIView *close = SGRFindByIdentifier(host, @"now-playing-minimize-button", &kCloseKey);

    // Conceal Spotify's top header row (chevron, context title, top-right ⋯) with zero alpha + empty mask
    // so nothing ghosts behind the top pull-down grabber.
    for (UIView *sub in host.subviews) {
        if (sub == objc_getAssociatedObject(host, &kGrabberKey)) continue;
        if (sub.alpha != 0.0) sub.alpha = 0.0;
        if (!sub.layer.mask) sub.layer.mask = [CALayer layer];
        sub.userInteractionEnabled = NO;
        sub.accessibilityElementsHidden = YES;
    }
    if (close) {
        close.alpha = 0.0;
        if (!close.layer.mask) close.layer.mask = [CALayer layer];
        close.userInteractionEnabled = NO;
    }

    UIView *grabber = objc_getAssociatedObject(host, &kGrabberKey);
    if (!grabber) {
        grabber = [UIView new];
        grabber.backgroundColor = [UIColor colorWithWhite:1 alpha:0.36];
        grabber.layer.cornerRadius = 2.5;
        grabber.layer.cornerCurve = kCACornerCurveContinuous;
        grabber.userInteractionEnabled = NO;
        objc_setAssociatedObject(host, &kGrabberKey, grabber, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (grabber.superview != host) [host addSubview:grabber];
    grabber.alpha = 1.0;
    CGFloat w = host.bounds.size.width;
    CGRect gFrame = CGRectMake(round((w - 38.0) / 2.0), 6.0, 38.0, 5.0);
    if (!CGRectEqualToRect(grabber.frame, gFrame)) grabber.frame = gFrame;
}

static void placeMoreInTitleRow(UIViewController *infoUnit) {
    UIView *host = infoUnit.viewIfLoaded;
    if (!host || host.bounds.size.width < 120) return;
    sg_infoHost = host;

    SGRGlyphButton *moreBtn = objc_getAssociatedObject(host, &kMovedMoreKey);
    if (!moreBtn) {
        moreBtn = [SGRGlyphButton buttonWithSymbol:@"ellipsis" pointSize:15 title:@"More"];
        moreBtn.glyph.tintColor = UIColor.whiteColor;
        moreBtn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
        moreBtn.layer.cornerRadius = 16;
        moreBtn.layer.cornerCurve = kCACornerCurveContinuous;
        moreBtn.clipsToBounds = YES;
        objc_setAssociatedObject(host, &kMovedMoreKey, moreBtn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    __weak UIView *weakBtn = moreBtn;
    moreBtn.onTap = ^{
        if (SGFlag(SGRKeyPlayerGlassMenu, YES)) {
            SGRPlayerPresentGlassMenu(weakBtn, sg_nativeMoreButton);
        } else {
            fireNativeMoreDirectly(sg_nativeMoreButton);
        }
    };
    if (moreBtn.superview != host) [host addSubview:moreBtn];

    CGFloat side = 32.0;
    CGFloat trailingMargin = 18.0;
    CGFloat leadingMargin = 18.0;
    CGRect btnFrame = CGRectMake(host.bounds.size.width - trailingMargin - side,
                                 round((host.bounds.size.height - side) / 2.0),
                                 side, side);
    if (!CGRectEqualToRect(moreBtn.frame, btnFrame)) moreBtn.frame = btnFrame;

    UIView *label = SGRFindByIdentifier(host, @"now-playing-title-label", &kTitleLabelKey);
    UIView *titleElement = nil;
    UIStackView *row = nil;
    for (UIView *v = label; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class] &&
            ((UIStackView *)v.superview).axis == UILayoutConstraintAxisHorizontal) {
            titleElement = v;
            row = (UIStackView *)v.superview;
            break;
        }
    }

    // Locate Spotify's Add / Save (✓ / +) button and its arranged wrapper inside the horizontal row.
    UIView *add = SGRFindByIdentifier(host, @"now-playing-add-to-button*", &kAddKey);
    if (!add) {
        __block UIView *found = nil;
        SGForEachView(host, ^(UIView *v) {
            if (found || v == moreBtn || [v isDescendantOfView:moreBtn]) return;
            NSString *ident = v.accessibilityIdentifier.lowercaseString;
            if ([ident containsString:@"add"] || [ident containsString:@"heart"] || [ident containsString:@"save"] || [ident containsString:@"curation"]) {
                found = v;
            }
        });
        add = found;
    }
    UIView *addArranged = nil;
    if (row && add && [add isDescendantOfView:row]) {
        for (UIView *v = add; v && v != row; v = v.superview) {
            if (v.superview == row) { addArranged = v; break; }
        }
    } else {
        for (UIView *v = add; v && v != host; v = v.superview) {
            if ([v.superview isKindOfClass:UIStackView.class] &&
                ((UIStackView *)v.superview).axis == UILayoutConstraintAxisHorizontal) {
                addArranged = v;
                break;
            }
        }
    }

    // Suppress Spotify's Smart Shuffle / recommended exclude (×) button & collapse dead leading space
    // (such as hidden inline mini-cover containers) so ✓ sits 10pt left of ⋯ and title expands cleanly.
    if (row) {
        NSUInteger titleIdx = titleElement ? [row.arrangedSubviews indexOfObject:titleElement] : NSNotFound;
        NSUInteger idx = 0;
        for (UIView *sub in row.arrangedSubviews) {
            if (sub == titleElement || sub == addArranged || sub == moreBtn) {
                idx++;
                continue;
            }
            if (titleIdx != NSNotFound && idx != titleIdx) {
                SGRPlayerVanish(sub);
                enforceZeroWidth(sub);
            }
            idx++;
        }

        // Walk up to the outermost stackView pinned by host so leading starts at 18pt,
        // while keeping trailing natural so UIStackView never reserves a double gap for ⋯.
        UIStackView *outerRow = row;
        while ([outerRow.superview isKindOfClass:UIStackView.class] && outerRow.superview != host) {
            outerRow = (UIStackView *)outerRow.superview;
        }
        for (NSLayoutConstraint *c in host.constraints) {
            if (c.firstItem == outerRow && (c.firstAttribute == NSLayoutAttributeLeading || c.firstAttribute == NSLayoutAttributeLeft)) {
                if (fabs(c.constant - leadingMargin) > 0.5) c.constant = leadingMargin;
            } else if (c.secondItem == outerRow && (c.secondAttribute == NSLayoutAttributeLeading || c.secondAttribute == NSLayoutAttributeLeft)) {
                if (fabs(c.constant + leadingMargin) > 0.5) c.constant = -leadingMargin;
            } else if (c.firstItem == outerRow && (c.firstAttribute == NSLayoutAttributeTrailing || c.firstAttribute == NSLayoutAttributeRight)) {
                if (fabs(c.constant + 12.0) > 0.5) c.constant = -12.0;
            } else if (c.secondItem == outerRow && (c.secondAttribute == NSLayoutAttributeTrailing || c.secondAttribute == NSLayoutAttributeRight)) {
                if (fabs(c.constant - 12.0) > 0.5) c.constant = 12.0;
            }
        }
        [outerRow layoutIfNeeded];
        if (row != outerRow) [row layoutIfNeeded];
    }

    // Position the visible ✓/⊕ glyph strictly 10pt to the left of ⋯ (eliminating empty 48x48 padding gap),
    // and let the song title + artist expand all the way to 12pt before the visible ✓ edge.
    CGFloat rightLimit = CGRectGetMinX(btnFrame);
    if (addArranged && addArranged != moreBtn) {
        CGRect visAdd = visualRectForButton(addArranged, host);
        CGFloat rawVisRight = CGRectGetMaxX(visAdd) - addArranged.transform.tx;
        CGFloat wantVisRight = CGRectGetMinX(btnFrame) - 10.0;
        CGFloat deltaX = wantVisRight - rawVisRight;
        CGAffineTransform nudge = (fabs(deltaX) > 0.5) ? CGAffineTransformMakeTranslation(round(deltaX), 0) : CGAffineTransformIdentity;
        if (!CGAffineTransformEqualToTransform(addArranged.transform, nudge)) addArranged.transform = nudge;
        CGRect finalVisAdd = visualRectForButton(addArranged, host);
        rightLimit = MIN(rightLimit, CGRectGetMinX(finalVisAdd));
    }
    clipTitleBeforeControls(host, rightLimit);
}

@interface SGRPlayerHeaderMarqueeWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRPlayerHeaderMarqueeWatcher {
    NSString *_lastTrackURI;
    NSInteger _lastPaused;
}

- (instancetype)init {
    if ((self = [super init])) _lastPaused = -1;
    return self;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *uri = SGURIString(state.track.URI);
    BOOL paused = state.isPaused;
    BOOL trackChanged = uri.length > 0 && ![uri isEqualToString:_lastTrackURI];
    BOOL pauseChanged = (_lastPaused != (paused ? 1 : 0));
    _lastTrackURI = uri;
    _lastPaused = paused ? 1 : 0;

    UIView *elem = sg_titleElementRef;
    if (elem && (paused || trackChanged || pauseChanged)) {
        SGRPlayerResetMarquee(elem, paused);
        SGRPlayerApplyMarqueeMask(elem, sg_lastAllowedWidth, paused);
        if (paused || trackChanged) {
            __weak UIView *weakElem = elem;
            dispatch_async(dispatch_get_main_queue(), ^{
                UIView *e = weakElem;
                if (!e) return;
                BOOL stillPaused = SGPlayerState().isPaused;
                SGRPlayerResetMarquee(e, stillPaused);
                SGRPlayerApplyMarqueeMask(e, sg_lastAllowedWidth, stillPaused);
            });
        }
    }
    updateMarqueeTimer();
}

@end

static SGRPlayerHeaderMarqueeWatcher *sg_marqueeWatcher;

%hook _TtC20NowPlaying_ModesImpl18HeaderElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    styleTopGrabber((UIViewController *)self);
}
%end

%hook _TtC20NowPlaying_ModesImpl23InformationElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    placeMoreInTitleRow((UIViewController *)self);
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    updateMarqueeTimer();
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    sg_marqueeWatcher = [SGRPlayerHeaderMarqueeWatcher new];
    SGAddPlayerStateObserver(sg_marqueeWatcher);
    SGRequireClasses(@[
        @"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit",
        @"_TtC20NowPlaying_ModesImpl23InformationElementsUnit",
    ]);
}

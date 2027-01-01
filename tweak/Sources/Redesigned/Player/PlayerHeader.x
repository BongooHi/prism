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

static char kCloseKey, kMoreKey, kGrabberKey, kMovedMoreKey, kQuickLyricsKey, kQuickQueueKey, kAddKey, kStarGlyphKey, kStarTapKey, kLikedStateKey, kTitleLabelKey, kMaxWidthKey, kZeroWidthKey, kLastRoomKey, kLastOpenKey, kOrigLeftFadeKey, kLastMaskScrollingKey, kStarLockTrailingKey, kFadeMaskViewKey;
static const CGFloat kHeaderEdgeMargin = SGRPlayerEdgeMargin;
static const CGFloat kHeaderInlineThumbSide = 66.0;
static const CGFloat kHeaderInlineThumbGap = 12.0;
static const CGFloat kHeaderButtonSide = 32.0;
static const CGFloat kHeaderActionGap = 10.0;
static const CGFloat kHeaderTitleToActionsGap = 14.0;
static const CGFloat kHeaderGrabberWidth = 38.0;
static const CGFloat kHeaderGrabberHeight = 5.0;
static const CGFloat kHeaderGrabberTop = 4.0;
static __weak UIView *sg_nativeMoreButton;
static __weak UIView *sg_topHeaderHost;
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

static BOOL headerIsSpotifyGreen(UIColor *color) {
    if (!color) return NO;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        CGColorRef cg = color.CGColor;
        const CGFloat *comps = cg ? CGColorGetComponents(cg) : NULL;
        size_t n = cg ? CGColorGetNumberOfComponents(cg) : 0;
        if (n >= 4) { r = comps[0]; g = comps[1]; b = comps[2]; a = comps[3]; }
        else return NO;
    }
    if (a < 0.1) return NO;
    return g > 0.45 && g > r * 1.40 && g > b * 1.30;
}

@interface SGRLikeStarTapHelper : NSObject
@end
@implementation SGRLikeStarTapHelper
- (void)didTapLike {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SGRPlayerRefreshHeaderLayout();
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SGRPlayerRefreshHeaderLayout();
    });
}
@end
static SGRLikeStarTapHelper *sg_likeTapHelper;

static BOOL detectAddButtonLiked(UIView *container) {
    __block NSInteger explicitState = -1; // 1 = liked, 0 = unliked
    __block BOOL foundGreen = NO;
    SGForEachView(container, ^(UIView *v) {
        if (v == objc_getAssociatedObject(container, &kStarGlyphKey)) return;
        if (headerIsSpotifyGreen(v.tintColor) || headerIsSpotifyGreen(v.backgroundColor)) foundGreen = YES;
        if ([v isKindOfClass:UIControl.class] && (((UIControl *)v).selected)) explicitState = 1;
        NSString *lbl = v.accessibilityLabel.lowercaseString ?: @"";
        NSString *val = v.accessibilityValue.lowercaseString ?: @"";
        NSString *combined = [NSString stringWithFormat:@"%@ %@", lbl, val];
        if ([combined containsString:@"remove"] || [combined containsString:@"added"] ||
            [combined containsString:@"saved"] || [combined containsString:@"unlike"] ||
            [combined containsString:@"checkmark"] || [combined containsString:@"in your library"] ||
            [combined containsString:@"liked"]) {
            explicitState = 1;
        } else if (explicitState == -1 && ([combined containsString:@"add to"] || [combined containsString:@"save"] ||
                                           [combined containsString:@"like this"])) {
            explicitState = 0;
        }
        if ((v.accessibilityTraits & UIAccessibilityTraitSelected) != 0) explicitState = 1;
    });
    if (explicitState != -1) {
        objc_setAssociatedObject(container, &kLikedStateKey, @(explicitState == 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return explicitState == 1;
    }
    if (foundGreen) {
        objc_setAssociatedObject(container, &kLikedStateKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return YES;
    }
    NSNumber *prev = objc_getAssociatedObject(container, &kLikedStateKey);
    return prev ? prev.boolValue : NO;
}

static void styleAddButtonAppearance(UIView *addContainer, BOOL visible) {
    if (!addContainer || !visible) return;
    if (!sg_likeTapHelper) sg_likeTapHelper = [SGRLikeStarTapHelper new];
    if (!objc_getAssociatedObject(addContainer, &kStarTapKey)) {
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:sg_likeTapHelper action:@selector(didTapLike)];
        tap.cancelsTouchesInView = NO;
        tap.delaysTouchesBegan = NO;
        tap.delaysTouchesEnded = NO;
        [addContainer addGestureRecognizer:tap];
        objc_setAssociatedObject(addContainer, &kStarTapKey, tap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    BOOL liked = detectAddButtonLiked(addContainer);
    BOOL starMode = SGFlag(SGRKeyPlayerLikeStarStyle, NO);
    SGRGlyphView *star = objc_getAssociatedObject(addContainer, &kStarGlyphKey);

    if (starMode) {
        static const CGFloat kStarPointSize = 24.0;
        if (!star) {
            star = [[SGRGlyphView alloc] initWithSymbol:(liked ? @"star.fill" : @"star")
                                              pointSize:kStarPointSize
                                                 weight:UIImageSymbolWeightSemibold];
            star.userInteractionEnabled = NO;
            star.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                                    UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
            objc_setAssociatedObject(addContainer, &kStarGlyphKey, star, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        // Allow the larger 24pt star to render cleanly without clipping inside Spotify's inner button frame.
        if (addContainer.clipsToBounds) addContainer.clipsToBounds = NO;
        // Keep addContainer alpha=1 so Spotify's native button receives all touches; hide only native visuals.
        for (UIView *sub in addContainer.subviews) {
            if (sub == star) continue;
            if (sub.alpha != 0.0) sub.alpha = 0.0;
        }
        if (star.superview != addContainer) [addContainer addSubview:star];
        [addContainer bringSubviewToFront:star];
        star.alpha = 1.0;
        NSString *wantSym = liked ? @"star.fill" : @"star";
        BOOL symChanged = ![star.symbol isEqualToString:wantSym];
        [star setSymbol:wantSym pointSize:kStarPointSize weight:UIImageSymbolWeightSemibold animated:symChanged];
        [star resetToNativeSize];
        star.tintColor = liked ? UIColor.whiteColor : SGRSecondary();
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CGPoint mid = CGPointMake(CGRectGetMidX(addContainer.bounds), CGRectGetMidY(addContainer.bounds));
        if (!CGPointEqualToPoint(star.center, mid)) star.center = mid;
        [CATransaction commit];
    } else {
        if (star) {
            star.alpha = 0.0;
            [star removeFromSuperview];
        }
        for (UIView *sub in addContainer.subviews) {
            if (sub.alpha < 0.99) sub.alpha = 1.0;
        }
        UIColor *mutedTint = liked ? [UIColor colorWithWhite:1 alpha:0.94] : SGRSecondary();
        UIColor *mutedFill = liked ? [UIColor colorWithWhite:1 alpha:0.22] : [UIColor colorWithWhite:1 alpha:0.14];
        SGForEachView(addContainer, ^(UIView *v) {
            if (v == star) return;
            if (headerIsSpotifyGreen(v.tintColor)) v.tintColor = mutedTint;
            if (headerIsSpotifyGreen(v.backgroundColor)) v.backgroundColor = mutedFill;
            if ([v isKindOfClass:UIImageView.class] && v.bounds.size.width >= 10 && v.bounds.size.width <= 40) {
                UIImageView *iv = (UIImageView *)v;
                if (iv.image && iv.image.renderingMode != UIImageRenderingModeAlwaysTemplate) {
                    iv.image = [iv.image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
                }
                iv.tintColor = mutedTint;
            }
        });
    }
}

static void restoreViewVisibility(UIView *view) {
    if (!view) return;
    NSLayoutConstraint *zw = objc_getAssociatedObject(view, &kZeroWidthKey);
    if (zw && zw.active) zw.active = NO;
    if (view.hidden) view.hidden = NO;
    if (view.alpha < 0.99) view.alpha = 1.0;
    if (!view.userInteractionEnabled) view.userInteractionEnabled = YES;
    if (view.accessibilityElementsHidden) view.accessibilityElementsHidden = NO;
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

static NSDictionary *marqueeMaskNoActions(void) {
    static NSDictionary *none;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNull *off = NSNull.null;
        none = @{@"bounds": off, @"position": off, @"frame": off, @"colors": off, @"locations": off, @"opacity": off};
    });
    return none;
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
    grad.actions = marqueeMaskNoActions();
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

// UIView-backed gradient mask so UIKit animates its frame/bounds with the exact same
// UIViewPropertyAnimator spring as titleElement during compact <-> full Now Playing transitions
// (eliminates the ~600ms narrow-width title clip and post-animation word jump on close).
@interface SGRHeaderFadeMaskView : UIView
@end

@implementation SGRHeaderFadeMaskView
+ (Class)layerClass { return CAGradientLayer.class; }
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    CAGradientLayer *g = (CAGradientLayer *)self.layer;
    g.startPoint = CGPointMake(0.0, 0.5);
    g.endPoint = CGPointMake(1.0, 0.5);
    return self;
}
@end

static void syncInternalMarqueeMaskBounds(UIView *marquee) {
    if (!marquee) return;
    CGRect mb = marquee.bounds;
    if (mb.size.width < 1.0 || mb.size.height < 1.0) return;
    if ([marquee.layer.mask isKindOfClass:CAGradientLayer.class]) {
        CAGradientLayer *g = (CAGradientLayer *)marquee.layer.mask;
        if (!CGRectEqualToRect(g.frame, mb)) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            g.frame = mb;
            [CATransaction commit];
        }
    }
    SGForEachView(marquee, ^(UIView *v) {
        CGRect vb = v.bounds;
        if (vb.size.width < 1.0 || vb.size.height < 1.0) return;
        if ([v.layer.mask isKindOfClass:CAGradientLayer.class]) {
            CAGradientLayer *g = (CAGradientLayer *)v.layer.mask;
            if (!CGRectEqualToRect(g.frame, vb)) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                g.frame = vb;
                [CATransaction commit];
            }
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
        syncInternalMarqueeMaskBounds(v);
    });

    CGRect bounds = element.bounds;
    BOOL inAnim = UIView.inheritedAnimationDuration > 0.0;
    if (bounds.size.height < 1.0 || (!inAnim && allowedWidth >= bounds.size.width - 0.5)) {
        if (element.maskView) element.maskView = nil;
        if (element.layer.mask) element.layer.mask = nil;
        return;
    }

    SGRHeaderFadeMaskView *maskView = objc_getAssociatedObject(element, &kFadeMaskViewKey);
    if (!maskView) {
        maskView = [[SGRHeaderFadeMaskView alloc] initWithFrame:CGRectMake(0, 0, MAX(0, allowedWidth), bounds.size.height)];
        objc_setAssociatedObject(element, &kFadeMaskViewKey, maskView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (element.maskView != maskView) {
        if (element.layer.mask && element.layer.mask != maskView.layer) element.layer.mask = nil;
        element.maskView = maskView;
    }

    CGFloat targetW = MAX(0.0, MIN(allowedWidth, bounds.size.width));
    BOOL needsRightFade = (allowedWidth < bounds.size.width - 0.5);
    BOOL wantLeftFade = anyScrolling && !isPaused;
    CGFloat rightFade = needsRightFade ? MIN(16.0, targetW) : 0.0;
    CGFloat rightStop = (targetW > 0 && needsRightFade) ? MAX(0.0, (targetW - rightFade) / targetW) : 1.0;
    CGFloat leftFade = MIN(14.0, targetW * 0.15);
    CGFloat leftStop = (wantLeftFade && targetW > 0) ? MIN(rightStop, leftFade / targetW) : 0.0;

    CGRect frame = CGRectMake(0, 0, targetW, bounds.size.height);
    if (!CGRectEqualToRect(maskView.frame, frame)) {
        if (inAnim) {
            // Animate maskView frame with the active UIViewPropertyAnimator spring (zero late pop).
            maskView.frame = frame;
        } else {
            [UIView performWithoutAnimation:^{
                maskView.frame = frame;
            }];
        }
    }

    CAGradientLayer *mask = (CAGradientLayer *)maskView.layer;
    NSInteger colorState = (wantLeftFade ? 2 : 0) | (needsRightFade ? 1 : 0);
    NSNumber *prevState = objc_getAssociatedObject(mask, &kLastMaskScrollingKey);
    if (prevState && prevState.integerValue == colorState) return;
    objc_setAssociatedObject(mask, &kLastMaskScrollingKey, @(colorState), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    id white = (id)UIColor.whiteColor.CGColor;
    id clear = (id)UIColor.clearColor.CGColor;
    id rightColor = needsRightFade ? clear : white;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (wantLeftFade) {
        mask.colors = @[clear, white, white, rightColor];
        mask.locations = @[@0.0, @(leftStop), @(rightStop), @1.0];
    } else {
        mask.colors = @[white, white, white, rightColor];
        mask.locations = @[@0.0, @0.0, @(rightStop), @1.0];
    }
    [CATransaction commit];
}

static BOOL sg_headerTransitioning;

static BOOL titleNeedsMarqueeScroll(UIView *element, CGFloat allowedWidth) {
    if (!element || allowedWidth <= 20.0) return NO;
    __block BOOL overflows = NO;
    SGForEachView(element, ^(UIView *v) {
        if (overflows) return;
        if ([v isKindOfClass:UILabel.class]) {
            UILabel *lbl = (UILabel *)v;
            if (lbl.text.length > 0) {
                CGSize nat = [lbl sizeThatFits:CGSizeMake(CGFLOAT_MAX, MAX(20.0, lbl.bounds.size.height))];
                if (nat.width > allowedWidth + 1.5) overflows = YES;
            }
        }
    });
    return overflows;
}

static void updateMarqueeTimer(void) {
    BOOL front = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    BOOL needsScroll = sg_titleElementRef != nil && titleNeedsMarqueeScroll(sg_titleElementRef, sg_lastAllowedWidth);
    BOOL shouldRun = front && sg_infoHost.window != nil && needsScroll && !SGPlayerState().isPaused;
    if (!shouldRun) {
        if (sg_marqueeTimer) {
            [sg_marqueeTimer invalidate];
            sg_marqueeTimer = nil;
        }
        return;
    }
    if (sg_marqueeTimer) return;
    sg_marqueeTimer = [NSTimer scheduledTimerWithTimeInterval:0.20 repeats:YES block:^(NSTimer *timer) {
        UIView *host = sg_infoHost;
        UIView *elem = sg_titleElementRef;
        BOOL active = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
        if (!active || !host || !host.window || !elem) {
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
        if (sg_headerTransitioning || SGRPlayerIsTransitioning()) return;
        SGRPlayerApplyMarqueeMask(elem, sg_lastAllowedWidth, NO);
    }];
    sg_marqueeTimer.tolerance = 0.04;
}

static BOOL sg_inHeaderLayout;

static void resetMarqueeIfNeeded(UIView *element, CGFloat room, BOOL open) {
    NSNumber *prevRoom = objc_getAssociatedObject(element, &kLastRoomKey);
    NSNumber *prevOpen = objc_getAssociatedObject(element, &kLastOpenKey);
    BOOL changed = !prevRoom || fabs(prevRoom.doubleValue - room) > 2.0 || (prevOpen && prevOpen.boolValue != open);
    objc_setAssociatedObject(element, &kLastRoomKey, @(room), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(element, &kLastOpenKey, @(open), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!changed) return;
    SGRPlayerResetMarquee(element, SGPlayerState().isPaused);
}

static BOOL isLeadingAttr(NSLayoutAttribute attr) {
    return attr == NSLayoutAttributeLeading || attr == NSLayoutAttributeLeft || attr == NSLayoutAttributeLeadingMargin;
}

static BOOL isTrailingAttr(NSLayoutAttribute attr) {
    return attr == NSLayoutAttributeTrailing || attr == NSLayoutAttributeRight || attr == NSLayoutAttributeTrailingMargin;
}

static BOOL isRemoveOrExcludeButton(UIView *view) {
    if (!view) return NO;
    __block BOOL matched = NO;
    SGForEachView(view, ^(UIView *v) {
        if (matched) return;
        NSString *cls = NSStringFromClass(v.class);
        if ([cls containsString:@"RemoveButtonElementUI"]) {
            matched = YES;
            return;
        }
        NSString *ident = v.accessibilityIdentifier.lowercaseString;
        if (ident.length && ([ident containsString:@"remove"] || [ident containsString:@"exclude"] ||
                             [ident containsString:@"dislike"] || [ident containsString:@"hide-button"] ||
                             [ident containsString:@"x-button"] || [ident containsString:@"ban"])) {
            matched = YES;
        }
    });
    return matched;
}

static BOOL isAddOrCurationView(UIView *v, UIView *moreBtn) {
    if (!v || v == moreBtn || [v isDescendantOfView:moreBtn]) return NO;
    NSString *cls = NSStringFromClass(v.class);
    if ([cls containsString:@"CurationButtonElementUI"] ||
        [cls containsString:@"SkipAddButtonElementUI"] ||
        [cls containsString:@"AddButtonElementUI"]) {
        return YES;
    }
    NSString *ident = v.accessibilityIdentifier.lowercaseString;
    if (!ident.length) return NO;
    if ([ident containsString:@"remove"] || [ident containsString:@"exclude"] ||
        [ident containsString:@"dislike"] || [ident containsString:@"more"] ||
        [ident containsString:@"context"] || [ident containsString:@"share"] ||
        [ident containsString:@"queue"] || [ident containsString:@"connect"]) {
        return NO;
    }
    return [ident containsString:@"curation-button"] ||
           [ident containsString:@"nowplaying-add"] ||
           [ident containsString:@"add-to-button"] ||
           [ident containsString:@"heart"] ||
           [ident containsString:@"like"] ||
           [ident containsString:@"save"] ||
           [ident containsString:@"curation"] ||
           [ident containsString:@"add"];
}

static UIView *findAddButton(UIView *host, UIStackView *row, UIView *titleElement, UIView *moreBtn) {
    UIView *cached = objc_getAssociatedObject(host, &kAddKey);
    if (cached && ![cached isDescendantOfView:host]) {
        objc_setAssociatedObject(host, &kAddKey, nil, OBJC_ASSOCIATION_ASSIGN);
        cached = nil;
    }
    if (cached) return cached;

    __block UIView *found = nil;
    // Prefer Spotify 9.1.86's exact curation / add button classes first.
    SGForEachView(host, ^(UIView *v) {
        if (found || v == moreBtn || [v isDescendantOfView:moreBtn]) return;
        NSString *cls = NSStringFromClass(v.class);
        if ([cls containsString:@"CurationButtonElementUI"] ||
            [cls containsString:@"SkipAddButtonElementUI"] ||
            [cls containsString:@"AddButtonElementUI"]) {
            found = v;
        }
    });
    if (!found) {
        SGForEachView(host, ^(UIView *v) {
            if (found) return;
            if (isAddOrCurationView(v, moreBtn)) {
                found = v;
            }
        });
    }
    if (!found && row && titleElement) {
        NSUInteger titleIdx = [row.arrangedSubviews indexOfObject:titleElement];
        if (titleIdx != NSNotFound) {
            for (NSInteger i = (NSInteger)row.arrangedSubviews.count - 1; i > (NSInteger)titleIdx; i--) {
                UIView *sub = row.arrangedSubviews[i];
                if (sub == moreBtn || isRemoveOrExcludeButton(sub)) continue;
                found = sub;
                break;
            }
        }
    }
    if (found) {
        objc_setAssociatedObject(host, &kAddKey, found, OBJC_ASSOCIATION_ASSIGN);
    }
    return found;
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
    sg_topHeaderHost = host;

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
    CGRect gFrame = CGRectMake(round((w - kHeaderGrabberWidth) / 2.0), kHeaderGrabberTop,
                               kHeaderGrabberWidth, kHeaderGrabberHeight);
    if (!CGRectEqualToRect(grabber.frame, gFrame)) grabber.frame = gFrame;
}

static SGRGlyphButton *headerActionButton(UIView *host, const void *key, NSString *symbol, NSString *title) {
    SGRGlyphButton *btn = objc_getAssociatedObject(host, key);
    if (!btn) {
        btn = [SGRGlyphButton buttonWithSymbol:symbol pointSize:15 title:title];
        btn.glyph.tintColor = UIColor.whiteColor;
        btn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
        btn.layer.cornerRadius = kHeaderButtonSide * 0.5;
        btn.layer.cornerCurve = kCACornerCurveContinuous;
        btn.clipsToBounds = YES;
        objc_setAssociatedObject(host, key, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (btn.superview != host) [host addSubview:btn];
    return btn;
}

static UIButton *nativeMoreMenuButton(UIView *host) {
    UIButton *btn = objc_getAssociatedObject(host, &kMovedMoreKey);
    if (!btn || ![btn isKindOfClass:UIButton.class]) {
        UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
        UIImageSymbolConfiguration *sym = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
        cfg.image = [UIImage systemImageNamed:@"ellipsis" withConfiguration:sym];
        cfg.baseForegroundColor = [UIColor colorWithWhite:1 alpha:0.90];
        btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
        btn.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        btn.backgroundColor = UIColor.clearColor;
        btn.accessibilityLabel = @"More";
        btn.showsMenuAsPrimaryAction = NO;
        objc_setAssociatedObject(host, &kMovedMoreKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (btn.superview != host) [host addSubview:btn];
    return btn;
}

static char kMoreFallbackTargetKey, kMoreGlassTargetKey;
@interface SGRMoreFallbackTarget : NSObject
- (void)fireNativeMore;
@end
@implementation SGRMoreFallbackTarget
- (void)fireNativeMore { fireNativeMoreDirectly(sg_nativeMoreButton); }
@end

@interface SGRMoreGlassMenuTarget : NSObject
@property (nonatomic, weak) UIView *anchorButton;
- (void)openGlassMenu;
@end
@implementation SGRMoreGlassMenuTarget
- (void)openGlassMenu {
    SGRPlayerPresentGlassMenu(self.anchorButton, sg_nativeMoreButton);
}
@end

void SGRPlayerSetHeaderTransitioning(BOOL moving) {
    sg_headerTransitioning = moving;
}

static void layoutHeaderRow(UIView *host, BOOL inlineOpen, BOOL layoutNow) {
    if (!host || host.bounds.size.width < 120 || sg_inHeaderLayout) return;
    sg_inHeaderLayout = YES;
    sg_infoHost = host;

    BOOL showAdd = SGFlag(SGRKeyPlayerHeaderShowAdd, YES);
    BOOL showMore = SGFlag(SGRKeyPlayerHeaderShowMore, YES);
    BOOL showLyrics = SGFlag(SGRKeyPlayerHeaderShowLyrics, NO);
    BOOL showQueue = SGFlag(SGRKeyPlayerHeaderShowQueue, NO);

    UIButton *moreBtn = nativeMoreMenuButton(host);
    BOOL useGlassMenu = SGFlag(SGRKeyPlayerGlassMenu, YES);
    moreBtn.showsMenuAsPrimaryAction = NO;
    moreBtn.menu = nil;
    if (useGlassMenu) {
        SGRMoreFallbackTarget *fb = objc_getAssociatedObject(moreBtn, &kMoreFallbackTargetKey);
        if (fb) [moreBtn removeTarget:fb action:@selector(fireNativeMore) forControlEvents:UIControlEventTouchUpInside];
        SGRMoreGlassMenuTarget *gt = objc_getAssociatedObject(moreBtn, &kMoreGlassTargetKey);
        if (!gt) {
            gt = [SGRMoreGlassMenuTarget new];
            gt.anchorButton = moreBtn;
            [moreBtn addTarget:gt action:@selector(openGlassMenu) forControlEvents:UIControlEventTouchUpInside];
            objc_setAssociatedObject(moreBtn, &kMoreGlassTargetKey, gt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            gt.anchorButton = moreBtn;
        }
    } else {
        SGRMoreGlassMenuTarget *gt = objc_getAssociatedObject(moreBtn, &kMoreGlassTargetKey);
        if (gt) [moreBtn removeTarget:gt action:@selector(openGlassMenu) forControlEvents:UIControlEventTouchUpInside];
        SGRMoreFallbackTarget *tgt = objc_getAssociatedObject(moreBtn, &kMoreFallbackTargetKey);
        if (!tgt) {
            tgt = [SGRMoreFallbackTarget new];
            [moreBtn addTarget:tgt action:@selector(fireNativeMore) forControlEvents:UIControlEventTouchUpInside];
            objc_setAssociatedObject(moreBtn, &kMoreFallbackTargetKey, tgt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    moreBtn.backgroundColor = UIColor.clearColor;
    moreBtn.hidden = !showMore;
    moreBtn.userInteractionEnabled = showMore;

    SGRGlyphButton *quickQueueBtn = headerActionButton(host, &kQuickQueueKey, @"list.bullet", @"Queue");
    quickQueueBtn.onTap = ^{ SGRPlayerToggleQueue(); };
    BOOL qOpen = SGRPlayerQueueOpen();
    quickQueueBtn.backgroundColor = qOpen ? [UIColor colorWithWhite:1 alpha:0.86] : [UIColor colorWithWhite:1 alpha:0.14];
    quickQueueBtn.glyph.tintColor = qOpen ? UIColor.blackColor : UIColor.whiteColor;
    quickQueueBtn.hidden = !showQueue;
    quickQueueBtn.userInteractionEnabled = showQueue;

    SGRGlyphButton *quickLyricsBtn = headerActionButton(host, &kQuickLyricsKey, @"quote.bubble", @"Lyrics");
    quickLyricsBtn.onTap = ^{ SGRPlayerToggleLyrics(); };
    BOOL lOpen = SGRPlayerLyricsOpen();
    [quickLyricsBtn.glyph setSymbol:(lOpen ? @"quote.bubble.fill" : @"quote.bubble") animated:NO];
    quickLyricsBtn.backgroundColor = lOpen ? [UIColor colorWithWhite:1 alpha:0.86] : [UIColor colorWithWhite:1 alpha:0.14];
    quickLyricsBtn.glyph.tintColor = lOpen ? UIColor.blackColor : UIColor.whiteColor;
    quickLyricsBtn.hidden = !showLyrics;
    quickLyricsBtn.userInteractionEnabled = showLyrics;

    CGFloat wantLeading = inlineOpen ? (kHeaderEdgeMargin + kHeaderInlineThumbSide + kHeaderInlineThumbGap) : kHeaderEdgeMargin;
    CGFloat centerY = round((host.bounds.size.height - kHeaderButtonSide) / 2.0);
    CGFloat cursorRight = host.bounds.size.width - kHeaderEdgeMargin;
    NSInteger visibleCustomCount = 0;

    BOOL disableActions = (UIView.inheritedAnimationDuration <= 0.0);
    if (disableActions) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
    }
    for (UIView *actionBtn in @[moreBtn, quickQueueBtn, quickLyricsBtn]) {
        if (actionBtn.hidden) continue;
        if (!CGAffineTransformIsIdentity(actionBtn.transform)) actionBtn.transform = CGAffineTransformIdentity;
        CGRect f = CGRectMake(cursorRight - kHeaderButtonSide, centerY, kHeaderButtonSide, kHeaderButtonSide);
        if (!CGRectEqualToRect(actionBtn.frame, f)) actionBtn.frame = f;
        if ([actionBtn isKindOfClass:SGRGlyphButton.class] && !((SGRGlyphButton *)actionBtn).highlighted) {
            [((SGRGlyphButton *)actionBtn).glyph resetToNativeSize];
        }
        actionBtn.layer.zPosition = 2;
        cursorRight = CGRectGetMinX(f) - kHeaderActionGap;
        visibleCustomCount++;
    }
    if (disableActions) {
        [CATransaction commit];
    }
    // Right edge available to Spotify's native Like / Plus button (or title if add is hidden).
    CGFloat wantVisRight = (visibleCustomCount > 0) ? cursorRight : (host.bounds.size.width - kHeaderEdgeMargin);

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

    UIView *add = findAddButton(host, row, titleElement, moreBtn);
    UIView *addArranged = nil;
    if (row && add && [add isDescendantOfView:row]) {
        for (UIView *v = add; v && v != row; v = v.superview) {
            if (v.superview == row) { addArranged = v; break; }
        }
    } else if (add) {
        for (UIView *v = add; v && v != host; v = v.superview) {
            if ([v.superview isKindOfClass:UIStackView.class] &&
                ((UIStackView *)v.superview).axis == UILayoutConstraintAxisHorizontal) {
                addArranged = v;
                break;
            }
        }
    }

    if (host.clipsToBounds) host.clipsToBounds = NO;
    // Subtle legibility drop shadow so white title/artist/star/... remain crisp over bright
    // colorful Canvas blurs without needing a heavy dark charcoal scrim.
    if (host.layer.shadowOpacity < 0.01f) {
        host.layer.shadowColor = UIColor.blackColor.CGColor;
        host.layer.shadowOpacity = 0.28f;
        host.layer.shadowRadius = 4.0f;
        host.layer.shadowOffset = CGSizeMake(0, 1.0);
    }
    moreBtn.layer.zPosition = 2;
    if (titleElement) {
        titleElement.layer.zPosition = 0;
        titleElement.layer.shouldRasterize = NO;
        titleElement.clipsToBounds = YES;
        if (!CGAffineTransformIsIdentity(titleElement.transform)) {
            titleElement.transform = CGAffineTransformIdentity;
        }
        SGForEachView(titleElement, ^(UIView *v) {
            if ([NSStringFromClass(v.class) containsString:@"MarqueeLabel"]) {
                v.clipsToBounds = YES;
            }
        });
    }
    if (add) {
        if (showAdd) {
            restoreViewVisibility(add);
            styleAddButtonAppearance(add, YES);
        } else {
            SGRPlayerVanish(add);
        }
    }
    if (addArranged && addArranged != moreBtn) {
        if (showAdd) {
            restoreViewVisibility(addArranged);
            if (addArranged.clipsToBounds) addArranged.clipsToBounds = NO;
            addArranged.layer.zPosition = 1;
        } else {
            SGRPlayerVanish(addArranged);
            enforceZeroWidth(addArranged);
        }
    }

    // Suppress Spotify's Smart Shuffle exclude (×) button & dead leading spacers, then drive outerRow's
    // Auto Layout leading/trailing constraints with consistent spacing constants.
    if (row) {
        if (row.clipsToBounds) row.clipsToBounds = NO;
        NSUInteger titleIdx = titleElement ? [row.arrangedSubviews indexOfObject:titleElement] : NSNotFound;
        NSUInteger idx = 0;
        for (UIView *sub in row.arrangedSubviews) {
            if (sub == titleElement || sub == addArranged || sub == moreBtn) {
                idx++;
                continue;
            }
            if (titleIdx != NSNotFound && (idx < titleIdx || isRemoveOrExcludeButton(sub))) {
                SGRPlayerVanish(sub);
                enforceZeroWidth(sub);
            }
            idx++;
        }

        CGFloat leftPad = 0.0, rightPad = 0.0;
        if (addArranged && addArranged != moreBtn) {
            if (!CGAffineTransformIsIdentity(addArranged.transform)) {
                addArranged.transform = CGAffineTransformIdentity;
            }
            CGRect outerAdd = SGFrameIn(addArranged, host);
            CGRect visAdd = visualRectForButton(addArranged, host);
            if (outerAdd.size.width > 1 && visAdd.size.width > 1) {
                leftPad = MAX(0.0, CGRectGetMinX(visAdd) - CGRectGetMinX(outerAdd));
                rightPad = MAX(0.0, CGRectGetMaxX(outerAdd) - CGRectGetMaxX(visAdd));
            }
        }

        CGFloat wantOuterRight = (showAdd && addArranged && addArranged != moreBtn)
            ? (wantVisRight + rightPad)
            : (wantVisRight + (visibleCustomCount > 0 ? (kHeaderActionGap - kHeaderTitleToActionsGap) : 0.0));
        CGFloat wantTrailingInset = MAX(0.0, host.bounds.size.width - wantOuterRight);

        UIStackView *outerRow = row;
        while ([outerRow.superview isKindOfClass:UIStackView.class] && outerRow.superview != host) {
            outerRow = (UIStackView *)outerRow.superview;
        }
        if (outerRow.clipsToBounds) outerRow.clipsToBounds = NO;
        UIView *pinParent = outerRow.superview ?: host;
        CGFloat parentLeftInHost = (pinParent == host) ? 0.0 : CGRectGetMinX(SGFrameIn(pinParent, host));
        CGFloat parentRightInsetInHost = (pinParent == host) ? 0.0 : MAX(0.0, host.bounds.size.width - CGRectGetMaxX(SGFrameIn(pinParent, host)));
        CGFloat localLeading = MAX(0.0, wantLeading - parentLeftInHost);
        CGFloat localTrailing = MAX(0.0, wantTrailingInset - parentRightInsetInHost);

        BOOL adjustedLeading = NO, adjustedTrailing = NO;
        NSArray<UIView *> *owners = (pinParent == host) ? @[host] : @[pinParent, host];
        for (UIView *owner in owners) {
            for (NSLayoutConstraint *c in owner.constraints) {
                if (c.firstItem == outerRow && isLeadingAttr(c.firstAttribute)) {
                    if (fabs(c.constant - localLeading) > 0.5) c.constant = localLeading;
                    adjustedLeading = YES;
                } else if (c.secondItem == outerRow && isLeadingAttr(c.secondAttribute)) {
                    if (fabs(c.constant + localLeading) > 0.5) c.constant = -localLeading;
                    adjustedLeading = YES;
                } else if (c.firstItem == outerRow && isTrailingAttr(c.firstAttribute)) {
                    if (fabs(c.constant + localTrailing) > 0.5) c.constant = -localTrailing;
                    adjustedTrailing = YES;
                } else if (c.secondItem == outerRow && isTrailingAttr(c.secondAttribute)) {
                    if (fabs(c.constant - localTrailing) > 0.5) c.constant = localTrailing;
                    adjustedTrailing = YES;
                }
            }
        }

        if (titleElement && showAdd && addArranged && addArranged.superview == row) {
            CGFloat wantGap = MAX(0.0, kHeaderTitleToActionsGap - leftPad);
            [row setCustomSpacing:wantGap afterView:titleElement];
        }

        if (!adjustedLeading || !adjustedTrailing) {
            CGRect f = outerRow.frame;
            if (!adjustedLeading) f.origin.x = localLeading;
            CGFloat targetW = MAX(80.0, (pinParent.bounds.size.width - localTrailing) - f.origin.x);
            f.size.width = targetW;
            outerRow.frame = f;
        }

        if (layoutNow) {
            [pinParent layoutIfNeeded];
            if (pinParent != host) [host layoutIfNeeded];
            [outerRow layoutIfNeeded];
            if (row != outerRow) [row layoutIfNeeded];
        }
    }

    // Lock Star/Add and the custom action buttons (..., Queue, Lyrics) together inside one
    // non-animated layout block so the Star can NEVER shift right of ... during Lyrics open/close.
    UIView *leftmostCustomBtn = nil;
    for (UIView *actionBtn in @[moreBtn, quickQueueBtn, quickLyricsBtn]) {
        if (actionBtn.hidden) continue;
        leftmostCustomBtn = actionBtn;
    }

    // Re-verify visible +/✓ position after Auto Layout and clamp titleElement's single width constraint
    // so it can never overlap any enabled header action button.
    CGFloat hardMaxVisRight = leftmostCustomBtn
        ? (CGRectGetMinX(leftmostCustomBtn.frame) - kHeaderActionGap)
        : (host.bounds.size.width - kHeaderEdgeMargin);
    CGFloat rightLimit = (visibleCustomCount > 0) ? (cursorRight + kHeaderActionGap) : (host.bounds.size.width - kHeaderEdgeMargin);
    if (showAdd && addArranged && addArranged != moreBtn) {
        if (layoutNow) {
            [UIView performWithoutAnimation:^{
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                CGRect visAdd = visualRectForButton(addArranged, host);
                CGFloat rawVisRight = CGRectGetMaxX(visAdd) - addArranged.transform.tx;
                CGFloat deltaX = hardMaxVisRight - rawVisRight;
                if (addArranged.bounds.size.width >= 8.0 && visAdd.size.width >= 8.0 && rawVisRight > 0.0 && fabs(deltaX) <= 160.0) {
                    if (rawVisRight + deltaX > hardMaxVisRight) deltaX = hardMaxVisRight - rawVisRight;
                    CGAffineTransform nudge = (fabs(deltaX) > 0.25) ? CGAffineTransformMakeTranslation(round(deltaX), 0) : CGAffineTransformIdentity;
                    if (!CGAffineTransformEqualToTransform(addArranged.transform, nudge)) addArranged.transform = nudge;
                } else {
                    if (!CGAffineTransformIsIdentity(addArranged.transform)) addArranged.transform = CGAffineTransformIdentity;
                }
                if (leftmostCustomBtn && addArranged.superview && addArranged.superview == leftmostCustomBtn.superview) {
                    NSLayoutConstraint *lockC = objc_getAssociatedObject(addArranged, &kStarLockTrailingKey);
                    if (lockC && lockC.secondItem != leftmostCustomBtn) {
                        lockC.active = NO;
                        lockC = nil;
                    }
                    if (!lockC) {
                        lockC = [addArranged.trailingAnchor constraintLessThanOrEqualToAnchor:leftmostCustomBtn.leadingAnchor constant:-kHeaderActionGap];
                        lockC.priority = UILayoutPriorityRequired;
                        lockC.active = YES;
                        objc_setAssociatedObject(addArranged, &kStarLockTrailingKey, lockC, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                }
                [CATransaction commit];
            }];
            CGRect finalVisAdd = visualRectForButton(addArranged, host);
            if (finalVisAdd.size.width >= 8.0) rightLimit = MIN(rightLimit, CGRectGetMinX(finalVisAdd));
        } else {
            if (leftmostCustomBtn && addArranged.superview && addArranged.superview == leftmostCustomBtn.superview) {
                NSLayoutConstraint *lockC = objc_getAssociatedObject(addArranged, &kStarLockTrailingKey);
                if (lockC && lockC.secondItem != leftmostCustomBtn) {
                    lockC.active = NO;
                    lockC = nil;
                }
                if (!lockC) {
                    lockC = [addArranged.trailingAnchor constraintLessThanOrEqualToAnchor:leftmostCustomBtn.leadingAnchor constant:-kHeaderActionGap];
                    lockC.priority = UILayoutPriorityRequired;
                    lockC.active = YES;
                    objc_setAssociatedObject(addArranged, &kStarLockTrailingKey, lockC, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            CGRect finalVisAdd = visualRectForButton(addArranged, host);
            if (finalVisAdd.size.width >= 8.0) rightLimit = MIN(rightLimit, CGRectGetMinX(finalVisAdd));
        }
    }

    if (titleElement && titleElement.bounds.size.height >= 1) {
        CGRect elemFrame = SGFrameIn(titleElement, host);
        CGFloat targetMinX = layoutNow ? CGRectGetMinX(elemFrame) : wantLeading;
        CGFloat allowed = MAX(80.0, rightLimit - kHeaderTitleToActionsGap - targetMinX);
        NSLayoutConstraint *maxW = objc_getAssociatedObject(titleElement, &kMaxWidthKey);
        if (!maxW) {
            maxW = [titleElement.widthAnchor constraintLessThanOrEqualToConstant:allowed];
            maxW.priority = UILayoutPriorityRequired - 1;
            objc_setAssociatedObject(titleElement, &kMaxWidthKey, maxW, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (fabs(maxW.constant - allowed) > 0.5) maxW.constant = allowed;
        if (!maxW.active) maxW.active = YES;

        // Always flush layout & sync the title fade mask + inner MarqueeLabel bounds synchronously
        // inside the active layout/animation pass (both layoutNow==YES and during animated transitions)
        // so closing Lyrics/Queue immediately expands the title width without a 600ms delayed clip/jump.
        [host layoutIfNeeded];
        if (row) [row layoutIfNeeded];
        [titleElement layoutIfNeeded];
        SGForEachView(titleElement, ^(UIView *v) {
            if ([NSStringFromClass(v.class) containsString:@"MarqueeLabel"]) {
                [v setNeedsLayout];
                [v layoutIfNeeded];
            }
        });

        BOOL paused = SGPlayerState().isPaused;
        if (layoutNow) {
            resetMarqueeIfNeeded(titleElement, allowed, inlineOpen);
            if (paused) SGRPlayerResetMarquee(titleElement, YES);
        } else {
            // Record the new target room/mode synchronously so completion doesn't trigger a late reset jump.
            objc_setAssociatedObject(titleElement, &kLastRoomKey, @(allowed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(titleElement, &kLastOpenKey, @(inlineOpen), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        SGRPlayerApplyMarqueeMask(titleElement, allowed, paused);
        if (layoutNow) updateMarqueeTimer();
    }

    sg_inHeaderLayout = NO;
    if (!inlineOpen && layoutNow) {
        SGRPlayerCanvasRefreshLayout();
    }
}

CGFloat SGRPlayerInfoRowTopYIn(UIView *target) {
    UIView *host = sg_infoHost;
    if (!host || !target || !host.window || !target.window) return 0.0;
    if (SGRPlayerLyricsOpen() || SGRPlayerQueueOpen()) return 0.0;
    CGRect r = [host convertRect:host.bounds toView:target];
    CGFloat h = target.window.bounds.size.height;
    if (h < 200.0 || CGRectIsEmpty(r)) return 0.0;
    // Sanity-clamp to the lower-middle controls band so offscreen/morph frames never pull blur off-target.
    if (r.origin.y < h * 0.46 || r.origin.y > h * 0.78) return 0.0;
    return r.origin.y;
}

void SGRPlayerLayoutHeaderRow(UIView *host, BOOL inlineOpen) {
    layoutHeaderRow(host, inlineOpen, YES);
}

void SGRPlayerUpdateHeaderRowConstraints(UIView *host, BOOL inlineOpen) {
    layoutHeaderRow(host, inlineOpen, NO);
}

void SGRPlayerPrepareHeaderTransition(UIView *host) {
    UIView *elem = sg_titleElementRef;
    if (!elem && host) {
        UIView *label = SGRFindByIdentifier(host, @"now-playing-title-label", &kTitleLabelKey);
        for (UIView *v = label; v && v != host; v = v.superview) {
            if ([v.superview isKindOfClass:UIStackView.class] &&
                ((UIStackView *)v.superview).axis == UILayoutConstraintAxisHorizontal) {
                elem = v;
                break;
            }
        }
    }
    if (elem) {
        SGRPlayerResetMarquee(elem, SGPlayerState().isPaused);
    }
}

NSString *SGRPlayerNativeContextTitle(void) {
    UIView *host = sg_topHeaderHost;
    if (!host) return nil;
    __block NSString *best = nil;
    __block CGFloat bestScore = -1.0;
    SGForEachView(host, ^(UIView *v) {
        if (![v isKindOfClass:UILabel.class]) return;
        UILabel *lbl = (UILabel *)v;
        NSString *txt = [lbl.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!txt.length) return;
        NSString *lower = txt.lowercaseString;
        if ([lower hasPrefix:@"playing from"] || [lower isEqualToString:@"now playing"] ||
            [lower isEqualToString:@"queue"] || [lower isEqualToString:@"lyrics"] ||
            [lower isEqualToString:@"playlist"] || [lower isEqualToString:@"album"] ||
            [lower isEqualToString:@"artist"]) {
            return;
        }
        BOOL allCaps = txt.length >= 4 && [txt isEqualToString:txt.uppercaseString] &&
                       [txt rangeOfCharacterFromSet:NSCharacterSet.letterCharacterSet].location != NSNotFound;
        CGFloat pt = lbl.font ? lbl.font.pointSize : 12.0;
        CGFloat score = pt + (allCaps ? -10.0 : 4.0);
        if (score > bestScore) {
            bestScore = score;
            best = txt;
        }
    });
    return best;
}

static void placeMoreInTitleRow(UIViewController *infoUnit) {
    if (sg_headerTransitioning) return;
    SGRPlayerLayoutHeaderRow(infoUnit.viewIfLoaded, SGRPlayerLyricsOpen() || SGRPlayerQueueOpen());
}

void SGRPlayerRefreshHeaderLayout(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sg_infoHost && sg_infoHost.window && !sg_headerTransitioning && !SGRPlayerIsTransitioning()) {
            SGRPlayerLayoutHeaderRow(sg_infoHost, SGRPlayerLyricsOpen() || SGRPlayerQueueOpen());
        }
    });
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

    if (SGAppIsBackgrounded()) {
        updateMarqueeTimer();
        return;
    }

    UIView *host = sg_infoHost;
    UIView *elem = sg_titleElementRef;
    // Immediately sync all header & Like/Star icons on every track change or state update.
    if (trackChanged) {
        UIView *oldAdd = host ? objc_getAssociatedObject(host, &kAddKey) : nil;
        if (oldAdd) objc_setAssociatedObject(oldAdd, &kLikedStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (elem && elem.window && (SGRPlayerQueueOpen() || SGRPlayerLyricsOpen()) && !SGRReduceMotion()) {
            CATransition *fade = [CATransition animation];
            fade.type = kCATransitionFade;
            fade.duration = 0.28;
            fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [elem.layer addAnimation:fade forKey:@"sgr.titleCrossfade"];
        }
    }
    if (!host || !host.window) {
        updateMarqueeTimer();
        return;
    }
    if (!sg_headerTransitioning) {
        __weak UIView *weakHostSync = host;
        SGRPlayerLayoutHeaderRow(host, SGRPlayerLyricsOpen() || SGRPlayerQueueOpen());
        if (trackChanged) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIView *h = weakHostSync;
                if (!SGAppIsBackgrounded() && h && h.window && !sg_headerTransitioning) {
                    SGRPlayerLayoutHeaderRow(h, SGRPlayerLyricsOpen() || SGRPlayerQueueOpen());
                }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.50 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIView *h = weakHostSync;
                if (!SGAppIsBackgrounded() && h && h.window && !sg_headerTransitioning) {
                    SGRPlayerLayoutHeaderRow(h, SGRPlayerLyricsOpen() || SGRPlayerQueueOpen());
                }
            });
        }
    }
    if (elem && !sg_headerTransitioning && (paused || trackChanged || pauseChanged)) {
        SGRPlayerResetMarquee(elem, paused);
        SGRPlayerApplyMarqueeMask(elem, sg_lastAllowedWidth, paused);
        if (paused || trackChanged) {
            __weak UIView *weakHost = host;
            __weak UIView *weakElem = elem;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (sg_headerTransitioning || SGAppIsBackgrounded()) return;
                UIView *h = weakHost;
                if (h && h.window) SGRPlayerLayoutHeaderRow(h, SGRPlayerLyricsOpen() || SGRPlayerQueueOpen());
                UIView *e = weakElem;
                if (!e || !e.window) return;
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
    SGRObservePlayerTransition(sg_marqueeWatcher, nil, ^(__unused id owner) {
        SGRPlayerRefreshHeaderLayout();
    });
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIApplicationDidEnterBackgroundNotification,
                                      UIApplicationWillResignActiveNotification,
                                      UIApplicationDidBecomeActiveNotification]) {
        [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            updateMarqueeTimer();
        }];
    }
    SGRequireClasses(@[
        @"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit",
        @"_TtC20NowPlaying_ModesImpl23InformationElementsUnit",
    ]);
}

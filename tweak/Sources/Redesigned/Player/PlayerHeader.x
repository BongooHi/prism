// Player redesign: Apple Music top pull-down grabber handle, with the ⋯ action button moved down
// beside the song title & Add button (so it rides cleanly up beside the thumbnail when Lyrics or
// Inline Queue opens, matching Apple Music).
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"
#import "PlayerMenu.h"

static char kCloseKey, kMoreKey, kGrabberKey, kMovedMoreKey, kAddKey, kTitleLabelKey, kMaxWidthKey, kZeroWidthKey, kLastRoomKey, kLastOpenKey;
static __weak UIView *sg_nativeMoreButton;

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

static void resetMarqueeIfNeeded(UIView *element, CGFloat room, BOOL open) {
    NSNumber *prevRoom = objc_getAssociatedObject(element, &kLastRoomKey);
    NSNumber *prevOpen = objc_getAssociatedObject(element, &kLastOpenKey);
    BOOL changed = !prevRoom || fabs(prevRoom.doubleValue - room) > 2.0 || (prevOpen && prevOpen.boolValue != open);
    objc_setAssociatedObject(element, &kLastRoomKey, @(room), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(element, &kLastOpenKey, @(open), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!changed) return;
    SGForEachView(element, ^(UIView *v) {
        if ([NSStringFromClass(v.class) containsString:@"MarqueeLabel"]) {
            SGForEachView(v, ^(UIView *child) {
                [child.layer removeAllAnimations];
            });
            [v setNeedsLayout];
            [v layoutIfNeeded];
        }
    });
}

// Clip Spotify's marquee title/artist element cleanly with a right-edge fade 12pt before the Liked
// checkmark button — capping `element` via a <= constraint at priority 750 so MarqueeLabel knows its
// true visible width, starts at x=0 with an initial pause, and never collapses short titles.
static void clipTitleBeforeControls(UIView *host, CGFloat rightLimit) {
    UIView *label = SGRFindByIdentifier(host, @"now-playing-title-label", &kTitleLabelKey);
    if (!label) return;
    UIView *element = nil;
    for (UIView *v = label; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class]) { element = v; break; }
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
        maxW.priority = UILayoutPriorityDefaultHigh;
        objc_setAssociatedObject(element, &kMaxWidthKey, maxW, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (fabs(maxW.constant - allowed) > 0.5) maxW.constant = allowed;
    if (!maxW.active) maxW.active = YES;

    resetMarqueeIfNeeded(element, allowed, NO);

    if (allowed >= element.bounds.size.width - 0.5) {
        element.layer.mask = nil;
        return;
    }
    CAGradientLayer *mask = [element.layer.mask isKindOfClass:CAGradientLayer.class] ? (CAGradientLayer *)element.layer.mask : nil;
    if (!mask) {
        mask = [CAGradientLayer layer];
        mask.colors = @[(id)UIColor.whiteColor.CGColor, (id)UIColor.whiteColor.CGColor, (id)UIColor.clearColor.CGColor];
        mask.startPoint = CGPointMake(0, 0.5);
        mask.endPoint = CGPointMake(1, 0.5);
        element.layer.mask = mask;
    }
    CGFloat fade = MIN(16.0, allowed);
    CGRect frame = CGRectMake(0, 0, allowed, element.bounds.size.height);
    if (CGRectEqualToRect(frame, mask.frame)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = frame;
    mask.locations = @[@0, @(allowed > 0 ? (allowed - fade) / allowed : 0), @1];
    [CATransaction commit];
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
    for (UIView *v = label; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class]) { titleElement = v; break; }
    }
    UIStackView *row = [titleElement.superview isKindOfClass:UIStackView.class] ? (UIStackView *)titleElement.superview : nil;

    // Locate Spotify's Add / Save (✓ / +) button and Smart Shuffle exclude/dismiss (×) button.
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
    for (UIView *v = add; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class]) { addArranged = v; break; }
    }

    // Suppress Spotify's Smart Shuffle / recommended exclude (×) button & collapse dead leading space
    // (such as hidden inline mini-cover containers) so +/⋯ never overlap and lyrics-off uses 18pt left margin.
    if (row) {
        NSUInteger titleIdx = titleElement ? [row.arrangedSubviews indexOfObject:titleElement] : NSNotFound;
        NSUInteger idx = 0;
        for (UIView *sub in row.arrangedSubviews) {
            if (sub == titleElement || sub == addArranged || sub == moreBtn) {
                idx++;
                continue;
            }
            if (titleIdx != NSNotFound && idx < titleIdx) {
                // Leading view before title (e.g., Spotify coverArtView) -> vanish & collapse to 0pt
                SGRPlayerVanish(sub);
                enforceZeroWidth(sub);
            } else {
                // Any trailing control beside addButton (Smart Shuffle exclude/remove/ban × button) -> suppress
                SGRPlayerVanish(sub);
                enforceZeroWidth(sub);
            }
            idx++;
        }

        // Pin stackView leading to 18pt and trailing to reserve 10pt + 32pt ⋯ + 18pt margin (= 60pt)
        CGFloat wantTrail = trailingMargin + side + 10.0;
        for (NSLayoutConstraint *c in host.constraints) {
            if (c.firstItem == row && (c.firstAttribute == NSLayoutAttributeLeading || c.firstAttribute == NSLayoutAttributeLeft)) {
                if (fabs(c.constant - leadingMargin) > 0.5) c.constant = leadingMargin;
            } else if (c.secondItem == row && (c.secondAttribute == NSLayoutAttributeLeading || c.secondAttribute == NSLayoutAttributeLeft)) {
                if (fabs(c.constant + leadingMargin) > 0.5) c.constant = -leadingMargin;
            } else if (c.firstItem == row && (c.firstAttribute == NSLayoutAttributeTrailing || c.firstAttribute == NSLayoutAttributeRight)) {
                if (fabs(c.constant + wantTrail) > 0.5) c.constant = -wantTrail;
            } else if (c.secondItem == row && (c.secondAttribute == NSLayoutAttributeTrailing || c.secondAttribute == NSLayoutAttributeRight)) {
                if (fabs(c.constant - wantTrail) > 0.5) c.constant = wantTrail;
            }
        }
        [row layoutIfNeeded];
    }

    CGFloat rightLimit = CGRectGetMinX(btnFrame);
    if (addArranged && addArranged != moreBtn) {
        CGRect curAdd = SGFrameIn(addArranged, host);
        CGRect rawAdd = CGRectOffset(curAdd, -addArranged.transform.tx, -addArranged.transform.ty);
        CGFloat wantAddRight = CGRectGetMinX(btnFrame) - 10.0;
        CGFloat deltaX = MIN(0.0, wantAddRight - CGRectGetMaxX(rawAdd));
        CGAffineTransform nudge = (fabs(deltaX) > 0.5) ? CGAffineTransformMakeTranslation(round(deltaX), 0) : CGAffineTransformIdentity;
        if (!CGAffineTransformEqualToTransform(addArranged.transform, nudge)) addArranged.transform = nudge;
        rightLimit = MIN(rightLimit, SGFrameIn(addArranged, host).origin.x);
    }
    clipTitleBeforeControls(host, rightLimit);
}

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
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[
        @"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit",
        @"_TtC20NowPlaying_ModesImpl23InformationElementsUnit",
    ]);
}

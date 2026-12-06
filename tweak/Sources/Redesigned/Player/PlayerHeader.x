// Player redesign: Apple Music top pull-down grabber handle, with the ⋯ action button moved down
// beside the song title & Add button (so it rides cleanly up beside the thumbnail when Lyrics or
// Inline Queue opens, matching Apple Music).
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"
#import "PlayerMenu.h"

static char kCloseKey, kMoreKey, kGrabberKey, kMovedMoreKey, kAddKey, kTitleLabelKey, kMaxWidthKey;
static __weak UIView *sg_nativeMoreButton;

static void applyMaxWidthConstraint(UIView *view, CGFloat maxWidth) {
    if (!view || maxWidth < 40.0) return;
    NSLayoutConstraint *c = objc_getAssociatedObject(view, &kMaxWidthKey);
    if (!c) {
        c = [view.widthAnchor constraintLessThanOrEqualToConstant:maxWidth];
        c.priority = UILayoutPriorityRequired - 1;
        c.active = YES;
        objc_setAssociatedObject(view, &kMaxWidthKey, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (fabs(c.constant - maxWidth) > 0.5) {
        c.constant = maxWidth;
    }
}

static void clipTitleBeforeControls(UIView *host, CGFloat rightLimit) {
    if (SGRPlayerLyricsOpen() || SGRPlayerQueueOpen()) return;
    UIView *label = SGRFindByIdentifier(host, @"now-playing-title-label", &kTitleLabelKey);
    if (!label) return;
    UIView *element = nil;
    for (UIView *v = label; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class]) { element = v; break; }
    }
    if (!element || element.bounds.size.height < 1) return;
    CGFloat elemLeft = SGFrameIn(element, host).origin.x;
    // Leave at least 14pt clear breathing room before the Liked checkmark button.
    CGFloat allowed = MAX(60.0, rightLimit - 14.0 - elemLeft);
    applyMaxWidthConstraint(element, allowed);
    element.clipsToBounds = YES;
    SGForEachView(element, ^(UIView *v) {
        if ([v isKindOfClass:UILabel.class]) {
            UILabel *lbl = (UILabel *)v;
            lbl.lineBreakMode = NSLineBreakByTruncatingTail;
            lbl.numberOfLines = 1;
            applyMaxWidthConstraint(lbl, allowed);
        }
    });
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
    CGRect btnFrame = CGRectMake(host.bounds.size.width - trailingMargin - side,
                                 round((host.bounds.size.height - side) / 2.0),
                                 side, side);
    if (!CGRectEqualToRect(moreBtn.frame, btnFrame)) moreBtn.frame = btnFrame;

    // Nudge Spotify's Add / Save (✓ / +) button cleanly to the left of our moved ⋯ button.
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
    CGFloat rightLimit = CGRectGetMinX(btnFrame);
    if (add && add != moreBtn) {
        UIView *arranged = add;
        for (UIView *v = add; v && v != host; v = v.superview) {
            if ([v.superview isKindOfClass:UIStackView.class]) { arranged = v; break; }
        }
        CGAffineTransform nudge = CGAffineTransformMakeTranslation(-(side + 10.0), 0);
        if (!CGAffineTransformEqualToTransform(arranged.transform, nudge)) arranged.transform = nudge;
        rightLimit = MIN(rightLimit, SGFrameIn(arranged, host).origin.x);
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

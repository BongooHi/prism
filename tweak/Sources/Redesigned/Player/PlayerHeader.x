// Player redesign: Apple Music top pull-down grabber handle, with the ⋯ action button moved down
// beside the song title & Add button (so it rides cleanly up beside the thumbnail when Lyrics or
// Inline Queue opens, matching Apple Music).
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Player/SpeedPitch.h"
#import "Player.h"
#import "PlayerMenu.h"

static char kCloseKey, kMoreKey, kGrabberKey, kMovedMoreKey, kAddKey;
static __weak UIView *sg_nativeMoreButton;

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

    // Conceal Spotify's top header row (chevron, context title, top-right ⋯) cleanly so only Apple Music's
    // centered pull-down grabber sits at the top of Now Playing.
    for (UIView *sub in host.subviews) {
        if (sub == objc_getAssociatedObject(host, &kGrabberKey)) continue;
        if (sub.alpha > 0.01) sub.alpha = 0.01;
        sub.userInteractionEnabled = NO;
        sub.accessibilityElementsHidden = YES;
    }
    if (close) {
        close.alpha = 0.01;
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
    CGRect gFrame = CGRectMake(round((w - 38.0) / 2.0), 8.0, 38.0, 5.0);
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
    if (add && add != moreBtn) {
        UIView *arranged = add;
        for (UIView *v = add; v && v != host; v = v.superview) {
            if ([v.superview isKindOfClass:UIStackView.class]) { arranged = v; break; }
        }
        CGAffineTransform nudge = CGAffineTransformMakeTranslation(-(side + 10.0), 0);
        if (!CGAffineTransformEqualToTransform(arranged.transform, nudge)) arranged.transform = nudge;
    }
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

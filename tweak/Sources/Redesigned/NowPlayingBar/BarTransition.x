// The now playing bar and the tab bar keep their glass while the player opens and closes.
//
// Spotify does not move the real bars with the player: it hides them and moves stand-ins, made once at
// the start. -[SPTBarOverlayPresentationTransition setupTransitioningContext:] takes the bar's with
// -snapshotViewAfterScreenUpdates: when the player opens, but with -[CALayer renderInContext:] into a
// UIImageView when it closes, and the tab bar's that way too when it closes over a compact tab bar.
// renderInContext: cannot draw glass (UIVisualEffectView, UIKit's tab bar platters), so every close
// showed the bar's artwork and title and the tab bar's glyphs floating on nothing, and the glass
// popped back in when the real bars returned. Checked in the simulator: a snapshot view keeps the glass,
// a rendered image loses all of it.
//
// A stand-in that is an image gets live glass behind it, copied pane by pane from the view it was
// taken of, with the image moved into a child on top, so it moves and fades with Spotify's own frame
// and alpha changes. Live glass at half alpha still renders (simulator). The tab bar's selection bubble
// is not copied.
//
// MainUI_TabBarUIImpl.CompactOverlayTransition is a Swift animator with the same stand-ins
// (npbSnapshotView, tabBarSnapshotView); which of the two 9.1.78 runs is not known, so both are hooked
// and the log says which fired.
#import "Core/SGCore.h"

@interface SPTBarOverlayPresentationTransition : NSObject
- (UIView *)bottomBarView;
- (UIView *)tabBarView;
- (UIView *)barSnapshotView;
- (UIView *)tabBarSnapshotView;
@end

// The panes to copy: glass views and UIKit's tab bar platters, whose glass is not a UIVisualEffectView.
// The source itself may be hidden: Spotify renders the closed bar and hides it again before handing
// the image over.
static void collectPanes(UIView *view, NSMutableArray<UIView *> *panes) {
    for (UIView *sub in view.subviews) {
        if (sub.hidden || sub.alpha < 0.01 || sub.layer.zPosition <= -5) continue;
        if ([sub isKindOfClass:UIVisualEffectView.class] || [NSStringFromClass(sub.class) hasSuffix:@"PlatterView"]) {
            [panes addObject:sub];
            continue;
        }
        collectPanes(sub, panes);
    }
}

static UIVisualEffectView *copyPane(UIView *pane) {
    BOOL platter = ![pane isKindOfClass:UIVisualEffectView.class];
    UIVisualEffect *effect = platter ? SGClearGlassEffect() : ((UIVisualEffectView *)pane).effect;
    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:effect];
    glass.userInteractionEnabled = NO;
    // The effect does not carry the appearance the pane was drawn in, dark for both bars, and the stand-in
    // would give the copy the system's.
    glass.overrideUserInterfaceStyle = pane.traitCollection.userInterfaceStyle;
    if (platter) {
        SGShapeGlass(glass, pane.bounds.size.height / 2, YES);
    } else if ([pane respondsToSelector:@selector(cornerConfiguration)] && [glass respondsToSelector:@selector(setCornerConfiguration:)]) {
        [glass setCornerConfiguration:[(id)pane cornerConfiguration]];
    }
    glass.layer.cornerRadius = pane.layer.cornerRadius;
    glass.layer.cornerCurve = pane.layer.cornerCurve;
    glass.clipsToBounds = pane.clipsToBounds;
    return glass;
}

static void backWithGlass(UIView *snapshot, UIView *source, NSString *what) {
    if (![snapshot isKindOfClass:UIImageView.class] || !source) return;
    UIImageView *image = (UIImageView *)snapshot;
    if (!image.image || image.subviews.count) return;
    NSMutableArray<UIView *> *panes = [NSMutableArray array];
    collectPanes(source, panes);
    if (!panes.count) return;

    CGSize from = source.bounds.size, to = image.bounds.size;
    CGFloat sx = from.width > 0 ? to.width / from.width : 1, sy = from.height > 0 ? to.height / from.height : 1;
    for (UIView *pane in panes) {
        CGRect frame = [pane.superview convertRect:pane.frame toView:source];
        UIVisualEffectView *glass = copyPane(pane);
        glass.frame = CGRectMake(frame.origin.x * sx, frame.origin.y * sy, frame.size.width * sx, frame.size.height * sy);
        glass.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleWidth
            | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin | UIViewAutoresizingFlexibleHeight;
        [image addSubview:glass];
    }
    UIImageView *content = [[UIImageView alloc] initWithImage:image.image];
    content.frame = image.bounds;
    content.contentMode = image.contentMode;
    content.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    image.image = nil;
    [image addSubview:content];

    static NSUInteger logged;
    if (logged++ < 4) SGLog(@"player transition: %@ stand-in got %lu glass panes", what, (unsigned long)panes.count);
}

%group SGRBarTransitionLegacy
%hook SPTBarOverlayPresentationTransition
- (void)setBarSnapshotView:(UIView *)view {
    if ([self respondsToSelector:@selector(bottomBarView)]) backWithGlass(view, [self bottomBarView], @"bar");
    %orig;
}
- (void)setTabBarSnapshotView:(UIView *)view {
    if ([self respondsToSelector:@selector(tabBarView)]) backWithGlass(view, [self tabBarView], @"tab bar");
    %orig;
}
- (void)destroyTransitioningContext {
    UIView *barSnap = [self respondsToSelector:@selector(barSnapshotView)] ? [self barSnapshotView] : nil;
    UIView *tabSnap = [self respondsToSelector:@selector(tabBarSnapshotView)] ? [self tabBarSnapshotView] : nil;
    for (UIView *snap in @[barSnap ?: NSNull.null, tabSnap ?: NSNull.null]) {
        if (![snap isKindOfClass:UIView.class]) continue;
        [snap.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        [snap removeFromSuperview];
    }
    %orig;
}
%end
%end

static id ivarNamed(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    return ivar ? object_getIvar(object, ivar) : nil;
}

static void styleCompactOverlaySnapshots(id transition) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"player transition: CompactOverlayTransition active, snapshots %@ / %@",
                                  [ivarNamed(transition, "npbSnapshotView") class], [ivarNamed(transition, "tabBarSnapshotView") class]); });
    backWithGlass(ivarNamed(transition, "npbSnapshotView"), ivarNamed(transition, "npbView"), @"bar");
    backWithGlass(ivarNamed(transition, "tabBarSnapshotView"), ivarNamed(transition, "tabBarView"), @"tab bar");
}

%hook _TtC19MainUI_TabBarUIImpl24CompactOverlayTransition
- (void)animateTransition:(id)context {
    %orig;
    styleCompactOverlaySnapshots(self);
}
- (void)startInteractiveTransition:(id)context {
    %orig;
    styleCompactOverlaySnapshots(self);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    if (objc_getClass("SPTBarOverlayPresentationTransition")) {
        %init(SGRBarTransitionLegacy);
    }
    SGRequireClasses(@[
        @"_TtC19MainUI_TabBarUIImpl24CompactOverlayTransition",
    ]);
}

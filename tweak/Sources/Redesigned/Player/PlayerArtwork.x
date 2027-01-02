// Player redesign: the cover sits on the field with continuous corners and a soft shadow, and shrinks
// back while playback is paused, the way the Music app's does; the lyric preview under it is gone.
//
// Tree (trees/clean/player/01.txt:36-43): CoverArtCellImpl > ... > CoverArtTiltView 354x354 > an
// ElementView the same size > ImageViewProxy > Encore.ImageView (clips) > UIImageView, with
// Lyrics_NPVContainerKit.LyricsContainerView under the tilt view. The ElementView is what gets the
// corners and the scale: the tilt view's own transform is left to the tilt Spotify gives it when the
// cover is inspected. The image clips, so the shadow is a plate of the Kit's behind it.
//
// The scale is identity while the player opens or closes: the bar morphs into a 354pt stand-in
// (NowPlaying_ECMKit.MaskView, 01.txt:86) and the cover under it has to match where it lands. Once
// the transition is over a paused cover springs down.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Player.h"
#import "PlayerLayout.h"

static const CGFloat kPausedScale = 0.84, kPausedScaleReduceMotion = 0.92;
// The bar's 40pt cover lives in a tilt view of its own; the player's is 354.
static const CGFloat kCoverMinWidth = 200;

static char kPlateKey, kZeroHeightKey;
static NSHashTable<UIView *> *sg_tilts;
// The cover of each tilt view once found. A frame Spotify sets on a scaled view becomes its scaled
// size, leaving bounds that no longer match the tilt view's, so the cover is not looked for by size again.
static NSMapTable<UIView *, UIView *> *sg_covers;
static __weak UIView *sg_cachedCoverList;
static BOOL sg_inAlignCoverMargin;

static CGFloat currentScale(void) {
    SPTPlayerState *state = SGPlayerState();
    if (!state.isPaused || SGRPlayerIsTransitioning()) return 1;
    return SGRReduceMotion() ? kPausedScaleReduceMotion : kPausedScale;
}

// The child of the tilt view the size of the cover.
static UIView *coverIn(UIView *tilt) {
    if (!tilt) return nil;
    UIView *cover = [sg_covers objectForKey:tilt];
    if (cover.superview == tilt) return cover;
    UIView *fallback = nil;
    CGFloat bestArea = 0.0;
    CGSize tb = tilt.bounds.size;
    for (UIView *sub in tilt.subviews) {
        if ([sub isKindOfClass:SGRShadowPlate.class]) continue;
        CGSize sb = sub.bounds.size;
        if (fabs(sb.width - tb.width) <= 2.0 && fabs(sb.height - tb.height) <= 2.0 && sb.width > 1.0) {
            [sg_covers setObject:sub forKey:tilt];
            return sub;
        }
        CGFloat area = sb.width * sb.height;
        if (sb.width >= kCoverMinWidth * 0.5 && sb.height >= kCoverMinWidth * 0.5 && area > bestArea) {
            bestArea = area;
            fallback = sub;
        }
    }
    if (fallback) [sg_covers setObject:fallback forKey:tilt];
    return fallback;
}

static BOOL inCoverCell(UIView *tilt) {
    static Class cell;
    if (!cell) cell = NSClassFromString(@"_TtC28NowPlaying_ContentLayersImpl16CoverArtCellImpl");
    for (UIView *v = tilt.superview; v; v = v.superview) {
        if ([v isKindOfClass:cell]) return YES;
    }
    return NO;
}

// Cap the Now Playing cover against the window's safe-area height and artwork band so 6.1" (iPhone 12 Pro)
// and 6.7" (iPhone 15 Plus) screens scale with balanced proportions instead of raw screen width.
static const CGFloat kMaxCoverSafeAreaHeightRatio = 0.44;
static const CGFloat kMaxCoverSidePt = 372.0;

static CGFloat coverFitScaleFor(UIView *tilt, SGRArtworkLayoutMode mode) {
    UIWindow *win = tilt.window;
    CGFloat rawSide = MAX(tilt.bounds.size.width, tilt.bounds.size.height);
    if (!win || rawSide < kCoverMinWidth) return 1.0;

    CGFloat winW = win.bounds.size.width;
    CGFloat winH = win.bounds.size.height;
    UIEdgeInsets safe = win.safeAreaInsets;
    CGFloat safeH = MAX(320.0, winH - safe.top - safe.bottom);

    CGFloat maxByBand = CGFLOAT_MAX;
    for (UIView *v = tilt.superview; v; v = v.superview) {
        if (v.bounds.size.width >= winW - 1.0 && v.bounds.size.height >= 180.0) {
            maxByBand = MAX(180.0, v.bounds.size.height - 16.0);
            break;
        }
    }

    if (mode == SGRArtworkLayoutFullScreen) {
        CGFloat fullSide = rawSide * 1.12;
        if (maxByBand < CGFLOAT_MAX && fullSide > maxByBand) {
            return MAX(0.70, maxByBand / fullSide);
        }
        return 1.0;
    }

    CGFloat maxSide = MIN(MIN(safeH * kMaxCoverSafeAreaHeightRatio, maxByBand), kMaxCoverSidePt);
    return MIN(1.0, MAX(0.70, maxSide / rawSide));
}

static void scaleCover(UIView *tilt, CGFloat scale) {
    UIView *cover = coverIn(tilt);
    if (!cover) return;
    SGRShadowPlate *plate = SGRShadowPlateIn(tilt, &kPlateKey);
    SGRArtworkLayoutMode mode = SGRCurrentArtworkLayout();
    CGFloat fitScale = coverFitScaleFor(tilt, mode);
    CGFloat layoutScale = ((mode == SGRArtworkLayoutFullScreen) ? (scale * 1.12) : scale) * fitScale;
    // Gently raise the artwork when idle to trim the empty top gap above the cover while staying
    // identity-aligned during open/close morph transitions.
    CGFloat liftY = SGRPlayerIsTransitioning() ? 0.0 : -10.0;
    CGAffineTransform transform = CGAffineTransformConcat(
        CGAffineTransformMakeScale(layoutScale, layoutScale),
        CGAffineTransformMakeTranslation(0, liftY)
    );
    cover.transform = transform;
    plate.transform = transform;
}

#pragma mark - where the cover is

// The tilt view of the cover on screen: the queue is a cover per cell and the cells out of view are
// kept hidden (player/02.txt:521), so the one showing is the one in a window with nothing hidden over it.
static UIView *showingTilt(void) {
    for (UIView *tilt in sg_tilts) {
        if (!tilt.window) continue;
        BOOL hidden = NO;
        for (UIView *v = tilt; v && !hidden; v = v.superview) hidden = v.hidden;
        if (!hidden) return tilt;
    }
    return nil;
}

static void recordCoverListFor(UIView *tilt) {
    for (UIView *v = tilt; v; v = v.superview) {
        if ([v isKindOfClass:UICollectionView.class]) {
            sg_cachedCoverList = v;
            return;
        }
    }
}

UIView *SGRPlayerCoverList(void) {
    for (UIView *v = showingTilt(); v; v = v.superview) {
        if ([v isKindOfClass:UICollectionView.class]) {
            sg_cachedCoverList = v;
            return v;
        }
    }
    if (sg_cachedCoverList && sg_cachedCoverList.superview) return sg_cachedCoverList;
    return nil;
}

CGRect SGRPlayerCoverFrameIn(UIView *host) {
    UIView *tilt = showingTilt();
    UIView *cover = coverIn(tilt);
    // The cover's own transform is the paused shrink, which is what the eye sees it at.
    return cover && host ? [host convertRect:cover.bounds fromView:cover] : CGRectNull;
}

CGRect SGRPlayerArtworkAreaIn(UIView *host) {
    UIView *tilt = showingTilt();
    if (!tilt || !host) return CGRectNull;
    // The band is the first view over the cover as wide as the player: the cover sits inset inside it
    // (01.txt:33-36, CoverArtCellImpl > UIView {0, 110, 402, 466.67} > UIView {24, 8, ...} > the tilt view).
    for (UIView *v = tilt.superview; v; v = v.superview) {
        if (v == host) break;
        if (v.bounds.size.width >= host.bounds.size.width - 1) return [host convertRect:v.bounds fromView:v];
    }
    return CGRectNull;
}

// The cover hidden for a stand-in, so the same one comes back if the list moved on meanwhile.
static __weak UIView *sg_hiddenCover, *sg_hiddenPlate;
static BOOL sg_canvasDimmingCover;

static void applyCanvasCoverAlpha(UIView *tilt) {
    UIView *cover = coverIn(tilt);
    SGRShadowPlate *plate = SGRShadowPlateIn(tilt, &kPlateKey);
    if (!cover) return;
    if (cover == sg_hiddenCover) return;
    CGFloat target = sg_canvasDimmingCover ? 0.0 : 1.0;
    if (fabs(cover.alpha - target) > 0.01) cover.alpha = target;
    if (plate && fabs(plate.alpha - target) > 0.01) plate.alpha = target;
}

void SGRPlayerSetCoverHiddenForCanvasImmediate(BOOL hidden) {
    sg_canvasDimmingCover = hidden;
    NSArray<UIView *> *tilts = sg_tilts.allObjects;
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        for (UIView *tilt in tilts) {
            UIView *cover = coverIn(tilt);
            SGRShadowPlate *plate = SGRShadowPlateIn(tilt, &kPlateKey);
            [cover.layer removeAnimationForKey:@"opacity"];
            [plate.layer removeAnimationForKey:@"opacity"];
            applyCanvasCoverAlpha(tilt);
        }
        [CATransaction commit];
    }];
}

void SGRPlayerSetCoverHiddenForCanvas(BOOL hidden) {
    if (sg_canvasDimmingCover == hidden) return;
    sg_canvasDimmingCover = hidden;
    NSArray<UIView *> *tilts = sg_tilts.allObjects;
    void (^apply)(void) = ^{
        for (UIView *tilt in tilts) applyCanvasCoverAlpha(tilt);
    };
    if (!SGRReduceMotion()) {
        [UIView animateWithDuration:0.32 delay:0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

void SGRPlayerSetCoverHidden(BOOL hidden) {
    sg_hiddenCover.alpha = sg_canvasDimmingCover ? 0.0 : 1.0;
    sg_hiddenPlate.alpha = sg_canvasDimmingCover ? 0.0 : 1.0;
    sg_hiddenCover = sg_hiddenPlate = nil;
    if (!hidden) return;
    UIView *tilt = showingTilt();
    UIView *cover = coverIn(tilt);
    if (!cover) return;
    UIView *plate = SGRShadowPlateIn(tilt, &kPlateKey);
    cover.alpha = 0;
    plate.alpha = 0;
    sg_hiddenCover = cover;
    sg_hiddenPlate = plate;
}

void SGRPlayerReconcileArtworkVisibility(BOOL inlineOpen) {
    UIView *list = SGRPlayerCoverList();
    if (inlineOpen) {
        if (list && list.alpha > 0.001) {
            [list.layer removeAnimationForKey:@"opacity"];
            list.alpha = 0.0;
        }
        return;
    }

    if (list) {
        [list.layer removeAnimationForKey:@"opacity"];
        if (list.hidden) list.hidden = NO;
        if (list.alpha < 0.99) list.alpha = 1.0;
        if (!list.userInteractionEnabled) list.userInteractionEnabled = YES;
    }

    if (!SGRPlayerIsTransitioning()) {
        sg_hiddenCover = nil;
        sg_hiddenPlate = nil;
    }

    BOOL canvasSuppresses = SGRPlayerCanvasSuppressesStaticCover();
    if (!canvasSuppresses && sg_canvasDimmingCover) {
        sg_canvasDimmingCover = NO;
    }

    CGFloat scale = currentScale();
    for (UIView *tilt in sg_tilts.allObjects) {
        if (!tilt.window || tilt.bounds.size.width < kCoverMinWidth || !inCoverCell(tilt)) continue;
        recordCoverListFor(tilt);
        UIView *cover = coverIn(tilt);
        if (!cover) continue;
        CGRect bounds = tilt.bounds;
        if (bounds.size.width < kCoverMinWidth || bounds.size.height < kCoverMinWidth) continue;
        CGPoint middle = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
        if (!CGSizeEqualToSize(cover.bounds.size, bounds.size)) {
            cover.bounds = (CGRect){CGPointZero, bounds.size};
        }
        if (!CGPointEqualToPoint(cover.center, middle)) cover.center = middle;
        SGRShadowPlate *plate = SGRShadowPlateIn(tilt, &kPlateKey);
        if (!CGRectEqualToRect(plate.bounds, cover.bounds)) plate.bounds = cover.bounds;
        if (!CGPointEqualToPoint(plate.center, cover.center)) plate.center = cover.center;
        scaleCover(tilt, scale);

        if (!canvasSuppresses && cover != sg_hiddenCover) {
            [cover.layer removeAnimationForKey:@"opacity"];
            [plate.layer removeAnimationForKey:@"opacity"];
            if (cover.hidden) cover.hidden = NO;
            if (cover.alpha < 0.99) cover.alpha = 1.0;
            if (plate && plate.hidden) plate.hidden = NO;
            if (plate && plate.alpha < 0.99) plate.alpha = 1.0;
        } else if (canvasSuppresses) {
            applyCanvasCoverAlpha(tilt);
        }
    }
}

#pragma mark - the paused shrink

static void scaleEveryCover(BOOL animated) {
    CGFloat scale = currentScale();
    NSArray<UIView *> *tilts = sg_tilts.allObjects;
    void (^apply)(void) = ^{
        for (UIView *tilt in tilts) scaleCover(tilt, scale);
    };
    if (animated) SGRAnimate(SGRMotionLayout, apply, nil);
    else apply();
}

static void alignCoverMargin(UIView *tilt) {
    if (sg_inAlignCoverMargin) return;
    if (!tilt || SGRCurrentArtworkLayout() != SGRArtworkLayoutSmall || SGRPlayerIsTransitioning() || SGRPlayerOverlayIsTransitioning()) return;
    UIView *band = nil;
    UIView *wrapper = nil;
    for (UIView *v = tilt.superview; v; v = v.superview) {
        if (v.superview && v.superview.bounds.size.width >= 300 && v.bounds.size.width < v.superview.bounds.size.width - 1.0) {
            wrapper = v;
            band = v.superview;
            break;
        }
        if (v.bounds.size.width >= 360 && !wrapper) break;
    }
    if (!wrapper || !band) return;
    sg_inAlignCoverMargin = YES;
    CGFloat want = SGRPlayerEdgeMargin;
    BOOL changed = NO;
    for (NSLayoutConstraint *c in band.constraints) {
        if (!c.active || c.relation != NSLayoutRelationEqual) continue;
        id other = (c.firstItem == wrapper) ? c.secondItem : ((c.secondItem == wrapper) ? c.firstItem : nil);
        if (!other || (other != band && !([other isKindOfClass:UILayoutGuide.class] && ((UILayoutGuide *)other).owningView == band))) continue;
        if (c.firstItem == wrapper && (c.firstAttribute == NSLayoutAttributeLeading || c.firstAttribute == NSLayoutAttributeLeft)) {
            if (fabs(c.constant - want) > 0.5) { c.constant = want; changed = YES; }
        } else if (c.secondItem == wrapper && (c.secondAttribute == NSLayoutAttributeLeading || c.secondAttribute == NSLayoutAttributeLeft)) {
            if (fabs(c.constant + want) > 0.5) { c.constant = -want; changed = YES; }
        } else if (c.firstItem == wrapper && (c.firstAttribute == NSLayoutAttributeTrailing || c.firstAttribute == NSLayoutAttributeRight)) {
            if (fabs(c.constant + want) > 0.5) { c.constant = -want; changed = YES; }
        } else if (c.secondItem == wrapper && (c.secondAttribute == NSLayoutAttributeTrailing || c.secondAttribute == NSLayoutAttributeRight)) {
            if (fabs(c.constant - want) > 0.5) { c.constant = want; changed = YES; }
        }
    }
    if (changed) [band layoutIfNeeded];
    sg_inAlignCoverMargin = NO;
}

%hook _TtC35NowPlaying_ContentLayerPlatformImpl24AccessibleCollectionView
- (void)layoutSubviews {
    %orig;
    sg_cachedCoverList = (UIView *)self;
}
%end

%hook _TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView
- (void)layoutSubviews {
    %orig;
    UIView *tilt = (UIView *)self;
    if (tilt.bounds.size.width < kCoverMinWidth || !inCoverCell(tilt)) return;
    recordCoverListFor(tilt);
    alignCoverMargin(tilt);
    UIView *cover = coverIn(tilt);
    if (!cover) return;
    [sg_tilts addObject:tilt];
    // The cover fills the tilt view (01.txt:37); bounds and center, unlike a frame, hold under the scale.
    CGRect bounds = tilt.bounds;
    CGPoint middle = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    if (!CGSizeEqualToSize(cover.bounds.size, bounds.size)) cover.bounds = (CGRect){cover.bounds.origin, bounds.size};
    if (!CGPointEqualToPoint(cover.center, middle)) cover.center = middle;

    cover.layer.cornerRadius = SGRCurrentArtworkLayout() == SGRArtworkLayoutFullScreen ? 0 : SGRRadiusArtwork;
    cover.layer.cornerCurve = kCACornerCurveContinuous;
    cover.clipsToBounds = YES;
    tilt.clipsToBounds = NO;
    SGRShadowPlate *plate = SGRShadowPlateIn(tilt, &kPlateKey);
    plate.bounds = cover.bounds;
    plate.center = cover.center;
    // The same value an animation in flight is heading to, so a layout pass never cuts one short.
    scaleCover(tilt, currentScale());
    applyCanvasCoverAlpha(tilt);

    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: cover %@ rounded %.0f with a shadow plate, scale %.2f", NSStringFromClass(cover.class), SGRRadiusArtwork, currentScale()); });
}
%end

static void collapseZeroHeight(UIView *v) {
    if (!v) return;
    if (!v.hidden) v.hidden = YES;
    if (v.alpha != 0) v.alpha = 0;
    v.userInteractionEnabled = NO;
    v.accessibilityElementsHidden = YES;
    NSLayoutConstraint *ours = objc_getAssociatedObject(v, &kZeroHeightKey);
    for (NSLayoutConstraint *c in v.constraints) {
        if (c == ours) continue;
        if (c.firstItem == v && c.secondItem == nil && c.firstAttribute == NSLayoutAttributeHeight) {
            if (c.relation == NSLayoutRelationEqual) {
                if (c.constant != 0) c.constant = 0;
            } else {
                c.active = NO;
            }
        }
    }
    if (!ours) {
        ours = [v.heightAnchor constraintEqualToConstant:0];
        ours.priority = UILayoutPriorityRequired - 1;
        ours.active = YES;
        objc_setAssociatedObject(v, &kZeroHeightKey, ours, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (!ours.active) {
        ours.active = YES;
    }
}

static void suppressSpotifyNPVLyricsIn(UIView *coverCell) {
    if (!coverCell) return;
    SGForEachView(coverCell, ^(UIView *v) {
        if (v == coverCell) return;
        NSString *cls = NSStringFromClass(v.class);
        if ([cls hasPrefix:@"SGR"]) return;   // never touch Prism's own views
        if ([cls containsString:@"CoverArtTilt"] || [cls containsString:@"ImageView"]) return;
        // Never hide large structural containers wrapping the album artwork.
        if (v.bounds.size.height > 140.0) return;
        NSString *aid = v.accessibilityIdentifier;
        BOOL isLyricsClass = [cls localizedCaseInsensitiveContainsString:@"lyric"]
                          || (aid.length > 0 && [aid localizedCaseInsensitiveContainsString:@"lyric"]);
        BOOL isCoverCellLabel = [v isKindOfClass:UILabel.class];
        if (!isLyricsClass && !isCoverCellLabel) return;
        collapseZeroHeight(v);
    });
}

// Spotify's own inline Now Playing lyrics preview (single white line under the album cover) is
// automatically disabled across both its container class and CoverArtCellImpl in Spotify 9.1.86.
%hook _TtC28NowPlaying_ContentLayersImpl16CoverArtCellImpl
- (void)layoutSubviews {
    %orig;
    suppressSpotifyNPVLyricsIn((UIView *)self);
}
%end

%hook _TtC22Lyrics_NPVContainerKit19LyricsContainerView
- (void)setHidden:(BOOL)hidden {
    %orig(YES);
}
- (void)setAlpha:(CGFloat)alpha {
    %orig(0);
}
- (void)didMoveToWindow {
    %orig;
    collapseZeroHeight((UIView *)self);
}
- (void)layoutSubviews {
    %orig;
    collapseZeroHeight((UIView *)self);
}
%end

@interface SGRPlayerArtworkWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRPlayerArtworkWatcher {
    NSInteger _paused;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _paused = -1;
    return self;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSInteger paused = state.isPaused ? 1 : 0;
    if (paused == _paused) return;
    _paused = paused;
    scaleEveryCover(YES);
    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"redesign player: state paused=%d loading=%d, %lu covers scaled", state.isPaused, state.isLoading, (unsigned long)sg_tilts.count);
}

@end

static SGRPlayerArtworkWatcher *sg_artworkWatcher;

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    sg_tilts = [NSHashTable weakObjectsHashTable];
    sg_covers = [NSMapTable weakToWeakObjectsMapTable];
    sg_artworkWatcher = [SGRPlayerArtworkWatcher new];
    SGAddPlayerStateObserver(sg_artworkWatcher);
    SGRObservePlayerTransition(sg_artworkWatcher, ^(id owner) {
        scaleEveryCover(YES);
    }, ^(id owner) {
        scaleEveryCover(YES);
        static dispatch_once_t once;
        dispatch_once(&once, ^{ SGLog(@"redesign player: transition over, cover scale %.2f", currentScale()); });
    });
    SGRequireClasses(@[
        @"_TtC35NowPlaying_ContentLayerPlatformImpl24AccessibleCollectionView",
        @"_TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView",
        @"_TtC28NowPlaying_ContentLayersImpl16CoverArtCellImpl",
        @"_TtC22Lyrics_NPVContainerKit19LyricsContainerView",
    ]);
}

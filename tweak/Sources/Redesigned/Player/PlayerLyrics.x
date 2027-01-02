// Player redesign: the lyrics come to the player itself, the way the Music app shows them. The player
// is one screen and does not scroll (PlayerScroll.x), so the footer's lyrics glyph is the only way to
// them: it shrinks the cover into a thumbnail at the top of the artwork band, lifts the track's title
// up beside it, and fades the Apple Music style lines (Redesigned/Lyrics/SGRKaraokeView.h) into the
// room that frees between the title and the progress bar. Tapping it again puts the cover back.
//
// Nothing of Spotify's is taken apart for it. The cover is the Kit's now playing artwork drawn again
// in a view of the redesign's own, flown from where Spotify's cover is drawn to where the thumbnail
// belongs, while Spotify's list of covers goes to alpha 0 underneath: one view to move instead of a
// paging list of them, and the two pictures are the same one, so the swap is not seen. The title row
// is Spotify's own unit translated, the way PlayerFooter.x moves the footer's controls -- a transform
// survives the stack view laying its arranged views out again -- with a mask over it where the controls
// it moved towards begin, so a long title fades out before them instead of running under them. The row
// of chips over it (Switch to video) goes while the lines are up, since they take the room it sits in.
//
// Tree (trees/clean/player/01.txt): SPTNowPlayingView (:26) holds the content layers, the header row
// (:91), and id=npv.bottomStackView {0, 576.67, 402, 236} (:127) whose arranged views are the
// information unit {0, 0, 402, 64} (:160, the title, the artist and the add button), the duration unit
// {0, 64, 402, 40} (:209), the controls (:240) and the footer (:295). The title is
// id=now-playing-title-label and the artist id=now-playing-subtitle-label (:174, :185), both inside one
// arranged element view {12, 2.33, 304, 43.33} of the unit's row. Every measurement here is taken from
// the views themselves, since a player with a volume row or another mode's units has other numbers.
//
// The geometry is re-applied on every layout pass of the units, since a new track rebuilds the
// elements inside them, and it is undone before the player closes: the bar morphs back into a full
// size cover, which a thumbnail would not match.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Redesigned/Lyrics/SGRSpicyLyricsHost.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Canvas/Canvas.h"
#import "Player.h"
#import "PlayerLyricsTools.h"
#import "PlayerQueue.h"

static const CGFloat kThumbSide = 66;          // Apple Music lyrics header artwork proportions
static const CGFloat kThumbCorner = 12;        // proportional continuous corner radius at 66x66
static const CGFloat kTitleLeading = SGRPlayerEdgeMargin; // shared 18pt left margin
static const CGFloat kThumbTop = 6;            // comfortable spacing under the top area
static const CGFloat kLyricsTop = 26;          // generous breathing room between header and scrolling lyrics
static const CGFloat kLyricsBottom = 8;        // above the progress bar
// The lines are a surface arriving, not something moving: they come up from just under full size as the
// room for them opens, and go at once when it closes. An exit the eye waits through reads as a stall.
static const CGFloat kLyricsEnterScale = 0.965;
static const NSTimeInterval kOverlaySwapDuration = 0.40;
static const NSTimeInterval kOverlayTransitionDuration = 0.48;
static const NSTimeInterval kThumbShrinkDuration = 0.46;
static const NSTimeInterval kInfoLiftDuration = 0.50;
static const NSTimeInterval kInfoLiftDelay = 0.08;
static const CGFloat kOverlaySpringDamping = 0.88;
// A track that changes while the lines are up has this long to bring its own before they are put away.
static const NSTimeInterval kLyricsGrace = 3;
// Below this the player has not laid out yet and nothing can be measured from it.
static const CGFloat kLivingHeight = 200;

typedef NS_ENUM(NSInteger, SGRPlayerOverlayMode) {
    SGRPlayerOverlayNone = 0,
    SGRPlayerOverlayLyrics = 1,
    SGRPlayerOverlayQueue = 2,
};

static char kOverlayKey, kPlateKey, kTitleKey, kFloatZeroHKey;
static SGRPlayerOverlayMode sg_mode;
static BOOL sg_moving;                      // the transition is in flight, so no layout pass may re-place it
static BOOL sg_inReconcile;                 // guards SGRPlayerApplyLayoutForCurrentMode against recursive layout loops
static NSMutableArray<UIViewPropertyAnimator *> *sg_transitionAnimators;
static NSUInteger sg_transitionGen;
static CGRect sg_snapshotCover;             // locked artwork target frame from the last open/close snapshot
static CGSize sg_snapshotHostSize;
static __weak UIView *sg_host;              // SPTNowPlayingView
static __weak UIViewController *sg_info, *sg_duration, *sg_floating;
static __weak UIView *sg_titleElement;      // the arranged element view holding the title and the artist
static id sg_overlayTransitionToken;

static BOOL isAnyOverlayOpen(void) { return sg_mode != SGRPlayerOverlayNone; }

BOOL SGRPlayerOverlayIsTransitioning(void) {
    return sg_moving;
}

#pragma mark - the overlay

// The thumbnail and the stage (either inline Lyrics or inline Continue Playing Queue), side by side
// under one view so Lyrics/Queue share the exact same thumbnail slide and lifted title row on Now Playing.
@interface SGRPlayerLyricsOverlay : UIView
@property (nonatomic, readonly) UIView *thumb;       // the cover, at full size, moved by its transform
@property (nonatomic, readonly) UIImageView *cover;
@property (nonatomic, readonly) UIView *stage;       // holds either the lyrics view or inline queue view
@property (nonatomic, readonly) SGRSpicyLyricsView *lyrics;
@property (nonatomic, readonly) SGRInlineQueueView *queueView;
- (void)showMode:(SGRPlayerOverlayMode)mode;
- (void)ensureMode:(SGRPlayerOverlayMode)mode;
- (void)syncQueueCanvas;
@end

@implementation SGRPlayerLyricsOverlay {
    UIView *_thumb, *_stage;
    UIImageView *_cover;
    AVPlayerLayer *_queueCanvasLayer;
    SGRSpicyLyricsView *_lyrics;
    SGRInlineQueueView *_queueView;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _thumb = [[UIView alloc] initWithFrame:CGRectZero];
    _thumb.userInteractionEnabled = NO;
    _cover = [[UIImageView alloc] initWithFrame:CGRectZero];
    _cover.contentMode = UIViewContentModeScaleAspectFill;
    _cover.clipsToBounds = YES;
    _cover.layer.cornerCurve = kCACornerCurveContinuous;
    _cover.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _queueCanvasLayer = [AVPlayerLayer layer];
    _queueCanvasLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    _queueCanvasLayer.opacity = 0.0f;
    [_cover.layer addSublayer:_queueCanvasLayer];
    [_thumb addSubview:_cover];
    _stage = [[UIView alloc] initWithFrame:CGRectZero];
    _stage.clipsToBounds = YES;
    [self addSubview:_stage];
    [self addSubview:_thumb];
    [[SGCanvasManager shared] registerSurface:_queueCanvasLayer role:SGCanvasSurfaceQueue];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(syncQueueCanvas) name:SGCanvasDidUpdateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(syncQueueCanvas) name:SGCanvasCacheDidUpdateNotification object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [[SGCanvasManager shared] unregisterSurfaceForRole:SGCanvasSurfaceQueue];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    SGCanvasLayoutSquareLayer(_queueCanvasLayer, _cover, _cover.layer.cornerRadius);
    if (_lyrics && _lyrics.superview == _stage) {
        if (!CGAffineTransformIsIdentity(_lyrics.transform)) _lyrics.transform = CGAffineTransformIdentity;
        if (!CGRectEqualToRect(_lyrics.frame, _stage.bounds)) _lyrics.frame = _stage.bounds;
    }
    if (_queueView && _queueView.superview == _stage) {
        if (!CGAffineTransformIsIdentity(_queueView.transform)) _queueView.transform = CGAffineTransformIdentity;
        if (!CGRectEqualToRect(_queueView.frame, _stage.bounds)) _queueView.frame = _stage.bounds;
    }
}

- (void)syncQueueCanvas {
    SGCanvasLayoutSquareLayer(_queueCanvasLayer, _cover, _cover.layer.cornerRadius);
    BOOL show = (sg_mode == SGRPlayerOverlayQueue) && [[SGCanvasManager shared] isRoleActiveAndReady:SGCanvasSurfaceQueue];
    float target = show ? 1.0f : 0.0f;
    if (fabsf(_queueCanvasLayer.opacity - target) > 0.01f) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _queueCanvasLayer.opacity = target;
        [CATransaction commit];
    }
}

- (UIView *)thumb { return _thumb; }
- (UIImageView *)cover { return _cover; }
- (UIView *)stage { return _stage; }

// The lines seek when they are tapped and the thumbnail takes no touches, so everywhere else the
// overlay would only swallow them: a view that takes touches does, even with nothing on it.
//
// What it hands them to instead is the title row. Translated to the top of the player it is drawn well
// outside the stack view it is arranged in, and UIKit stops looking at a view whose bounds the touch is
// not in, so the add button and the menu that rode up with it are past Spotify's own reach. Asked here
// directly, the row answers for where it is drawn.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit != self) return hit;
    UIView *row = isAnyOverlayOpen() ? sg_info.viewIfLoaded : nil;
    UIView *inRow = row ? [row hitTest:[row convertPoint:point fromView:self] withEvent:event] : nil;
    return inRow == row ? nil : inRow;
}

- (SGRSpicyLyricsView *)lyrics {
    if (!_lyrics) {
        _lyrics = SGRCreateSpicyLyricsView(_stage.bounds);
        _lyrics.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    if (_lyrics.superview != _stage) [_stage addSubview:_lyrics];
    if (!CGAffineTransformIsIdentity(_lyrics.transform)) _lyrics.transform = CGAffineTransformIdentity;
    _lyrics.bounds = (CGRect){CGPointZero, _stage.bounds.size};
    _lyrics.center = CGPointMake(CGRectGetMidX(_stage.bounds), CGRectGetMidY(_stage.bounds));
    return _lyrics;
}

- (SGRInlineQueueView *)queueView {
    if (!_queueView) {
        _queueView = [[SGRInlineQueueView alloc] initWithFrame:_stage.bounds];
        _queueView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    if (_queueView.superview != _stage) [_stage addSubview:_queueView];
    if (!CGAffineTransformIsIdentity(_queueView.transform)) _queueView.transform = CGAffineTransformIdentity;
    _queueView.bounds = (CGRect){CGPointZero, _stage.bounds.size};
    _queueView.center = CGPointMake(CGRectGetMidX(_stage.bounds), CGRectGetMidY(_stage.bounds));
    return _queueView;
}

- (void)showMode:(SGRPlayerOverlayMode)mode {
    if (mode == SGRPlayerOverlayLyrics) {
        [_queueView removeFromSuperview];
        [self lyrics];
    } else if (mode == SGRPlayerOverlayQueue) {
        [_lyrics removeFromSuperview];
        [[self queueView] refreshNow];
    }
    [self syncQueueCanvas];
}

// Idempotent mount check for layout reconciliation passes (never triggers redundant Queue refreshes).
- (void)ensureMode:(SGRPlayerOverlayMode)mode {
    if (mode == SGRPlayerOverlayLyrics) {
        if (!_lyrics || _lyrics.superview != _stage || _queueView.superview == _stage) {
            [self showMode:mode];
        }
    } else if (mode == SGRPlayerOverlayQueue) {
        if (!_queueView || _queueView.superview != _stage || _lyrics.superview == _stage) {
            [self showMode:mode];
        }
    }
}

@end

static SGRPlayerLyricsOverlay *overlayIn(UIView *host) {
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);
    if (!overlay) {
        overlay = [[SGRPlayerLyricsOverlay alloc] initWithFrame:host.bounds];
        objc_setAssociatedObject(host, &kOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // On top of the player: it reaches from under the header row down to the progress bar, so it is over
    // the covers and the gradients and clear of every control. Under them instead, the mixing background
    // Spotify keeps between the two (01.txt:72) would be free to draw over the lines.
    if (overlay.superview != host) [host addSubview:overlay];
    return overlay;
}

#pragma mark - the measurements

typedef struct {
    BOOL ok;
    CGRect cover;     // where Spotify draws the cover now, in the player
    CGRect thumb;     // where it goes
    CGRect stage;     // where the lines go
    CGFloat lift;     // how far the title row rises
} SGRLyricsLayout;

// What a view's frame would be with the translation this file put on it left out.
static CGRect untransformed(UIView *view, UIView *host) {
    CGRect frame = SGFrameIn(view, host);
    CGAffineTransform t = view.transform;
    return CGRectOffset(frame, -t.tx, -t.ty);
}

static SGRLyricsLayout layoutIn(UIView *host) {
    SGRLyricsLayout l = {0};
    UIView *info = sg_info.viewIfLoaded, *duration = sg_duration.viewIfLoaded, *title = sg_titleElement;
    if (!host || host.bounds.size.height < kLivingHeight || !info || !duration) return l;
    CGRect area = SGRPlayerArtworkAreaIn(host), cover = SGRPlayerCoverFrameIn(host);
    if ((CGRectIsNull(cover) || CGRectIsEmpty(cover)) && !CGRectIsEmpty(sg_snapshotCover) && CGSizeEqualToSize(host.bounds.size, sg_snapshotHostSize)) {
        cover = sg_snapshotCover;
    }
    if (CGRectIsNull(cover) || CGRectIsEmpty(cover)) return l;
    CGRect row = untransformed(info, host), bar = untransformed(duration, host);
    // Standard 18pt left edge so the 66x66 thumbnail aligns cleanly with the collapsed title stack.
    CGFloat leading = kTitleLeading;
    CGFloat safeTop = host.window.safeAreaInsets.top > 0 ? host.window.safeAreaInsets.top : host.safeAreaInsets.top;
    if (safeTop < 20) safeTop = 44;
    // Balanced breathing room below the top grabber handle without crowding the status bar.
    CGFloat compactTop = safeTop + 26.0;
    CGFloat areaMinY = (!CGRectIsNull(area) && !CGRectIsEmpty(area)) ? CGRectGetMinY(area) : compactTop;
    CGFloat thumbY = round(MIN(areaMinY + kThumbTop, compactTop));
    l.cover = cover;
    l.thumb = CGRectMake(leading, thumbY, kThumbSide, kThumbSide);
    // Beside the thumbnail when the title can be moved clear of it, under it when it cannot be found.
    CGFloat top = title ? CGRectGetMidY(l.thumb) - row.size.height / 2 : CGRectGetMaxY(l.thumb) + SGRGrid;
    l.lift = top - CGRectGetMinY(row);
    CGFloat lines = MAX(CGRectGetMaxY(l.thumb), top + row.size.height) + kLyricsTop;
    // Always lock the lyrics/queue stage horizontally to host.bounds (x=0, full host width).
    // Never read CGRectGetMinX(area) because CoverArtCellImpl inside Spotify's paging UICollectionView
    // shifts horizontally on track changes/swipes, which would drag lyrics & empty states off-center.
    CGFloat stageH = MAX(0.0, CGRectGetMinY(bar) - kLyricsBottom - lines);
    l.stage = CGRectMake(0.0, lines, host.bounds.size.width, stageH);
    l.ok = l.stage.size.height > kLivingHeight / 2 && l.lift < 0;
    return l;
}

#pragma mark - the title row

// Lifts the unit vertically for inline lyrics/queue and delegates horizontal leading/trailing
// Auto Layout, clipsToBounds, and marquee reset to SGRPlayerLayoutHeaderRow (PlayerHeader.x)
// so titleElement shrinks via Auto Layout instead of shifting over + / ✓.
static void placeTitleRow(SGRLyricsLayout l) {
    UIView *info = sg_info.viewIfLoaded;
    if (!info) return;
    BOOL open = isAnyOverlayOpen();
    CGFloat lift = open ? l.lift : -8.0;
    CGAffineTransform rise = CGAffineTransformMakeTranslation(0, round(lift));
    if (!CGAffineTransformEqualToTransform(info.transform, rise)) info.transform = rise;
    SGRPlayerLayoutHeaderRow(info, open);
}

#pragma mark - opening and closing

BOOL SGRPlayerLyricsAvailable(void) {
    NSString *track = SGKaraokePlayingTrack();
    if (!track.length) return NO;
    return SGKaraokeLinesForTrack(track) != nil ||
           SGLyricsIsFetchingForTrack(track) ||
           (sg_mode == SGRPlayerOverlayLyrics && SGLyricsDidExhaustForTrack(track));
}

BOOL SGRPlayerLyricsOpen(void) {
    return sg_mode == SGRPlayerOverlayLyrics;
}

BOOL SGRPlayerQueueOpen(void) {
    return sg_mode == SGRPlayerOverlayQueue;
}

// Puts the overlay's own views where the measurements say, without animating. The thumbnail is laid out
// at the size and place Spotify draws its cover at and moved by its transform alone, so a pass that
// runs while it is up leaves it exactly where the eye has it: the two are worked out from one
// measurement. Bounds and a centre, not a frame, since both views can be under a transform.
static void place(SGRPlayerLyricsOverlay *overlay, UIView *host, SGRLyricsLayout l) {
    BOOL changed = NO;
    if (!CGAffineTransformIsIdentity(overlay.transform)) {
        overlay.transform = CGAffineTransformIdentity;
        changed = YES;
    }
    // Keep overlay strictly 1:1 with host.bounds (origin {0,0}) so an off-center CoverArtCellImpl
    // in Spotify's horizontal paging carousel can never shift overlay/stage coordinates off-screen.
    if (!CGRectEqualToRect(overlay.frame, host.bounds)) {
        overlay.frame = host.bounds;
        changed = YES;
    }
    CGRect cover = l.cover, stage = l.stage;
    CGRect thumbBounds = (CGRect){CGPointZero, cover.size};
    CGPoint thumbCenter = CGPointMake(CGRectGetMidX(cover), CGRectGetMidY(cover));
    if (!CGRectEqualToRect(overlay.thumb.bounds, thumbBounds)) { overlay.thumb.bounds = thumbBounds; changed = YES; }
    if (!CGPointEqualToPoint(overlay.thumb.center, thumbCenter)) { overlay.thumb.center = thumbCenter; changed = YES; }
    if (!CGRectEqualToRect(overlay.cover.frame, overlay.thumb.bounds)) { overlay.cover.frame = overlay.thumb.bounds; changed = YES; }
    [overlay syncQueueCanvas];
    SGRShadowPlate *plate = SGRShadowPlateIn(overlay.thumb, &kPlateKey);
    CGPoint plateCenter = CGPointMake(CGRectGetMidX(overlay.thumb.bounds), CGRectGetMidY(overlay.thumb.bounds));
    if (!CGRectEqualToRect(plate.bounds, overlay.thumb.bounds)) { plate.bounds = overlay.thumb.bounds; changed = YES; }
    if (!CGPointEqualToPoint(plate.center, plateCenter)) { plate.center = plateCenter; changed = YES; }
    CGRect stageBounds = (CGRect){CGPointZero, stage.size};
    CGPoint stageCenter = CGPointMake(CGRectGetMidX(stage), CGRectGetMidY(stage));
    if (!CGRectEqualToRect(overlay.stage.bounds, stageBounds)) { overlay.stage.bounds = stageBounds; changed = YES; }
    if (!CGPointEqualToPoint(overlay.stage.center, stageCenter)) { overlay.stage.center = stageCenter; changed = YES; }
    if (changed) [overlay setNeedsLayout];
}

// Where the thumbnail's view has to go to land on `l.thumb`, as a transform about its own centre: the
// shadow and the corners travel with it that way, instead of a shadow redrawn on every frame.
static CGAffineTransform thumbTransform(SGRLyricsLayout l) {
    CGFloat scale = l.cover.size.width > 0 ? l.thumb.size.width / l.cover.size.width : 1;
    CGAffineTransform move = CGAffineTransformMakeTranslation(round(CGRectGetMidX(l.thumb) - CGRectGetMidX(l.cover)),
                                                             round(CGRectGetMidY(l.thumb) - CGRectGetMidY(l.cover)));
    return CGAffineTransformConcat(CGAffineTransformMakeScale(scale, scale), move);
}

// The corners as they will be drawn: a radius under a scale is drawn scaled, so the thumbnail asks for
// the radius it wants divided by the shrink, and the two ends of the animation are 12pt and 11pt corners.
static CGFloat thumbRadius(SGRLyricsLayout l, BOOL open) {
    if (!open) return SGRRadiusArtwork;
    CGFloat scale = l.cover.size.width > 0 ? l.thumb.size.width / l.cover.size.width : 1;
    return scale > 0 ? kThumbCorner / scale : SGRRadiusArtwork;
}

static void syncThumbPlate(SGRPlayerLyricsOverlay *overlay, SGRLyricsLayout l, BOOL open) {
    SGRShadowPlate *plate = SGRShadowPlateIn(overlay.thumb, &kPlateKey);
    plate.cornerRadius = thumbRadius(l, open);
    plate.layer.shadowOpacity = open ? 0.34f : 0.45f;
}

static void suppressFloatingChips(UIView *view);

// Cleanly stops/finishes/invalidates every in-flight mode transition animator and strips residual
// layer animations BEFORE a new transition or reconciliation runs. Bumping `sg_transitionGen` FIRST
// ensures any synchronous/asynchronous stale completion block is an immediate no-op.
static NSUInteger stopAllTransitionAnimators(void) {
    NSUInteger nextGen = ++sg_transitionGen;
    NSArray<UIViewPropertyAnimator *> *active = [sg_transitionAnimators copy];
    [sg_transitionAnimators removeAllObjects];
    for (UIViewPropertyAnimator *a in active) {
        if (a.state == UIViewAnimatingStateActive) {
            [a stopAnimation:YES];
        } else if (a.state == UIViewAnimatingStateStopped) {
            [a finishAnimationAtPosition:UIViewAnimatingPositionCurrent];
        }
    }
    UIView *host = sg_host;
    SGRPlayerLyricsOverlay *overlay = host ? objc_getAssociatedObject(host, &kOverlayKey) : nil;
    if (overlay) {
        [overlay.layer removeAllAnimations];
        [overlay.thumb.layer removeAllAnimations];
        [overlay.cover.layer removeAllAnimations];
        [overlay.stage.layer removeAllAnimations];
    }
    UIView *info = sg_info.viewIfLoaded;
    if (info) {
        [info.layer removeAllAnimations];
    }
    sg_moving = NO;
    SGRPlayerSetHeaderTransitioning(NO);
    return nextGen;
}

// Single authoritative, idempotent reconciler enforcing exact mode invariants for Full Now Playing,
// Inline Lyrics, and Inline Queue. Safe to invoke from viewDidLayoutSubviews, track changes,
// presentation callbacks, cancelled swipe-dismiss, and settled animator completions.
static void reconcileLayoutForCurrentMode(BOOL fullSync) {
    if (sg_inReconcile) return;
    if (sg_moving) return;

    UIView *host = sg_host;
    if (!host || host.bounds.size.height < kLivingHeight) return;

    sg_inReconcile = YES;
    BOOL open = isAnyOverlayOpen();
    SGRLyricsLayout l = layoutIn(host);
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);

    suppressFloatingChips(sg_floating.viewIfLoaded);
    SGRPlayerSetHeaderTransitioning(NO);

    if (!open) {
        // Full Now Playing invariants: no lingering overlay, full-width header, visible artwork,
        // identity transforms & native icon bounds on transport/footer controls, full-width scrubber.
        BOOL removedStaleOverlay = NO;
        if (overlay) {
            if (!CGAffineTransformIsIdentity(overlay.thumb.transform)) overlay.thumb.transform = CGAffineTransformIdentity;
            if (overlay.thumb.alpha < 0.99) overlay.thumb.alpha = 1.0;
            if (!CGAffineTransformIsIdentity(overlay.stage.transform)) overlay.stage.transform = CGAffineTransformIdentity;
            if (overlay.stage.alpha > 0.001) overlay.stage.alpha = 0.0;
            if (overlay.superview) {
                [overlay removeFromSuperview];
                removedStaleOverlay = YES;
            }
        }
        sg_snapshotCover = CGRectZero;
        sg_snapshotHostSize = CGSizeZero;

        if (fullSync || removedStaleOverlay) {
            [SGRPlayerField() setLyricsReadabilityActive:NO animated:NO];
            [[SGCanvasManager shared] setInlineLyricsOccluding:NO];
            [[SGCanvasManager shared] setSurfaceVisible:NO role:SGCanvasSurfaceQueue];
            SGRPlayerCanvasRefreshVisibility();
        }
        SGRPlayerReconcileArtworkVisibility(NO);

        placeTitleRow(l);
        if (fullSync || removedStaleOverlay) {
            SGRPlayerLyricsChanged();
            if (!SGRPlayerIsTransitioning()) {
                SGRPlayerReconcileControlsLayout();
                SGRPlayerReconcileFooterLayout();
            }
        }
        sg_inReconcile = NO;
        return;
    }

    // Inline Lyrics / Inline Queue invariants.
    if (l.ok) {
        overlay = overlayIn(host);
        if (overlay.hidden) overlay.hidden = NO;
        if (overlay.alpha < 0.99) overlay.alpha = 1.0;
        place(overlay, host, l);
        [overlay ensureMode:sg_mode];
        if (!overlay.cover.image) {
            UIImage *art = SGRNowPlayingArtwork(NULL, NULL);
            if (art) overlay.cover.image = art;
        }
        if (overlay.thumb.alpha < 0.99) overlay.thumb.alpha = 1.0;
        CGAffineTransform away = thumbTransform(l);
        if (!CGAffineTransformEqualToTransform(overlay.thumb.transform, away)) overlay.thumb.transform = away;
        overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
        syncThumbPlate(overlay, l, YES);
        if (overlay.stage.alpha < 0.99) overlay.stage.alpha = 1.0;
        if (!CGAffineTransformIsIdentity(overlay.stage.transform)) overlay.stage.transform = CGAffineTransformIdentity;
        [overlay syncQueueCanvas];
        if (sg_mode == SGRPlayerOverlayLyrics) {
            if (!CGAffineTransformIsIdentity(overlay.lyrics.transform)) overlay.lyrics.transform = CGAffineTransformIdentity;
            if (!CGRectEqualToRect(overlay.lyrics.frame, overlay.stage.bounds)) overlay.lyrics.frame = overlay.stage.bounds;
        } else if (sg_mode == SGRPlayerOverlayQueue) {
            if (!CGAffineTransformIsIdentity(overlay.queueView.transform)) overlay.queueView.transform = CGAffineTransformIdentity;
            if (!CGRectEqualToRect(overlay.queueView.frame, overlay.stage.bounds)) overlay.queueView.frame = overlay.stage.bounds;
        }
        placeTitleRow(l);
        SGRPlayerReconcileArtworkVisibility(YES);
    }

    if (fullSync) {
        SGRPlayerLyricsChanged();
        if (!SGRPlayerIsTransitioning()) {
            SGRPlayerReconcileControlsLayout();
            SGRPlayerReconcileFooterLayout();
        }
    }
    sg_inReconcile = NO;
}

void SGRPlayerApplyLayoutForCurrentMode(BOOL animated) {
    if (sg_inReconcile) return;
    if (animated) {
        stopAllTransitionAnimators();
    } else if (sg_moving) {
        // Never fight an actively running 0.48s open/close spring from a mid-flight layout pass.
        return;
    }
    reconcileLayoutForCurrentMode(YES);
}

static void setOverlayMode(SGRPlayerOverlayMode targetMode, BOOL animated) {
    UIView *host = sg_host;
    if (targetMode == sg_mode) {
        if (!sg_moving) SGRPlayerApplyLayoutForCurrentMode(NO);
        return;
    }
    if (!host) {
        SGLog(@"redesign player: overlay requested before the player laid out");
        if (targetMode == SGRPlayerOverlayNone) {
            stopAllTransitionAnimators();
            sg_mode = SGRPlayerOverlayNone;
            SGRPlayerLyricsChanged();
        }
        return;
    }
    BOOL wasOpen = (sg_mode != SGRPlayerOverlayNone);
    BOOL willOpen = (targetMode != SGRPlayerOverlayNone);

    // Flush pending layout BEFORE snapshotting artwork target rects so open/close never reads a stale frame.
    if (animated && !SGRReduceMotion() && !(wasOpen && willOpen)) {
        [UIView performWithoutAnimation:^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            [host layoutIfNeeded];
            [CATransaction commit];
        }];
    }

    SGRLyricsLayout l = layoutIn(host);
    if (!willOpen && wasOpen && (CGRectIsNull(l.cover) || CGRectIsEmpty(l.cover))) {
        if (!CGRectIsEmpty(sg_snapshotCover) && CGSizeEqualToSize(host.bounds.size, sg_snapshotHostSize)) {
            l.cover = sg_snapshotCover;
        }
    }
    if (willOpen && !l.ok) {
        SGLog(@"redesign player: overlay has nowhere to go (stage %.0fx%.0f, lift %.0f)", l.stage.size.width, l.stage.size.height, l.lift);
        return;
    }
    UIImage *picture = SGRNowPlayingArtwork(NULL, NULL);
    if (willOpen && !wasOpen && !picture) {
        SGLog(@"redesign player: no artwork read yet, overlay stays down");
        return;
    }

    // Always cancel/invalidate any in-flight transition animators BEFORE starting a new mode transition.
    if (!sg_transitionAnimators) sg_transitionAnimators = [NSMutableArray array];
    NSUInteger transitionGen = stopAllTransitionAnimators();

    BOOL canvasActive = SGRPlayerCanvasSuppressesStaticCover();
    // Lock static cover suppression immediately BEFORE flipping modes so Canvas tracks never
    // briefly expose the static square cover underneath or on top during open/close.
    if (canvasActive) {
        SGRPlayerSetCoverHiddenForCanvasImmediate(YES);
    }

    sg_mode = targetMode;
    SGRPlayerLyricsChanged();
    [[SGCanvasManager shared] setInlineLyricsOccluding:(targetMode == SGRPlayerOverlayLyrics)];
    [[SGCanvasManager shared] setSurfaceVisible:(targetMode == SGRPlayerOverlayQueue) role:SGCanvasSurfaceQueue];
    SGRPlayerCanvasRefreshVisibility();
    // Darken ONLY the moving artwork background layer strictly behind all Lyrics/Queue UI.
    [SGRPlayerField() setLyricsReadabilityActive:(targetMode == SGRPlayerOverlayLyrics || targetMode == SGRPlayerOverlayQueue) animated:animated];

    // Closing to Full mode when cover rect cannot be measured (e.g. off-window / mid-dismiss):
    // skip animated thumb fly-back and reconcile Full mode invariants immediately so artwork never vanishes.
    if (!willOpen && (CGRectIsNull(l.cover) || CGRectIsEmpty(l.cover))) {
        SGRPlayerApplyLayoutForCurrentMode(NO);
        return;
    }

    SGRPlayerLyricsOverlay *overlay = overlayIn(host);
    // Lock/snapshot the artwork frame before starting open/close so mid-transition layouts can't shift it.
    if (!CGRectIsNull(l.cover) && !CGRectIsEmpty(l.cover)) {
        sg_snapshotCover = l.cover;
        sg_snapshotHostSize = host.bounds.size;
    }
    CGAffineTransform away = thumbTransform(l);

    // Direct swap between Inline Lyrics <-> Inline Queue while already open: keep thumbnail & title
    // rock steady (reconciling immediately in case we interrupted an open spring!) and smoothly
    // crossfade the stage content with a token-guarded interruptible animator.
    if (wasOpen && willOpen) {
        [UIView performWithoutAnimation:^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            place(overlay, host, l);
            [overlay showMode:targetMode];
            if (!overlay.cover.image && picture) overlay.cover.image = picture;
            overlay.thumb.alpha = 1.0;
            overlay.thumb.transform = away;
            overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
            syncThumbPlate(overlay, l, YES);
            placeTitleRow(l);
            SGRPlayerReconcileArtworkVisibility(YES);
            [overlay syncQueueCanvas];
            [overlay layoutIfNeeded];
            [CATransaction commit];
        }];
        if (animated && !SGRReduceMotion()) {
            overlay.stage.alpha = 0.0;
            overlay.stage.transform = CGAffineTransformMakeScale(kLyricsEnterScale, kLyricsEnterScale);
            UIViewPropertyAnimator *swapAnim = [[UIViewPropertyAnimator alloc] initWithDuration:kOverlaySwapDuration curve:UIViewAnimationCurveEaseInOut animations:^{
                overlay.stage.alpha = 1.0;
                overlay.stage.transform = CGAffineTransformIdentity;
            }];
            swapAnim.interruptible = YES;
            [sg_transitionAnimators addObject:swapAnim];
            [swapAnim addCompletion:^(__unused UIViewAnimatingPosition pos) {
                if (transitionGen != sg_transitionGen) return;
                [sg_transitionAnimators removeAllObjects];
                SGRPlayerApplyLayoutForCurrentMode(NO);
            }];
            [swapAnim startAnimation];
        } else {
            overlay.stage.alpha = 1.0;
            overlay.stage.transform = CGAffineTransformIdentity;
            SGRPlayerApplyLayoutForCurrentMode(NO);
        }
        return;
    }

    // Transition between Full Cover <-> Open Overlay (Lyrics or Queue).
    // When Canvas is active on Now Playing, NEVER fly/expand the static square album artwork card
    // over the live Canvas — instead fade the 66x66 thumbnail cleanly in/out in place at `away`.
    CGAffineTransform awayCompact = CGAffineTransformConcat(CGAffineTransformMakeScale(0.90, 0.90), away);
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        place(overlay, host, l);
        if (canvasActive) {
            overlay.thumb.transform = willOpen ? awayCompact : away;
            overlay.thumb.alpha = willOpen ? 0.0 : 1.0;
            overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
            syncThumbPlate(overlay, l, YES);
        } else {
            overlay.thumb.alpha = 1.0;
            overlay.thumb.transform = willOpen ? CGAffineTransformIdentity : away;
            overlay.cover.layer.cornerRadius = thumbRadius(l, !willOpen);
            syncThumbPlate(overlay, l, !willOpen);
        }
        if (willOpen) {
            overlay.cover.image = picture;
            overlay.stage.alpha = 0;
            overlay.stage.transform = CGAffineTransformMakeScale(kLyricsEnterScale, kLyricsEnterScale);
            [overlay showMode:targetMode];
            SGRPlayerReconcileArtworkVisibility(YES);
        }
        [overlay layoutIfNeeded];
        [CATransaction commit];
    }];

    void (^show)(void) = ^{
        overlay.stage.alpha = willOpen ? 1 : 0;
        overlay.stage.transform = willOpen ? CGAffineTransformIdentity
                                           : CGAffineTransformMakeScale(kLyricsEnterScale, kLyricsEnterScale);
    };
    void (^settled)(BOOL) = ^(__unused BOOL finished) {
        if (transitionGen != sg_transitionGen) return;
        [sg_transitionAnimators removeAllObjects];
        sg_moving = NO;
        SGRPlayerSetHeaderTransitioning(NO);
        SGRPlayerApplyLayoutForCurrentMode(NO);
    };

    if (!animated || SGRReduceMotion()) {
        settled(YES);
    } else if (willOpen) {
        // Coordinated open springs:
        // 1) Shrink cover + shift title leading edge to thumb.maxX + 12pt immediately (0.46s spring).
        // 2) Lift title row vertically with a 0.08s lead-in (0.50s spring) so the shrinking cover has
        //    already cleared x = 96pt before the title arrives beside it — zero overlap on any frame.
        sg_moving = YES;
        SGRPlayerSetHeaderTransitioning(YES);
        UIView *info = sg_info.viewIfLoaded;
        [UIView performWithoutAnimation:^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            if (info) {
                SGRPlayerPrepareHeaderTransition(info);
                SGRPlayerLayoutHeaderRow(info, NO);
                info.transform = CGAffineTransformMakeTranslation(0, -8.0);
            }
            if (canvasActive) {
                overlay.thumb.transform = awayCompact;
                overlay.thumb.alpha = 0.0;
                overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
                syncThumbPlate(overlay, l, YES);
            } else {
                overlay.thumb.alpha = 1.0;
                overlay.thumb.transform = CGAffineTransformIdentity;
                overlay.cover.layer.cornerRadius = thumbRadius(l, NO);
                syncThumbPlate(overlay, l, NO);
            }
            [host layoutIfNeeded];
            [CATransaction commit];
        }];

        UISpringTimingParameters *primaryTiming = [[UISpringTimingParameters alloc] initWithDampingRatio:kOverlaySpringDamping initialVelocity:CGVectorMake(0, 0)];
        UIViewPropertyAnimator *primaryAnim = [[UIViewPropertyAnimator alloc] initWithDuration:(canvasActive ? kOverlayTransitionDuration : kThumbShrinkDuration) timingParameters:primaryTiming];
        primaryAnim.interruptible = YES;
        [sg_transitionAnimators addObject:primaryAnim];
        [primaryAnim addAnimations:^{
            overlay.thumb.transform = away;
            overlay.thumb.alpha = 1.0;
            overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
            syncThumbPlate(overlay, l, YES);
            if (info) {
                if (canvasActive) info.transform = CGAffineTransformMakeTranslation(0, round(l.lift));
                SGRPlayerUpdateHeaderRowConstraints(info, YES);
            }
            sg_floating.viewIfLoaded.alpha = 0;
            [host layoutIfNeeded];
        }];

        void (^finishOpen)(UIViewAnimatingPosition) = ^(__unused UIViewAnimatingPosition pos) {
            if (transitionGen != sg_transitionGen) return;
            [UIView performWithoutAnimation:^{
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                if (info) {
                    info.transform = CGAffineTransformMakeTranslation(0, round(l.lift));
                }
                overlay.thumb.alpha = 1.0;
                overlay.thumb.transform = away;
                overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
                syncThumbPlate(overlay, l, YES);
                [CATransaction commit];
                settled(YES);
            }];
        };

        if (canvasActive) {
            [primaryAnim addAnimations:show delayFactor:0.22];
            [primaryAnim addCompletion:finishOpen];
            [primaryAnim startAnimation];
        } else {
            UISpringTimingParameters *liftTiming = [[UISpringTimingParameters alloc] initWithDampingRatio:kOverlaySpringDamping initialVelocity:CGVectorMake(0, 0)];
            UIViewPropertyAnimator *liftAnim = [[UIViewPropertyAnimator alloc] initWithDuration:kInfoLiftDuration timingParameters:liftTiming];
            liftAnim.interruptible = YES;
            [sg_transitionAnimators addObject:liftAnim];
            [liftAnim addAnimations:^{
                if (info) info.transform = CGAffineTransformMakeTranslation(0, round(l.lift));
            }];
            [liftAnim addAnimations:show delayFactor:0.22];
            [liftAnim addCompletion:finishOpen];
            [primaryAnim startAnimation];
            [liftAnim startAnimationAfterDelay:kInfoLiftDelay];
        }
    } else {
        // Single shared interruptible close spring (0.48s, damping 0.88):
        // 1) At delayFactor 0.0: drops title row, widens title & fade mask synchronously on frame 0,
        //    and fades lyrics/queue stage out (plus thumbnail in-place when Canvas is active).
        // 2) At delayFactor 0.12 (static cover): expands cover smoothly right behind the dropping title
        //    with zero overlap on any frame.
        sg_moving = YES;
        SGRPlayerSetHeaderTransitioning(YES);
        UIView *info = sg_info.viewIfLoaded;
        [UIView performWithoutAnimation:^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            if (info) {
                SGRPlayerPrepareHeaderTransition(info);
                SGRPlayerLayoutHeaderRow(info, YES);
                info.transform = CGAffineTransformMakeTranslation(0, round(l.lift));
            }
            overlay.thumb.alpha = 1.0;
            overlay.thumb.transform = away;
            overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
            syncThumbPlate(overlay, l, YES);
            [host layoutIfNeeded];
            [CATransaction commit];
        }];

        UISpringTimingParameters *closeTiming = [[UISpringTimingParameters alloc] initWithDampingRatio:kOverlaySpringDamping initialVelocity:CGVectorMake(0, 0)];
        UIViewPropertyAnimator *closeAnim = [[UIViewPropertyAnimator alloc] initWithDuration:kOverlayTransitionDuration timingParameters:closeTiming];
        closeAnim.interruptible = YES;
        [sg_transitionAnimators addObject:closeAnim];
        [closeAnim addAnimations:^{
            overlay.stage.alpha = 0;
            overlay.stage.transform = CGAffineTransformMakeScale(kLyricsEnterScale, kLyricsEnterScale);
            if (canvasActive) {
                overlay.thumb.alpha = 0.0;
                overlay.thumb.transform = awayCompact;
            }
            if (info) {
                info.transform = CGAffineTransformMakeTranslation(0, -8.0);
                SGRPlayerUpdateHeaderRowConstraints(info, NO);
            }
            sg_floating.viewIfLoaded.alpha = 0;
            [host layoutIfNeeded];
        }];
        if (!canvasActive) {
            [closeAnim addAnimations:^{
                overlay.thumb.transform = CGAffineTransformIdentity;
                overlay.cover.layer.cornerRadius = thumbRadius(l, NO);
                syncThumbPlate(overlay, l, NO);
            } delayFactor:0.12];
        }
        [closeAnim addCompletion:^(__unused UIViewAnimatingPosition pos) {
            if (transitionGen != sg_transitionGen) return;
            [UIView performWithoutAnimation:^{
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                if (info) {
                    info.transform = CGAffineTransformMakeTranslation(0, -8.0);
                }
                if (!canvasActive) {
                    overlay.thumb.transform = CGAffineTransformIdentity;
                    overlay.cover.layer.cornerRadius = thumbRadius(l, NO);
                    syncThumbPlate(overlay, l, NO);
                }
                [CATransaction commit];
                settled(YES);
                if (info) [info layoutIfNeeded];
            }];
        }];
        [closeAnim startAnimation];
    }
}

void SGRPlayerToggleLyrics(void) {
    SGPlayFeedback(SGFeedbackSheet);
    if (sg_mode == SGRPlayerOverlayLyrics) {
        setOverlayMode(SGRPlayerOverlayNone, YES);
    } else {
        setOverlayMode(SGRPlayerOverlayLyrics, YES);
    }
}

void SGRPlayerToggleQueue(void) {
    SGPlayFeedback(SGFeedbackSheet);
    if (sg_mode == SGRPlayerOverlayQueue) {
        setOverlayMode(SGRPlayerOverlayNone, YES);
    } else {
        setOverlayMode(SGRPlayerOverlayQueue, YES);
    }
}

static void suppressFloatingChips(UIView *view) {
    if (!view) return;
    if (view.alpha != 0) view.alpha = 0;
    if (!view.hidden) view.hidden = YES;
    view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
    NSLayoutConstraint *zeroH = objc_getAssociatedObject(view, &kFloatZeroHKey);
    for (NSLayoutConstraint *c in view.constraints) {
        if (c == zeroH) continue;
        if (c.firstItem == view && c.secondItem == nil && c.firstAttribute == NSLayoutAttributeHeight) {
            if (c.relation == NSLayoutRelationEqual) c.constant = 0;
            else c.active = NO;
        }
    }
    if (!zeroH) {
        zeroH = [view.heightAnchor constraintEqualToConstant:0];
        zeroH.priority = UILayoutPriorityRequired - 1;
        zeroH.active = YES;
        objc_setAssociatedObject(view, &kFloatZeroHKey, zeroH, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (!zeroH.active) {
        zeroH.active = YES;
    }
}

// A layout pass, a new track or a turn of the phone: delegates to the lightweight non-looping
// reconciler pass (guarded against recursive layout loops and skipped while a mode spring runs).
static void replace(void) {
    reconcileLayoutForCurrentMode(NO);
}

#pragma mark - the units

%hook _TtC19NowPlaying_ViewImpl24NowPlayingViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host || host.bounds.size.height < kLivingHeight) return;
    if (sg_host != host) {
        sg_host = host;
        SGLog(@"redesign player: the lyrics have the player's view %.0fx%.0f", host.bounds.size.width, host.bounds.size.height);
    }
    reconcileLayoutForCurrentMode(NO);
    if (!sg_moving && !SGRPlayerIsTransitioning()) {
        SGRPlayerReconcileControlsLayout();
        SGRPlayerReconcileFooterLayout();
    }
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (host && host.bounds.size.height >= kLivingHeight) sg_host = host;
    if (sg_moving && !isAnyOverlayOpen()) stopAllTransitionAnimators();
    SGKaraokeRefreshIfNeeded();
    SGRPlayerLyricsChanged();
    if (sg_mode == SGRPlayerOverlayLyrics) {
        SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);
        [overlay.lyrics refreshLyricsIfNeeded];
    }
    SGRPlayerApplyLayoutForCurrentMode(NO);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (host && host.bounds.size.height >= kLivingHeight) sg_host = host;
    SGRPlayerApplyLayoutForCurrentMode(NO);
}

// The bar morphs back out of a full size cover as the player closes, so the thumbnail is put away first
// and any in-flight inline transition animator is cancelled cleanly before dismissal.
- (void)viewWillDisappear:(BOOL)animated {
    SGRPlayerDismissLyricsTimingTray();
    if (isAnyOverlayOpen()) {
        setOverlayMode(SGRPlayerOverlayNone, NO);
    } else if (sg_moving) {
        stopAllTransitionAnimators();
        SGRPlayerApplyLayoutForCurrentMode(NO);
    }
    %orig;
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    if (isAnyOverlayOpen()) {
        setOverlayMode(SGRPlayerOverlayNone, NO);
    } else if (sg_moving) {
        stopAllTransitionAnimators();
    }
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    SGRPlayerLyricsOverlay *overlay = host ? objc_getAssociatedObject(host, &kOverlayKey) : nil;
    if (overlay.superview) [overlay removeFromSuperview];
    SGRPlayerReconcileArtworkVisibility(NO);
}
%end

%hook _TtC20NowPlaying_ModesImpl23InformationElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    UIViewController *unit = (UIViewController *)self;
    sg_info = unit;
    UIView *host = unit.viewIfLoaded;
    // The title and the artist are two labels of one arranged element view, which is what moves.
    UIView *label = SGRFindByIdentifier(host, @"now-playing-title-label", &kTitleKey);
    UIView *element = nil;
    for (UIView *v = label; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class] &&
            ((UIStackView *)v.superview).axis == UILayoutConstraintAxisHorizontal) {
            element = v;
            break;
        }
    }
    if (element && sg_titleElement != element) {
        sg_titleElement = element;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ SGLog(@"redesign player: the title rides on %@ %@", NSStringFromClass(element.class), NSStringFromCGRect(element.frame)); });
    }
    replace();
}
%end

%hook _TtC20NowPlaying_ModesImpl19DurationElementUnit
- (void)viewDidLayoutSubviews {
    %orig;
    sg_duration = (UIViewController *)self;
    replace();
}
%end

// Permanently hide Spotify's "Switch to video" pill button & collapse its height to 0pt so it never
// clutters above the track title.
%hook _TtC20NowPlaying_ModesImpl20FloatingElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    sg_floating = (UIViewController *)self;
    suppressFloatingChips(((UIViewController *)self).viewIfLoaded);
    replace();
}
%end

#pragma mark - the track changing under them

@interface SGRPlayerLyricsWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRPlayerLyricsWatcher {
    NSString *_track;
    NSUInteger _generation;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *track = SGURIString(state.track.URI);
    if (!track || [track isEqualToString:_track]) return;
    _track = track;
    NSUInteger gen = ++_generation;
    if (SGAppIsBackgrounded()) return;
    SGRPlayerLyricsChanged();
    SGRPlayerApplyLayoutForCurrentMode(NO);
    if (sg_mode == SGRPlayerOverlayLyrics && sg_host) {
        SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
        [overlay.lyrics refreshLyricsIfNeeded];
    }
    // Lyrics arrive a moment after the track does, so refresh the glyph while they load.
    // Never forcibly close the lyrics view when a track is instrumental or has no lyrics.
    for (NSNumber *delay in @[@1, @(kLyricsGrace)]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gen != self->_generation || SGAppIsBackgrounded()) return;
            SGRPlayerLyricsChanged();
            SGRPlayerApplyLayoutForCurrentMode(NO);
        });
    }
}

@end

static SGRPlayerLyricsWatcher *sg_watcher;

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    sg_watcher = [SGRPlayerLyricsWatcher new];
    SGAddPlayerStateObserver(sg_watcher);
    sg_overlayTransitionToken = [NSObject new];
    SGRObservePlayerTransition(sg_overlayTransitionToken, nil, ^(__unused id owner) {
        // Reconcile after presentation completes OR after a cancelled swipe-to-dismiss returns to Now Playing.
        SGRPlayerApplyLayoutForCurrentMode(NO);
    });
    [NSNotificationCenter.defaultCenter addObserverForName:SGLyricsStatusDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        SGRPlayerLyricsChanged();
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        SGKaraokeRefreshIfNeeded();
        SGRPlayerLyricsChanged();
        if (sg_mode == SGRPlayerOverlayLyrics && sg_host) {
            SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
            [overlay.lyrics refreshLyricsIfNeeded];
        }
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:SGRNowPlayingArtworkDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (!isAnyOverlayOpen()) return;
        SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
        UIImage *img = SGRNowPlayingArtwork(NULL, NULL);
        if (!img || !overlay.cover) return;
        if (!SGRReduceMotion() && overlay.cover.window) {
            [UIView transitionWithView:overlay.cover
                              duration:0.32
                               options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                            animations:^{ overlay.cover.image = img; }
                            completion:nil];
        } else {
            overlay.cover.image = img;
        }
    }];
    SGRequireClasses(@[
        @"_TtC19NowPlaying_ViewImpl24NowPlayingViewController",
        @"_TtC20NowPlaying_ModesImpl23InformationElementsUnit",
        @"_TtC20NowPlaying_ModesImpl19DurationElementUnit",
        @"_TtC20NowPlaying_ModesImpl20FloatingElementsUnit",
    ]);
}

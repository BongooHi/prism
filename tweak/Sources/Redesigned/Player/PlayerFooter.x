// Player redesign: the footer as the Music app's row of three glyphs, lyrics, devices and queue, spread
// evenly across the player, and no share button.
//
// Spotify's footer is Connect with the device's name at the leading edge, share, and the queue at the
// trailing edge. Connect and the queue stay Spotify's controls (the device sheet, the remote device
// tint, the Jam avatars) and are only moved, by a translation of the arranged view that holds each: a
// transform survives the stack view laying them out again, and moving the holder keeps its touches
// inside its own bounds. The device name goes transparent, since the glyph alone sits in the middle.
// Spotify has no lyrics control down here, so that one is the Kit's glyph button, and it turns the
// lyrics in the player on and off (PlayerLyrics.x): filled while they are up, dimmed and dead for a
// track that has none.
//
// The row sits lower than Spotify puts it, just over the home indicator the way the Music app's does
// (issue #54): the footer unit's view is translated down, the controls follow it part of the way, and a
// band of the redesign's hands the touches below the bottom stack's bounds back to the row.
//
// Tree (trees/clean/player/01.txt:295-320): FooterElementsUnit's view 402x44 > UIStackView 382x44 >
// ElementView > ConnectButtonOutputSwitcherViewHolder id=Components.ConnectButtonOutputSwitcher 153x36
// (a 19x19 UIImageView glyph and a MarqueeLabel with the device name), a spacer, a hidden media trimmer,
// ElementView > EncoreButton id=ShareButtonNowPlayingView 44x44, ElementView > Queue control
// id=QueueButtonNowPlaying 47x32.
#import <AVFoundation/AVFoundation.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Player.h"
#import "PlayerQueue.h"

static const CGFloat kLyricsGlyphSize = 17;
// Filled and at full strength while the lyrics are up, the way the Music app marks the control that is on.
static NSString *const kLyricsSymbol = @"quote.bubble", *const kLyricsSymbolOpen = @"quote.bubble.fill";
// Where the three glyphs sit, as parts of the footer's width.
static const CGFloat kLeading = 0.2, kMiddle = 0.5, kTrailing = 0.8;
static const CGFloat kGlyphMaxWidth = 36;

// Rebalance vertical rhythm on Now Playing: pull the bottom utility row cleanly above the home indicator
// and let the transport controls follow with generous separation below the scrub bar & audio quality badge.
static const CGFloat kRowAboveSafeArea = 10, kRowMinBottom = 24;
static const CGFloat kControlsShare = 0.56;

static char kConnectKey, kConnectGlyphKey, kShareKey, kTrimmerKey, kQueueKey, kLyricsGlyphKey, kQueueGlyphKey, kReachKey;
static __weak SGRGlyphButton *sg_lyricsGlyph, *sg_queueGlyph;
static __weak UIView *sg_connectView, *sg_footerHost;
static id sg_footerTransitionToken;
static UIView *connectGlyphIn(UIView *holder);

static NSString *symbolForActiveAudioRoute(void) {
    AVAudioSessionPortDescription *out = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    if (!out) return @"airplayaudio";
    AVAudioSessionPort portType = out.portType;
    NSString *name = out.portName.lowercaseString ?: @"";
    if ([portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothLE] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothHFP]) {
        if ([name containsString:@"airpods max"]) return @"airpodsmax";
        if ([name containsString:@"airpods pro"]) return @"airpodspro";
        if ([name containsString:@"airpods"]) return @"airpods";
        if ([name containsString:@"beats"]) return @"beats.headphones";
        if ([name containsString:@"speaker"] || [name containsString:@"homepod"] || [name containsString:@"bose"] || [name containsString:@"jbl"] || [name containsString:@"sonos"]) {
            return @"hifispeaker.fill";
        }
        return @"headphones";
    }
    if ([portType isEqualToString:AVAudioSessionPortHeadphones]) return @"headphones";
    if ([portType isEqualToString:AVAudioSessionPortCarAudio]) return @"car.fill";
    if ([portType isEqualToString:AVAudioSessionPortHDMI]) return @"tv.fill";
    if ([portType isEqualToString:AVAudioSessionPortUSBAudio]) return @"cable.connector";
    if ([portType isEqualToString:AVAudioSessionPortAirPlay]) return @"airplayaudio";
    return @"airplayaudio";
}

static Class encoreIconClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cls = NSClassFromString(@"SPTEncoreIconView"); });
    return cls;
}

static void applyDynamicRouteIconOnConnect(UIView *connect, UIView *nativeGlyph) {
    if (!connect) return;
    if ([nativeGlyph isKindOfClass:SGRGlyphView.class]) nativeGlyph = nil;

    NSString *sym = symbolForActiveAudioRoute();
    SGRGlyphView *routeGlyph = objc_getAssociatedObject(connect, &kConnectGlyphKey);
    if (!routeGlyph) {
        routeGlyph = [[SGRGlyphView alloc] initWithSymbol:sym pointSize:kLyricsGlyphSize weight:UIImageSymbolWeightRegular];
        routeGlyph.userInteractionEnabled = NO;
        objc_setAssociatedObject(connect, &kConnectGlyphKey, routeGlyph, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // Permanently suppress EVERY native Connect icon (UIImageView via SGRSuppress so Spotify cannot
    // un-hide it on route/state updates, plus SPTEncoreIconView via SGRPlayerVanish) and strip any
    // duplicate/orphaned SGRGlyphView so only our single routeGlyph is ever visible.
    Class iconCls = encoreIconClass();
    __block NSMutableArray<UIView *> *orphans = nil;
    SGForEachView(connect, ^(UIView *v) {
        if (v == routeGlyph) return;
        if ([v isKindOfClass:SGRGlyphView.class]) {
            if (!orphans) orphans = [NSMutableArray array];
            [orphans addObject:v];
            return;
        }
        if ([v isKindOfClass:UIImageView.class]) {
            SGRSuppress(v);
            SGRPlayerVanish(v);
            return;
        }
        if (iconCls && [v isKindOfClass:iconCls]) {
            SGRPlayerVanish(v);
            return;
        }
        if (v.bounds.size.width <= 10.0 && v.bounds.size.height <= 10.0 && v.backgroundColor) {
            CGFloat r = 0, g = 0, b = 0, a = 0;
            if ([v.backgroundColor getRed:&r green:&g blue:&b alpha:&a] && a > 0.1 && g > 0.45 && g > r * 1.40) {
                SGRPlayerVanish(v);
            }
        }
    });
    for (UIView *orphan in orphans) [orphan removeFromSuperview];

    if (![routeGlyph.symbol isEqualToString:sym]) {
        [routeGlyph setSymbol:sym animated:NO];
    }
    [routeGlyph resetToNativeSize];
    // Always lock strictly to the same muted Apple Music grey/white as Lyrics and Queue.
    routeGlyph.tintColor = SGRSecondary();
    routeGlyph.alpha = 1.0;

    UIView *anchorHost = (nativeGlyph && nativeGlyph.superview) ? nativeGlyph.superview : connect;
    if (anchorHost.clipsToBounds) anchorHost.clipsToBounds = NO;
    if (routeGlyph.superview != anchorHost) [anchorHost addSubview:routeGlyph];
    [anchorHost bringSubviewToFront:routeGlyph];
    if (nativeGlyph && nativeGlyph.bounds.size.width > 0) {
        routeGlyph.center = nativeGlyph.center;
    } else {
        routeGlyph.center = CGPointMake(CGRectGetMidX(anchorHost.bounds), CGRectGetMidY(anchorHost.bounds));
    }
}

void SGRPlayerRefreshFooterTint(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sg_connectView) {
            applyDynamicRouteIconOnConnect(sg_connectView, connectGlyphIn(sg_connectView));
        }
    });
}

// The view the footer's stack view arranges around `view`.
static UIView *arrangedAround(UIView *view, UIView *host) {
    for (UIView *v = view; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class]) return v;
    }
    return nil;
}

// Where `point` of `view` is in the host with the arranged view's own transform left out.
static CGFloat untransformedX(UIView *arranged, UIView *view, CGPoint point, UIView *host) {
    CGPoint local = [view convertPoint:point toView:arranged];
    CGPoint inRow = CGPointMake(arranged.center.x + local.x - CGRectGetMidX(arranged.bounds), arranged.center.y);
    return [arranged.superview convertPoint:inRow toView:host].x;
}

static CGFloat moveTo(UIView *arranged, UIView *view, CGPoint point, UIView *host, CGFloat x) {
    if (!arranged || !view || !host) return -1;
    if (arranged.bounds.size.width < 1.0 || view.bounds.size.width < 1.0 || host.bounds.size.width < 100.0) return -1;
    CGFloat from = untransformedX(arranged, view, point, host);
    CGFloat limit = host.bounds.size.width * 0.65;
    CGFloat dx = MAX(-limit, MIN(limit, round(x - from)));
    CGAffineTransform transform = CGAffineTransformMakeTranslation(dx, 0);
    if (!CGAffineTransformEqualToTransform(arranged.transform, transform)) arranged.transform = transform;
    return from;
}

#pragma mark - lyrics

void SGRPlayerLyricsChanged(void) {
    SGRGlyphButton *glyph = sg_lyricsGlyph;
    if (glyph) {
        BOOL enabled = YES, open = SGRPlayerLyricsOpen();
        BOOL wasOpen = [glyph.glyph.symbol isEqualToString:kLyricsSymbolOpen];
        BOOL animated = (wasOpen != open) && glyph.window && !SGRPlayerIsTransitioning();
        if (wasOpen != open) [glyph.glyph setSymbol:open ? kLyricsSymbolOpen : kLyricsSymbol animated:animated];
        void (^mark)(void) = ^{
            glyph.enabled = enabled;
            glyph.backgroundColor = open ? [UIColor colorWithWhite:1 alpha:0.78] : UIColor.clearColor;
            glyph.glyph.tintColor = open ? [UIColor colorWithWhite:0.0 alpha:0.85] : SGRSecondary();
        };
        if (animated) SGRAnimate(SGRMotionFade, mark, nil);
        else mark();
    }
    SGRGlyphButton *q = sg_queueGlyph;
    if (q) {
        static char kLastQOpenKey;
        BOOL qOpen = SGRPlayerQueueOpen();
        NSNumber *prev = objc_getAssociatedObject(q, &kLastQOpenKey);
        if (!prev || prev.boolValue != qOpen) {
            objc_setAssociatedObject(q, &kLastQOpenKey, @(qOpen), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            BOOL animated = prev != nil && q.window && !SGRPlayerIsTransitioning();
            void (^markQ)(void) = ^{
                q.backgroundColor = qOpen ? [UIColor colorWithWhite:1 alpha:0.86] : UIColor.clearColor;
                q.glyph.tintColor = qOpen ? UIColor.blackColor : SGRSecondary();
            };
            if (animated) SGRAnimate(SGRMotionFade, markQ, nil);
            else markQ();
        }
    }
}

static SGRGlyphButton *queueGlyphIn(UIView *host) {
    SGRGlyphButton *glyph = objc_getAssociatedObject(host, &kQueueGlyphKey);
    if (!glyph) {
        glyph = [SGRGlyphButton buttonWithSymbol:@"list.bullet" pointSize:kLyricsGlyphSize title:@"Queue"];
        glyph.glyph.tintColor = SGRSecondary();
        glyph.layer.cornerRadius = 18;
        glyph.layer.cornerCurve = kCACornerCurveContinuous;
        glyph.clipsToBounds = YES;
        glyph.onTap = ^{ SGRPlayerToggleQueue(); };
        objc_setAssociatedObject(host, &kQueueGlyphKey, glyph, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (glyph.superview != host) [host addSubview:glyph];
    sg_queueGlyph = glyph;
    return glyph;
}

static SGRGlyphButton *lyricsGlyphIn(UIView *host) {
    SGRGlyphButton *glyph = objc_getAssociatedObject(host, &kLyricsGlyphKey);
    if (!glyph) {
        glyph = [SGRGlyphButton buttonWithSymbol:kLyricsSymbol pointSize:kLyricsGlyphSize title:@"Lyrics"];
        glyph.glyph.tintColor = SGRSecondary();
        glyph.layer.cornerRadius = 18;
        glyph.layer.cornerCurve = kCACornerCurveContinuous;
        glyph.clipsToBounds = YES;
        glyph.onTap = ^{ SGRPlayerToggleLyrics(); };
        objc_setAssociatedObject(host, &kLyricsGlyphKey, glyph, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (glyph.superview != host) [host addSubview:glyph];
    sg_lyricsGlyph = glyph;
    return glyph;
}

#pragma mark - the row

static UIView *connectGlyphIn(UIView *holder) {
    if (!holder) return nil;
    Class iconCls = encoreIconClass();
    __block UIView *glyph = nil;
    __block UIView *unsizedFallback = nil;
    SGForEachView(holder, ^(UIView *view) {
        if (glyph) return;
        if ([view isKindOfClass:SGRGlyphView.class]) return;
        BOOL isNativeIcon = [view isKindOfClass:UIImageView.class] || (iconCls && [view isKindOfClass:iconCls]);
        if (!isNativeIcon) return;
        CGFloat w = view.bounds.size.width;
        if (w > 0 && w <= kGlyphMaxWidth) {
            glyph = view;
        } else if (!unsizedFallback && w <= kGlyphMaxWidth) {
            unsizedFallback = view;
        }
    });
    return glyph ?: unsizedFallback;
}

#pragma mark - lower down

// Moved down, the row is drawn partly below the bottom stack it is arranged in, and UIKit does not look
// into a view for a touch outside its bounds. This band over the part that hangs out hands such a touch
// to the row itself, and lets every other one through.
@interface SGRFooterReach : UIView
@property (nonatomic, weak) UIView *row;
@end

@implementation SGRFooterReach
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *row = self.row;
    if (!row.window || row.alpha < 0.01 || row.hidden) return nil;
    UIView *hit = [row hitTest:[row convertPoint:point fromView:self] withEvent:event];
    return hit == row ? nil : hit;
}
@end

static UIViewController *unitOf(UIView *view) {
    UIResponder *next = view.nextResponder;
    return [next isKindOfClass:UIViewController.class] && ((UIViewController *)next).viewIfLoaded == view ? (UIViewController *)next : nil;
}

// The arranged view drawn right above `row` in its stack, by where the stack put them.
static UIView *rowAbove(UIView *row) {
    UIView *best = nil;
    CGFloat top = row.center.y - row.bounds.size.height / 2, bestBottom = -CGFLOAT_MAX;
    for (UIView *sibling in row.superview.subviews) {
        if (sibling == row || sibling.hidden || sibling.alpha < 0.01 || sibling.bounds.size.height < 1) continue;
        CGFloat bottom = sibling.center.y + sibling.bounds.size.height / 2;
        if (bottom <= top + 1 && bottom > bestBottom) {
            best = sibling;
            bestBottom = bottom;
        }
    }
    return best;
}

static void lowerRow(UIView *row) {
    UIWindow *window = row.window;
    if (!window || !row.superview) return;
    // Find the enclosing vertical UIStackView (npv.bottomStackView), even if Spotify wraps the unit view;
    // if Spotify replaced it with another container, fall back to row's direct superview.
    UIView *arranged = row;
    UIView *container = row.superview;
    for (UIView *v = row; v.superview && ![v.superview isKindOfClass:UIWindow.class]; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class] && ((UIStackView *)v.superview).axis == UILayoutConstraintAxisVertical) {
            arranged = v;
            container = v.superview;
            break;
        }
    }
    UIView *player = container.superview;
    if (!player) return;
    // Walk up to the full-height player view so geometry stays in the player's own coordinates
    // (invariant while the player sheet slides up or is dragged down).
    for (UIView *v = player; v && v.superview && ![v.superview isKindOfClass:UIWindow.class]; v = v.superview) {
        if (v.bounds.size.height >= window.bounds.size.height - 20) {
            player = v;
            break;
        }
    }
    // Never bake in coordinates measured while PlayerMorph has scaled overlay.layer.sublayerTransform
    // or while an inline Lyrics/Queue transition is mid-flight; post-transition reconciliation runs once settled.
    if (SGRPlayerIsTransitioning() || SGRPlayerOverlayIsTransitioning() || !CATransform3DIsIdentity(player.layer.sublayerTransform)) return;
    if (player.bounds.size.height < 200.0 || arranged.bounds.size.height < 10.0) return;

    // Where the container put `arranged`, `arranged`'s own transform left out, and where it belongs.
    CGFloat middle = [container convertPoint:arranged.center toView:player].y;
    CGFloat height = player.bounds.size.height;
    CGFloat target = height - MAX(window.safeAreaInsets.bottom + kRowAboveSafeArea, kRowMinBottom);
    CGFloat move = MAX(0.0, MIN(72.0, round(target - middle)));
    CGAffineTransform down = CGAffineTransformMakeTranslation(0, move);
    if (!CGAffineTransformEqualToTransform(arranged.transform, down)) arranged.transform = down;

    // Only the controls, and only straight above: a volume row between them keeps its place and theirs.
    UIView *above = rowAbove(arranged);
    BOOL controls = [NSStringFromClass(unitOf(above).class) containsString:@"PlaybackControlsElementsUnit"];
    CGAffineTransform follow = CGAffineTransformMakeTranslation(0, controls ? round(move * kControlsShare) : 0);
    if (above && controls && !CGAffineTransformEqualToTransform(above.transform, follow)) above.transform = follow;

    SGRFooterReach *reach = objc_getAssociatedObject(arranged, &kReachKey);
    if (!reach) {
        reach = [SGRFooterReach new];
        reach.row = arranged;
        objc_setAssociatedObject(arranged, &kReachKey, reach, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (reach.superview != player) [player addSubview:reach];
    CGRect containerFrame = [container convertRect:container.bounds toView:player];
    CGRect drawn = [arranged convertRect:arranged.bounds toView:player];
    CGFloat from = CGRectGetMaxY(containerFrame);
    CGRect band = CGRectMake(CGRectGetMinX(drawn), from, drawn.size.width, MAX(0, CGRectGetMaxY(drawn) - from));
    if (!CGRectEqualToRect(reach.frame, band)) reach.frame = band;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLog(@"redesign player: footer row from %.0f to %.0f of %.0f (safe area %.0f), controls %@ %.0f", middle, middle + move, height,
              window.safeAreaInsets.bottom, controls ? @"follow" : @"stay", controls ? round(move * kControlsShare) : 0);
    });
}

static BOOL sg_inReconcileFooter;
static void reconcileFooterIn(UIView *host);

void SGRPlayerReconcileFooterLayout(void) {
    UIView *host = sg_footerHost;
    if (!host || !host.window || SGRPlayerIsTransitioning() || SGRPlayerOverlayIsTransitioning()) return;
    reconcileFooterIn(host);
}

void SGRPlayerRefreshFooterLayout(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        SGRPlayerReconcileFooterLayout();
    });
}

static void reconcileFooterIn(UIView *host) {
    if (!host || sg_inReconcileFooter) return;
    CGFloat width = host.bounds.size.width;
    if (width < 100.0 || host.bounds.size.height < 10.0) return;
    sg_inReconcileFooter = YES;
    sg_footerHost = host;
    // The unit lays out before its row does, and the moves are measured from where the row put things.
    UIStackView *row = SGRowIn(host);
    if (!row) {
        __block UIStackView *fallback = nil;
        SGForEachView(host, ^(UIView *v) {
            if (!fallback && [v isKindOfClass:UIStackView.class] && ((UIStackView *)v).axis == UILayoutConstraintAxisHorizontal) {
                fallback = (UIStackView *)v;
            }
        });
        row = fallback;
    }
    [row layoutIfNeeded];
    CGFloat middleY = CGRectGetMidY(host.bounds);
    BOOL rtl = host.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;

    UIView *share = SGRFindByIdentifier(host, @"ShareButtonNowPlayingView", &kShareKey);
    // The arranged view goes too: a view that takes touches swallows them even with nothing on it.
    SGRPlayerVanish(share);
    SGRPlayerVanish(arrangedAround(share, host));
    // Spotify's clip button, hidden in every clean tree, would turn up where the queue moves to.
    UIView *trimmer = SGRFindByIdentifier(host, @"nowplaying-npv-media-trimmer-navigation-button", &kTrimmerKey);
    SGRPlayerVanish(trimmer);
    SGRPlayerVanish(arrangedAround(trimmer, host));

    SGRGlyphButton *lyrics = lyricsGlyphIn(host);
    if (!CGAffineTransformIsIdentity(lyrics.transform)) lyrics.transform = CGAffineTransformIdentity;
    if (!lyrics.highlighted) [lyrics.glyph resetToNativeSize];
    CGRect lBounds = CGRectMake(0, 0, 36, 36);
    CGPoint lCenter = CGPointMake(round(width * (rtl ? kTrailing : kLeading)), middleY);
    if (!CGRectEqualToRect(lyrics.bounds, lBounds)) lyrics.bounds = lBounds;
    if (!CGPointEqualToPoint(lyrics.center, lCenter)) lyrics.center = lCenter;

    UIView *connect = SGRFindByIdentifier(host, @"Components.ConnectButtonOutputSwitcher", &kConnectKey);
    sg_connectView = connect;
    UIView *glyph = connectGlyphIn(connect);
    applyDynamicRouteIconOnConnect(connect, glyph);
    for (UIView *view = glyph.superview; view && view != connect; view = view.superview) {
        for (UIView *sibling in view.subviews) {
            if ([NSStringFromClass(sibling.class) containsString:@"MarqueeLabel"]) SGRPlayerVanish(sibling);
        }
    }
    UIView *pinned = glyph ?: connect;
    CGFloat connectFrom = moveTo(arrangedAround(connect, host), pinned, CGPointMake(CGRectGetMidX(pinned.bounds), CGRectGetMidY(pinned.bounds)), host, round(width * kMiddle));

    UIView *queue = SGRFindByIdentifier(host, @"QueueButtonNowPlaying", &kQueueKey);
    CGFloat queueFrom = -1;
    static BOOL continueQueueEnabled;
    static dispatch_once_t queueFlagOnce;
    dispatch_once(&queueFlagOnce, ^{ continueQueueEnabled = SGFlag(SGRKeyContinuePlayingQueue, YES); });
    if (continueQueueEnabled) {
        SGRPlayerVanish(queue);
        SGRPlayerVanish(arrangedAround(queue, host));
        SGRGlyphButton *queueBtn = queueGlyphIn(host);
        if (!CGAffineTransformIsIdentity(queueBtn.transform)) queueBtn.transform = CGAffineTransformIdentity;
        if (!queueBtn.highlighted) [queueBtn.glyph resetToNativeSize];
        CGRect qBounds = CGRectMake(0, 0, 36, 36);
        CGPoint qCenter = CGPointMake(round(width * (rtl ? kLeading : kTrailing)), middleY);
        if (!CGRectEqualToRect(queueBtn.bounds, qBounds)) queueBtn.bounds = qBounds;
        if (!CGPointEqualToPoint(queueBtn.center, qCenter)) queueBtn.center = qCenter;
        queueFrom = queueBtn.center.x;
    } else {
        queueFrom = moveTo(arrangedAround(queue, host), queue, CGPointMake(CGRectGetMidX(queue.bounds), CGRectGetMidY(queue.bounds)), host, round(width * (rtl ? kLeading : kTrailing)));
    }
    SGRPlayerLyricsChanged();

    lowerRow(host);
    sg_inReconcileFooter = NO;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLog(@"redesign player: footer lyrics at %.0f, connect %.0f (%@) to %.0f, queue %.0f to %.0f, share %@", lyrics.center.x,
              connectFrom, glyph ? @"glyph" : @"button", round(width * kMiddle), queueFrom, round(width * (rtl ? kLeading : kTrailing)), share ? @"gone" : @"not found");
    });
}

%hook _TtC20NowPlaying_ModesImpl18FooterElementsUnit
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (host) {
        sg_footerHost = host;
        reconcileFooterIn(host);
    }
}

- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host) return;
    reconcileFooterIn(host);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    sg_footerTransitionToken = [NSObject new];
    SGRObservePlayerTransition(sg_footerTransitionToken, nil, ^(__unused id owner) {
        SGRPlayerRefreshFooterLayout();
    });
    [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        SGRPlayerRefreshFooterTint();
    }];
    SGRequireClasses(@[@"_TtC20NowPlaying_ModesImpl18FooterElementsUnit"]);
}

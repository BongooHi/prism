// Player redesign: previous, play and next as bare glyphs, the way the Music app draws them, and the
// timestamps under the slider in digits of one width, so they stop twitching every second.
//
// The glyphs are drawn over Spotify's controls rather than instead of them: each button keeps its
// action, its enabled state, its accessibility and the Gestures zones around it, and the glyph takes no
// touches. Previous and next get theirs inside the button's content view, so the button's own press
// and disabled look carry over; Spotify's icon under it goes transparent on every pass (SPTEncoreIconView
// is a Swift class, which SGRSuppress cannot keep). Play loses its white disc, a plain UIImageView the
// size of the button, which SGRSuppress keeps transparent, and the glyph over it follows the player's state.
//
// Tree (trees/clean/player/01.txt): PlaybackControlsElementsUnit's view holds
// id=SPTNowPlayingPreviousTrackButton 56x56 > UIView > StackView > StackView > SPTEncoreIconView (:257),
// id=SPTNowPlayingPlayButton (PlayButtonView 64x64, :266) > CondensedButton (a UIButton,
// objc-meta-Spotify.txt:207312) > UIImageView 64x64 and a hidden SpinnerView, next to a hidden UIView
// holding a UIImageView (:277), and id=SPTNowPlayingNextTrackButton. DurationElementUnit's view holds
// id=now-playing-time-take-label and id=now-playing-time-remaning-label, SPTEncoreLabels whose UILabel
// is id=...-internal (:227). The sticky header has a play button of its own (:492), which a search
// inside the unit's view never reaches.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Player.h"

static const CGFloat kSkipGlyphSize = 32, kPlayGlyphSize = 44;
// A spinner that is still up this long after a state change is buffering, not a track starting.
static const NSTimeInterval kSpinnerCheck = 0.6;

// After a tap the glyph shows what the tap asked for, and a state still saying the opposite is taken for
// one sent before the player caught up, for this long; after it the player's word is final.
static const NSTimeInterval kTapTrust = 1.2;

static char kPreviousKey, kNextKey, kPlayKey, kGlyphKey, kTakeKey, kRemainingKey, kActivePillKey, kSliderKey, kGhostHiddenKey, kSideGlyphKey;
static __weak UIView *sg_playView;
static __weak UIButton *sg_playButton;
static CFTimeInterval sg_tappedUntil;
static BOOL sg_tappedPaused;
static __weak SGRGlyphView *sg_playGlyph;
static __weak UIView *sg_controlsHost;
static __weak UIView *sg_durationHost;

static SGRGlyphView *glyphFor(UIView *owner, NSString *symbol, CGFloat size);
static void keepOnTop(UIView *view, UIView *host);

static BOOL isSpotifyGreen(UIColor *color) {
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

static BOOL viewContainsDescendant(UIView *root, UIView *target) {
    if (!root || !target) return NO;
    for (UIView *v = target; v; v = v.superview) {
        if (v == root) return YES;
    }
    return NO;
}

static BOOL viewLooksLike(UIView *root, NSString *needle) {
    __block BOOL found = NO;
    SGForEachView(root, ^(UIView *v) {
        if (found) return;
        NSString *cls = NSStringFromClass(v.class).lowercaseString;
        NSString *aid = v.accessibilityIdentifier.lowercaseString ?: @"";
        NSString *lbl = v.accessibilityLabel.lowercaseString ?: @"";
        if ([cls containsString:needle] || [aid containsString:needle] || [lbl containsString:needle]) {
            found = YES;
        }
    });
    return found;
}

static BOOL stripGreenAndDetectActive(UIView *root, UIColor *targetTint) {
    __block BOOL wasGreen = NO;
    SGForEachView(root, ^(UIView *v) {
        if (v == objc_getAssociatedObject(root, &kActivePillKey)) return;
        if (isSpotifyGreen(v.tintColor)) {
            wasGreen = YES;
            v.tintColor = targetTint;
        }
        if (v.bounds.size.width <= 9.0 && v.bounds.size.height <= 9.0 && isSpotifyGreen(v.backgroundColor)) {
            wasGreen = YES;
            v.backgroundColor = [UIColor colorWithWhite:1 alpha:0.85];
        }
        if ([v isKindOfClass:UIImageView.class]) {
            UIImageView *iv = (UIImageView *)v;
            if (isSpotifyGreen(iv.tintColor)) wasGreen = YES;
            if (iv.image && iv.image.renderingMode != UIImageRenderingModeAlwaysTemplate &&
                iv.bounds.size.width >= 10 && iv.bounds.size.width <= 40) {
                iv.image = [iv.image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            }
            iv.tintColor = targetTint;
        }
    });
    return wasGreen;
}

static UIView *commonHorizontalStackFor(UIView *a, UIView *b, UIView *c, UIView *host, UIView **outA, UIView **outB, UIView **outC) {
    if (!a || !b || !c || !host) return nil;
    // Walk up from `a` to find the horizontal UIStackView that directly contains wrappers for all three buttons.
    for (UIView *v = a; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class] &&
            ((UIStackView *)v.superview).axis == UILayoutConstraintAxisHorizontal) {
            UIStackView *cand = (UIStackView *)v.superview;
            UIView *wrapA = nil, *wrapB = nil, *wrapC = nil;
            for (UIView *arr in cand.arrangedSubviews) {
                if (!wrapA && viewContainsDescendant(arr, a)) wrapA = arr;
                if (!wrapB && viewContainsDescendant(arr, b)) wrapB = arr;
                if (!wrapC && viewContainsDescendant(arr, c)) wrapC = arr;
            }
            if (wrapA && wrapB && wrapC && wrapA != wrapB && wrapB != wrapC && wrapA != wrapC) {
                if (outA) *outA = wrapA;
                if (outB) *outB = wrapB;
                if (outC) *outC = wrapC;
                return cand;
            }
        }
    }
    return nil;
}

static void enforceNonCompressedView(UIView *v) {
    if (!v) return;
    [v setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [v setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    // Strip any accidental non-uniform or residual scale/rotation while keeping pure translations intact.
    CGAffineTransform t = v.transform;
    if (fabs(t.a - 1.0) > 0.001 || fabs(t.d - 1.0) > 0.001 || fabs(t.b) > 0.001 || fabs(t.c) > 0.001) {
        v.transform = CGAffineTransformMakeTranslation(t.tx, t.ty);
    }
}

static void layoutControlRow(UIView *host) {
    UIStackView *row = SGRowIn(host);
    if (!row) {
        __block UIStackView *fallback = nil;
        SGForEachView(host, ^(UIView *v) {
            if (!fallback && [v isKindOfClass:UIStackView.class] &&
                ((UIStackView *)v).axis == UILayoutConstraintAxisHorizontal &&
                ((UIStackView *)v).arrangedSubviews.count >= 3) {
                fallback = (UIStackView *)v;
            }
        });
        row = fallback;
    }
    if (row) [row layoutIfNeeded];
}

static void applyTransportSideControls(UIView *host) {
    if (!host) return;
    [host setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    UIView *prev = SGRFindByIdentifier(host, @"SPTNowPlayingPreviousTrackButton", &kPreviousKey);
    UIView *play = SGRFindByIdentifier(host, @"SPTNowPlayingPlayButton", &kPlayKey);
    UIView *next = SGRFindByIdentifier(host, @"SPTNowPlayingNextTrackButton", &kNextKey);
    UIView *prevArr = nil, *playArr = nil, *nextArr = nil;
    UIStackView *stack = (UIStackView *)commonHorizontalStackFor(prev, play, next, host, &prevArr, &playArr, &nextArr);
    if (!stack || !prevArr || !playArr || !nextArr) return;
    enforceNonCompressedView(stack);
    enforceNonCompressedView(prevArr);
    enforceNonCompressedView(playArr);
    enforceNonCompressedView(nextArr);
    enforceNonCompressedView(prev);
    enforceNonCompressedView(play);
    enforceNonCompressedView(next);
    if (!CGAffineTransformIsIdentity(playArr.transform)) playArr.transform = CGAffineTransformIdentity;

    BOOL hideSide = SGFlag(SGRKeyHideShuffleRepeat, NO);
    SPTPlayerState *state = SGPlayerState();
    SPTPlayerOptions *opts = (state && [state respondsToSelector:@selector(options)]) ? state.options : nil;
    BOOL shuffling = [opts respondsToSelector:@selector(shufflingContext)] && opts.shufflingContext;
    BOOL repCtx = [opts respondsToSelector:@selector(repeatingContext)] && opts.repeatingContext;
    BOOL repTrk = [opts respondsToSelector:@selector(repeatingTrack)] && opts.repeatingTrack;
    BOOL repeating = repCtx || repTrk;

    // Restore any nested views hidden by an earlier hideSide=YES pass when toggled back off live.
    if (!hideSide) {
        SGForEachView(host, ^(UIView *v) {
            NSNumber *wasHidden = objc_getAssociatedObject(v, &kGhostHiddenKey);
            if (wasHidden && wasHidden.boolValue) {
                objc_setAssociatedObject(v, &kGhostHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                v.alpha = 1.0;
                v.userInteractionEnabled = YES;
                v.accessibilityElementsHidden = NO;
            }
        });
    }

    static Class iconCls;
    if (!iconCls) iconCls = NSClassFromString(@"SPTEncoreIconView");

    for (UIView *arr in stack.arrangedSubviews) {
        if (arr == prevArr || arr == playArr || arr == nextArr) continue;
        if (viewContainsDescendant(arr, prev) || viewContainsDescendant(arr, play) || viewContainsDescendant(arr, next)) continue;
        if (!hideSide && arr.bounds.size.width < 12) continue;

        // Remove any legacy circular background pill behind Shuffle/Repeat.
        UIView *oldPill = objc_getAssociatedObject(arr, &kActivePillKey);
        if (oldPill) {
            [oldPill removeFromSuperview];
            objc_setAssociatedObject(arr, &kActivePillKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        if (hideSide) {
            if (arr.alpha != 0.0) arr.alpha = 0.0;
            arr.userInteractionEnabled = NO;
            arr.accessibilityElementsHidden = YES;
            objc_setAssociatedObject(arr, &kGhostHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            continue;
        }
        objc_setAssociatedObject(arr, &kGhostHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (arr.alpha != 1.0) arr.alpha = 1.0;
        arr.userInteractionEnabled = YES;
        arr.accessibilityElementsHidden = NO;

        BOOL isShuffle = viewLooksLike(arr, @"shuffle");
        BOOL isRepeat = viewLooksLike(arr, @"repeat");
        // Fallback by position relative to Play if Spotify renames identifiers.
        if (!isShuffle && !isRepeat) {
            CGFloat arrX = [stack convertPoint:arr.center toView:host].x;
            CGFloat playX = [stack convertPoint:playArr.center toView:host].x;
            BOOL rtl = host.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
            if ((arrX < playX && !rtl) || (arrX > playX && rtl)) isShuffle = YES;
            else isRepeat = YES;
        }

        // Locate the interactive button inside the arranged slot (Spotify 9.1.86 uses Encore buttons).
        UIView *btn = nil;
        if (isShuffle) btn = SGRFindByIdentifier(arr, @"Components.UI.ShuffleButton", NULL);
        else if (isRepeat) btn = SGRFindByIdentifier(arr, @"Nowplaying-RepeatButton", NULL);
        if (!btn) {
            if ([arr isKindOfClass:UIControl.class]) {
                btn = arr;
            } else {
                __block UIView *foundCtrl = nil;
                SGForEachView(arr, ^(UIView *v) {
                    if (!foundCtrl && [v isKindOfClass:UIControl.class]) foundCtrl = v;
                });
                btn = foundCtrl ?: arr;
            }
        }
        // Keep the button itself visible/interactive so Spotify's actions & haptics work normally.
        if (btn.alpha != 1.0) btn.alpha = 1.0;
        btn.userInteractionEnabled = YES;
        btn.accessibilityElementsHidden = NO;

        BOOL active = (isShuffle && shuffling) || (isRepeat && repeating);
        if (!active && stripGreenAndDetectActive(arr, SGRSecondary())) {
            active = YES;
        }

        NSString *symbol = isShuffle ? @"shuffle" : (repTrk ? @"repeat.1" : @"repeat");
        UIColor *tint = active ? [UIColor colorWithWhite:1 alpha:0.96] : SGRSecondary();
        SGRGlyphView *glyph = objc_getAssociatedObject(arr, &kSideGlyphKey);
        if (!glyph) {
            glyph = [[SGRGlyphView alloc] initWithSymbol:symbol
                                               pointSize:20.0
                                                  weight:active ? UIImageSymbolWeightSemibold : UIImageSymbolWeightMedium];
            glyph.userInteractionEnabled = NO;
            objc_setAssociatedObject(arr, &kSideGlyphKey, glyph, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        // Vanish Spotify's native green icon views & indicator dots underneath our Apple SF Symbol.
        SGForEachView(arr, ^(UIView *v) {
            if (v == arr || v == btn || v == glyph) return;
            if (viewContainsDescendant(v, btn)) return;
            if ((iconCls && [v isKindOfClass:iconCls]) || [v isKindOfClass:UIImageView.class]) {
                SGRPlayerVanish(v);
                return;
            }
            if (v.bounds.size.width <= 10.0 && v.bounds.size.height <= 10.0 &&
                (isSpotifyGreen(v.backgroundColor) || v.backgroundColor != nil)) {
                SGRPlayerVanish(v);
            }
        });

        enforceNonCompressedView(arr);
        enforceNonCompressedView(btn);
        if (!CGAffineTransformIsIdentity(arr.transform)) arr.transform = CGAffineTransformIdentity;

        UIImageSymbolWeight symWeight = active ? UIImageSymbolWeightSemibold : UIImageSymbolWeightMedium;
        [glyph setSymbol:symbol pointSize:20.0 weight:symWeight animated:NO];
        glyph.tintColor = tint;
        glyph.alpha = 1.0;
        keepOnTop(glyph, btn);
    }

    // Extra ghost-guard: keep any nested Shuffle/Repeat/Loop button locked hidden across all Spotify updates.
    if (hideSide) {
        SGForEachView(host, ^(UIView *v) {
            if (v == prev || v == play || v == next) return;
            if (viewContainsDescendant(prevArr, v) || viewContainsDescendant(playArr, v) || viewContainsDescendant(nextArr, v)) return;
            NSString *cls = NSStringFromClass(v.class).lowercaseString;
            NSString *aid = v.accessibilityIdentifier.lowercaseString ?: @"";
            NSString *lbl = v.accessibilityLabel.lowercaseString ?: @"";
            if ([cls containsString:@"shuffle"] || [cls containsString:@"repeat"] ||
                [aid containsString:@"shuffle"] || [aid containsString:@"repeat"] ||
                [lbl containsString:@"shuffle"] || [lbl containsString:@"repeat"]) {
                if (v.alpha != 0.0) v.alpha = 0.0;
                v.userInteractionEnabled = NO;
                v.accessibilityElementsHidden = YES;
                objc_setAssociatedObject(v, &kGhostHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        });
    }

    // Chroma-style wide 3-button spacing aligned cleanly above the bottom Lyrics (0.20) & Queue (0.80) buttons.
    // Note: UIView.center is already untransformed, so never subtract transform.tx here
    // (doing so compounded the shift on every Play/Pause state update and pushed buttons off-screen).
    if (hideSide) {
        // Ensure Previous and Next always stay visible and interactive.
        for (UIView *v in @[prevArr, playArr, nextArr]) {
            if (v.alpha < 0.99) v.alpha = 1.0;
            v.userInteractionEnabled = YES;
            v.accessibilityElementsHidden = NO;
        }
        CGFloat playX = [stack convertPoint:playArr.center toView:host].x;
        CGFloat prevX = [stack convertPoint:prevArr.center toView:host].x;
        CGFloat nextX = [stack convertPoint:nextArr.center toView:host].x;
        CGFloat targetDist = round(host.bounds.size.width * 0.30);
        BOOL rtl = host.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
        CGFloat currentPrevDist = rtl ? (prevX - playX) : (playX - prevX);
        CGFloat currentNextDist = rtl ? (playX - nextX) : (nextX - playX);
        CGFloat prevDelta = (currentPrevDist > 1.0) ? (targetDist - currentPrevDist) : 0.0;
        CGFloat nextDelta = (currentNextDist > 1.0) ? (targetDist - currentNextDist) : 0.0;
        prevDelta = MAX(-72.0, MIN(72.0, prevDelta));
        nextDelta = MAX(-72.0, MIN(72.0, nextDelta));
        CGFloat prevShift = rtl ? prevDelta : -prevDelta;
        CGFloat nextShift = rtl ? -nextDelta : nextDelta;
        CGAffineTransform prevT = CGAffineTransformMakeTranslation(round(prevShift), 0);
        CGAffineTransform nextT = CGAffineTransformMakeTranslation(round(nextShift), 0);
        if (!CGAffineTransformEqualToTransform(prevArr.transform, prevT)) prevArr.transform = prevT;
        if (!CGAffineTransformEqualToTransform(nextArr.transform, nextT)) nextArr.transform = nextT;
    } else {
        if (!CGAffineTransformEqualToTransform(prevArr.transform, CGAffineTransformIdentity)) prevArr.transform = CGAffineTransformIdentity;
        if (!CGAffineTransformEqualToTransform(nextArr.transform, CGAffineTransformIdentity)) nextArr.transform = CGAffineTransformIdentity;
    }
}

static void alignScrubBarToEdgeMargin(UIView *host);
static void skipGlyph(UIView *host, NSString *identifier, const void *findKey, NSString *symbol);
static void playGlyph(UIView *host);
static char kAlignedWidthsKey;

void SGRPlayerRefreshControlsLayout(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sg_controlsHost) {
            layoutControlRow(sg_controlsHost);
            skipGlyph(sg_controlsHost, @"SPTNowPlayingPreviousTrackButton", &kPreviousKey, @"backward.fill");
            skipGlyph(sg_controlsHost, @"SPTNowPlayingNextTrackButton", &kNextKey, @"forward.fill");
            playGlyph(sg_controlsHost);
            applyTransportSideControls(sg_controlsHost);
            [sg_controlsHost setNeedsLayout];
            [sg_controlsHost layoutIfNeeded];
        }
        if (sg_durationHost) {
            UIView *slider = SGRFindByIdentifier(sg_durationHost, @"SPTNowPlayingSliderV2", &kSliderKey);
            if (slider) objc_setAssociatedObject(slider, &kAlignedWidthsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            alignScrubBarToEdgeMargin(sg_durationHost);
        }
    });
}

void SGRPlayerVanish(UIView *view) {
    if (!view) return;
    if (view.alpha != 0) view.alpha = 0;
    view.userInteractionEnabled = NO;
    view.accessibilityElementsHidden = YES;
}

static void logMissing(NSString *what) {
    static NSMutableSet<NSString *> *logged;
    if (!logged) logged = [NSMutableSet set];
    if ([logged containsObject:what]) return;
    [logged addObject:what];
    SGLog(@"redesign player: %@ not found, left as Spotify's", what);
}

static SGRGlyphView *glyphFor(UIView *owner, NSString *symbol, CGFloat size) {
    SGRGlyphView *glyph = objc_getAssociatedObject(owner, &kGlyphKey);
    if (!glyph) {
        glyph = [[SGRGlyphView alloc] initWithSymbol:symbol pointSize:size weight:UIImageSymbolWeightRegular];
        objc_setAssociatedObject(owner, &kGlyphKey, glyph, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return glyph;
}

// Centred by the autoresizing mask as well as here: the unit lays out before the buttons in its row
// have a size, so a centre set then is the middle of nothing, (0, 0), and no later pass of the unit's
// comes to move it (trees/continuous/1.txt, 2026-09-17: glyphs at {-23.7, -14.7} in 56pt buttons).
static void keepOnTop(UIView *view, UIView *host) {
    if (!view || !host) return;
    if (host.clipsToBounds) host.clipsToBounds = NO;
    if (view.superview != host) {
        view.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
                              | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        [host addSubview:view];
    } else if (host.subviews.lastObject != view) {
        [host bringSubviewToFront:view];
    }
    if ([view isKindOfClass:SGRGlyphView.class]) {
        [(SGRGlyphView *)view resetToNativeSize];
    } else if (!CGAffineTransformIsIdentity(view.transform)) {
        view.transform = CGAffineTransformIdentity;
    }
    CGPoint mid = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds));
    if (!CGPointEqualToPoint(view.center, mid)) view.center = mid;
}

#pragma mark - previous and next

static void skipGlyph(UIView *host, NSString *identifier, const void *findKey, NSString *symbol) {
    UIView *button = SGRFindByIdentifier(host, identifier, findKey);
    UIView *content = button.subviews.firstObject;
    if (!content) {
        logMissing(identifier);
        return;
    }
    static Class icon;
    if (!icon) icon = NSClassFromString(@"SPTEncoreIconView");
    SGRGlyphView *glyph = glyphFor(button, symbol, kSkipGlyphSize);
    SGForEachView(content, ^(UIView *view) {
        if (view != glyph && [view isKindOfClass:icon]) SGRPlayerVanish(view);
    });
    keepOnTop(glyph, content);
}

#pragma mark - play

static BOOL spinnerShowing(UIButton *button) {
    for (UIView *sub in button.subviews) {
        if (!sub.hidden && sub.alpha > 0.01 && [NSStringFromClass(sub.class) containsString:@"SpinnerView"]) return YES;
    }
    return NO;
}

static NSString *symbolFor(BOOL paused) {
    return paused ? @"play.fill" : @"pause.fill";
}

static void refreshPlayGlyph(BOOL animated) {
    SGRGlyphView *glyph = sg_playGlyph;
    SPTPlayerState *state = SGPlayerState();
    if (!glyph || !state) return;
    glyph.alpha = spinnerShowing(sg_playButton) ? 0 : 1;
    CFTimeInterval now = CACurrentMediaTime();
    if (now < sg_tappedUntil) {
        if (state.isPaused != sg_tappedPaused) return;
        sg_tappedUntil = 0;
    }
    [glyph setSymbol:symbolFor(state.isPaused) animated:animated];
}

// The player's state reaches the glyph a beat after the tap (the request goes through the player core
// and comes back as a state), which read as a slow button; Spotify's own disc turns at the touch. So the
// glyph turns at the touch too, to the opposite of what it shows, and the state settles it after.
static void playTapped(void) {
    SGRGlyphView *glyph = sg_playGlyph;
    if (!glyph || glyph.alpha == 0) return;
    sg_tappedPaused = ![glyph.symbol isEqualToString:@"play.fill"];
    sg_tappedUntil = CACurrentMediaTime() + kTapTrust;
    [glyph setSymbol:symbolFor(sg_tappedPaused) animated:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kTapTrust * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ refreshPlayGlyph(YES); });
}

static void playGlyph(UIView *host) {
    UIView *play = SGRFindByIdentifier(host, @"SPTNowPlayingPlayButton", &kPlayKey);
    if (!play) {
        logMissing(@"SPTNowPlayingPlayButton");
        return;
    }
    // Before the player has reported a state the glyph could only guess, so the disc stays.
    SPTPlayerState *state = SGPlayerState();
    if (!state) return;
    UIButton *button = nil;
    for (UIView *sub in play.subviews) {
        if ([sub isKindOfClass:UIButton.class]) button = (UIButton *)sub;
    }
    UIImageView *disc = nil;
    for (UIView *sub in button.subviews) {
        if ([sub isKindOfClass:UIImageView.class] && CGSizeEqualToSize(sub.bounds.size, button.bounds.size)) disc = (UIImageView *)sub;
    }
    if (!disc) {
        logMissing(@"the play button's disc");
        return;
    }
    SGRSuppress(disc);
    // The holder Spotify crossfades a snapshot of the disc in when play turns to pause.
    for (UIView *sub in play.subviews) {
        if (object_getClass(sub) != UIView.class) continue;
        for (UIView *image in sub.subviews) {
            if ([image isKindOfClass:UIImageView.class]) SGRSuppress(image);
        }
    }

    // Inside the button, over the disc it replaces, so it follows the button's own press.
    SGRGlyphView *glyph = glyphFor(play, symbolFor(state.isPaused), kPlayGlyphSize);
    keepOnTop(glyph, button);
    sg_playView = play;
    sg_playButton = button;
    sg_playGlyph = glyph;
    refreshPlayGlyph(NO);

    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: play glyph over %@ (disc %@ suppressed), spinner %@", NSStringFromClass(play.class), NSStringFromClass(disc.class), spinnerShowing(button) ? @"showing" : @"hidden"); });
}

%hook _TtC20NowPlaying_ModesImpl28PlaybackControlsElementsUnit
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host) return;
    sg_controlsHost = host;
    applyTransportSideControls(host);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host) return;
    sg_controlsHost = host;
    applyTransportSideControls(host);
}

- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host) return;
    [host setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    // The unit lays out before its row does, and the glyphs are centred on the buttons in it.
    layoutControlRow(host);
    sg_controlsHost = host;
    skipGlyph(host, @"SPTNowPlayingPreviousTrackButton", &kPreviousKey, @"backward.fill");
    skipGlyph(host, @"SPTNowPlayingNextTrackButton", &kNextKey, @"forward.fill");
    playGlyph(host);
    applyTransportSideControls(host);
}
%end

static void triggerSyncedTimerUpdate(void);
static void updateSyncedTimerSchedule(void);

@interface SGRPlayerControlsWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRPlayerControlsWatcher {
    NSUInteger _generation;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (SGAppIsBackgrounded()) return;
    // The first state can land after the controls laid out, which left the disc for want of one.
    if (!sg_playGlyph) [sg_controlsHost setNeedsLayout];
    refreshPlayGlyph(YES);
    if (sg_controlsHost) applyTransportSideControls(sg_controlsHost);
    SGRPlayerRefreshFooterTint();
    triggerSyncedTimerUpdate();
    updateSyncedTimerSchedule();
    NSUInteger gen = ++_generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != self->_generation || SGAppIsBackgrounded()) return;
        if (sg_controlsHost) applyTransportSideControls(sg_controlsHost);
        SGRPlayerRefreshFooterTint();
    });
    // Spotify raises its spinner a moment after a state says loading, and drops it a moment after.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSpinnerCheck * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != self->_generation || SGAppIsBackgrounded() || !sg_playGlyph.window) return;
        refreshPlayGlyph(YES);
        if (sg_controlsHost) applyTransportSideControls(sg_controlsHost);
        SGRPlayerRefreshFooterTint();
    });
}

@end

static SGRPlayerControlsWatcher *sg_controlsWatcher;

#pragma mark - times (always-on rolling digit transitions)

static char kRollingViewKey;

@interface SGRRollingTimeView : UIView
@property (nonatomic, weak) UILabel *sourceLabel;
@property (nonatomic) BOOL rollsUp;
@property (nonatomic) BOOL rightAligned;
- (void)applyText:(NSString *)next;
- (void)syncFromSource;
@end

static __weak SGRRollingTimeView *sg_elapsedRolling, *sg_remainingRolling;
static NSTimer *sg_syncedTimer;
static NSInteger sg_lastSyncedElapsed = -1;
static NSInteger sg_lastSyncedDuration = -1;
static NSString *sg_lastSyncedTrackURI;

static NSString *formatTimeSec(NSInteger totalSec, BOOL negative) {
    if (totalSec < 0) totalSec = 0;
    NSInteger h = totalSec / 3600;
    NSInteger m = (totalSec % 3600) / 60;
    NSInteger s = totalSec % 60;
    NSString *prefix = negative ? @"-" : @"";
    if (h > 0) return [NSString stringWithFormat:@"%@%ld:%02ld:%02ld", prefix, (long)h, (long)m, (long)s];
    return [NSString stringWithFormat:@"%@%ld:%02ld", prefix, (long)m, (long)s];
}

static void triggerSyncedTimerUpdate(void) {
    SPTPlayerState *state = SGPlayerState();
    SGRRollingTimeView *left = sg_elapsedRolling;
    SGRRollingTimeView *right = sg_remainingRolling;
    if (!state || (!left && !right)) return;

    double dur = state.duration;
    if (dur <= 0 || isnan(dur) || isinf(dur)) return;

    // Spotify's `state.position` is already the live computed position (in seconds),
    // and `state.positionAsOfTimestamp` is the position snapshot when paused.
    double pos = state.isPaused ? state.positionAsOfTimestamp : state.position;
    if (isnan(pos) || isinf(pos)) pos = 0.0;
    pos = MAX(0.0, MIN(dur, pos));

    // Single shared integer second drives BOTH elapsed and remaining so they tick at the exact same instant.
    NSInteger totalSec = (NSInteger)floor(dur);
    NSInteger elapsedSec = MIN(totalSec, (NSInteger)floor(pos));
    NSInteger remainingSec = MAX(0, totalSec - elapsedSec);
    NSString *uri = state.track ? SGURIString(state.track.URI) : nil;
    BOOL trackChanged = uri.length && ![uri isEqualToString:sg_lastSyncedTrackURI];

    if (!trackChanged && elapsedSec == sg_lastSyncedElapsed && totalSec == sg_lastSyncedDuration) {
        return;
    }
    sg_lastSyncedTrackURI = [uri copy];
    sg_lastSyncedElapsed = elapsedSec;
    sg_lastSyncedDuration = totalSec;

    [left applyText:formatTimeSec(elapsedSec, NO)];
    [right applyText:formatTimeSec(remainingSec, YES)];
}

static void updateSyncedTimerSchedule(void) {
    SPTPlayerState *state = SGPlayerState();
    BOOL active = state && !state.isPaused && !SGAppIsBackgrounded()
        && (sg_elapsedRolling.window != nil || sg_remainingRolling.window != nil);
    if (active) {
        if (!sg_syncedTimer) {
            sg_syncedTimer = [NSTimer scheduledTimerWithTimeInterval:0.20 repeats:YES block:^(__unused NSTimer *t) {
                if (SGAppIsBackgrounded()) {
                    updateSyncedTimerSchedule();
                    return;
                }
                triggerSyncedTimerUpdate();
            }];
            sg_syncedTimer.tolerance = 0.05;
            [NSRunLoop.mainRunLoop addTimer:sg_syncedTimer forMode:NSRunLoopCommonModes];
        }
    } else if (sg_syncedTimer) {
        [sg_syncedTimer invalidate];
        sg_syncedTimer = nil;
    }
}

@implementation SGRRollingTimeView {
    NSString *_currentText;
    NSMutableArray<UILabel *> *_slotLabels;
    UIFont *_monoFont;
    UIColor *_tintTextColor;
    CGFloat _cachedFontPt;
    CGFloat _digitWidth;
    CGFloat _colonWidth;
    CGFloat _minusWidth;
    CGFloat _minMultiDigitW;
    BOOL _observing;
}

- (instancetype)initWithSource:(UILabel *)source rollsUp:(BOOL)rollsUp rightAligned:(BOOL)rightAligned {
    if (!(self = [super initWithFrame:source.frame])) return nil;
    _sourceLabel = source;
    _rollsUp = rollsUp;
    _rightAligned = rightAligned;
    _slotLabels = [NSMutableArray array];
    self.clipsToBounds = YES;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self refreshStyleFromSource];
    [self observeSource];
    [self syncFromSource];
    return self;
}

- (void)observeSource {
    if (_observing || !_sourceLabel) return;
    _observing = YES;
    [_sourceLabel addObserver:self forKeyPath:@"text" options:NSKeyValueObservingOptionNew context:NULL];
    [_sourceLabel addObserver:self forKeyPath:@"attributedText" options:NSKeyValueObservingOptionNew context:NULL];
}

- (void)detachObserver {
    if (!_observing || !_sourceLabel) return;
    _observing = NO;
    @try { [_sourceLabel removeObserver:self forKeyPath:@"text"]; } @catch (__unused id e) {}
    @try { [_sourceLabel removeObserver:self forKeyPath:@"attributedText"]; } @catch (__unused id e) {}
}

- (void)dealloc {
    [self detachObserver];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    // Stop the 5 Hz synced timer immediately when Now Playing closes; restart when reopened.
    updateSyncedTimerSchedule();
    if (self.window) triggerSyncedTimerUpdate();
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (object == _sourceLabel) {
        if (NSThread.isMainThread) triggerSyncedTimerUpdate();
        else dispatch_async(dispatch_get_main_queue(), ^{ triggerSyncedTimerUpdate(); });
    }
}

- (void)refreshStyleFromSource {
    UILabel *src = _sourceLabel;
    if (!src) return;
    CGFloat pt = src.font ? src.font.pointSize : 12.0;
    if (!_monoFont || fabs(_cachedFontPt - pt) > 0.05) {
        _cachedFontPt = pt;
        _monoFont = [UIFont monospacedDigitSystemFontOfSize:pt weight:UIFontWeightMedium];
        NSDictionary *attrs = @{NSFontAttributeName: _monoFont};
        _colonWidth = ceil([@":" sizeWithAttributes:attrs].width) + 0.5;
        _minusWidth = ceil([@"-" sizeWithAttributes:attrs].width) + 1.0;
        CGFloat maxDigit = 0.0;
        for (int d = 0; d <= 9; d++) {
            NSString *s = [NSString stringWithFormat:@"%d", d];
            CGFloat w = [s sizeWithAttributes:attrs].width;
            if (w > maxDigit) maxDigit = w;
        }
        _digitWidth = ceil(maxDigit) + 0.5;
        _minMultiDigitW = ceil([@"88:88" sizeWithAttributes:attrs].width) + 28.0;
    }
    _tintTextColor = src.textColor ?: SGRSecondary();
}

- (UILabel *)makeCharLabel:(NSString *)ch {
    UILabel *lbl = [UILabel new];
    lbl.font = _monoFont;
    lbl.textColor = _tintTextColor;
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.text = ch;
    lbl.clipsToBounds = NO;
    lbl.backgroundColor = UIColor.clearColor;
    return lbl;
}

- (CGFloat)slotWidthForChar:(NSString *)ch {
    if ([ch isEqualToString:@":"] || [ch isEqualToString:@"."]) return _colonWidth;
    if ([ch isEqualToString:@"-"] || [ch isEqualToString:@"−"]) return _minusWidth;
    return _digitWidth;
}

- (CGFloat)totalWidthForText:(NSString *)text {
    CGFloat totalW = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        totalW += [self slotWidthForChar:[text substringWithRange:NSMakeRange(i, 1)]];
    }
    return totalW;
}

// Always size the rolling container wide enough to the right (without shifting origin.x left)
// and pin its outer edge to SGRPlayerEdgeMargin so digits ("0:00" .. "10:00+") never clip.
- (void)updateContainerFrameForWidth:(CGFloat)neededW {
    UILabel *src = _sourceLabel;
    if (!src || !self.superview) return;
    CGRect base = src.frame;
    CGFloat minMultiDigitW = _minMultiDigitW > 0.0 ? _minMultiDigitW : 64.0;
    CGFloat targetW = MAX(MAX(base.size.width, ceil(neededW) + 28.0), minMultiDigitW);
    CGFloat targetH = MAX(base.size.height, ceil(_monoFont.lineHeight) + 4.0);
    CGFloat targetX = _rightAligned ? (CGRectGetMaxX(base) - targetW) : base.origin.x;

    UIView *durHost = sg_durationHost;
    if (durHost && durHost.bounds.size.width > 120.0 && [self.superview isDescendantOfView:durHost]) {
        if (_rightAligned) {
            CGFloat hostMaxX = durHost.bounds.size.width - SGRPlayerEdgeMargin;
            CGFloat localMaxX = [self.superview convertPoint:CGPointMake(hostMaxX, 0) fromView:durHost].x;
            targetX = localMaxX - targetW;
        } else {
            CGFloat localMinX = [self.superview convertPoint:CGPointMake(SGRPlayerEdgeMargin, 0) fromView:durHost].x;
            targetX = localMinX;
        }
    }

    CGRect desired = CGRectMake(round(targetX), base.origin.y - round((targetH - base.size.height) * 0.5), targetW, targetH);
    if (!CGRectEqualToRect(self.frame, desired)) self.frame = desired;
}

- (void)layoutSlotsForText:(NSString *)text {
    if (!text.length) return;
    NSMutableArray<NSNumber *> *widths = [NSMutableArray arrayWithCapacity:text.length];
    CGFloat totalW = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        CGFloat w = [self slotWidthForChar:[text substringWithRange:NSMakeRange(i, 1)]];
        [widths addObject:@(w)];
        totalW += w;
    }
    [self updateContainerFrameForWidth:totalW];
    CGFloat h = MAX(self.bounds.size.height, ceil(_monoFont.lineHeight));
    CGFloat x = _rightAligned ? (self.bounds.size.width - totalW - 1.0) : 0.0;
    for (NSUInteger i = 0; i < _slotLabels.count && i < widths.count; i++) {
        CGFloat w = widths[i].doubleValue;
        UILabel *slot = _slotLabels[i];
        slot.textAlignment = (i == 0 && !_rightAligned) ? NSTextAlignmentLeft : NSTextAlignmentCenter;
        if (CGAffineTransformIsIdentity(slot.transform)) {
            slot.frame = CGRectMake(x, 0, w, h);
        }
        x += w;
    }
}

- (void)syncFromSource {
    UILabel *src = _sourceLabel;
    if (!src) return;
    if (src.alpha != 0.0) src.alpha = 0.0;
    [self refreshStyleFromSource];
    NSString *fallback = src.text ?: src.attributedText.string ?: @"";
    if (!_currentText.length && fallback.length) {
        [self applyText:fallback];
    } else {
        [self updateContainerFrameForWidth:[self totalWidthForText:_currentText ?: fallback]];
    }
    triggerSyncedTimerUpdate();
    updateSyncedTimerSchedule();
}

- (void)applyText:(NSString *)next {
    UILabel *src = _sourceLabel;
    if (!src || !next.length) return;
    [self refreshStyleFromSource];
    if (src.alpha != 0.0) src.alpha = 0.0;

    CGFloat totalW = [self totalWidthForText:next];
    [self updateContainerFrameForWidth:totalW];

    if ([next isEqualToString:_currentText]) {
        for (UILabel *l in _slotLabels) {
            l.font = _monoFont;
            l.textColor = _tintTextColor;
        }
        [self layoutSlotsForText:next];
        return;
    }

    NSString *prev = _currentText ?: @"";
    _currentText = [next copy];

    BOOL canRoll = (prev.length == next.length) && prev.length > 0 && self.window != nil && !SGRReduceMotion();
    if (!canRoll) {
        for (UILabel *old in _slotLabels) [old removeFromSuperview];
        [_slotLabels removeAllObjects];
        for (NSUInteger i = 0; i < next.length; i++) {
            NSString *ch = [next substringWithRange:NSMakeRange(i, 1)];
            UILabel *l = [self makeCharLabel:ch];
            [self addSubview:l];
            [_slotLabels addObject:l];
        }
        [self layoutSlotsForText:next];
        return;
    }

    CGFloat h = MAX(self.bounds.size.height, ceil(_monoFont.lineHeight));
    CGFloat dir = _rollsUp ? 1.0 : -1.0;

    // Precompute exact untransformed slot frames before setting any animation transforms.
    NSMutableArray<NSValue *> *slotFrames = [NSMutableArray arrayWithCapacity:next.length];
    CGFloat x = _rightAligned ? (self.bounds.size.width - totalW - 2.0) : 0.0;
    for (NSUInteger i = 0; i < next.length; i++) {
        CGFloat w = [self slotWidthForChar:[next substringWithRange:NSMakeRange(i, 1)]];
        [slotFrames addObject:[NSValue valueWithCGRect:CGRectMake(x, 0, w, h)]];
        x += w;
    }

    for (NSUInteger i = 0; i < next.length; i++) {
        NSString *oldCh = [prev substringWithRange:NSMakeRange(i, 1)];
        NSString *newCh = [next substringWithRange:NSMakeRange(i, 1)];
        CGRect targetFrame = slotFrames[i].CGRectValue;
        UILabel *cur = _slotLabels[i];
        cur.font = _monoFont;
        cur.textColor = _tintTextColor;
        if ([oldCh isEqualToString:newCh]) {
            if (CGAffineTransformIsIdentity(cur.transform) && !CGRectEqualToRect(cur.frame, targetFrame)) {
                cur.frame = targetFrame;
            }
            continue;
        }

        UILabel *incoming = [self makeCharLabel:newCh];
        incoming.textAlignment = (i == 0 && !_rightAligned) ? NSTextAlignmentLeft : NSTextAlignmentCenter;
        incoming.frame = targetFrame;
        incoming.alpha = 0.0;
        incoming.transform = CGAffineTransformMakeTranslation(0, dir * h * 0.72);
        [self addSubview:incoming];
        _slotLabels[i] = incoming;

        UILabel *outgoing = cur;
        [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            outgoing.transform = CGAffineTransformMakeTranslation(0, -dir * h * 0.72);
            outgoing.alpha = 0.0;
            incoming.transform = CGAffineTransformIdentity;
            incoming.alpha = 1.0;
        } completion:^(__unused BOOL finished) {
            [outgoing removeFromSuperview];
        }];
    }
}

@end

static UILabel *monospaced(UIView *host, NSString *identifier, const void *findKey, BOOL rollsUp, BOOL rightAligned) {
    UILabel *label = (UILabel *)SGRFindByIdentifier(host, identifier, findKey);
    if (![label isKindOfClass:UILabel.class]) {
        logMissing(identifier);
        return nil;
    }
    SGRMonospacedDigits(label);
    UIView *parent = label.superview;
    if (parent) {
        // Ensure no tight SPTEncoreLabel wrapper between the timer and DurationElementUnit clips digits.
        for (UIView *p = parent; p && p != host; p = p.superview) {
            if (![p isKindOfClass:UIScrollView.class]) p.clipsToBounds = NO;
        }
        SGRRollingTimeView *rolling = objc_getAssociatedObject(label, &kRollingViewKey);
        if (!rolling) {
            rolling = [[SGRRollingTimeView alloc] initWithSource:label rollsUp:rollsUp rightAligned:rightAligned];
            objc_setAssociatedObject(label, &kRollingViewKey, rolling, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (rollsUp) sg_elapsedRolling = rolling;
        else sg_remainingRolling = rolling;
        if (rolling.superview != parent) [parent addSubview:rolling];
        [rolling syncFromSource];
    }
    return label;
}

static BOOL isLeadingAttrCtrl(NSLayoutAttribute a) {
    return a == NSLayoutAttributeLeading || a == NSLayoutAttributeLeft;
}

static BOOL isTrailingAttrCtrl(NSLayoutAttribute a) {
    return a == NSLayoutAttributeTrailing || a == NSLayoutAttributeRight;
}

static void alignScrubBarToEdgeMargin(UIView *host) {
    if (!host || host.bounds.size.width < 120.0 || SGRPlayerIsTransitioning()) return;
    UIView *slider = SGRFindByIdentifier(host, @"SPTNowPlayingSliderV2", &kSliderKey);
    if (!slider || slider.bounds.size.width < 40.0) return;

    // Skip redundant transform measurement/re-assignment once cleanly aligned for current host+slider width.
    CGSize curPair = CGSizeMake(round(host.bounds.size.width * 2.0), round(slider.bounds.size.width * 2.0));
    NSValue *prevPair = objc_getAssociatedObject(slider, &kAlignedWidthsKey);
    if (prevPair && CGSizeEqualToSize(prevPair.CGSizeValue, curPair)) return;

    // Always reset transform to identity BEFORE measuring track bounds so overhang never compounds!
    CGAffineTransform prevTx = slider.transform;
    slider.transform = CGAffineTransformIdentity;

    // Locate the outermost non-full-width row/wrapper containing the slider inside DurationElementUnit.
    UIView *target = slider;
    for (UIView *v = slider; v && v != host; v = v.superview) {
        if (v.superview && v.superview.bounds.size.width >= host.bounds.size.width - 1.0 &&
            v.bounds.size.width < host.bounds.size.width - 1.0) {
            target = v;
            break;
        }
    }

    UIView *parent = target.superview ?: host;
    CGFloat wantLead = SGRPlayerEdgeMargin;
    CGFloat wantTrail = SGRPlayerEdgeMargin;
    CGFloat wantMaxX = host.bounds.size.width - wantTrail;
    CGFloat wantW = MAX(80.0, wantMaxX - wantLead);

    // Clear any internal layout margins on intermediate stack/container views so they don't add inset.
    for (UIView *v = slider.superview; v && v != host; v = v.superview) {
        if ([v isKindOfClass:UIStackView.class]) {
            UIStackView *sv = (UIStackView *)v;
            if (sv.isLayoutMarginsRelativeArrangement && (sv.directionalLayoutMargins.leading > 0.5 || sv.directionalLayoutMargins.trailing > 0.5)) {
                NSDirectionalEdgeInsets m = sv.directionalLayoutMargins;
                m.leading = 0.0;
                m.trailing = 0.0;
                sv.directionalLayoutMargins = m;
            }
        }
    }

    // Measure the slider's true painted track rect in `host` coordinates (scanning both subviews and
    // sublayers so custom capsule tracks drawn directly with CALayer/CAShapeLayer are caught).
    CGRect sliderRectInHost = [host convertRect:slider.bounds fromView:slider];
    __block CGRect trackRectInHost = CGRectNull;
    SGForEachView(slider, ^(UIView *v) {
        if (v == slider || v.hidden || v.alpha < 0.01) return;
        CGFloat h = v.bounds.size.height;
        CGFloat w = v.bounds.size.width;
        if (h > 0.5 && h <= 24.0 && w > slider.bounds.size.width * 0.55) {
            CGRect r = [host convertRect:v.bounds fromView:v];
            if (CGRectIsNull(trackRectInHost) || r.size.width > trackRectInHost.size.width) {
                trackRectInHost = r;
            }
        }
    });
    if (CGRectIsNull(trackRectInHost)) {
        for (CALayer *sub in slider.layer.sublayers) {
            if (sub.hidden || sub.opacity < 0.01) continue;
            CGFloat h = sub.bounds.size.height;
            CGFloat w = sub.bounds.size.width;
            if (h > 0.5 && h <= 24.0 && w > slider.bounds.size.width * 0.55) {
                CGRect r = [host.layer convertRect:sub.bounds fromLayer:sub];
                if (CGRectIsNull(trackRectInHost) || r.size.width > trackRectInHost.size.width) {
                    trackRectInHost = r;
                }
            }
        }
    }
    if (CGRectIsNull(trackRectInHost) && [slider isKindOfClass:UISlider.class]) {
        CGRect tr = [(UISlider *)slider trackRectForBounds:slider.bounds];
        if (!CGRectIsEmpty(tr) && tr.size.width > 40.0) {
            trackRectInHost = [host convertRect:tr fromView:slider];
        }
    }

    CGFloat leftOverhang = 0.0;
    CGFloat rightOverhang = 0.0;
    if (!CGRectIsNull(trackRectInHost) && trackRectInHost.size.width > 40.0) {
        leftOverhang = MAX(0.0, CGRectGetMinX(sliderRectInHost) - CGRectGetMinX(trackRectInHost));
        rightOverhang = MAX(0.0, CGRectGetMaxX(trackRectInHost) - CGRectGetMaxX(sliderRectInHost));
    }

    // Update Auto Layout leading/trailing constraints owned by any ancestor between `parent` and `host`.
    CGFloat targetLeadInParent = wantLead + leftOverhang;
    CGFloat targetTrailInParent = wantTrail + rightOverhang;
    NSMutableArray<UIView *> *owners = [NSMutableArray array];
    for (UIView *o = parent; o; o = o.superview) {
        [owners addObject:o];
        if (o == host) break;
    }
    BOOL updatedConstraint = NO;
    for (UIView *owner in owners) {
        for (NSLayoutConstraint *c in owner.constraints) {
            if (c.firstItem == target && isLeadingAttrCtrl(c.firstAttribute)) {
                if (fabs(c.constant - targetLeadInParent) > 0.25) { c.constant = targetLeadInParent; updatedConstraint = YES; }
            } else if (c.secondItem == target && isLeadingAttrCtrl(c.secondAttribute)) {
                if (fabs(c.constant + targetLeadInParent) > 0.25) { c.constant = -targetLeadInParent; updatedConstraint = YES; }
            } else if (c.firstItem == target && isTrailingAttrCtrl(c.firstAttribute)) {
                if (fabs(c.constant + targetTrailInParent) > 0.25) { c.constant = -targetTrailInParent; updatedConstraint = YES; }
            } else if (c.secondItem == target && isTrailingAttrCtrl(c.secondAttribute)) {
                if (fabs(c.constant - targetTrailInParent) > 0.25) { c.constant = targetTrailInParent; updatedConstraint = YES; }
            }
        }
    }
    if (updatedConstraint) [host layoutIfNeeded];

    // Measure the true final untransformed visual track edges and eliminate any remaining 2-6pt
    // cap/thumb overhang via a precise horizontal transform on `slider` (survives Auto Layout).
    CGRect finalTrack = CGRectNull;
    __block CGRect found = CGRectNull;
    SGForEachView(slider, ^(UIView *v) {
        if (v == slider || v.hidden || v.alpha < 0.01) return;
        CGFloat h = v.bounds.size.height;
        CGFloat w = v.bounds.size.width;
        if (h > 0.5 && h <= 24.0 && w > slider.bounds.size.width * 0.55) {
            CGRect r = [host convertRect:v.bounds fromView:v];
            if (CGRectIsNull(found) || r.size.width > found.size.width) found = r;
        }
    });
    if (!CGRectIsNull(found)) finalTrack = found;
    else if ([slider isKindOfClass:UISlider.class]) {
        CGRect tr = [(UISlider *)slider trackRectForBounds:slider.bounds];
        if (tr.size.width > 40.0) finalTrack = [host convertRect:tr fromView:slider];
    }
    if (CGRectIsNull(finalTrack)) finalTrack = [host convertRect:slider.bounds fromView:slider];

    CGFloat dx = wantLead - CGRectGetMinX(finalTrack);
    CGFloat dRight = wantMaxX - CGRectGetMaxX(finalTrack);
    CGFloat curW = finalTrack.size.width;
    CGAffineTransform nextTx = CGAffineTransformIdentity;
    if (fabs(dx) > 0.25 || fabs(dRight) > 0.25) {
        CGFloat scaleX = (curW > 40.0 && fabs(curW - wantW) > 0.5 && fabs(curW - wantW) < 28.0) ? (wantW / curW) : 1.0;
        CGFloat finalMidX = CGRectGetMidX(finalTrack);
        CGFloat wantMidX = wantLead + wantW * 0.5;
        CGFloat shiftX = (scaleX != 1.0) ? (wantMidX - finalMidX) : (fabs(dx) < 28.0 ? dx : 0.0);
        nextTx = CGAffineTransformConcat(CGAffineTransformMakeScale(scaleX, 1.0),
                                         CGAffineTransformMakeTranslation(round(shiftX * 2.0) / 2.0, 0.0));
    }
    if (!CGAffineTransformEqualToTransform(prevTx, nextTx) || !CGAffineTransformEqualToTransform(slider.transform, nextTx)) {
        slider.transform = nextTx;
    }
    if (!CGRectIsNull(found) || slider.bounds.size.width > 120.0) {
        CGSize finalPair = CGSizeMake(round(host.bounds.size.width * 2.0), round(slider.bounds.size.width * 2.0));
        objc_setAssociatedObject(slider, &kAlignedWidthsKey, [NSValue valueWithCGSize:finalPair], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLog(@"redesign player: scrub aligned to %.1f..%.1f (raw track %.1f..%.1f, tx %.1f)",
              wantLead, wantMaxX, CGRectGetMinX(finalTrack), CGRectGetMaxX(finalTrack), nextTx.tx);
    });
}

// The action the play button's own UIButton sends (objc-methods.txt: -[PlayButtonView uiButtonTapped]).
// Only the player's button turns the glyph: the sticky header and every page with a play button of
// its own use the same class.
%hook _TtC28EncoreConsumerMobile_BaseKit14PlayButtonView
- (void)uiButtonTapped {
    %orig;
    if ((UIView *)self != sg_playView) return;
    playTapped();
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: play glyph turned at the tap"); });
}
%end

%hook _TtC20NowPlaying_ModesImpl19DurationElementUnit
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host) return;
    sg_durationHost = host;
    alignScrubBarToEdgeMargin(host);
    UILabel *taken = monospaced(host, @"now-playing-time-take-label-internal", &kTakeKey, YES, NO);
    monospaced(host, @"now-playing-time-remaning-label-internal", &kRemainingKey, NO, YES);
    // Whether Spotify's font has digits of one width shows in the descriptor's feature settings.
    if (!taken) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ SGLog(@"redesign player: monospaced times in %@ %.0fpt, features %@", taken.font.fontName, taken.font.pointSize, taken.font.fontDescriptor.fontAttributes[UIFontDescriptorFeatureSettingsAttribute]); });
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    sg_controlsWatcher = [SGRPlayerControlsWatcher new];
    SGAddPlayerStateObserver(sg_controlsWatcher);
    SGRObservePlayerTransition(sg_controlsWatcher, nil, ^(__unused id owner) {
        SGRPlayerRefreshControlsLayout();
    });
    SGRequireClasses(@[
        @"_TtC20NowPlaying_ModesImpl28PlaybackControlsElementsUnit",
        @"_TtC20NowPlaying_ModesImpl19DurationElementUnit",
        @"_TtC28EncoreConsumerMobile_BaseKit14PlayButtonView",
        @"SPTEncoreIconView",
    ]);
}

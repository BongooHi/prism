// A double tap on the player, read against the grid Settings draws: the recognizer, what each cell does
// and the playback controller it does it with. Which view of the player it goes on is each look's own
// hookup (Native/Player/PlayerGestures.x, Redesigned/Player/PlayerGestures.x), which call SGGestureAttach.
//
// The player already answers a sideways swipe with the next track and a vertical drag with the
// cards below, which leaves the double tap as the one gesture free to take.
#import <objc/runtime.h>
#import "Core/SGCore.h"
#import "Gestures.h"
#import "Headers/SPTNowPlayingPlaybackController.h"
#import "Headers/SPTPlayer.h"
#import "Shared/Player/PlayerState.h"

static __weak SPTNowPlayingPlaybackControllerImplementation *sg_player;
static void (^sg_observer)(SGGestureAction action);

void SGGestureSetObserver(void (^observer)(SGGestureAction action)) {
    sg_observer = [observer copy];
}

#pragma mark - what a cell does

static void performViaEsperanto(SGGestureAction action) {
    id<SPTPlayer> esperanto = SGPlayer();
    if (!esperanto) return;
    SPTPlayerState *state = [esperanto respondsToSelector:@selector(state)] ? esperanto.state : SGPlayerState();
    SPTPlayerRestrictions *restrictions = [state respondsToSelector:@selector(restrictions)] ? state.restrictions : nil;
    SPTPlayerOptions *options = [state respondsToSelector:@selector(options)] ? state.options : nil;

    switch (action) {
        case SGGestureNothing:
            break;
        case SGGestureSeekBack:
        case SGGestureSeekForward: {
            if (restrictions && [restrictions respondsToSelector:@selector(disallowSeeking)] && restrictions.disallowSeeking) break;
            if (![esperanto respondsToSelector:@selector(seekTo:)]) break;
            double cur = [state respondsToSelector:@selector(position)] ? state.position
                       : ([state respondsToSelector:@selector(positionAsOfTimestamp)] ? state.positionAsOfTimestamp : 0.0);
            double dur = [state respondsToSelector:@selector(duration)] ? state.duration : 0.0;
            double delta = (action == SGGestureSeekForward) ? (double)SGGestureStep() : -(double)SGGestureStep();
            double target = cur + delta;
            if (target < 0.0) target = 0.0;
            if (dur > 0.0 && target > dur) target = dur;
            [esperanto seekTo:target];
            break;
        }
        case SGGesturePlayPause: {
            BOOL paused = [state respondsToSelector:@selector(isPaused)] ? state.isPaused : NO;
            if (paused) {
                if (!(restrictions && [restrictions respondsToSelector:@selector(disallowResuming)] && restrictions.disallowResuming)
                    && [esperanto respondsToSelector:@selector(resume:)]) {
                    [esperanto resume:nil];
                }
            } else {
                if (!(restrictions && [restrictions respondsToSelector:@selector(disallowPausing)] && restrictions.disallowPausing)
                    && [esperanto respondsToSelector:@selector(pause:)]) {
                    [esperanto pause:nil];
                }
            }
            break;
        }
        case SGGestureNextTrack:
            if (!(restrictions && [restrictions respondsToSelector:@selector(disallowSkippingToNextTrack)] && restrictions.disallowSkippingToNextTrack)
                && [esperanto respondsToSelector:@selector(skipToNextTrackWithOptions:)]) {
                [esperanto skipToNextTrackWithOptions:nil];
            }
            break;
        case SGGesturePreviousTrack:
            if (!(restrictions && [restrictions respondsToSelector:@selector(disallowSkippingToPreviousTrack)] && restrictions.disallowSkippingToPreviousTrack)
                && [esperanto respondsToSelector:@selector(skipToPreviousTrackWithOptions:)]) {
                [esperanto skipToPreviousTrackWithOptions:nil];
            }
            break;
        case SGGestureShuffle:
            if ([esperanto respondsToSelector:@selector(setShufflingContext:)]) {
                BOOL cur = [options respondsToSelector:@selector(shufflingContext)] && options.shufflingContext;
                [esperanto setShufflingContext:!cur];
            }
            break;
        case SGGestureRepeat: {
            BOOL repTrack = [options respondsToSelector:@selector(repeatingTrack)] && options.repeatingTrack;
            BOOL repCtx = [options respondsToSelector:@selector(repeatingContext)] && options.repeatingContext;
            if (!repTrack && !repCtx) {
                if ([esperanto respondsToSelector:@selector(setRepeatingContext:)]) [esperanto setRepeatingContext:YES];
            } else if (repCtx && !repTrack) {
                if ([esperanto respondsToSelector:@selector(setRepeatingTrack:)]) [esperanto setRepeatingTrack:YES];
            } else {
                if ([esperanto respondsToSelector:@selector(setRepeatingTrack:)]) [esperanto setRepeatingTrack:NO];
                if ([esperanto respondsToSelector:@selector(setRepeatingContext:)]) [esperanto setRepeatingContext:NO];
            }
            break;
        }
    }
}

static void perform(SGGestureAction action) {
    SPTNowPlayingPlaybackControllerImplementation *player = sg_player;
    id<SPTPlayer> esperanto = SGPlayer();
    if (!player && !esperanto) return;
    if (action != SGGestureNothing && sg_observer) sg_observer(action);
    if (!player) {
        performViaEsperanto(action);
        return;
    }
    switch (action) {
        case SGGestureNothing:
            break;
        case SGGestureSeekBack:
            if ([player respondsToSelector:@selector(seekingAllowed)] && [player respondsToSelector:@selector(seekBackwardBySeconds:)] && player.seekingAllowed) {
                [player seekBackwardBySeconds:SGGestureStep()];
            } else {
                performViaEsperanto(action);
            }
            break;
        case SGGestureSeekForward:
            if ([player respondsToSelector:@selector(seekingAllowed)] && [player respondsToSelector:@selector(seekForwardBySeconds:)] && player.seekingAllowed) {
                [player seekForwardBySeconds:SGGestureStep()];
            } else {
                performViaEsperanto(action);
            }
            break;
        case SGGesturePlayPause:
            if ([player respondsToSelector:@selector(isPaused)] && [player respondsToSelector:@selector(setPaused:)]) {
                if (player.isPaused ? !player.disallowResuming : !player.disallowPausing) {
                    [player setPaused:!player.isPaused];
                }
            } else {
                performViaEsperanto(action);
            }
            break;
        case SGGestureNextTrack:
            if ([player respondsToSelector:@selector(canSkipNext)] && [player respondsToSelector:@selector(skipToNextWhileDragging:)]) {
                if (player.canSkipNext) [player skipToNextWhileDragging:NO];
            } else {
                performViaEsperanto(action);
            }
            break;
        case SGGesturePreviousTrack:
            if ([player respondsToSelector:@selector(skipToPreviousWhileDragging:)]) {
                [player skipToPreviousWhileDragging:NO];
            } else {
                performViaEsperanto(action);
            }
            break;
        case SGGestureShuffle:
            if ([player respondsToSelector:@selector(isShuffling)] && [player respondsToSelector:@selector(setGlobalShuffleMode:)]) {
                [player setGlobalShuffleMode:!player.isShuffling];
            } else {
                performViaEsperanto(action);
            }
            break;
        case SGGestureRepeat:
            if ([player respondsToSelector:@selector(toggleRepeatMode)]) {
                [player toggleRepeatMode];
            } else {
                performViaEsperanto(action);
            }
            break;
    }
}

#pragma mark - the recognizer

@interface SGGestureTarget : NSObject
@end

@implementation SGGestureTarget

- (void)doubleTapped:(UITapGestureRecognizer *)tap {
    // The recognizer outlives the switch: it stays on the player once attached, so the switch is
    // read here as well and the gesture stops the moment it goes off.
    if (!SGFlag(SGKeyGestures, NO)) return;
    // The host is the queue scrolled sideways, so a tap lands in content coordinates a few million
    // points out; its bounds origin is that scroll, and taking it off gives the point on screen.
    UIView *host = tap.view;
    CGRect visible = host.bounds;
    CGPoint point = [tap locationInView:host];
    point.x -= visible.origin.x;
    point.y -= visible.origin.y;
    NSInteger cell = SGGestureCellAt(point, visible.size);
    NSArray<NSNumber *> *zones = SGGestureZones();
    if (cell < 0 || cell >= (NSInteger)zones.count) return;
    perform((SGGestureAction)zones[(NSUInteger)cell].integerValue);
}

@end

static SGGestureTarget *target(void) {
    static SGGestureTarget *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [SGGestureTarget new]; });
    return shared;
}

// Spotify's own single tap on the player scrolls it to the cards below, and would fire on the first
// of a pair as well; every one above the artwork is asked to wait for the double tap to miss.
static void yieldSingleTaps(UIView *host, UITapGestureRecognizer *tap) {
    for (UIView *view = host; view; view = view.superview) {
        for (UIGestureRecognizer *other in view.gestureRecognizers) {
            if (other == tap || ![other isKindOfClass:UITapGestureRecognizer.class]) continue;
            if (((UITapGestureRecognizer *)other).numberOfTapsRequired != 1) continue;
            [other requireGestureRecognizerToFail:tap];
        }
    }
}

static char kTapKey, kSeenKey;

// Spotify adds its own recognizers as the player's controllers load, which is not ordered against
// this hook: the count of what stands above the artwork is watched so a later one still yields.
static NSUInteger tapsAbove(UIView *host) {
    NSUInteger count = 0;
    for (UIView *view = host; view; view = view.superview) count += view.gestureRecognizers.count;
    return count;
}

void SGGestureAttach(UIView *host) {
    if (!host || !SGFlag(SGKeyGestures, NO)) return;
    UITapGestureRecognizer *tap = objc_getAssociatedObject(host, &kTapKey);
    if (!tap) {
        tap = [[UITapGestureRecognizer alloc] initWithTarget:target() action:@selector(doubleTapped:)];
        tap.numberOfTapsRequired = 2;
        [host addGestureRecognizer:tap];
        objc_setAssociatedObject(host, &kTapKey, tap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSNumber *seen = objc_getAssociatedObject(host, &kSeenKey);
    NSUInteger now = tapsAbove(host);
    if (seen.unsignedIntegerValue == now) return;
    objc_setAssociatedObject(host, &kSeenKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    yieldSingleTaps(host, tap);
}

#pragma mark - hooks

%group SGGesturesLegacyController
%hook SPTNowPlayingPlaybackControllerImplementation
- (id)initWithPlayer:(id)player testManager:(id)manager inStreamClient:(id)client {
    id controller = %orig;
    sg_player = controller;
    return controller;
}
%end
%end

// A single tap on the cover is Spotify's way into the tilt mode, the artwork alone in 3D. That is
// the half of a double tap that misses, so while the zones are on it would open on the way to every
// gesture; the tap goes back to Spotify with the switch.
%ctor {
    Class legacyCls = objc_getClass("SPTNowPlayingPlaybackControllerImplementation");
    if (legacyCls && class_getInstanceMethod(legacyCls, sel_registerName("initWithPlayer:testManager:inStreamClient:"))) {
        %init(SGGesturesLegacyController);
    }
    SGRequireClasses(@[@"SPTEsperantoPlayer"]);
}

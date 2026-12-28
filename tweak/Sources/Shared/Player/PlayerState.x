// PlayerState.h names the hooks and why they are the ones.
#import <objc/message.h>
#import <stdatomic.h>
#import "Core/SGCore.h"
#import "PlayerState.h"

NSString *SGURIString(id uri) {
    if ([uri isKindOfClass:NSString.class]) return uri;
    if ([uri isKindOfClass:NSURL.class]) return ((NSURL *)uri).absoluteString;
    return nil;
}

static NSHashTable<id<SGPlayerStateObserver>> *sg_stateObservers;
static SPTPlayerState *sg_playerState;
static __weak id<SPTPlayer> sg_player;
static NSString *sg_stateKey;
static NSString *sg_lastTrackURI;
static _Atomic uint64_t sg_trackGen = 0;
static double sg_lastPausedPos = -1.0;
// Set once the now playing platform has reported; the mod's own observer on the player stands down.
static BOOL sg_platformReported = NO;

uint64_t SGTrackGeneration(void) {
    return atomic_load(&sg_trackGen);
}

uint64_t SGTrackGenerationNoteURI(NSString *trackURI) {
    if (!trackURI.length) return atomic_load(&sg_trackGen);
    @synchronized (@"sg_trackGenURI") {
        if (![trackURI isEqualToString:sg_lastTrackURI]) {
            sg_lastTrackURI = [trackURI copy];
            return atomic_fetch_add(&sg_trackGen, 1) + 1;
        }
    }
    return atomic_load(&sg_trackGen);
}

void SGAddPlayerStateObserver(id<SGPlayerStateObserver> observer) {
    if (!observer) return;
    if (!sg_stateObservers) sg_stateObservers = [NSHashTable weakObjectsHashTable];
    [sg_stateObservers addObject:observer];
}

SPTPlayerState *SGPlayerState(void) {
    return sg_playerState;
}

id<SPTPlayer> SGPlayer(void) {
    return sg_player;
}

// What an observer is told about; the state object itself is new with every position report.
static NSString *keyOf(SPTPlayerState *state) {
    if (!state) return @"";
    SPTPlayerTrack *track = [state respondsToSelector:@selector(track)] ? state.track : nil;
    NSString *trackURI = (track && [track respondsToSelector:@selector(URI)]) ? SGURIString(track.URI) : nil;
    NSString *ctxURI = [state respondsToSelector:@selector(contextURI)] ? SGURIString(state.contextURI) : nil;
    SPTPlayerOptions *options = [state respondsToSelector:@selector(options)] ? state.options : nil;
    BOOL shuffling = [options respondsToSelector:@selector(shufflingContext)] && options.shufflingContext;
    BOOL repCtx = [options respondsToSelector:@selector(repeatingContext)] && options.repeatingContext;
    BOOL repTrk = [options respondsToSelector:@selector(repeatingTrack)] && options.repeatingTrack;
    NSUInteger futureCount = ([state respondsToSelector:@selector(future)] && [state.future isKindOfClass:NSArray.class]) ? state.future.count : 0;
    id pq = [state respondsToSelector:@selector(playbackQuality)] ? ((id (*)(id, SEL))objc_msgSend)(state, @selector(playbackQuality)) : nil;
    NSUInteger bitrateLevel = (pq && [pq respondsToSelector:@selector(bitrateLevel)]) ? ((NSUInteger (*)(id, SEL))objc_msgSend)(pq, @selector(bitrateLevel)) : 0;
    return [NSString stringWithFormat:@"%@|%@|%d%d%d%d%d%d|%lu|%lu", trackURI ?: @"", ctxURI ?: @"",
            state.isPaused, state.isPlaying, [state respondsToSelector:@selector(isLoading)] && state.isLoading,
            shuffling, repCtx, repTrk, (unsigned long)futureCount, (unsigned long)bitrateLevel];
}

static void publish(SPTPlayerState *state) {
    if (!state) return;
    sg_playerState = state;
    SPTPlayerTrack *trk = [state respondsToSelector:@selector(track)] ? state.track : nil;
    NSString *trkURI = (trk && [trk respondsToSelector:@selector(URI)]) ? SGURIString(trk.URI) : nil;
    if (trkURI.length) SGTrackGenerationNoteURI(trkURI);
    NSString *key = keyOf(state);
    BOOL pausedSeek = NO;
    if (state.isPaused) {
        double pos = [state respondsToSelector:@selector(positionAsOfTimestamp)]
            ? state.positionAsOfTimestamp
            : ([state respondsToSelector:@selector(position)] ? state.position : -1.0);
        if (pos >= 0.0) {
            if (sg_lastPausedPos >= 0.0 && fabs(pos - sg_lastPausedPos) > 0.25) pausedSeek = YES;
            sg_lastPausedPos = pos;
        }
    } else {
        sg_lastPausedPos = -1.0;
    }
    if (!pausedSeek && [key isEqualToString:sg_stateKey]) return;
    sg_stateKey = key;
    NSArray<id<SGPlayerStateObserver>> *snapshot = sg_stateObservers.allObjects;
    for (id<SGPlayerStateObserver> observer in snapshot) {
        if ([observer respondsToSelector:@selector(playerStateDidChange:)]) [observer playerStateDidChange:state];
    }
}

static void report(id state, BOOL platform) {
    if (![state isKindOfClass:objc_getClass("SPTPlayerState")]) return;
    dispatch_block_t apply = ^{
        if (platform) sg_platformReported = YES;
        else if (sg_platformReported) return;
        publish(state);
    };
    if (NSThread.isMainThread) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

@interface SGPlayerObserver : NSObject
@end

@implementation SGPlayerObserver
- (void)player:(id)player stateDidChange:(id)state {
    report(state, NO);
}
@end

static SGPlayerObserver *sg_ownObserver;

%hook _TtC23NowPlaying_PlatformImpl28StatefulPlayerImplementation
- (void)player:(id)player stateDidChange:(id)state {
    %orig;
    if (!sg_player && [player respondsToSelector:@selector(pause:)]) sg_player = (id<SPTPlayer>)player;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLog(@"player state: from %@, a %@, on the main thread %d", [player class], [state class], NSThread.isMainThread);
    });
    report(state, YES);
}
%end

// Observers are added from several threads as the app starts; the first player seen is the one
// watched, the way KaraokeSource.x takes the first player the app asks.
%hook SPTEsperantoPlayer
- (void)addPlayerObserver:(id)observer {
    %orig;
    id player = self;
    if (!sg_player) sg_player = (id<SPTPlayer>)player;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            sg_player = (id<SPTPlayer>)player;
            sg_ownObserver = [SGPlayerObserver new];
            [(id<SPTPlayer>)player addPlayerObserver:sg_ownObserver];
            id state = [player respondsToSelector:@selector(state)] ? [(id<SPTPlayer>)player state] : nil;
            if (state) report(state, NO);
        });
    });
}
%end

%ctor {
    %init;
    SGRequireClasses(@[@"_TtC23NowPlaying_PlatformImpl28StatefulPlayerImplementation", @"SPTEsperantoPlayer", @"SPTPlayerState"]);
}

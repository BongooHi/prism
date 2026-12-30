// Vibrations > Music Haptics: real-time 5-band Taptic Engine feedback (Bass, Kicks, Drums, Melody, Vocals)
// paired with Apple native Music Haptics hybrid handoff (iOS 18+ MediaAccessibility MAMusicHapticsManager
// + MPNowPlayingInfoCenter ISRC injection for background/lock-screen playback).
//
// Hybrid Handoff:
//   - Injects MPNowPlayingInfoPropertyInternationalStandardRecordingCode into MPNowPlayingInfoCenter
//     (from Spotify metadata, LyricsSources ISRC cache, or an off-main cached resolver when system
//     Music Haptics is active).
//   - Observes MAMusicHapticsManager (weak-linked iOS 18+): when Apple's native Music Haptics is ON
//     and driving/available for the current track, Prism's custom CHHapticEngine yields completely
//     so the two engines never double-vibrate or waste power.
//   - When native Music Haptics is OFF or unavailable for the track (e.g. non-Apple-indexed OSTs),
//     Prism's recalibrated 5-band CHHapticEngine runs cleanly in-app.
//
// Thermal & Perf Guardrails:
//   - Multi-image + dynamic SGRebindImport (works standalone AND sideloaded inside LiveContainer)
//     plus shared PCM tap from AudioEffects.x & SpeedPitch.x.
//   - Active-band vDSP bitmask skips disabled biquad filters completely; ~24 Hz max CoreHaptics
//     sendParameters cadence with 0.02/0.03 epsilon; worker blocks on DISPATCH_TIME_FOREVER when
//     idle, silent, paused, backgrounded, throttled, or yielded to Apple native haptics.
#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>
#import <mach/mach_time.h>
#import <os/lock.h>
#import <pthread.h>
#import <stdatomic.h>
#import <math.h>
#import <string.h>
#import "Core/SGCore.h"
#import "Core/SGRebind.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/Player/PlayerState.h"
#import "Haptics.h"
#import "SGMusicAnalyzer.h"

#pragma mark - Weak-linked iOS 18+ MediaAccessibility MAMusicHapticsManager protocol

@protocol SGMAMusicHapticsManager <NSObject>
@property (nonatomic, readonly) BOOL isActive;
+ (instancetype)sharedManager;
- (id<NSCopying>)addStatusObserver:(void (^)(NSString *internationalStandardRecordingCode, BOOL musicHapticsActive))statusHandler;
- (void)checkHapticTrackAvailabilityForMediaMatchingCode:(NSString *)internationalStandardRecordingCode
                                       completionHandler:(void (^)(BOOL musicHapticsAvailable))completionHandler;
@end

static NSString *const kMAMusicHapticsStatusDidChangeNotification = @"MAMusicHapticsManagerActiveStatusDidChangeNotification";
static NSString *const kGainCalibratedV2Key = @"spotifyglass.haptics.music.gainCalibratedV2";
static const NSTimeInterval kISRCCacheTTL = 30.0 * 24.0 * 3600.0;

// Core Haptics scheduling & thermal guardrails.
static const double kHapticLead = 0.015;
static const double kMaxScheduleLead = 0.45;
// Apple CoreHaptics enforces a strict 30-second maximum per CHHapticEventTypeHapticContinuous.
// Setting loopEnd = 0 loops cleanly at the exact event duration with zero premature loop-seam click.
static const NSTimeInterval kContinuousDuration = 28.0;
// Throttle CHHapticEngine sendParameters to ~24 Hz max (42ms) with 0.02/0.025 epsilon; force refresh at 4 Hz.
static const double kMinParamSendInterval = 0.042;
static const double kParamRefreshInterval = 0.25;
static const float kIntensityEpsilon = 0.02f;
static const float kSharpnessEpsilon = 0.025f;
// Worker-side minimum transient spacing guardrail (never machine-gun hapticd).
static const double kMinWorkerTransientGap = 0.095;
// Smooth silence ramp & real silence idle shutdown (never tear down/recreate player on short quiet dips).
static const double kSilenceRampAfter = 0.30;
static const double kEngineStopAfter = 1.90;
// Exponential retry backoff after CHHapticEngine init/start failure (0.5s -> 1 -> 2 -> 4 -> 8 -> 15s).
static const double kInitialRetryBackoff = 0.5;
static const double kMaxRetryBackoff = 15.0;

enum {
    kRingSize = 256,
    kMonoStackFrames = 2048,
    kMaxTrackedUnits = 8,
    kTransientPoolSize = 8,
};

typedef enum {
    SGEngineStateIdle = 0,
    SGEngineStateRunning = 1,
    SGEngineStateStopped = 2,
    SGEngineStateResetting = 3,
    SGEngineStateBackoff = 4,
    SGEngineStateUnsupported = 5,
    SGEngineStateYieldedApple = 6,
} SGEngineState;

#pragma mark - shared state, atomics & live diagnostics

static atomic_bool sg_enabled;
static atomic_bool sg_active;
static atomic_bool sg_interrupted;
static atomic_bool sg_paused;
static atomic_bool sg_appleSystemActive;
static atomic_bool sg_appleTrackAvailable;
static atomic_bool sg_appleTrackDriving;
static atomic_bool sg_appleYielding;
static atomic_bool sg_listening;
static atomic_bool sg_diagVisible;
static atomic_uint sg_generation;
static atomic_uint sg_bandMask;
static atomic_uint_fast64_t sg_latencyBits;
static atomic_uint_fast64_t sg_fallbackRateBits;

// Live user mixing controls (written on main thread, read lock-free on player/render threads).
static atomic_uint_fast64_t sg_masterBits;
static atomic_uint_fast64_t sg_bassGainBits;
static atomic_uint_fast64_t sg_kicksGainBits;
static atomic_uint_fast64_t sg_drumsGainBits;
static atomic_uint_fast64_t sg_melodyGainBits;
static atomic_uint_fast64_t sg_vocalsGainBits;
static atomic_uint_fast64_t sg_cutoffHzBits;

// Lock-free SPSC ring buffer (render thread -> player thread) with explicit ARM64 acquire/release barriers.
static SGMusicBandFrame sg_ring[kRingSize];
static atomic_uint sg_head;
static atomic_uint sg_tail;
static dispatch_semaphore_t sg_wake;

// Render-thread guards & cross-tap deduplication.
static atomic_flag sg_dspBusy = ATOMIC_FLAG_INIT;
static atomic_uint_fast64_t sg_lastObservedHostTime;
static atomic_uint sg_lastObservedFrames;

// Live diagnostic counters & snapshots (lock-free atomic writes on hot paths).
static atomic_uint_fast64_t sg_diagFramesIn;
static atomic_uint_fast64_t sg_diagBuffersIn;
static atomic_uint_fast64_t sg_diagRawCallbacks;
static atomic_uint_fast64_t sg_diagRingPushed;
static atomic_uint_fast64_t sg_diagRingDropped;
static atomic_uint_fast64_t sg_diagSkippedFmt;
static atomic_uint_fast64_t sg_diagWorkerTicks;
static atomic_uint_fast64_t sg_diagParamSends;
static atomic_uint_fast64_t sg_diagSampleRateBits;
static atomic_uint sg_diagChannels;
static atomic_uint sg_diagFormatBits;
static atomic_uint sg_diagFormatFlags;
static atomic_uint sg_diagUnitCount;
static _Atomic(const char *) sg_diagHookTag;

static atomic_uint sg_diagInputRMSBits;
static atomic_uint sg_diagBassBits;
static atomic_uint sg_diagKicksBits;
static atomic_uint sg_diagDrumsBits;
static atomic_uint sg_diagMelodyBits;
static atomic_uint sg_diagVocalsBits;
static atomic_uint sg_diagMixIntBits;
static atomic_uint sg_diagMixSharpBits;

static atomic_int sg_diagEngineState;
static atomic_bool sg_diagStandaloneMode;
static atomic_uint sg_diagRetryCount;
static os_unfair_lock sg_diagErrLock = OS_UNFAIR_LOCK_INIT;
static NSString *sg_diagLastError;

// Apple native Music Haptics & ISRC state (protected by sg_isrcLock).
static os_unfair_lock sg_isrcLock = OS_UNFAIR_LOCK_INIT;
static NSString *sg_currentTrackURI;
static NSString *sg_currentTrackID;
static NSString *sg_currentISRC;
static NSString *sg_currentISRCSource;
static NSString *sg_lastInjectedNowPlayingISRC;
static NSDictionary<NSString *, id> *sg_lastSpotifyNowPlayingInfo;
static atomic_uint_fast64_t sg_diagISRCInjectedCount;
static NSMutableDictionary<NSString *, NSString *> *sg_isrcMemCache;
static NSMutableSet<NSString *> *sg_isrcInFlight;
static id<NSCopying> sg_maObserverToken;
static BOOL sg_injectingNowPlaying;

static double sg_secondsPerTick;

static void updateListening(void);

static inline float clampFloat(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline void storeDouble(atomic_uint_fast64_t *slot, double value) {
    uint64_t bits = 0;
    memcpy(&bits, &value, sizeof bits);
    atomic_store_explicit(slot, bits, memory_order_release);
}

static inline double loadDouble(atomic_uint_fast64_t *slot) {
    uint64_t bits = atomic_load_explicit(slot, memory_order_acquire);
    double value = 0;
    memcpy(&value, &bits, sizeof value);
    return value;
}

static inline void storeFloat(atomic_uint *slot, float value) {
    uint32_t bits = 0;
    memcpy(&bits, &value, sizeof bits);
    atomic_store_explicit(slot, bits, memory_order_relaxed);
}

static inline float loadFloat(atomic_uint *slot) {
    uint32_t bits = atomic_load_explicit(slot, memory_order_relaxed);
    float value = 0;
    memcpy(&value, &bits, sizeof value);
    return value;
}

static inline double hostSeconds(uint64_t ticks) {
    return ticks * sg_secondsPerTick;
}

static void recordEngineError(NSString *context, NSError *error) {
    NSString *msg = error
        ? [NSString stringWithFormat:@"%@: %@ (%ld) %@", context, error.domain ?: @"?", (long)error.code, error.localizedDescription ?: @""]
        : context;
    os_unfair_lock_lock(&sg_diagErrLock);
    sg_diagLastError = msg;
    os_unfair_lock_unlock(&sg_diagErrLock);
}

static void clearEngineError(void) {
    os_unfair_lock_lock(&sg_diagErrLock);
    sg_diagLastError = nil;
    os_unfair_lock_unlock(&sg_diagErrLock);
}

static NSString *copyEngineError(void) {
    os_unfair_lock_lock(&sg_diagErrLock);
    NSString *copy = [sg_diagLastError copy];
    os_unfair_lock_unlock(&sg_diagErrLock);
    return copy;
}

#pragma mark - Apple Native Music Haptics (MAMusicHapticsManager) + ISRC Injection

static id<SGMAMusicHapticsManager> appleMusicHapticsManager(void) {
    static Class cls;
    static BOOL checked;
    if (!checked) {
        checked = YES;
        cls = NSClassFromString(@"MAMusicHapticsManager");
    }
    if (!cls || ![cls respondsToSelector:@selector(sharedManager)]) return nil;
    return [cls sharedManager];
}

static NSString *normalizeISRCString(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || !raw.length) return nil;
    NSMutableString *out = [NSMutableString stringWithCapacity:12];
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ([alnum characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    NSString *upper = [out uppercaseString];
    return (upper.length == 12) ? upper : nil;
}

static NSString *trackIDFromState(SPTPlayerState *state) {
    NSString *uri = SGURIString(state.track.URI);
    if (!uri.length) return nil;
    if ([uri hasPrefix:@"spotify:track:"]) return [uri substringFromIndex:@"spotify:track:".length];
    return nil;
}

static NSString *isrcFromSpotifyTrack(SPTPlayerTrack *track) {
    if (!track || ![track respondsToSelector:@selector(metadata)]) return nil;
    NSDictionary *meta = [track.metadata isKindOfClass:NSDictionary.class] ? track.metadata : nil;
    if (!meta) return nil;
    return normalizeISRCString(meta[@"isrc"]) ?: normalizeISRCString(meta[@"external_id_isrc"]);
}

static void refreshAppleYieldState(void) {
    BOOL sysActive = atomic_load_explicit(&sg_appleSystemActive, memory_order_acquire);
    BOOL driving = atomic_load_explicit(&sg_appleTrackDriving, memory_order_acquire);
    BOOL avail = atomic_load_explicit(&sg_appleTrackAvailable, memory_order_acquire);
    BOOL yielding = sysActive && (driving || avail);
    atomic_store_explicit(&sg_appleYielding, yielding, memory_order_release);
    updateListening();
}

static void checkAppleAvailabilityForISRC(NSString *isrc) {
    id<SGMAMusicHapticsManager> mgr = appleMusicHapticsManager();
    if (!mgr) return;
    BOOL sysActive = [mgr respondsToSelector:@selector(isActive)] && mgr.isActive;
    atomic_store_explicit(&sg_appleSystemActive, sysActive, memory_order_release);
    if (!isrc.length || ![mgr respondsToSelector:@selector(checkHapticTrackAvailabilityForMediaMatchingCode:completionHandler:)]) {
        atomic_store_explicit(&sg_appleTrackAvailable, false, memory_order_release);
        refreshAppleYieldState();
        return;
    }
    NSString *wantedISRC = [isrc copy];
    [mgr checkHapticTrackAvailabilityForMediaMatchingCode:wantedISRC completionHandler:^(BOOL available) {
        os_unfair_lock_lock(&sg_isrcLock);
        BOOL stillCurrent = [sg_currentISRC isEqualToString:wantedISRC];
        os_unfair_lock_unlock(&sg_isrcLock);
        if (!stillCurrent) return;
        atomic_store_explicit(&sg_appleTrackAvailable, available, memory_order_release);
        refreshAppleYieldState();
    }];
}

static NSString *nowPlayingISRCKey(void) {
    if (@available(iOS 18.0, *)) {
        return MPNowPlayingInfoPropertyInternationalStandardRecordingCode;
    }
    return nil;
}

static void injectCurrentISRCIntoNowPlayingOnMain(NSString *isrc) {
    NSString *key = nowPlayingISRCKey();
    if (!isrc.length || !key.length) return;
    NSString *cleanISRC = [isrc copy];
    dispatch_block_t apply = ^{
        MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
        NSDictionary *existing = center.nowPlayingInfo;
        if (!existing.count) {
            os_unfair_lock_lock(&sg_isrcLock);
            existing = sg_lastSpotifyNowPlayingInfo;
            os_unfair_lock_unlock(&sg_isrcLock);
        }
        if (!existing.count) return;
        NSString *already = existing[key];
        if ([already isKindOfClass:NSString.class] && [already caseInsensitiveCompare:cleanISRC] == NSOrderedSame) {
            os_unfair_lock_lock(&sg_isrcLock);
            sg_lastInjectedNowPlayingISRC = cleanISRC;
            os_unfair_lock_unlock(&sg_isrcLock);
            return;
        }
        NSMutableDictionary *updated = [existing mutableCopy];
        updated[key] = cleanISRC;
        sg_injectingNowPlaying = YES;
        center.nowPlayingInfo = updated;
        sg_injectingNowPlaying = NO;
        atomic_fetch_add_explicit(&sg_diagISRCInjectedCount, 1, memory_order_relaxed);
        os_unfair_lock_lock(&sg_isrcLock);
        sg_lastInjectedNowPlayingISRC = cleanISRC;
        sg_lastSpotifyNowPlayingInfo = [updated copy];
        os_unfair_lock_unlock(&sg_isrcLock);
    };
    if (NSThread.isMainThread) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

static void applyResolvedISRC(NSString *trackID, NSString *trackURI, NSString *rawISRC, NSString *source) {
    NSString *clean = normalizeISRCString(rawISRC);
    if (!trackID.length || !clean.length) return;

    BOOL updatedCurrent = NO;
    os_unfair_lock_lock(&sg_isrcLock);
    if (!sg_isrcMemCache) sg_isrcMemCache = [NSMutableDictionary dictionary];
    if (sg_isrcMemCache.count > 500) [sg_isrcMemCache removeAllObjects];
    sg_isrcMemCache[trackID] = clean;
    if (trackURI.length) sg_isrcMemCache[trackURI] = clean;
    BOOL matchesActive = [sg_currentTrackID isEqualToString:trackID] ||
                         (trackURI.length && [sg_currentTrackURI isEqualToString:trackURI]);
    if (matchesActive) {
        if (![sg_currentISRC isEqualToString:clean]) {
            sg_currentISRC = clean;
            sg_currentISRCSource = source;
            updatedCurrent = YES;
        } else if (![sg_lastInjectedNowPlayingISRC isEqualToString:clean]) {
            updatedCurrent = YES;
        }
    }
    os_unfair_lock_unlock(&sg_isrcLock);

    // Persist in disk cache off-main so repeat plays resolve instantaneously with zero network traffic.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        SGCacheWriteData(@"isrc-v1", trackID, [clean dataUsingEncoding:NSUTF8StringEncoding]);
    });

    if (updatedCurrent) {
        injectCurrentISRCIntoNowPlayingOnMain(clean);
        checkAppleAvailabilityForISRC(clean);
    }
}

static void resolveISRCOffMainIfNeeded(NSString *trackID, NSString *trackURI, NSString *title, NSString *artist) {
    if (!trackID.length) return;
    // Only fetch ISRCs on iOS 18+ where MPNowPlayingInfoPropertyInternationalStandardRecordingCode exists.
    if (!nowPlayingISRCKey().length) return;

    // Check in-memory cache first (by trackURI or trackID).
    os_unfair_lock_lock(&sg_isrcLock);
    NSString *memHit = (trackURI.length ? sg_isrcMemCache[trackURI] : nil) ?: sg_isrcMemCache[trackID];
    BOOL inFlight = [sg_isrcInFlight containsObject:trackID];
    if (!memHit && !inFlight) {
        if (!sg_isrcInFlight) sg_isrcInFlight = [NSMutableSet set];
        [sg_isrcInFlight addObject:trackID];
    }
    os_unfair_lock_unlock(&sg_isrcLock);

    if (memHit.length) {
        applyResolvedISRC(trackID, trackURI, memHit, @"Cache");
        return;
    }
    if (inFlight) return;

    NSString *lyricsKnown = SGLyricsISRCForTrack(trackID);
    if (lyricsKnown.length) {
        os_unfair_lock_lock(&sg_isrcLock);
        [sg_isrcInFlight removeObject:trackID];
        os_unfair_lock_unlock(&sg_isrcLock);
        applyResolvedISRC(trackID, trackURI, lyricsKnown, @"LyricsCache");
        return;
    }

    // Off-main disk cache + lightweight resolver chain (LastWave -> Deezer -> LRC.RED).
    // Note: Do NOT gate on sg_appleSystemActive, because MAMusicHapticsManager.isActive may report NO
    // until a Now Playing item with a valid ISRC is published or observer setup finishes.
    NSString *tidCopy = [trackID copy];
    NSString *uriCopy = [trackURI copy];
    NSString *titleCopy = [title copy];
    NSString *artistCopy = [artist copy];

    void (^finishISRC)(NSString *, NSString *) = ^(NSString *found, NSString *src) {
        os_unfair_lock_lock(&sg_isrcLock);
        [sg_isrcInFlight removeObject:tidCopy];
        os_unfair_lock_unlock(&sg_isrcLock);
        if (found.length) applyResolvedISRC(tidCopy, uriCopy, found, src);
    };

    void (^tryLrcRed)(void) = ^{
        if (!titleCopy.length || !artistCopy.length) { finishISRC(nil, nil); return; }
        NSURLComponents *sComps = [NSURLComponents componentsWithString:@"https://lrc.red/search.json"];
        NSString *lead = [artistCopy componentsSeparatedByString:@","].firstObject ?: artistCopy;
        sComps.queryItems = @[[NSURLQueryItem queryItemWithName:@"q" value:[NSString stringWithFormat:@"%@ %@", titleCopy, lead]]];
        if (!sComps.URL) { finishISRC(nil, nil); return; }
        NSMutableURLRequest *sReq = [NSMutableURLRequest requestWithURL:sComps.URL
                                                            cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                        timeoutInterval:6.0];
        [sReq setValue:@"Prism/" @SG_VERSION @" (https://github.com/BongooHi/prism)" forHTTPHeaderField:@"User-Agent"];
        [[NSURLSession.sharedSession dataTaskWithRequest:sReq completionHandler:^(NSData *sData, NSURLResponse *sResp, NSError *sErr) {
            NSString *searchISRC = nil;
            if (!sErr && sData.length && [sResp isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)sResp).statusCode < 400) {
                id root = [NSJSONSerialization JSONObjectWithData:sData options:0 error:nil];
                NSArray *hits = [root isKindOfClass:NSDictionary.class] ? root[@"hits"] : nil;
                if ([hits isKindOfClass:NSArray.class] && hits.count) {
                    NSDictionary *first = [hits.firstObject isKindOfClass:NSDictionary.class] ? hits.firstObject : nil;
                    searchISRC = normalizeISRCString(first[@"isrc"]);
                }
            }
            finishISRC(searchISRC, @"LRC.RED");
        }] resume];
    };

    void (^tryDeezer)(void) = ^{
        if (!titleCopy.length || !artistCopy.length) { tryLrcRed(); return; }
        NSString *lead = [[artistCopy componentsSeparatedByString:@","].firstObject stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: artistCopy;
        NSURLComponents *dComps = [NSURLComponents componentsWithString:@"https://api.deezer.com/search/track"];
        dComps.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"q" value:[NSString stringWithFormat:@"artist:\"%@\" track:\"%@\"", lead, titleCopy]],
            [NSURLQueryItem queryItemWithName:@"limit" value:@"3"],
        ];
        if (!dComps.URL) { tryLrcRed(); return; }
        NSMutableURLRequest *dReq = [NSMutableURLRequest requestWithURL:dComps.URL
                                                            cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                        timeoutInterval:6.0];
        [dReq setValue:@"Prism/" @SG_VERSION @" (https://github.com/BongooHi/prism)" forHTTPHeaderField:@"User-Agent"];
        [[NSURLSession.sharedSession dataTaskWithRequest:dReq completionHandler:^(NSData *dData, NSURLResponse *dResp, NSError *dErr) {
            NSNumber *dzTrackID = nil;
            if (!dErr && dData.length && [dResp isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)dResp).statusCode < 400) {
                id root = [NSJSONSerialization JSONObjectWithData:dData options:0 error:nil];
                NSArray *items = [root isKindOfClass:NSDictionary.class] ? root[@"data"] : nil;
                if ([items isKindOfClass:NSArray.class] && items.count) {
                    NSDictionary *first = [items.firstObject isKindOfClass:NSDictionary.class] ? items.firstObject : nil;
                    if ([first[@"id"] isKindOfClass:NSNumber.class]) dzTrackID = first[@"id"];
                }
            }
            if (!dzTrackID) { tryLrcRed(); return; }
            NSURL *tURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.deezer.com/track/%@", dzTrackID]];
            if (!tURL) { tryLrcRed(); return; }
            NSMutableURLRequest *tReq = [NSMutableURLRequest requestWithURL:tURL
                                                                cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                            timeoutInterval:6.0];
            [tReq setValue:@"Prism/" @SG_VERSION @" (https://github.com/BongooHi/prism)" forHTTPHeaderField:@"User-Agent"];
            [[NSURLSession.sharedSession dataTaskWithRequest:tReq completionHandler:^(NSData *tData, NSURLResponse *tResp, NSError *tErr) {
                NSString *dzISRC = nil;
                if (!tErr && tData.length && [tResp isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)tResp).statusCode < 400) {
                    id root = [NSJSONSerialization JSONObjectWithData:tData options:0 error:nil];
                    if ([root isKindOfClass:NSDictionary.class]) dzISRC = normalizeISRCString(root[@"isrc"]);
                }
                if (dzISRC.length) finishISRC(dzISRC, @"Deezer");
                else tryLrcRed();
            }] resume];
        }] resume];
    };

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *disk = SGCacheReadData(@"isrc-v1", tidCopy, kISRCCacheTTL);
        if (disk.length) {
            NSString *diskISRC = [[NSString alloc] initWithData:disk encoding:NSUTF8StringEncoding];
            if (normalizeISRCString(diskISRC).length) {
                finishISRC(diskISRC, @"DiskCache");
                return;
            }
        }

        NSURLComponents *comps = [NSURLComponents componentsWithString:@"https://clashgram.org/v1/lyrics"];
        comps.queryItems = @[[NSURLQueryItem queryItemWithName:@"spotify_id" value:tidCopy]];
        if (!comps.URL) { tryDeezer(); return; }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:comps.URL
                                                           cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                       timeoutInterval:5.0];
        [req setValue:@"Prism/" @SG_VERSION @" (https://github.com/BongooHi/prism)" forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];

        [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSString *foundISRC = nil;
            if (!err && data.length && [resp isKindOfClass:NSHTTPURLResponse.class] && ((NSHTTPURLResponse *)resp).statusCode < 400) {
                id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([root isKindOfClass:NSDictionary.class]) {
                    foundISRC = normalizeISRCString(root[@"isrc"]);
                }
            }
            if (foundISRC.length) finishISRC(foundISRC, @"LastWave");
            else tryDeezer();
        }] resume];
    });
}

static void handleTrackOrPauseChange(SPTPlayerState *state) {
    BOOL paused = state ? state.isPaused : NO;
    atomic_store_explicit(&sg_paused, paused, memory_order_release);

    NSString *trackURI = SGURIString(state.track.URI);
    NSString *trackID = trackIDFromState(state);
    NSString *metaISRC = isrcFromSpotifyTrack(state.track);
    NSString *lyricsISRC = trackID.length ? SGLyricsISRCForTrack(trackID) : nil;

    BOOL trackChanged = NO;
    NSString *activeISRC = nil;
    os_unfair_lock_lock(&sg_isrcLock);
    if (trackID.length && ![sg_currentTrackID isEqualToString:trackID]) {
        sg_currentTrackID = [trackID copy];
        sg_currentTrackURI = [trackURI copy];
        sg_currentISRC = nil;
        sg_currentISRCSource = nil;
        sg_lastInjectedNowPlayingISRC = nil;
        trackChanged = YES;
    } else if (trackURI.length && !sg_currentTrackURI.length) {
        sg_currentTrackURI = [trackURI copy];
    }
    if (!sg_currentISRC.length) {
        if (metaISRC.length) {
            sg_currentISRC = metaISRC;
            sg_currentISRCSource = @"Spotify";
        } else if (lyricsISRC.length) {
            sg_currentISRC = lyricsISRC;
            sg_currentISRCSource = @"LyricsCache";
        } else if (trackURI.length && sg_isrcMemCache[trackURI].length) {
            sg_currentISRC = sg_isrcMemCache[trackURI];
            sg_currentISRCSource = @"Cache";
        } else if (trackID.length && sg_isrcMemCache[trackID].length) {
            sg_currentISRC = sg_isrcMemCache[trackID];
            sg_currentISRCSource = @"Cache";
        }
    }
    activeISRC = sg_currentISRC;
    os_unfair_lock_unlock(&sg_isrcLock);

    if (trackChanged) {
        atomic_store_explicit(&sg_appleTrackAvailable, false, memory_order_release);
        atomic_store_explicit(&sg_appleTrackDriving, false, memory_order_release);
    }
    if (activeISRC.length) {
        injectCurrentISRCIntoNowPlayingOnMain(activeISRC);
        checkAppleAvailabilityForISRC(activeISRC);
    } else if (trackID.length) {
        resolveISRCOffMainIfNeeded(trackID, trackURI, state.track.trackTitle, state.track.artistName);
        refreshAppleYieldState();
    } else {
        refreshAppleYieldState();
    }
}

@interface SGMusicHapticsPlayerBridge : NSObject <SGPlayerStateObserver>
@end

@implementation SGMusicHapticsPlayerBridge
- (void)playerStateDidChange:(SPTPlayerState *)state {
    handleTrackOrPauseChange(state);
}
@end

static SGMusicHapticsPlayerBridge *sg_playerBridge;

%hook MPNowPlayingInfoCenter
- (void)setNowPlayingInfo:(NSDictionary<NSString *, id> *)nowPlayingInfo {
    NSString *key = nowPlayingISRCKey();
    if (sg_injectingNowPlaying || !nowPlayingInfo.count || !key.length) {
        %orig;
        return;
    }

    NSString *existing = normalizeISRCString(nowPlayingInfo[key]);
    if (existing.length) {
        os_unfair_lock_lock(&sg_isrcLock);
        NSString *tid = sg_currentTrackID;
        NSString *uri = sg_currentTrackURI;
        sg_lastInjectedNowPlayingISRC = existing;
        sg_lastSpotifyNowPlayingInfo = [nowPlayingInfo copy];
        os_unfair_lock_unlock(&sg_isrcLock);
        if (tid.length) applyResolvedISRC(tid, uri, existing, @"NowPlaying");
        %orig;
        return;
    }

    NSString *isrc = nil;
    os_unfair_lock_lock(&sg_isrcLock);
    isrc = sg_currentISRC;
    sg_lastSpotifyNowPlayingInfo = [nowPlayingInfo copy];
    os_unfair_lock_unlock(&sg_isrcLock);

    if (!isrc.length) {
        SPTPlayerState *st = SGPlayerState();
        isrc = isrcFromSpotifyTrack(st.track);
        NSString *tid = trackIDFromState(st);
        NSString *uri = SGURIString(st.track.URI);
        if (!isrc.length && tid.length) isrc = SGLyricsISRCForTrack(tid);
        if (!isrc.length && (uri.length || tid.length)) {
            os_unfair_lock_lock(&sg_isrcLock);
            isrc = (uri.length ? sg_isrcMemCache[uri] : nil) ?: (tid.length ? sg_isrcMemCache[tid] : nil);
            os_unfair_lock_unlock(&sg_isrcLock);
        }
        if (isrc.length && tid.length) {
            applyResolvedISRC(tid, uri, isrc, @"NowPlayingSync");
        } else if (tid.length) {
            resolveISRCOffMainIfNeeded(tid, uri, st.track.trackTitle, st.track.artistName);
        }
    }
    if (isrc.length) {
        NSMutableDictionary *augmented = [nowPlayingInfo mutableCopy];
        augmented[key] = isrc;
        atomic_fetch_add_explicit(&sg_diagISRCInjectedCount, 1, memory_order_relaxed);
        os_unfair_lock_lock(&sg_isrcLock);
        sg_lastInjectedNowPlayingISRC = isrc;
        sg_lastSpotifyNowPlayingInfo = [augmented copy];
        os_unfair_lock_unlock(&sg_isrcLock);
        %orig(augmented);
        return;
    }
    %orig;
}
%end

static void setupAppleMusicHapticsObserver(void) {
    id<SGMAMusicHapticsManager> mgr = appleMusicHapticsManager();
    if (!mgr) return;
    BOOL sysActive = [mgr respondsToSelector:@selector(isActive)] && mgr.isActive;
    atomic_store_explicit(&sg_appleSystemActive, sysActive, memory_order_release);

    if ([mgr respondsToSelector:@selector(addStatusObserver:)]) {
        sg_maObserverToken = [mgr addStatusObserver:^(NSString *code, BOOL musicHapticsActive) {
            NSString *normCode = normalizeISRCString(code);
            os_unfair_lock_lock(&sg_isrcLock);
            BOOL matchesCurrent = !normCode.length || !sg_currentISRC.length || [sg_currentISRC isEqualToString:normCode];
            os_unfair_lock_unlock(&sg_isrcLock);
            if (matchesCurrent) {
                atomic_store_explicit(&sg_appleTrackDriving, musicHapticsActive, memory_order_release);
                if (musicHapticsActive) atomic_store_explicit(&sg_appleTrackAvailable, true, memory_order_release);
                refreshAppleYieldState();
            }
        }];
    }

    [NSNotificationCenter.defaultCenter addObserverForName:kMAMusicHapticsStatusDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        id<SGMAMusicHapticsManager> m = appleMusicHapticsManager();
        BOOL active = m && [m respondsToSelector:@selector(isActive)] && m.isActive;
        atomic_store_explicit(&sg_appleSystemActive, active, memory_order_release);
        if (!active) {
            atomic_store_explicit(&sg_appleTrackDriving, false, memory_order_release);
        } else {
            SPTPlayerState *st = SGPlayerState();
            if (st) handleTrackOrPauseChange(st);
        }
        refreshAppleYieldState();
    }];
}

#pragma mark - seqlock-tracked output audio units

typedef struct {
    atomic_uint seq;   // even = consistent, odd = writer active
    AudioUnit unit;
    AudioStreamBasicDescription outASBD;
    AudioStreamBasicDescription inASBD;
    BOOL hasOutFormat;
    BOOL hasInFormat;
    BOOL notifyAttached;
    uint64_t lastUsed;
} SGUnitSlot;

static os_unfair_lock sg_unitLock = OS_UNFAIR_LOCK_INIT;
static SGUnitSlot sg_units[kMaxTrackedUnits];
static uint64_t sg_unitCounter;

static void updateUnitCountLocked(void) {
    uint32_t count = 0;
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit) count++;
    }
    atomic_store_explicit(&sg_diagUnitCount, count, memory_order_relaxed);
}

static BOOL isOutputAudioUnit(AudioUnit unit) {
    if (!unit) return NO;
    AudioComponentDescription desc = {0};
    if (AudioComponentGetDescription(AudioComponentInstanceGetComponent(unit), &desc) != noErr) return NO;
    return desc.componentType == kAudioUnitType_Output;
}

static BOOL isReadablePCM(const AudioStreamBasicDescription *asbd) {
    if (!asbd) return NO;
    if (asbd->mFormatID != kAudioFormatLinearPCM || asbd->mSampleRate < 8000.0 || asbd->mSampleRate > 192000.0) return NO;
    if (asbd->mChannelsPerFrame < 1) return NO;
    UInt32 bits = asbd->mBitsPerChannel;
    if (bits != 16 && bits != 32) return NO;
    return (asbd->mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger)) != 0;
}

static BOOL queryScopeFormat(AudioUnit unit, AudioUnitScope scope, AudioStreamBasicDescription *outASBD) {
    if (!unit || !outASBD) return NO;
    AudioStreamBasicDescription fmt = {0};
    UInt32 size = sizeof(fmt);
    OSStatus st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0, &fmt, &size);
    if (st == noErr && isReadablePCM(&fmt)) {
        *outASBD = fmt;
        return YES;
    }
    return NO;
}

static BOOL readSlotSnapshot(size_t idx, AudioStreamBasicDescription *outASBD, BOOL *hasOut,
                             AudioStreamBasicDescription *inASBD, BOOL *hasIn) {
    if (idx >= kMaxTrackedUnits) return NO;
    SGUnitSlot *slot = &sg_units[idx];
    for (int attempt = 0; attempt < 2; attempt++) {
        uint32_t s1 = atomic_load_explicit(&slot->seq, memory_order_acquire);
        if (s1 & 1u) return NO;
        AudioStreamBasicDescription o = slot->outASBD;
        AudioStreamBasicDescription i = slot->inASBD;
        BOOL ho = slot->hasOutFormat;
        BOOL hi = slot->hasInFormat;
        atomic_thread_fence(memory_order_acquire);
        uint32_t s2 = atomic_load_explicit(&slot->seq, memory_order_relaxed);
        if (s1 == s2) {
            if (outASBD) *outASBD = o;
            if (hasOut) *hasOut = ho;
            if (inASBD) *inASBD = i;
            if (hasIn) *hasIn = hi;
            return YES;
        }
    }
    return NO;
}

static BOOL readUnitSnapshot(AudioUnit unit, AudioStreamBasicDescription *outASBD, BOOL *hasOut,
                             AudioStreamBasicDescription *inASBD, BOOL *hasIn) {
    if (!unit) return NO;
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        SGUnitSlot *slot = &sg_units[i];
        uint32_t s1 = atomic_load_explicit(&slot->seq, memory_order_acquire);
        if (s1 & 1u) continue;
        if (slot->unit != unit) continue;
        return readSlotSnapshot(i, outASBD, hasOut, inASBD, hasIn);
    }
    return NO;
}

#pragma mark - real-time PCM extraction & 5-band DSP (render thread)

static SGMusicAnalyzer sg_analyzer;

static BOOL extractMonoPCM(const AudioBufferList *abl, UInt32 startFrame, UInt32 count,
                           const AudioStreamBasicDescription *asbd, float *outMono) {
    if (!abl || abl->mNumberBuffers == 0 || count == 0 || !asbd || !outMono) return NO;
    BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL isSignedInt = (asbd->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
    BOOL nonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 bits = asbd->mBitsPerChannel ? asbd->mBitsPerChannel : (isFloat ? 32 : 16);

    if (isFloat && bits == 32) {
        if (nonInterleaved || abl->mNumberBuffers > 1) {
            const AudioBuffer *b0 = &abl->mBuffers[0];
            if (!b0->mData || b0->mDataByteSize < (startFrame + count) * sizeof(float)) return NO;
            const float *c0 = (const float *)b0->mData + startFrame;
            if (abl->mNumberBuffers >= 2) {
                const AudioBuffer *b1 = &abl->mBuffers[1];
                if (b1->mData && b1->mDataByteSize >= (startFrame + count) * sizeof(float)) {
                    const float *c1 = (const float *)b1->mData + startFrame;
                    vDSP_vadd(c0, 1, c1, 1, outMono, 1, count);
                    float half = 0.5f;
                    vDSP_vsmul(outMono, 1, &half, outMono, 1, count);
                    return YES;
                }
            }
            memcpy(outMono, c0, count * sizeof(float));
            return YES;
        }
        const AudioBuffer *b = &abl->mBuffers[0];
        UInt32 ch = asbd->mChannelsPerFrame > 0 ? asbd->mChannelsPerFrame : (b->mNumberChannels > 0 ? b->mNumberChannels : 1);
        if (!b->mData || b->mDataByteSize < (startFrame + count) * ch * sizeof(float)) return NO;
        const float *src = (const float *)b->mData + (startFrame * ch);
        if (ch == 1) {
            memcpy(outMono, src, count * sizeof(float));
        } else {
            float invCh = 1.0f / (float)ch;
            for (UInt32 i = 0; i < count; i++) {
                float sum = 0.0f;
                UInt32 base = i * ch;
                for (UInt32 c = 0; c < ch; c++) sum += src[base + c];
                outMono[i] = sum * invCh;
            }
        }
        return YES;
    }

    if (isSignedInt && bits == 16) {
        const float scale16 = 1.0f / 32768.0f;
        if (nonInterleaved || abl->mNumberBuffers > 1) {
            const AudioBuffer *b0 = &abl->mBuffers[0];
            if (!b0->mData || b0->mDataByteSize < (startFrame + count) * sizeof(int16_t)) return NO;
            const int16_t *c0 = (const int16_t *)b0->mData + startFrame;
            if (abl->mNumberBuffers >= 2 && abl->mBuffers[1].mData &&
                abl->mBuffers[1].mDataByteSize >= (startFrame + count) * sizeof(int16_t)) {
                const int16_t *c1 = (const int16_t *)abl->mBuffers[1].mData + startFrame;
                for (UInt32 i = 0; i < count; i++) outMono[i] = ((float)c0[i] + (float)c1[i]) * (0.5f * scale16);
            } else {
                for (UInt32 i = 0; i < count; i++) outMono[i] = (float)c0[i] * scale16;
            }
            return YES;
        }
        const AudioBuffer *b = &abl->mBuffers[0];
        UInt32 ch = asbd->mChannelsPerFrame > 0 ? asbd->mChannelsPerFrame : (b->mNumberChannels > 0 ? b->mNumberChannels : 1);
        if (!b->mData || b->mDataByteSize < (startFrame + count) * ch * sizeof(int16_t)) return NO;
        const int16_t *src = (const int16_t *)b->mData + (startFrame * ch);
        float scale = scale16 / (float)ch;
        for (UInt32 i = 0; i < count; i++) {
            float sum = 0.0f;
            UInt32 base = i * ch;
            for (UInt32 c = 0; c < ch; c++) sum += (float)src[base + c];
            outMono[i] = sum * scale;
        }
        return YES;
    }

    if (isSignedInt && bits == 32) {
        UInt32 fracBits = (asbd->mFormatFlags & kLinearPCMFormatFlagsSampleFractionMask) >> kLinearPCMFormatFlagsSampleFractionShift;
        float scale32 = (fracBits > 0 && fracBits < 31) ? (1.0f / (float)(1u << fracBits)) : (1.0f / 2147483648.0f);
        if (nonInterleaved || abl->mNumberBuffers > 1) {
            const AudioBuffer *b0 = &abl->mBuffers[0];
            if (!b0->mData || b0->mDataByteSize < (startFrame + count) * sizeof(int32_t)) return NO;
            const int32_t *c0 = (const int32_t *)b0->mData + startFrame;
            if (abl->mNumberBuffers >= 2 && abl->mBuffers[1].mData &&
                abl->mBuffers[1].mDataByteSize >= (startFrame + count) * sizeof(int32_t)) {
                const int32_t *c1 = (const int32_t *)abl->mBuffers[1].mData + startFrame;
                for (UInt32 i = 0; i < count; i++) outMono[i] = ((float)c0[i] + (float)c1[i]) * (0.5f * scale32);
            } else {
                for (UInt32 i = 0; i < count; i++) outMono[i] = (float)c0[i] * scale32;
            }
            return YES;
        }
        const AudioBuffer *b = &abl->mBuffers[0];
        UInt32 ch = asbd->mChannelsPerFrame > 0 ? asbd->mChannelsPerFrame : (b->mNumberChannels > 0 ? b->mNumberChannels : 1);
        if (!b->mData || b->mDataByteSize < (startFrame + count) * ch * sizeof(int32_t)) return NO;
        const int32_t *src = (const int32_t *)b->mData + (startFrame * ch);
        float scale = scale32 / (float)ch;
        for (UInt32 i = 0; i < count; i++) {
            float sum = 0.0f;
            UInt32 base = i * ch;
            for (UInt32 c = 0; c < ch; c++) sum += (float)src[base + c];
            outMono[i] = sum * scale;
        }
        return YES;
    }

    return NO;
}

static AudioStreamBasicDescription inferFormatFromBuffer(const AudioBufferList *abl, UInt32 frames, double fallbackRate) {
    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = (fallbackRate >= 8000.0 && fallbackRate <= 192000.0) ? fallbackRate : 48000.0;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFramesPerPacket = 1;
    if (abl->mNumberBuffers > 1) {
        UInt32 bpf = frames > 0 ? abl->mBuffers[0].mDataByteSize / frames : 4;
        fmt.mChannelsPerFrame = abl->mNumberBuffers;
        if (bpf == 2) {
            fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
            fmt.mBitsPerChannel = 16;
            fmt.mBytesPerFrame = fmt.mBytesPerPacket = 2;
        } else {
            fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
            fmt.mBitsPerChannel = 32;
            fmt.mBytesPerFrame = fmt.mBytesPerPacket = 4;
        }
    } else {
        UInt32 ch = abl->mBuffers[0].mNumberChannels > 0 ? abl->mBuffers[0].mNumberChannels : 1;
        UInt32 bpf = frames > 0 ? abl->mBuffers[0].mDataByteSize / frames : (4 * ch);
        UInt32 bps = ch > 0 ? bpf / ch : 4;
        fmt.mChannelsPerFrame = ch;
        if (bps == 2) {
            fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
            fmt.mBitsPerChannel = 16;
            fmt.mBytesPerFrame = fmt.mBytesPerPacket = 2 * ch;
        } else {
            fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
            fmt.mBitsPerChannel = 32;
            fmt.mBytesPerFrame = fmt.mBytesPerPacket = 4 * ch;
        }
    }
    return fmt;
}

static void pushBandFrame(const SGMusicBandFrame *frame, void *context) {
    (void)context;
    unsigned head = atomic_load_explicit(&sg_head, memory_order_relaxed);
    unsigned tail = atomic_load_explicit(&sg_tail, memory_order_acquire);
    if (head - tail >= kRingSize) {
        atomic_fetch_add_explicit(&sg_diagRingDropped, 1, memory_order_relaxed);
        return;
    }
    sg_ring[head & (kRingSize - 1)] = *frame;
    atomic_store_explicit(&sg_head, head + 1, memory_order_release);
    atomic_fetch_add_explicit(&sg_diagRingPushed, 1, memory_order_relaxed);

    if (atomic_load_explicit(&sg_diagVisible, memory_order_relaxed)) {
        storeFloat(&sg_diagBassBits, frame->bass);
        storeFloat(&sg_diagKicksBits, frame->kickTransient);
        storeFloat(&sg_diagDrumsBits, fmaxf(frame->drumBody, frame->drumTransient));
        storeFloat(&sg_diagMelodyBits, frame->melody);
        storeFloat(&sg_diagVocalsBits, frame->vocals);
    }
}

static void recordUsedFormat(const AudioStreamBasicDescription *asbd, const char *sourceTag) {
    if (asbd) {
        storeDouble(&sg_diagSampleRateBits, asbd->mSampleRate);
        atomic_store_explicit(&sg_diagChannels, asbd->mChannelsPerFrame, memory_order_relaxed);
        atomic_store_explicit(&sg_diagFormatBits, asbd->mBitsPerChannel, memory_order_relaxed);
        atomic_store_explicit(&sg_diagFormatFlags, asbd->mFormatFlags, memory_order_relaxed);
    }
    if (sourceTag) {
        atomic_store_explicit(&sg_diagHookTag, sourceTag, memory_order_relaxed);
    }
}

static void observePCMInternal(AudioUnit unit,
                               size_t knownSlotIndex,
                               const AudioUnitRenderActionFlags *flags,
                               const AudioTimeStamp *timestamp,
                               UInt32 frames,
                               const AudioBufferList *data,
                               const AudioStreamBasicDescription *suppliedFormat,
                               const char *sourceTag) {
    if (!data || !data->mNumberBuffers || frames == 0) return;

    BOOL diagOpen = atomic_load_explicit(&sg_diagVisible, memory_order_relaxed);
    if (diagOpen) {
        atomic_fetch_add_explicit(&sg_diagRawCallbacks, 1, memory_order_relaxed);
        if (sourceTag && !atomic_load_explicit(&sg_diagHookTag, memory_order_relaxed)) {
            atomic_store_explicit(&sg_diagHookTag, sourceTag, memory_order_relaxed);
        }
    }

    // Zero vDSP work when disabled, paused, backgrounded, throttled, or yielded to Apple native haptics.
    if (!atomic_load_explicit(&sg_listening, memory_order_acquire)) return;
    if (flags && (*flags & kAudioUnitRenderAction_OutputIsSilence) != 0) return;

    uint32_t bandMask = atomic_load_explicit(&sg_bandMask, memory_order_relaxed);
    if (bandMask == 0) return;

    // Deduplicate across shared taps so every rendered audio slice is analyzed at most once.
    uint64_t hostTime = (timestamp && (timestamp->mFlags & kAudioTimeStampHostTimeValid)) ? timestamp->mHostTime : mach_absolute_time();
    if (timestamp && (timestamp->mFlags & kAudioTimeStampHostTimeValid)) {
        uint64_t prevTime = atomic_load_explicit(&sg_lastObservedHostTime, memory_order_relaxed);
        UInt32 prevFrames = atomic_load_explicit(&sg_lastObservedFrames, memory_order_relaxed);
        if (prevTime == hostTime && prevFrames == frames) return;
    }

    if (atomic_flag_test_and_set_explicit(&sg_dspBusy, memory_order_acquire)) return;

    if (timestamp && (timestamp->mFlags & kAudioTimeStampHostTimeValid)) {
        uint64_t prevTime = atomic_load_explicit(&sg_lastObservedHostTime, memory_order_relaxed);
        UInt32 prevFrames = atomic_load_explicit(&sg_lastObservedFrames, memory_order_relaxed);
        if (prevTime == hostTime && prevFrames == frames) {
            atomic_flag_clear_explicit(&sg_dspBusy, memory_order_release);
            return;
        }
        atomic_store_explicit(&sg_lastObservedHostTime, hostTime, memory_order_relaxed);
        atomic_store_explicit(&sg_lastObservedFrames, frames, memory_order_relaxed);
    }

    AudioStreamBasicDescription outASBD = {0}, inASBD = {0};
    BOOL hasOut = NO, hasIn = NO;
    if (knownSlotIndex < kMaxTrackedUnits) {
        readSlotSnapshot(knownSlotIndex, &outASBD, &hasOut, &inASBD, &hasIn);
    } else if (unit) {
        readUnitSnapshot(unit, &outASBD, &hasOut, &inASBD, &hasIn);
    }

    double fallbackRate = loadDouble(&sg_fallbackRateBits);
    if (fallbackRate < 8000.0 || fallbackRate > 192000.0) fallbackRate = 48000.0;

    UInt32 cappedFrames = frames < kMonoStackFrames ? frames : kMonoStackFrames;
    float mono[kMonoStackFrames];
    AudioStreamBasicDescription usedFormat = {0};
    BOOL extracted = NO;

    if (suppliedFormat && isReadablePCM(suppliedFormat) && extractMonoPCM(data, 0, cappedFrames, suppliedFormat, mono)) {
        usedFormat = *suppliedFormat;
        extracted = YES;
    } else if (hasOut && extractMonoPCM(data, 0, cappedFrames, &outASBD, mono)) {
        usedFormat = outASBD;
        extracted = YES;
    } else if (hasIn && extractMonoPCM(data, 0, cappedFrames, &inASBD, mono)) {
        usedFormat = inASBD;
        extracted = YES;
    } else {
        double guessRate = (suppliedFormat && suppliedFormat->mSampleRate >= 8000.0) ? suppliedFormat->mSampleRate
            : (hasOut ? outASBD.mSampleRate : (hasIn ? inASBD.mSampleRate : fallbackRate));
        AudioStreamBasicDescription inferred = inferFormatFromBuffer(data, frames, guessRate);
        if (extractMonoPCM(data, 0, cappedFrames, &inferred, mono)) {
            usedFormat = inferred;
            extracted = YES;
        }
    }

    if (!extracted) {
        atomic_fetch_add_explicit(&sg_diagSkippedFmt, 1, memory_order_relaxed);
        atomic_flag_clear_explicit(&sg_dspBusy, memory_order_release);
        return;
    }

    recordUsedFormat(&usedFormat, sourceTag);
    atomic_fetch_add_explicit(&sg_diagFramesIn, cappedFrames, memory_order_relaxed);
    atomic_fetch_add_explicit(&sg_diagBuffersIn, 1, memory_order_relaxed);
    SGTelemetryHapticsNoteAudioBuffer();

    if (diagOpen) {
        float sumSq = 0.0f;
        vDSP_svesq(mono, 1, &sumSq, cappedFrames);
        float rms = sqrtf(sumSq / (float)cappedFrames);
        storeFloat(&sg_diagInputRMSBits, rms);
    }

    static double analyzedRate = 0.0;
    static unsigned analyzedGen = 0;
    unsigned gen = atomic_load_explicit(&sg_generation, memory_order_acquire);
    double cutoffHz = loadDouble(&sg_cutoffHzBits);
    if (cutoffHz < 40.0 || cutoffHz > 400.0) cutoffHz = 120.0;

    if (fabs(usedFormat.mSampleRate - analyzedRate) >= 1.0 || gen != analyzedGen) {
        SGMusicAnalyzerReset(&sg_analyzer, usedFormat.mSampleRate, cutoffHz, 1.0 / sg_secondsPerTick);
        analyzedRate = usedFormat.mSampleRate;
        analyzedGen = gen;
    } else {
        SGMusicAnalyzerSetBassCutoff(&sg_analyzer, cutoffHz);
    }

    unsigned headBefore = atomic_load_explicit(&sg_head, memory_order_relaxed);
    SGMusicAnalyzerProcess(&sg_analyzer, mono, cappedFrames, hostTime, bandMask, pushBandFrame, NULL);
    unsigned headAfter = atomic_load_explicit(&sg_head, memory_order_relaxed);

    atomic_flag_clear_explicit(&sg_dspBusy, memory_order_release);

    if (headAfter != headBefore && sg_wake) {
        dispatch_semaphore_signal(sg_wake);
    }
}

void SGMusicHapticsObserveAudio(AudioUnit unit,
                                const AudioUnitRenderActionFlags *flags,
                                const AudioTimeStamp *timestamp,
                                UInt32 frames,
                                const AudioBufferList *data,
                                const AudioStreamBasicDescription *format,
                                const char *sourceTag) {
    observePCMInternal(unit, kMaxTrackedUnits, flags, timestamp, frames, data, format, sourceTag);
}

static OSStatus rendered(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp,
                         UInt32 bus, UInt32 frames, AudioBufferList *data) {
    if (!flags || (*flags & kAudioUnitRenderAction_PostRender) == 0 || bus != 0 || !data || !data->mNumberBuffers || frames == 0) {
        return noErr;
    }
    size_t slotIndex = (size_t)(uintptr_t)refCon;
    observePCMInternal(NULL, slotIndex, flags, timestamp, frames, data, NULL, "MusicHaptics.RemoteIO");
    return noErr;
}

#pragma mark - output unit tracking & AudioToolbox rebindings

static OSStatus (*sg_startOutput)(AudioUnit unit);
static OSStatus (*sg_setProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
static OSStatus (*sg_disposeUnit)(AudioComponentInstance);

static void formatChanged(void *refCon, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element);

static size_t findOrAllocSlotLocked(AudioUnit unit, AudioUnit *evictedUnit, size_t *evictedSlot) {
    if (evictedUnit) *evictedUnit = NULL;
    if (evictedSlot) *evictedSlot = 0;
    size_t freeIdx = kMaxTrackedUnits, oldestIdx = 0;
    uint64_t oldestUse = UINT64_MAX;
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit == unit) {
            sg_units[i].lastUsed = ++sg_unitCounter;
            return i;
        }
        if (sg_units[i].unit == NULL && freeIdx == kMaxTrackedUnits) freeIdx = i;
        if (sg_units[i].lastUsed < oldestUse) {
            oldestUse = sg_units[i].lastUsed;
            oldestIdx = i;
        }
    }
    size_t target = freeIdx < kMaxTrackedUnits ? freeIdx : oldestIdx;
    SGUnitSlot *slot = &sg_units[target];
    if (slot->unit && slot->notifyAttached) {
        if (evictedUnit) *evictedUnit = slot->unit;
        if (evictedSlot) *evictedSlot = target;
    }
    uint32_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
    atomic_store_explicit(&slot->seq, s + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    slot->unit = unit;
    memset(&slot->outASBD, 0, sizeof(slot->outASBD));
    memset(&slot->inASBD, 0, sizeof(slot->inASBD));
    slot->hasOutFormat = NO;
    slot->hasInFormat = NO;
    slot->notifyAttached = NO;
    slot->lastUsed = ++sg_unitCounter;
    atomic_store_explicit(&slot->seq, s + 2u, memory_order_release);
    updateUnitCountLocked();
    return target;
}

static void refreshUnitFormats(AudioUnit unit) {
    if (!unit) return;
    AudioStreamBasicDescription outFmt = {0}, inFmt = {0};
    BOOL hasOut = queryScopeFormat(unit, kAudioUnitScope_Output, &outFmt);
    BOOL hasIn = queryScopeFormat(unit, kAudioUnitScope_Input, &inFmt);
    if (!hasOut && !hasIn) return;

    os_unfair_lock_lock(&sg_unitLock);
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit == unit) {
            SGUnitSlot *slot = &sg_units[i];
            uint32_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
            atomic_store_explicit(&slot->seq, s + 1u, memory_order_relaxed);
            atomic_thread_fence(memory_order_release);
            if (hasOut) { slot->outASBD = outFmt; slot->hasOutFormat = YES; }
            if (hasIn) { slot->inASBD = inFmt; slot->hasInFormat = YES; }
            atomic_store_explicit(&slot->seq, s + 2u, memory_order_release);
            break;
        }
    }
    os_unfair_lock_unlock(&sg_unitLock);
}

static void refreshAllTrackedUnitFormats(void) {
    AudioUnit snapshot[kMaxTrackedUnits] = {0};
    size_t count = 0;
    os_unfair_lock_lock(&sg_unitLock);
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit) snapshot[count++] = sg_units[i].unit;
    }
    os_unfair_lock_unlock(&sg_unitLock);
    for (size_t i = 0; i < count; i++) refreshUnitFormats(snapshot[i]);
}

static void formatChanged(void *refCon, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element) {
    (void)refCon;
    if (property == kAudioUnitProperty_StreamFormat && element == 0 &&
        (scope == kAudioUnitScope_Output || scope == kAudioUnitScope_Input)) {
        refreshUnitFormats(unit);
    }
}

static void attachOutputUnit(AudioUnit unit, BOOL forceReattach) {
    if (!isOutputAudioUnit(unit)) return;

    AudioStreamBasicDescription outFmt = {0}, inFmt = {0};
    BOOL hasOut = queryScopeFormat(unit, kAudioUnitScope_Output, &outFmt);
    BOOL hasIn = queryScopeFormat(unit, kAudioUnitScope_Input, &inFmt);

    AudioUnit evicted = NULL;
    size_t evictedSlot = 0;
    BOOL needAttach = NO;

    os_unfair_lock_lock(&sg_unitLock);
    size_t slotIdx = findOrAllocSlotLocked(unit, &evicted, &evictedSlot);
    SGUnitSlot *slot = &sg_units[slotIdx];
    uint32_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
    atomic_store_explicit(&slot->seq, s + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    if (hasOut) { slot->outASBD = outFmt; slot->hasOutFormat = YES; }
    if (hasIn) { slot->inASBD = inFmt; slot->hasInFormat = YES; }
    needAttach = forceReattach || !slot->notifyAttached;
    if (needAttach) slot->notifyAttached = YES;
    atomic_store_explicit(&slot->seq, s + 2u, memory_order_release);
    os_unfair_lock_unlock(&sg_unitLock);

    if (evicted) {
        AudioUnitRemoveRenderNotify(evicted, rendered, (void *)(uintptr_t)evictedSlot);
        AudioUnitRemovePropertyListenerWithUserData(evicted, kAudioUnitProperty_StreamFormat, formatChanged, NULL);
    }

    if (needAttach) {
        AudioUnitRemoveRenderNotify(unit, rendered, (void *)(uintptr_t)slotIdx);
        AudioUnitRemovePropertyListenerWithUserData(unit, kAudioUnitProperty_StreamFormat, formatChanged, NULL);
        AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, formatChanged, NULL);
        OSStatus st = AudioUnitAddRenderNotify(unit, rendered, (void *)(uintptr_t)slotIdx);
        if (st != noErr) {
            SGLog(@"music haptics: render notify attach failed (%d)", (int)st);
            os_unfair_lock_lock(&sg_unitLock);
            if (sg_units[slotIdx].unit == unit) sg_units[slotIdx].notifyAttached = NO;
            os_unfair_lock_unlock(&sg_unitLock);
        }
    }
}

static void untrackUnit(AudioUnit unit) {
    if (!unit) return;
    BOOL removeNotify = NO;
    size_t idx = 0;
    os_unfair_lock_lock(&sg_unitLock);
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit == unit) {
            SGUnitSlot *slot = &sg_units[i];
            removeNotify = slot->notifyAttached;
            idx = i;
            uint32_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
            atomic_store_explicit(&slot->seq, s + 1u, memory_order_relaxed);
            atomic_thread_fence(memory_order_release);
            slot->unit = NULL;
            slot->hasOutFormat = NO;
            slot->hasInFormat = NO;
            slot->notifyAttached = NO;
            memset(&slot->outASBD, 0, sizeof(slot->outASBD));
            memset(&slot->inASBD, 0, sizeof(slot->inASBD));
            atomic_store_explicit(&slot->seq, s + 2u, memory_order_release);
            updateUnitCountLocked();
            break;
        }
    }
    os_unfair_lock_unlock(&sg_unitLock);
    if (removeNotify) {
        AudioUnitRemoveRenderNotify(unit, rendered, (void *)(uintptr_t)idx);
        AudioUnitRemovePropertyListenerWithUserData(unit, kAudioUnitProperty_StreamFormat, formatChanged, NULL);
    }
}

static OSStatus startOutput(AudioUnit unit) {
    if (unit) attachOutputUnit(unit, YES);
    return sg_startOutput(unit);
}

static OSStatus hookedSetProperty(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                                  AudioUnitElement element, const void *data, UInt32 size) {
    OSStatus status = sg_setProperty(unit, property, scope, element, data, size);
    if (status == noErr && unit && element == 0) {
        if (property == kAudioUnitProperty_StreamFormat && data && size >= sizeof(AudioStreamBasicDescription) &&
            (scope == kAudioUnitScope_Output || scope == kAudioUnitScope_Input) && isOutputAudioUnit(unit)) {
            refreshUnitFormats(unit);
        } else if ((property == kAudioUnitProperty_SetRenderCallback || property == kAudioUnitProperty_MakeConnection) &&
                   scope == kAudioUnitScope_Input && isOutputAudioUnit(unit)) {
            attachOutputUnit(unit, NO);
        }
    }
    return status;
}

static OSStatus hookedDisposeUnit(AudioComponentInstance instance) {
    if (instance) untrackUnit(instance);
    return sg_disposeUnit(instance);
}

#pragma mark - Recalibrated 5-band tactile mixer & CoreHaptics player thread

typedef struct {
    float intensity;
    float sharpness;
    float transientIntensity;
    float transientSharpness;
} SGMixedHaptic;

// Perceptual gain curve (~0.40x base output at 100%, soft-knee tanhf limiting for subtle musical
// texture at default settings, scaling smoothly up to heavy vibration near 200%).
static SGMixedHaptic mixBandsLive(const SGMusicBandFrame *b) {
    float master = clampFloat((float)loadDouble(&sg_masterBits), 0.0f, 2.0f);
    float effMaster = master > 0.0f ? (powf(master, 1.35f) * 0.42f) : 0.0f;

    float bassGain   = clampFloat((float)loadDouble(&sg_bassGainBits), 0.0f, 2.0f);
    float kicksGain  = clampFloat((float)loadDouble(&sg_kicksGainBits), 0.0f, 2.0f);
    float drumsGain  = clampFloat((float)loadDouble(&sg_drumsGainBits), 0.0f, 2.0f);
    float melodyGain = clampFloat((float)loadDouble(&sg_melodyGainBits), 0.0f, 2.0f);
    float vocalsGain = clampFloat((float)loadDouble(&sg_vocalsGainBits), 0.0f, 2.0f);

    // Subtle perceptual taper on per-element continuous gains.
    float cBass   = b->bass     * (bassGain   > 0.0f ? powf(bassGain,   1.15f) : 0.0f);
    float cVocal  = b->vocals   * (vocalsGain > 0.0f ? powf(vocalsGain, 1.15f) * 0.85f : 0.0f);
    float cMelody = b->melody   * (melodyGain > 0.0f ? powf(melodyGain, 1.15f) * 0.80f : 0.0f);
    float cDrum   = b->drumBody * (drumsGain  > 0.0f ? powf(drumsGain,  1.15f) * 0.85f : 0.0f);

    float maxBand = fmaxf(fmaxf(cBass, cVocal), fmaxf(cMelody, cDrum));
    float sumOthers = (cBass + cVocal + cMelody + cDrum) - maxBand;
    float blended = maxBand + sumOthers * 0.28f;

    // Soft-knee tanhf limiter: musical dynamic range without rattling the chassis.
    float intensity = (blended > 0.005f && effMaster > 0.0f)
        ? clampFloat(0.72f * tanhf(blended * effMaster * 1.15f), 0.0f, 0.82f)
        : 0.0f;

    // Keep continuous rumble sharpness LOW (0.05..0.32) so the Taptic Engine produces a warm,
    // silky continuous body rather than harsh buzzing/clicking. Sharpness rises gently with melody/vocals.
    float totalWeight = cBass + cVocal + cMelody + cDrum;
    float sharpness = 0.12f;
    if (totalWeight > 0.001f) {
        sharpness = (cBass * 0.06f + cVocal * 0.22f + cMelody * 0.30f + cDrum * 0.26f) / totalWeight;
    }
    sharpness = clampFloat(sharpness, 0.05f, 0.32f);

    // Crisp transient scaling without a harsh hard floor; micro-hits below 0.06 are skipped cleanly.
    float kickRaw = (kicksGain > 0.0f && b->kickTransient > 0.0f)
        ? powf(b->kickTransient, 1.15f) * powf(kicksGain, 1.15f) * effMaster * 1.35f
        : 0.0f;
    float kickInt = kickRaw >= 0.06f ? clampFloat(0.88f * tanhf(kickRaw), 0.06f, 0.88f) : 0.0f;

    float drumRaw = (drumsGain > 0.0f && b->drumTransient > 0.0f)
        ? powf(b->drumTransient, 1.15f) * powf(drumsGain, 1.15f) * effMaster * 1.10f
        : 0.0f;
    float drumInt = drumRaw >= 0.06f ? clampFloat(0.78f * tanhf(drumRaw), 0.06f, 0.78f) : 0.0f;

    float tInt = 0.0f;
    float tSharp = 0.56f;
    if (kickInt > 0.0f && drumInt > 0.0f) {
        tInt = fmaxf(kickInt, drumInt);
        tSharp = (kickInt * 0.50f + drumInt * 0.88f) / (kickInt + drumInt);
    } else if (kickInt > 0.0f) {
        tInt = kickInt;
        tSharp = 0.50f;
    } else if (drumInt > 0.0f) {
        tInt = drumInt;
        tSharp = 0.88f;
    }

    if (atomic_load_explicit(&sg_diagVisible, memory_order_relaxed)) {
        storeFloat(&sg_diagMixIntBits, intensity);
        storeFloat(&sg_diagMixSharpBits, sharpness);
    }
    return (SGMixedHaptic){intensity, sharpness, tInt, tSharp};
}

static CHHapticEngine *sg_engine;
static atomic_bool sg_engineRunning;
static BOOL sg_engineIsStandalone;
static atomic_bool sg_engineStopped;
static atomic_bool sg_engineResetNeeded;
static atomic_bool sg_resetBackoff;
static id<CHHapticAdvancedPatternPlayer> sg_continuousPlayer;
static BOOL sg_continuousPlaying;
static float sg_lastSentIntensity = -1.0f;
static float sg_lastSentSharpness = -1.0f;
static float sg_smoothIntensity = 0.0f;
static float sg_smoothSharpness = 0.12f;
static double sg_lastParamSentAt;
static double sg_lastTransientAt;
static double sg_retryAt;
static double sg_backoffSec = kInitialRetryBackoff;
static uint32_t sg_consecutiveFailures;
static id<CHHapticPatternPlayer> sg_transientPool[kTransientPoolSize];
static NSUInteger sg_transientSlot;

// Thread-safe foreground + running gate checked immediately before any CoreHaptics call so the
// worker thread never invokes CHHapticEngine / pattern players after iOS stops the engine on
// resign-active, backgrounding, lock, or audio session interruption.
static inline BOOL canUseHapticEngineNow(void) {
    return atomic_load_explicit(&sg_listening, memory_order_acquire)
        && atomic_load_explicit(&sg_active, memory_order_acquire)
        && !SGAppIsBackgrounded()
        && !atomic_load_explicit(&sg_interrupted, memory_order_acquire)
        && atomic_load_explicit(&sg_engineRunning, memory_order_acquire)
        && !atomic_load_explicit(&sg_engineStopped, memory_order_acquire)
        && !atomic_load_explicit(&sg_engineResetNeeded, memory_order_acquire);
}

static void clearTransientPool(void) {
    for (NSUInteger i = 0; i < kTransientPoolSize; i++) sg_transientPool[i] = nil;
    sg_transientSlot = 0;
}

static void scheduleBackoff(double now, NSString *context, NSError *error) {
    sg_consecutiveFailures++;
    double delay = sg_backoffSec;
    sg_retryAt = now + delay;
    sg_backoffSec = fmin(kMaxRetryBackoff, sg_backoffSec * 2.0);
    atomic_store_explicit(&sg_diagRetryCount, sg_consecutiveFailures, memory_order_relaxed);
    atomic_store_explicit(&sg_diagEngineState, SGEngineStateBackoff, memory_order_relaxed);
    recordEngineError(context, error);
    if (sg_consecutiveFailures <= 3) {
        SGLog(@"music haptics: %@ (backoff %.1fs): %@", context, delay, error);
    }
}

static void markEngineStoppedAfterException(NSString *context, NSException *ex) {
    atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
    atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
    sg_continuousPlaying = NO;
    sg_continuousPlayer = nil;
    clearTransientPool();
    NSError *wrapped = [NSError errorWithDomain:@"SGMusicHapticsException"
                                           code:-1
                                       userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@: %@", ex.name ?: @"NSException", ex.reason ?: @""]}];
    scheduleBackoff(hostSeconds(mach_absolute_time()), context, wrapped);
}

static void resetBackoffState(void) {
    sg_retryAt = 0.0;
    sg_backoffSec = kInitialRetryBackoff;
    sg_consecutiveFailures = 0;
    atomic_store_explicit(&sg_diagRetryCount, 0, memory_order_relaxed);
}

static void stopEngine(BOOL tearDownEngine) {
    BOOL wasRunning = atomic_exchange_explicit(&sg_engineRunning, false, memory_order_acq_rel);
    BOOL sysStopped = atomic_load_explicit(&sg_engineStopped, memory_order_acquire)
                   || atomic_load_explicit(&sg_engineResetNeeded, memory_order_acquire);
    BOOL safeToCallEngine = wasRunning && !sysStopped && atomic_load_explicit(&sg_active, memory_order_acquire) && !SGAppIsBackgrounded();

    if (sg_continuousPlayer && sg_continuousPlaying && safeToCallEngine) {
        @try {
            [sg_continuousPlayer stopAtTime:CHHapticTimeImmediate error:nil];
        } @catch (NSException *ex) {
            recordEngineError(@"stopEngine.stopAtTime", [NSError errorWithDomain:@"SGMusicHapticsException" code:-1 userInfo:@{NSLocalizedDescriptionKey: ex.reason ?: @"exception"}]);
        }
    }
    sg_continuousPlaying = NO;
    sg_lastSentIntensity = -1.0f;
    sg_lastSentSharpness = -1.0f;
    sg_smoothIntensity = 0.0f;
    sg_smoothSharpness = 0.12f;
    sg_lastTransientAt = 0.0;
    clearTransientPool();
    if (sg_engine && wasRunning && !sysStopped) {
        @try {
            [sg_engine stopWithCompletionHandler:^(__unused NSError *error) {}];
        } @catch (NSException *ex) {
            recordEngineError(@"stopEngine.stop", [NSError errorWithDomain:@"SGMusicHapticsException" code:-1 userInfo:@{NSLocalizedDescriptionKey: ex.reason ?: @"exception"}]);
        }
    }
    if (tearDownEngine || sysStopped) {
        sg_continuousPlayer = nil;
        if (tearDownEngine) {
            sg_engine = nil;
            sg_engineIsStandalone = NO;
            atomic_store_explicit(&sg_diagStandaloneMode, false, memory_order_relaxed);
        }
    }
    if (atomic_load_explicit(&sg_diagEngineState, memory_order_relaxed) != SGEngineStateUnsupported) {
        SGEngineState idleState = atomic_load_explicit(&sg_appleYielding, memory_order_acquire)
            ? SGEngineStateYieldedApple : SGEngineStateIdle;
        atomic_store_explicit(&sg_diagEngineState, idleState, memory_order_relaxed);
    }
}

static CHHapticEngine *createConfiguredEngine(BOOL preferStandalone, NSError **outError) {
    NSError *error = nil;
    CHHapticEngine *engine = nil;
    BOOL usedStandalone = preferStandalone;
    @try {
        if (!preferStandalone) {
            engine = [[CHHapticEngine alloc] initWithAudioSession:AVAudioSession.sharedInstance error:&error];
            if (!engine) {
                error = nil;
                engine = [[CHHapticEngine alloc] initAndReturnError:&error];
                usedStandalone = YES;
            }
        } else {
            engine = [[CHHapticEngine alloc] initAndReturnError:&error];
            usedStandalone = YES;
        }
    } @catch (NSException *ex) {
        error = [NSError errorWithDomain:@"SGMusicHapticsException" code:-1 userInfo:@{NSLocalizedDescriptionKey: ex.reason ?: @"init exception"}];
        engine = nil;
    }
    if (!engine || error) {
        if (outError) *outError = error;
        return nil;
    }
    engine.playsHapticsOnly = YES;
    engine.autoShutdownEnabled = NO;
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
        atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
        atomic_store_explicit(&sg_diagEngineState, SGEngineStateStopped, memory_order_relaxed);
        recordEngineError([NSString stringWithFormat:@"stoppedHandler(reason=%ld)", (long)reason], nil);
        SGLog(@"music haptics: engine stopped (reason %ld)", (long)reason);
    };
    engine.resetHandler = ^{
        atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
        atomic_store_explicit(&sg_engineResetNeeded, true, memory_order_release);
        atomic_store_explicit(&sg_diagEngineState, SGEngineStateResetting, memory_order_relaxed);
        recordEngineError(@"resetHandler fired", nil);
        SGLog(@"music haptics: engine reset");
    };
    sg_engineIsStandalone = usedStandalone;
    atomic_store_explicit(&sg_diagStandaloneMode, usedStandalone, memory_order_relaxed);
    return engine;
}

static BOOL ensureEngineAndContinuousPlayer(void) {
    if (!atomic_load_explicit(&sg_active, memory_order_acquire) || SGAppIsBackgrounded() ||
        atomic_load_explicit(&sg_interrupted, memory_order_acquire)) {
        return NO;
    }
    static BOOL supported, checked;
    if (!checked) {
        checked = YES;
        supported = (NSClassFromString(@"CHHapticEngine") != Nil) &&
                    CHHapticEngine.capabilitiesForHardware.supportsHaptics;
        if (!supported) {
            atomic_store_explicit(&sg_diagEngineState, SGEngineStateUnsupported, memory_order_relaxed);
            recordEngineError(@"hardware does not support CoreHaptics", nil);
        }
    }
    if (!supported) return NO;

    if (atomic_exchange_explicit(&sg_resetBackoff, false, memory_order_acq_rel)) {
        resetBackoffState();
    }

    if (atomic_exchange_explicit(&sg_engineResetNeeded, false, memory_order_acq_rel)) {
        stopEngine(YES);
    } else if (atomic_exchange_explicit(&sg_engineStopped, false, memory_order_acq_rel)) {
        atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
        sg_continuousPlaying = NO;
        sg_continuousPlayer = nil;
        sg_lastSentIntensity = -1.0f;
        clearTransientPool();
    }

    double now = hostSeconds(mach_absolute_time());
    if (!atomic_load_explicit(&sg_engineRunning, memory_order_acquire) && now < sg_retryAt) return NO;

    @try {
        NSError *error = nil;
        if (!sg_engine) {
            BOOL preferStandalone = (sg_consecutiveFailures > 0);
            sg_engine = createConfiguredEngine(preferStandalone, &error);
            if (!sg_engine) {
                scheduleBackoff(now, @"engine init", error);
                return NO;
            }
        }

        if (!atomic_load_explicit(&sg_engineRunning, memory_order_acquire)) {
            if (!atomic_load_explicit(&sg_active, memory_order_acquire) || SGAppIsBackgrounded()) return NO;
            error = nil;
            if (![sg_engine startAndReturnError:&error]) {
                if (!sg_engineIsStandalone) {
                    sg_engine = nil;
                    sg_continuousPlayer = nil;
                    NSError *fallbackErr = nil;
                    CHHapticEngine *standalone = createConfiguredEngine(YES, &fallbackErr);
                    if (standalone && [standalone startAndReturnError:&fallbackErr]) {
                        sg_engine = standalone;
                        atomic_store_explicit(&sg_engineRunning, true, memory_order_release);
                        resetBackoffState();
                        clearEngineError();
                    } else {
                        scheduleBackoff(now, @"engine start (shared+standalone)", fallbackErr ?: error);
                        return NO;
                    }
                } else {
                    scheduleBackoff(now, @"engine start", error);
                    return NO;
                }
            } else {
                atomic_store_explicit(&sg_engineRunning, true, memory_order_release);
                resetBackoffState();
                clearEngineError();
            }
        }

        if (!canUseHapticEngineNow()) return NO;

        if (!sg_continuousPlayer) {
            // Base continuous event starts warm (low sharpness 0.12) and loops seamlessly over its full
            // 28s duration (loopEnd = 0 avoids premature loop-point clicks/seams).
            CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
            CHHapticEventParameter *pSharp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.12f];
            CHHapticEvent *hum = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                               parameters:@[pInt, pSharp]
                                                             relativeTime:0.0
                                                                 duration:kContinuousDuration];
            error = nil;
            CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[hum] parameters:@[] error:&error];
            if (!pattern || error) {
                scheduleBackoff(now, @"continuous pattern", error);
                return NO;
            }
            error = nil;
            id<CHHapticAdvancedPatternPlayer> player = [sg_engine createAdvancedPlayerWithPattern:pattern error:&error];
            if (!player || error) {
                scheduleBackoff(now, @"createAdvancedPlayer", error);
                return NO;
            }
            player.loopEnabled = YES;
            player.loopEnd = 0.0;
            sg_continuousPlayer = player;
            sg_continuousPlaying = NO;
        }

        if (!sg_continuousPlaying) {
            if (!canUseHapticEngineNow()) return NO;
            error = nil;
            if (![sg_continuousPlayer startAtTime:CHHapticTimeImmediate error:&error]) {
                sg_continuousPlaying = NO;
                atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
                scheduleBackoff(now, @"continuous start", error);
                return NO;
            }
            sg_continuousPlaying = YES;
            sg_lastSentIntensity = -1.0f;
            sg_lastSentSharpness = -1.0f;
        }
    } @catch (NSException *ex) {
        markEngineStoppedAfterException(@"ensureEngine", ex);
        return NO;
    }

    if (!canUseHapticEngineNow()) return NO;
    atomic_store_explicit(&sg_diagEngineState, SGEngineStateRunning, memory_order_relaxed);
    SGTelemetryHapticsSetMode(SGTelemetryHapticsCustom5Band);
    return YES;
}

static NSTimeInterval scheduledTimeFor(uint64_t hostTime) {
    if (!sg_engine || !canUseHapticEngineNow()) return CHHapticTimeImmediate;
    double now = hostSeconds(mach_absolute_time());
    double latency = loadDouble(&sg_latencyBits);
    double heard = hostSeconds(hostTime) + latency - kHapticLead;
    double lead = heard - now;
    if (lead <= 0.002) return CHHapticTimeImmediate;
    if (lead > kMaxScheduleLead) lead = kMaxScheduleLead;
    @try {
        return sg_engine.currentTime + lead;
    } @catch (NSException *ex) {
        markEngineStoppedAfterException(@"currentTime", ex);
        return CHHapticTimeImmediate;
    }
}

static void sendContinuous(float intensity, float sharpness, NSTimeInterval atTime) {
    if (!sg_continuousPlayer || !sg_continuousPlaying || !canUseHapticEngineNow()) return;
    intensity = clampFloat(intensity, 0.0f, 1.0f);
    sharpness = clampFloat(sharpness, 0.0f, 1.0f);

    double now = hostSeconds(mach_absolute_time());
    double sinceLast = now - sg_lastParamSentAt;
    BOOL turningOff = (intensity == 0.0f && sg_lastSentIntensity > 0.0f);

    // Throttle to ~24 Hz max unless muting to 0, and skip tiny deltas below epsilon.
    if (!turningOff && sinceLast < kMinParamSendInterval) return;
    BOOL refreshDue = sinceLast >= kParamRefreshInterval;
    if (!turningOff && !refreshDue &&
        fabsf(intensity - sg_lastSentIntensity) < kIntensityEpsilon &&
        fabsf(sharpness - sg_lastSentSharpness) < kSharpnessEpsilon) {
        return;
    }

    @try {
        if (!canUseHapticEngineNow()) return;
        CHHapticDynamicParameter *pInt = [[CHHapticDynamicParameter alloc]
            initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:intensity relativeTime:0.0];
        CHHapticDynamicParameter *pSharp = [[CHHapticDynamicParameter alloc]
            initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl value:sharpness relativeTime:0.0];
        NSError *error = nil;
        if ([sg_continuousPlayer sendParameters:@[pInt, pSharp] atTime:atTime error:&error]) {
            sg_lastSentIntensity = intensity;
            sg_lastSentSharpness = sharpness;
            sg_lastParamSentAt = now;
            atomic_fetch_add_explicit(&sg_diagParamSends, 1, memory_order_relaxed);
            SGTelemetryHapticsNoteParamSend();
        } else {
            sg_continuousPlaying = NO;
            atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
            scheduleBackoff(now, @"sendParameters", error);
        }
    } @catch (NSException *ex) {
        markEngineStoppedAfterException(@"sendParameters", ex);
    }
}

static void playTransient(float intensity, float sharpness, NSTimeInterval atTime) {
    if (!sg_engine || !canUseHapticEngineNow()) return;
    double now = hostSeconds(mach_absolute_time());
    if (sg_lastTransientAt > 0.0 && (now - sg_lastTransientAt) < kMinWorkerTransientGap) return;
    intensity = clampFloat(intensity, 0.06f, 0.90f);
    sharpness = clampFloat(sharpness, 0.12f, 0.85f);

    @try {
        if (!canUseHapticEngineNow()) return;
        CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDHapticIntensity value:intensity];
        CHHapticEventParameter *pSharp = [[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
        CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
                                                          parameters:@[pInt, pSharp]
                                                        relativeTime:0.0];
        NSError *error = nil;
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&error];
        if (!pattern || error) return;
        if (!canUseHapticEngineNow()) return;
        id<CHHapticPatternPlayer> player = [sg_engine createPlayerWithPattern:pattern error:&error];
        if (!player || error) return;
        if (!canUseHapticEngineNow()) return;
        if ([player startAtTime:atTime error:&error]) {
            sg_lastTransientAt = now;
            sg_transientPool[sg_transientSlot] = player;
            sg_transientSlot = (sg_transientSlot + 1) % kTransientPoolSize;
        } else if (error) {
            recordEngineError(@"playTransient", error);
            if (error.code == CHHapticErrorCodeEngineNotRunning || error.code == CHHapticErrorCodeServerInterrupted) {
                atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
                atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
            }
        }
    } @catch (NSException *ex) {
        markEngineStoppedAfterException(@"playTransient", ex);
    }
}

static void *playerLoop(void *unused) {
    (void)unused;
    pthread_setname_np("spotifyglass.music-haptics");
    double lastAudioAt = 0.0;
    BOOL idle = YES;

    for (;;) {
        // Block forever with 0% CPU whenever idle, paused, off, yielded to Apple, or getting 0 frames.
        dispatch_time_t wait = idle
            ? DISPATCH_TIME_FOREVER
            : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC));
        dispatch_semaphore_wait(sg_wake, wait);
        atomic_fetch_add_explicit(&sg_diagWorkerTicks, 1, memory_order_relaxed);

        @autoreleasepool {
            double now = hostSeconds(mach_absolute_time());
            if (!atomic_load_explicit(&sg_listening, memory_order_acquire) ||
                !atomic_load_explicit(&sg_active, memory_order_acquire) ||
                SGAppIsBackgrounded()) {
                unsigned h = atomic_load_explicit(&sg_head, memory_order_acquire);
                atomic_store_explicit(&sg_tail, h, memory_order_release);
                stopEngine(NO);
                idle = YES;
                continue;
            }

            unsigned head = atomic_load_explicit(&sg_head, memory_order_acquire);
            unsigned tail = atomic_load_explicit(&sg_tail, memory_order_relaxed);

            if (tail != head) {
                SGMusicBandFrame merged = {0};
                for (; tail != head; tail++) {
                    SGMusicBandFrame f = sg_ring[tail & (kRingSize - 1)];
                    merged.hostTime = f.hostTime;
                    merged.bass = f.bass;
                    merged.vocals = f.vocals;
                    merged.melody = f.melody;
                    merged.drumBody = f.drumBody;
                    if (f.kickTransient > merged.kickTransient) merged.kickTransient = f.kickTransient;
                    if (f.drumTransient > merged.drumTransient) merged.drumTransient = f.drumTransient;
                }
                atomic_store_explicit(&sg_tail, head, memory_order_release);

                SGMixedHaptic mixed = mixBandsLive(&merged);
                lastAudioAt = now;

                // Asymmetric exponential envelope smoothing on continuous intensity & sharpness so
                // stepped 24 Hz updates glide smoothly with zero clicking or chatter.
                float targetInt = mixed.intensity;
                float intAlpha = (targetInt > sg_smoothIntensity) ? 0.50f : 0.18f;
                sg_smoothIntensity += intAlpha * (targetInt - sg_smoothIntensity);
                if (sg_smoothIntensity < 0.008f && targetInt <= 0.008f) sg_smoothIntensity = 0.0f;

                sg_smoothSharpness += 0.22f * (mixed.sharpness - sg_smoothSharpness);
                sg_smoothSharpness = clampFloat(sg_smoothSharpness, 0.05f, 0.32f);

                if (!atomic_load_explicit(&sg_engineRunning, memory_order_acquire) && now < sg_retryAt && !atomic_load_explicit(&sg_resetBackoff, memory_order_relaxed)) {
                    idle = YES;
                    continue;
                }

                if (sg_smoothIntensity <= 0.008f && mixed.transientIntensity <= 0.0f) {
                    // Keep the single continuous player alive at 0.0 intensity during short quiet dips
                    // so we never click/restart mid-track.
                    if (sg_continuousPlaying && sg_lastSentIntensity > 0.0f && canUseHapticEngineNow()) {
                        sendContinuous(0.0f, sg_smoothSharpness, CHHapticTimeImmediate);
                    }
                    idle = !atomic_load_explicit(&sg_engineRunning, memory_order_acquire);
                } else if (ensureEngineAndContinuousPlayer()) {
                    idle = NO;
                    NSTimeInterval at = scheduledTimeFor(merged.hostTime);
                    sendContinuous(sg_smoothIntensity, sg_smoothSharpness, CHHapticTimeImmediate);
                    if (mixed.transientIntensity > 0.0f) {
                        playTransient(mixed.transientIntensity, mixed.transientSharpness, at);
                    }
                } else {
                    idle = YES;
                }
                continue;
            }

            if (lastAudioAt <= 0.0) {
                idle = YES;
                continue;
            }
            double elapsed = now - lastAudioAt;
            if (elapsed >= kSilenceRampAfter && sg_continuousPlaying && sg_lastSentIntensity > 0.0f && canUseHapticEngineNow()) {
                // Smoothly decay intensity to 0.0 without hard-resetting biquads mid-song.
                sg_smoothIntensity *= 0.45f;
                if (sg_smoothIntensity < 0.015f) sg_smoothIntensity = 0.0f;
                sendContinuous(sg_smoothIntensity, sg_smoothSharpness, CHHapticTimeImmediate);
            }
            if (elapsed >= kEngineStopAfter) {
                stopEngine(NO);
                idle = YES;
            }
        }
    }
    return NULL;
}

#pragma mark - lifecycle, settings calibration & diagnostics API

static void migrateDefaultStrengthsIfUntouched(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud boolForKey:kGainCalibratedV2Key]) return;
    // Lower old hot defaults (100/100/100/80/80/80) ONLY when untouched or matching v1 defaults.
    NSDictionary<NSString *, NSArray<NSNumber *> *> *pairs = @{
        SGKeyMusicStrength:       @[@100, @(SGMusicMasterDefault)],
        SGKeyMusicBassStrength:   @[@100, @(SGMusicBassDefault)],
        SGKeyMusicKicksStrength:  @[@100, @(SGMusicKicksDefault)],
        SGKeyMusicDrumsStrength:  @[@80,  @(SGMusicDrumsDefault)],
        SGKeyMusicMelodyStrength: @[@80,  @(SGMusicMelodyDefault)],
        SGKeyMusicVocalsStrength: @[@80,  @(SGMusicVocalsDefault)],
    };
    for (NSString *key in pairs) {
        id stored = [ud objectForKey:key];
        NSInteger oldDef = pairs[key][0].integerValue;
        NSInteger newDef = pairs[key][1].integerValue;
        if (!stored || ([stored isKindOfClass:NSNumber.class] && [(NSNumber *)stored integerValue] == oldDef)) {
            [ud setInteger:newDef forKey:key];
        }
    }
    [ud setBool:YES forKey:kGainCalibratedV2Key];
}

static void readAudioSessionInfo(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    storeDouble(&sg_latencyBits, session.outputLatency);
    double sr = session.sampleRate;
    if (sr >= 8000.0 && sr <= 192000.0) {
        storeDouble(&sg_fallbackRateBits, sr);
    }
}

static void readSettings(void) {
    double master = SGHapticsStrength(SGKeyMusicStrength);
    double bass   = SGFlag(SGKeyMusicBassEnabled, YES)   ? SGMusicElementStrength(SGKeyMusicBassStrength, SGMusicBassDefault) : 0.0;
    double kicks  = SGFlag(SGKeyMusicKicksEnabled, YES)  ? SGMusicElementStrength(SGKeyMusicKicksStrength, SGMusicKicksDefault) : 0.0;
    double drums  = SGFlag(SGKeyMusicDrumsEnabled, YES)  ? SGMusicElementStrength(SGKeyMusicDrumsStrength, SGMusicDrumsDefault) : 0.0;
    double melody = SGFlag(SGKeyMusicMelodyEnabled, YES) ? SGMusicElementStrength(SGKeyMusicMelodyStrength, SGMusicMelodyDefault) : 0.0;
    double vocals = SGFlag(SGKeyMusicVocalsEnabled, YES) ? SGMusicElementStrength(SGKeyMusicVocalsStrength, SGMusicVocalsDefault) : 0.0;

    storeDouble(&sg_masterBits, master);
    storeDouble(&sg_bassGainBits, bass);
    storeDouble(&sg_kicksGainBits, kicks);
    storeDouble(&sg_drumsGainBits, drums);
    storeDouble(&sg_melodyGainBits, melody);
    storeDouble(&sg_vocalsGainBits, vocals);
    storeDouble(&sg_cutoffHzBits, SGMusicBassCutoffHz());

    uint32_t mask = 0;
    if (bass > 0.0)   mask |= SGMusicBandBass;
    if (kicks > 0.0)  mask |= SGMusicBandKicks;
    if (drums > 0.0)  mask |= SGMusicBandDrums;
    if (melody > 0.0) mask |= SGMusicBandMelody;
    if (vocals > 0.0) mask |= SGMusicBandVocals;
    atomic_store_explicit(&sg_bandMask, mask, memory_order_release);
}

static void ensureWorkerThreadStarted(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pthread_attr_t attributes;
        pthread_attr_init(&attributes);
        pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INITIATED, 0);
        pthread_t thread;
        if (pthread_create(&thread, &attributes, playerLoop, NULL) == 0) pthread_detach(thread);
        pthread_attr_destroy(&attributes);
    });
}

static void updateListening(void) {
    BOOL yielding = atomic_load_explicit(&sg_appleYielding, memory_order_acquire);
    BOOL listening = atomic_load_explicit(&sg_enabled, memory_order_acquire)
                  && atomic_load_explicit(&sg_active, memory_order_acquire)
                  && !atomic_load_explicit(&sg_paused, memory_order_acquire)
                  && !atomic_load_explicit(&sg_interrupted, memory_order_acquire)
                  && !yielding
                  && !SGAppIsBackgrounded()
                  && !SGPowerIsThrottled();

    BOOL prev = atomic_exchange_explicit(&sg_listening, listening, memory_order_acq_rel);
    if (listening) {
        ensureWorkerThreadStarted();
        if (!prev) {
            atomic_store_explicit(&sg_resetBackoff, true, memory_order_release);
            atomic_fetch_add_explicit(&sg_generation, 1, memory_order_release);
            readAudioSessionInfo();
            refreshAllTrackedUnitFormats();
        }
    } else if (yielding && atomic_load_explicit(&sg_diagEngineState, memory_order_relaxed) != SGEngineStateUnsupported) {
        atomic_store_explicit(&sg_diagEngineState, SGEngineStateYieldedApple, memory_order_relaxed);
        SGTelemetryHapticsSetMode(SGTelemetryHapticsAppleNative);
    } else if (!atomic_load_explicit(&sg_enabled, memory_order_acquire)) {
        SGTelemetryHapticsSetMode(SGTelemetryHapticsOff);
    } else {
        SGTelemetryHapticsSetMode(SGTelemetryHapticsIdle);
    }
    if (prev != listening && sg_wake) dispatch_semaphore_signal(sg_wake);
}

void SGSetMusicHapticsEnabled(BOOL on) {
    if (!sg_wake) return;
    atomic_store_explicit(&sg_enabled, on, memory_order_release);
    if (on) {
        readSettings();
        atomic_store_explicit(&sg_resetBackoff, true, memory_order_release);
        if (NSThread.isMainThread) {
            BOOL activeNow = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
            atomic_store_explicit(&sg_active, activeNow, memory_order_release);
        }
    }
    updateListening();
}

void SGMusicHapticsSettingsChanged(void) {
    if (!sg_wake) return;
    readSettings();
    dispatch_semaphore_signal(sg_wake);
}

void SGMusicHapticsSetDiagnosticsVisible(BOOL visible) {
    atomic_store_explicit(&sg_diagVisible, visible, memory_order_release);
}

static NSString *engineStateName(SGEngineState st) {
    switch (st) {
        case SGEngineStateIdle: return @"Idle";
        case SGEngineStateRunning: return @"Running";
        case SGEngineStateStopped: return @"Stopped";
        case SGEngineStateResetting: return @"Resetting";
        case SGEngineStateBackoff: return @"Backoff";
        case SGEngineStateUnsupported: return @"Unsupported";
        case SGEngineStateYieldedApple: return @"Yielded (Apple Native)";
    }
    return @"Unknown";
}

static NSString *appStateName(UIApplicationState st) {
    switch (st) {
        case UIApplicationStateActive: return @"Active";
        case UIApplicationStateInactive: return @"Inactive";
        case UIApplicationStateBackground: return @"Background";
    }
    return @"Unknown";
}

static NSString *currentAudioRouteSummary(void) {
    AVAudioSessionRouteDescription *route = AVAudioSession.sharedInstance.currentRoute;
    if (!route.outputs.count) return @"none";
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:route.outputs.count];
    for (AVAudioSessionPortDescription *out in route.outputs) {
        [parts addObject:[NSString stringWithFormat:@"%@ (%@)", out.portName ?: @"?", out.portType ?: @"?"]];
    }
    return [parts componentsJoinedByString:@", "];
}

static NSString *formatDescriptionSummary(void) {
    double sr = loadDouble(&sg_diagSampleRateBits);
    UInt32 ch = atomic_load_explicit(&sg_diagChannels, memory_order_relaxed);
    UInt32 bits = atomic_load_explicit(&sg_diagFormatBits, memory_order_relaxed);
    UInt32 flags = atomic_load_explicit(&sg_diagFormatFlags, memory_order_relaxed);
    if (sr <= 0.0 || ch == 0) return @"not seen yet";
    BOOL isFloat = (flags & kAudioFormatFlagIsFloat) != 0;
    BOOL split = (flags & kAudioFormatFlagIsNonInterleaved) != 0;
    return [NSString stringWithFormat:@"%.0f Hz, %uch, %u-bit %@ %@",
            sr, (unsigned)ch, (unsigned)bits, isFloat ? @"float" : @"int", split ? @"non-interleaved" : @"interleaved"];
}

NSString *SGMusicHapticsDiagnosticsText(void) {
    BOOL enabled = atomic_load_explicit(&sg_enabled, memory_order_acquire);
    BOOL active = atomic_load_explicit(&sg_active, memory_order_acquire);
    BOOL paused = atomic_load_explicit(&sg_paused, memory_order_acquire);
    BOOL interrupted = atomic_load_explicit(&sg_interrupted, memory_order_acquire);
    BOOL bg = SGAppIsBackgrounded();
    BOOL throttled = SGPowerIsThrottled();
    BOOL listening = atomic_load_explicit(&sg_listening, memory_order_acquire);
    NSString *appState = NSThread.isMainThread ? appStateName(UIApplication.sharedApplication.applicationState) : @"?";
    NSString *route = currentAudioRouteSummary();

    BOOL maAvailable = (appleMusicHapticsManager() != nil);
    BOOL appleSysOn = atomic_load_explicit(&sg_appleSystemActive, memory_order_acquire);
    BOOL appleTrackAvail = atomic_load_explicit(&sg_appleTrackAvailable, memory_order_acquire);
    BOOL appleDriving = atomic_load_explicit(&sg_appleTrackDriving, memory_order_acquire);
    BOOL yielding = atomic_load_explicit(&sg_appleYielding, memory_order_acquire);
    BOOL plistKey = [[NSBundle.mainBundle objectForInfoDictionaryKey:@"MusicHapticsSupported"] boolValue];

    os_unfair_lock_lock(&sg_isrcLock);
    NSString *curTrack = [sg_currentTrackID copy] ?: @"none";
    NSString *curISRC = [sg_currentISRC copy] ?: @"unresolved";
    NSString *curISRCSrc = [sg_currentISRCSource copy] ?: @"-";
    NSString *lastInjISRC = [sg_lastInjectedNowPlayingISRC copy];
    os_unfair_lock_unlock(&sg_isrcLock);
    uint64_t isrcInjectedCount = atomic_load_explicit(&sg_diagISRCInjectedCount, memory_order_relaxed);
    NSString *npKey = nowPlayingISRCKey();
    NSString *liveNPISRC = (npKey.length && NSThread.isMainThread)
        ? normalizeISRCString(MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo[npKey])
        : lastInjISRC;
    NSString *npStatus = liveNPISRC.length ? [NSString stringWithFormat:@"YES (%@)", liveNPISRC] : @"NO";

    const char *hookTag = atomic_load_explicit(&sg_diagHookTag, memory_order_relaxed);
    NSUInteger units = atomic_load_explicit(&sg_diagUnitCount, memory_order_relaxed);
    NSString *startImg = SGRebindImageSummary("AudioOutputUnitStart");
    NSString *propImg = SGRebindImageSummary("AudioUnitSetProperty");

    uint64_t framesIn = atomic_load_explicit(&sg_diagFramesIn, memory_order_relaxed);
    uint64_t buffersIn = atomic_load_explicit(&sg_diagBuffersIn, memory_order_relaxed);
    uint64_t rawCb = atomic_load_explicit(&sg_diagRawCallbacks, memory_order_relaxed);
    uint64_t pushed = atomic_load_explicit(&sg_diagRingPushed, memory_order_relaxed);
    uint64_t dropped = atomic_load_explicit(&sg_diagRingDropped, memory_order_relaxed);
    uint64_t skipped = atomic_load_explicit(&sg_diagSkippedFmt, memory_order_relaxed);
    uint64_t ticks = atomic_load_explicit(&sg_diagWorkerTicks, memory_order_relaxed);
    uint64_t sends = atomic_load_explicit(&sg_diagParamSends, memory_order_relaxed);

    float rms = loadFloat(&sg_diagInputRMSBits);
    NSString *dbStr = (rms > 1e-6f) ? [NSString stringWithFormat:@"%.1f dB", 20.0f * log10f(rms)] : @"-inf dB";

    float bass = loadFloat(&sg_diagBassBits);
    float kicks = loadFloat(&sg_diagKicksBits);
    float drums = loadFloat(&sg_diagDrumsBits);
    float melody = loadFloat(&sg_diagMelodyBits);
    float vocals = loadFloat(&sg_diagVocalsBits);
    float mixInt = loadFloat(&sg_diagMixIntBits);
    float mixSharp = loadFloat(&sg_diagMixSharpBits);

    SGEngineState engState = (SGEngineState)atomic_load_explicit(&sg_diagEngineState, memory_order_relaxed);
    BOOL standalone = atomic_load_explicit(&sg_diagStandaloneMode, memory_order_relaxed);
    uint32_t retries = atomic_load_explicit(&sg_diagRetryCount, memory_order_relaxed);
    BOOL hwSupported = (NSClassFromString(@"CHHapticEngine") != Nil) && CHHapticEngine.capabilitiesForHardware.supportsHaptics;
    NSString *lastErr = copyEngineError() ?: @"none";

    return [NSString stringWithFormat:
        @"1. GATES\n"
         "  enabled: %@  |  listening: %@\n"
         "  sg_active: %@  |  paused: %@\n"
         "  appState: %@  |  backgrounded: %@\n"
         "  interrupted: %@  |  throttled: %@\n"
         "  route: %@\n\n"
         "2. APPLE NATIVE (MAMusicHapticsManager)\n"
         "  framework: %@  |  Info.plist: %@\n"
         "  iOS Music Haptics: %@  |  yielding: %@\n"
         "  track: %@\n"
         "  ISRC: %@ (%@)\n"
         "  in nowPlayingInfo: %@  |  injections: %llu\n"
         "  Apple track avail: %@  |  driving: %@\n\n"
         "3. AUDIO HOOK\n"
         "  active tap: %s\n"
         "  Start rebind: %@\n"
         "  SetProp rebind: %@\n"
         "  tracked units: %lu\n"
         "  format: %@\n\n"
         "4. STREAM\n"
         "  frames_in: %llu (%llu bufs, raw_cb: %llu)\n"
         "  ring_pushed: %llu  |  ring_dropped: %llu\n"
         "  skipped_fmt: %llu  |  worker_ticks: %llu\n"
         "  param_sends: %llu  |  RMS: %.4f (%@)\n\n"
         "5. ANALYZER (5-BAND)\n"
         "  Bass:   %.2f   Kicks:  %.2f\n"
         "  Drums:  %.2f   Melody: %.2f\n"
         "  Vocals: %.2f\n"
         "  Mix -> Int: %.2f  Sharp: %.2f\n\n"
         "6. ENGINE (CoreHaptics)\n"
         "  hardware: %@  |  state: %@\n"
         "  mode: %@  |  retries: %u\n"
         "  last error: %@",
        enabled ? @"YES" : @"NO", listening ? @"YES" : @"NO",
        active ? @"YES" : @"NO", paused ? @"YES" : @"NO",
        appState, bg ? @"YES" : @"NO",
        interrupted ? @"YES" : @"NO", throttled ? @"YES" : @"NO",
        route,
        maAvailable ? @"loaded (iOS 18+)" : @"unavailable", plistKey ? @"YES" : @"NO",
        appleSysOn ? @"ON" : @"OFF", yielding ? @"YES" : @"NO",
        curTrack,
        curISRC, curISRCSrc,
        npStatus, (unsigned long long)isrcInjectedCount,
        appleTrackAvail ? @"YES" : @"NO", appleDriving ? @"YES" : @"NO",
        hookTag ?: "none",
        startImg, propImg,
        (unsigned long)units,
        formatDescriptionSummary(),
        (unsigned long long)framesIn, (unsigned long long)buffersIn, (unsigned long long)rawCb,
        (unsigned long long)pushed, (unsigned long long)dropped,
        (unsigned long long)skipped, (unsigned long long)ticks,
        (unsigned long long)sends, rms, dbStr,
        bass, kicks,
        drums, melody,
        vocals,
        mixInt, mixSharp,
        hwSupported ? @"supported" : @"unsupported", engineStateName(engState),
        standalone ? @"Standalone" : @"SharedAudioSession", retries,
        lastErr];
}

BOOL SGMusicHapticsFireTestPulse(NSString * __autoreleasing *errorOut) {
    if (NSClassFromString(@"CHHapticEngine") == Nil || !CHHapticEngine.capabilitiesForHardware.supportsHaptics) {
        if (errorOut) *errorOut = @"Hardware reports supportsHaptics = NO";
        return NO;
    }
    if (SGAppIsBackgrounded() || !atomic_load_explicit(&sg_active, memory_order_acquire)) {
        if (errorOut) *errorOut = @"App is not active in foreground";
        return NO;
    }
    atomic_store_explicit(&sg_resetBackoff, true, memory_order_release);
    if (sg_wake) dispatch_semaphore_signal(sg_wake);

    static CHHapticEngine *testEngine;
    static id<CHHapticPatternPlayer> testPlayer;
    @try {
        NSError *error = nil;
        if (!testEngine) {
            testEngine = [[CHHapticEngine alloc] initAndReturnError:&error];
            if (!testEngine || error) {
                if (errorOut) *errorOut = [NSString stringWithFormat:@"init failed: %@ (%ld) %@",
                                           error.domain ?: @"?", (long)error.code, error.localizedDescription ?: @""];
                testEngine = nil;
                return NO;
            }
            testEngine.playsHapticsOnly = YES;
            testEngine.autoShutdownEnabled = YES;
        }
        if (![testEngine startAndReturnError:&error]) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"start failed: %@ (%ld) %@",
                                       error.domain ?: @"?", (long)error.code, error.localizedDescription ?: @""];
            testEngine = nil;
            return NO;
        }
        CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.75f];
        CHHapticEventParameter *pSharp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.55f];
        CHHapticEvent *tap = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
                                                           parameters:@[pInt, pSharp]
                                                         relativeTime:0.0];
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[tap] parameters:@[] error:&error];
        if (!pattern || error) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"pattern failed: %@", error.localizedDescription ?: @"?"];
            return NO;
        }
        testPlayer = [testEngine createPlayerWithPattern:pattern error:&error];
        if (!testPlayer || error) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"createPlayer failed: %@", error.localizedDescription ?: @"?"];
            return NO;
        }
        if (![testPlayer startAtTime:CHHapticTimeImmediate error:&error]) {
            if (errorOut) *errorOut = [NSString stringWithFormat:@"startAtTime failed: %@ (%ld) %@",
                                       error.domain ?: @"?", (long)error.code, error.localizedDescription ?: @""];
            return NO;
        }
        return YES;
    } @catch (NSException *ex) {
        testPlayer = nil;
        testEngine = nil;
        if (errorOut) *errorOut = [NSString stringWithFormat:@"CoreHaptics exception: %@", ex.reason ?: ex.name ?: @"unknown"];
        return NO;
    }
}

%ctor {
    SGMigrateKey(SGKeyMusicHapticsWas, SGKeyMusicHaptics);
    SGMigrateKey(SGKeyMusicStrengthWas, SGKeyMusicStrength);
    SGMigrateKey(SGKeyMusicFollowsWas, SGKeyMusicFollows);
    migrateDefaultStrengthsIfUntouched();

    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    sg_secondsPerTick = (double)timebase.numer / (double)timebase.denom / 1e9;
    storeDouble(&sg_fallbackRateBits, 48000.0);

    sg_wake = dispatch_semaphore_create(0);
    readSettings();
    readAudioSessionInfo();
    atomic_store_explicit(&sg_enabled, SGFlag(SGKeyMusicHaptics, NO), memory_order_release);

    if (!SGRebindImport("AudioOutputUnitStart", startOutput, (void **)&sg_startOutput)) {
        sg_startOutput = NULL;
    }
    if (!SGRebindImport("AudioUnitSetProperty", hookedSetProperty, (void **)&sg_setProperty)) {
        sg_setProperty = NULL;
    }
    if (!SGRebindImport("AudioComponentInstanceDispose", hookedDisposeUnit, (void **)&sg_disposeUnit)) {
        sg_disposeUnit = NULL;
    }

    %init;

    sg_playerBridge = [SGMusicHapticsPlayerBridge new];
    SGAddPlayerStateObserver(sg_playerBridge);

    dispatch_async(dispatch_get_main_queue(), ^{
        setupAppleMusicHapticsObserver();
        BOOL isActive = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
        atomic_store_explicit(&sg_active, isActive, memory_order_release);
        SPTPlayerState *st = SGPlayerState();
        if (st) handleTrackOrPauseChange(st);
        updateListening();
    });

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:SGLyricsISRCDidLearnNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        NSString *tid = note.userInfo[@"trackID"];
        NSString *isrc = note.userInfo[@"isrc"];
        if (tid.length && isrc.length) applyResolvedISRC(tid, [@"spotify:track:" stringByAppendingString:tid], isrc, @"LyricsCache");
    }];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_active, true, memory_order_release);
        atomic_store_explicit(&sg_interrupted, false, memory_order_release);
        atomic_store_explicit(&sg_resetBackoff, true, memory_order_release);
        updateListening();
    }];
    // Do NOT mark sg_active = true on WillEnterForeground (app is still inactive/background until DidBecomeActive).
    [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_active, false, memory_order_release);
        atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
        atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
        updateListening();
    }];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_active, false, memory_order_release);
        atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
        atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
        updateListening();
    }];
    [center addObserverForName:SGPowerThrottleDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        updateListening();
    }];
    [center addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
        if (![typeNum isKindOfClass:NSNumber.class]) return;
        AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)typeNum.unsignedIntegerValue;
        if (type == AVAudioSessionInterruptionTypeBegan) {
            atomic_store_explicit(&sg_interrupted, true, memory_order_release);
            atomic_store_explicit(&sg_engineRunning, false, memory_order_release);
            atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            atomic_store_explicit(&sg_interrupted, false, memory_order_release);
            atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
            atomic_store_explicit(&sg_resetBackoff, true, memory_order_release);
        }
        updateListening();
    }];
    [center addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_engineResetNeeded, true, memory_order_release);
        atomic_store_explicit(&sg_resetBackoff, true, memory_order_release);
        atomic_fetch_add_explicit(&sg_generation, 1, memory_order_release);
        readAudioSessionInfo();
        refreshAllTrackedUnitFormats();
        if (sg_wake) dispatch_semaphore_signal(sg_wake);
    }];
    [center addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        readAudioSessionInfo();
        refreshAllTrackedUnitFormats();
        atomic_store_explicit(&sg_resetBackoff, true, memory_order_release);
        atomic_fetch_add_explicit(&sg_generation, 1, memory_order_release);
    }];
}

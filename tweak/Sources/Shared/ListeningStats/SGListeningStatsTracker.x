// Lightweight playback observer for Prism Listening Stats.
// Reuses Shared/Player/PlayerState.x (Spotify 9.2.4 StatefulPlayerImplementation / SPTEsperantoPlayer)
// with zero polling loops, accurate wall-clock play-only interval tracking, scrub deduplication,
// and batched SQLite writes on a serial utility queue.
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Headers/SPTPlayer.h"
#import "Shared/Player/PlayerState.h"
#import "ListeningStats.h"
#import "SGListeningStatsDB.h"

static uint64_t sg_sessionSeq = 0;

static NSString *resolveArtworkURL(NSDictionary *metadata) {
    if (![metadata isKindOfClass:NSDictionary.class]) return @"";
    for (NSString *field in @[@"image_url", @"image_large_url", @"image_small_url", @"image_xlarge_url"]) {
        id raw = metadata[field];
        if (![raw isKindOfClass:NSString.class]) continue;
        NSString *val = (NSString *)raw;
        if (!val.length) continue;
        if ([val hasPrefix:@"spotify:image:"]) {
            NSString *imgID = [val substringFromIndex:@"spotify:image:".length];
            if (imgID.length) return [@"https://i.scdn.co/image/" stringByAppendingString:imgID];
        } else if ([val hasPrefix:@"https://"] || [val hasPrefix:@"http://"]) {
            return val;
        }
    }
    return @"";
}

static BOOL isTrackEligibleForStats(NSString *trackURI, NSDictionary *metadata) {
    if (!trackURI.length) return NO;
    // Skip ads, interruptions, delimiters, and non-music streams.
    if ([trackURI hasPrefix:@"spotify:ad:"] ||
        [trackURI hasPrefix:@"spotify:interruption:"] ||
        [trackURI hasPrefix:@"spotify:delimiter:"]) {
        return NO;
    }
    if (![trackURI hasPrefix:@"spotify:track:"] && ![trackURI hasPrefix:@"spotify:local:"]) {
        return NO;
    }
    if ([metadata isKindOfClass:NSDictionary.class]) {
        id isAd = metadata[@"is_advertisement"] ?: metadata[@"advertisement"];
        if ([isAd isKindOfClass:NSString.class]) {
            NSString *lo = [(NSString *)isAd lowercaseString];
            if ([lo isEqualToString:@"true"] || [lo isEqualToString:@"1"]) return NO;
        } else if ([isAd isKindOfClass:NSNumber.class] && [(NSNumber *)isAd boolValue]) {
            return NO;
        }
    }
    return YES;
}

// Valid listen threshold:
// - Normal tracks (>= 60s): >= 30s played
// - Short tracks (< 60s): >= 15s AND >= 50% of duration (ignoring tiny <10s blips unless looped to 15s)
static int64_t validListenThresholdMs(int64_t durationMs) {
    if (durationMs <= 0) return 30000;
    if (durationMs >= 60000) return 30000;
    if (durationMs < 15000) return (durationMs >= 10000) ? (durationMs * 8 / 10) : 15000;
    int64_t half = durationMs / 2;
    return MIN(durationMs, MAX((int64_t)15000, half));
}

static double statePositionSeconds(SPTPlayerState *state) {
    if (!state) return 0.0;
    double pos = 0.0;
    if ([state respondsToSelector:@selector(position)]) {
        pos = state.position;
    } else if ([state respondsToSelector:@selector(positionAsOfTimestamp)]) {
        pos = state.positionAsOfTimestamp;
    }
    if (isnan(pos) || isinf(pos) || pos < 0.0) return 0.0;
    return pos;
}

static int64_t extractDurationMs(SPTPlayerState *state, NSDictionary *metadata) {
    double sec = (state && [state respondsToSelector:@selector(duration)]) ? state.duration : 0.0;
    int64_t ms = (!isnan(sec) && !isinf(sec) && sec > 0.0) ? (int64_t)llround(sec * 1000.0) : 0;
    if (ms <= 0 && [metadata isKindOfClass:NSDictionary.class]) {
        id rawDur = metadata[@"duration"];
        if ([rawDur isKindOfClass:NSString.class]) ms = [(NSString *)rawDur longLongValue];
        else if ([rawDur isKindOfClass:NSNumber.class]) ms = [(NSNumber *)rawDur longLongValue];
    }
    if (ms < 0) return 0;
    if (ms > 86400000) return 86400000;
    return ms;
}

@interface SGListeningStatsTracker : NSObject <SGPlayerStateObserver>
- (void)flushCurrentSessionFlushDB:(BOOL)flushDB;
- (void)resetActiveSession;
@end

@implementation SGListeningStatsTracker {
    NSString *_sessionKey;
    NSString *_trackURI;
    NSString *_title;
    NSString *_artist;
    NSString *_album;
    NSString *_artworkURL;
    int64_t _durationMs;
    int64_t _sessionStartEpochSec;
    int64_t _accumulatedMs;
    int64_t _lastPersistedMs;
    BOOL _isAccumulating;
    CFTimeInterval _segmentStartMediaTime;
    BOOL _sessionLogged;
    BOOL _sessionCompleted;
    BOOL _lastPersistedCompleted;
    BOOL _repeatingTrack;
    double _lastObservedPositionSec;
    CFTimeInterval _lastStateMediaTime;
    dispatch_source_t _checkpointTimer;
    dispatch_source_t _repeatEndTimer;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(handleAppResignOrBackground:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(handleAppResignOrBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(handleAppTerminate:) name:UIApplicationWillTerminateNotification object:nil];
    [nc addObserver:self selector:@selector(handleAudioInterruption:) name:AVAudioSessionInterruptionNotification object:nil];
    [nc addObserver:self selector:@selector(handleAudioRouteChange:) name:AVAudioSessionRouteChangeNotification object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self cancelTimers];
}

#pragma mark - One-Shot Timers (Zero Polling)

- (void)cancelCheckpointTimer {
    if (_checkpointTimer) {
        dispatch_source_cancel(_checkpointTimer);
        _checkpointTimer = nil;
    }
}

- (void)cancelRepeatEndTimer {
    if (_repeatEndTimer) {
        dispatch_source_cancel(_repeatEndTimer);
        _repeatEndTimer = nil;
    }
}

- (void)cancelTimers {
    [self cancelCheckpointTimer];
    [self cancelRepeatEndTimer];
}

// Single one-shot wakeup scheduled for the exact remaining time to reach the valid listen threshold.
// Fires at most once per track session; cancelled immediately on pause, stop, or track change.
- (void)armCheckpointTimerIfNeeded {
    [self cancelCheckpointTimer];
    if (!_isAccumulating || _sessionLogged || !_trackURI.length) return;
    int64_t thresholdMs = validListenThresholdMs(_durationMs);
    int64_t remainingMs = thresholdMs - _accumulatedMs;
    if (remainingMs <= 0) {
        [self persistSessionIfQualifiedFlushDB:NO];
        return;
    }
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    uint64_t delayNs = (uint64_t)(remainingMs + 250) * NSEC_PER_MSEC;
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs),
                              DISPATCH_TIME_FOREVER,
                              500 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s cancelCheckpointTimer];
        if (!s->_isAccumulating) return;
        // Verify Spotify is still actively playing before committing.
        SPTPlayerState *live = SGPlayerState();
        if (live && (live.isPaused || !live.isPlaying)) {
            s->_isAccumulating = NO;
            s->_segmentStartMediaTime = 0;
            return;
        }
        [s accumulateElapsedNow];
        [s persistSessionIfQualifiedFlushDB:NO];
    });
    _checkpointTimer = timer;
    dispatch_resume(timer);
}

// Single one-shot check near the natural end of a track ONLY when Repeat Track is enabled,
// so genuine repeat-one replays open a new play session even when trackURI does not change.
- (void)armRepeatEndTimerIfNeededWithPositionSec:(double)posSec {
    [self cancelRepeatEndTimer];
    if (!_isAccumulating || !_repeatingTrack || _durationMs < 15000 || !_trackURI.length) return;
    double durSec = (double)_durationMs / 1000.0;
    double remainingSec = durSec - posSec;
    if (remainingSec < 0.5) remainingSec = 1.0;
    if (remainingSec > durSec + 2.0) remainingSec = durSec;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    uint64_t delayNs = (uint64_t)llround((remainingSec + 1.2) * (double)NSEC_PER_SEC);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs),
                              DISPATCH_TIME_FOREVER,
                              500 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s cancelRepeatEndTimer];
        SPTPlayerState *live = SGPlayerState();
        if (!live || !s->_trackURI.length) return;
        NSString *liveURI = (live.track && [live.track respondsToSelector:@selector(URI)]) ? SGURIString(live.track.URI) : nil;
        if (![liveURI isEqualToString:s->_trackURI]) return;
        [s accumulateElapsedNow];
        double livePos = statePositionSeconds(live);
        double trackDurSec = (double)s->_durationMs / 1000.0;
        if (s->_accumulatedMs >= (int64_t)(s->_durationMs * 0.85) && livePos < MIN(12.0, trackDurSec * 0.35)) {
            s->_sessionCompleted = YES;
            [s persistSessionIfQualifiedFlushDB:NO];
            // Begin a fresh session for the genuine repeat.
            [s startNewSessionForState:live trackURI:liveURI activePlaying:(live.isPlaying && !live.isPaused && !live.isLoading)];
        } else if (s->_isAccumulating && s->_repeatingTrack) {
            [s armRepeatEndTimerIfNeededWithPositionSec:livePos];
        }
    });
    _repeatEndTimer = timer;
    dispatch_resume(timer);
}

#pragma mark - Session Accounting

- (void)accumulateElapsedNow {
    if (!_isAccumulating || _segmentStartMediaTime <= 0.0) return;
    CFTimeInterval now = CACurrentMediaTime();
    double deltaSec = now - _segmentStartMediaTime;
    _segmentStartMediaTime = now;
    if (deltaSec <= 0.0) return;

    // Guard against runaway elapsed delta if an interruption/suspend event was missed.
    double maxPlausibleSec = (_durationMs > 0) ? MAX(1800.0, ((double)_durationMs / 1000.0) * 2.0) : 1800.0;
    if (deltaSec > maxPlausibleSec) {
        deltaSec = (_durationMs > 0) ? ((double)_durationMs / 1000.0) : 0.0;
    }

    int64_t addMs = (int64_t)llround(deltaSec * 1000.0);
    if (addMs <= 0) return;
    _accumulatedMs += addMs;

    int64_t maxSessionMs = (_durationMs > 0) ? MAX((int64_t)3600000, _durationMs * 3) : 3600000;
    if (_accumulatedMs > maxSessionMs) _accumulatedMs = maxSessionMs;

    if (_durationMs > 0 && _accumulatedMs >= (int64_t)(_durationMs * 0.85)) {
        _sessionCompleted = YES;
    }
}

- (void)persistSessionIfQualifiedFlushDB:(BOOL)flushDB {
    if (!_trackURI.length) return;
    int64_t thresholdMs = validListenThresholdMs(_durationMs);
    if (_accumulatedMs < thresholdMs) return;

    if (!_sessionCompleted && _durationMs > 0) {
        int64_t posMs = (int64_t)llround(_lastObservedPositionSec * 1000.0);
        if (_accumulatedMs >= (int64_t)(_durationMs * 0.85) ||
            (posMs >= _durationMs - 4000 && _accumulatedMs >= thresholdMs)) {
            _sessionCompleted = YES;
        }
    }

    BOOL newlyCompleted = _sessionCompleted && !_lastPersistedCompleted;

    // Never enqueue a duplicate write if neither completion state nor listened duration progressed
    // (even when flushDB == YES, preventing flush -> notification -> reload feedback loops).
    if (_sessionLogged && !newlyCompleted) {
        if (_accumulatedMs <= _lastPersistedMs) return;
        if (!flushDB && (_accumulatedMs - _lastPersistedMs) < 5000) return;
    }

    SGListeningStatsRecord *rec = [SGListeningStatsRecord new];
    rec.sessionKey = _sessionKey;
    rec.trackURI = _trackURI;
    rec.title = _title ?: @"";
    rec.artist = _artist ?: @"";
    rec.album = _album ?: @"";
    rec.artworkURL = _artworkURL ?: @"";
    rec.durationMs = _durationMs;
    rec.listenedMs = _accumulatedMs;
    rec.completed = _sessionCompleted;
    rec.playedAt = _sessionStartEpochSec > 0 ? _sessionStartEpochSec : (int64_t)floor(NSDate.date.timeIntervalSince1970);

    _sessionLogged = YES;
    _lastPersistedMs = _accumulatedMs;
    _lastPersistedCompleted = _sessionCompleted;
    [SGListeningStatsDB.shared enqueueRecord:rec flushImmediately:(flushDB || newlyCompleted)];
}

- (void)finalizeCurrentSessionFlushDB:(BOOL)flushDB {
    [self cancelTimers];
    if (_isAccumulating) {
        [self accumulateElapsedNow];
        _isAccumulating = NO;
        _segmentStartMediaTime = 0.0;
    }
    [self persistSessionIfQualifiedFlushDB:flushDB];
    _sessionKey = nil;
    _trackURI = nil;
    _title = nil;
    _artist = nil;
    _album = nil;
    _artworkURL = nil;
    _durationMs = 0;
    _sessionStartEpochSec = 0;
    _accumulatedMs = 0;
    _lastPersistedMs = 0;
    _sessionLogged = NO;
    _sessionCompleted = NO;
    _lastPersistedCompleted = NO;
    _repeatingTrack = NO;
    _lastObservedPositionSec = 0.0;
    _lastStateMediaTime = 0.0;
}

- (void)populateMetadataFromState:(SPTPlayerState *)state {
    SPTPlayerTrack *track = [state respondsToSelector:@selector(track)] ? state.track : nil;
    if (!track) return;
    NSDictionary *meta = ([track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class])
        ? track.metadata : nil;

    NSString *title = ([track respondsToSelector:@selector(trackTitle)] && [track.trackTitle isKindOfClass:NSString.class])
        ? track.trackTitle : nil;
    if (!title.length && [meta[@"title"] isKindOfClass:NSString.class]) title = meta[@"title"];
    if (title.length) _title = [title copy];

    NSString *artist = ([track respondsToSelector:@selector(artistName)] && [track.artistName isKindOfClass:NSString.class])
        ? track.artistName : nil;
    if (!artist.length && [meta[@"artist_name"] isKindOfClass:NSString.class]) artist = meta[@"artist_name"];
    if (artist.length) _artist = [artist copy];

    NSString *album = [meta[@"album_title"] isKindOfClass:NSString.class] ? meta[@"album_title"] : nil;
    if (album.length) _album = [album copy];

    NSString *art = resolveArtworkURL(meta);
    if (art.length) _artworkURL = [art copy];

    int64_t dur = extractDurationMs(state, meta);
    if (dur > 0) _durationMs = dur;

    SPTPlayerOptions *opts = [state respondsToSelector:@selector(options)] ? state.options : nil;
    _repeatingTrack = (opts && [opts respondsToSelector:@selector(repeatingTrack)] && opts.repeatingTrack);
}

- (void)startNewSessionForState:(SPTPlayerState *)state trackURI:(NSString *)trackURI activePlaying:(BOOL)activePlaying {
    [self cancelTimers];
    int64_t nowEpochSec = (int64_t)floor(NSDate.date.timeIntervalSince1970);
    int64_t nowEpochMs = (int64_t)llround(NSDate.date.timeIntervalSince1970 * 1000.0);
    sg_sessionSeq++;

    _sessionKey = [NSString stringWithFormat:@"%@|%lld|%llu", trackURI, (long long)nowEpochMs, (unsigned long long)sg_sessionSeq];
    _trackURI = [trackURI copy];
    _title = @"";
    _artist = @"";
    _album = @"";
    _artworkURL = @"";
    _durationMs = 0;
    _sessionStartEpochSec = nowEpochSec;
    _accumulatedMs = 0;
    _lastPersistedMs = 0;
    _sessionLogged = NO;
    _sessionCompleted = NO;
    _lastPersistedCompleted = NO;
    _isAccumulating = NO;
    _segmentStartMediaTime = 0.0;
    _lastObservedPositionSec = statePositionSeconds(state);
    _lastStateMediaTime = CACurrentMediaTime();

    [self populateMetadataFromState:state];

    if (activePlaying) {
        _isAccumulating = YES;
        _segmentStartMediaTime = CACurrentMediaTime();
        [self armCheckpointTimerIfNeeded];
        [self armRepeatEndTimerIfNeededWithPositionSec:_lastObservedPositionSec];
    }
}

#pragma mark - SGPlayerStateObserver

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!state) return;
    SPTPlayerTrack *track = [state respondsToSelector:@selector(track)] ? state.track : nil;
    NSString *trackURI = (track && [track respondsToSelector:@selector(URI)]) ? SGURIString(track.URI) : nil;
    NSDictionary *meta = (track && [track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class])
        ? track.metadata : nil;

    if (!isTrackEligibleForStats(trackURI, meta)) {
        // Track stopped or switched to an ad/interruption — finalize & flush active music session cleanly.
        if (_trackURI.length) {
            [self finalizeCurrentSessionFlushDB:YES];
        }
        return;
    }

    BOOL isLoading = [state respondsToSelector:@selector(isLoading)] && state.isLoading;
    BOOL activePlaying = state.isPlaying && !state.isPaused && !isLoading;
    double posSec = statePositionSeconds(state);
    CFTimeInterval nowMT = CACurrentMediaTime();

    if (![_trackURI isEqualToString:trackURI]) {
        if (_trackURI.length) {
            [self finalizeCurrentSessionFlushDB:YES];
        }
        [self startNewSessionForState:state trackURI:trackURI activePlaying:activePlaying];
        return;
    }

    // Estimate playback position prior to this event (PlayerState does not fire on every second).
    double estimatedPrevPosSec = _lastObservedPositionSec;
    if (_isAccumulating && _lastStateMediaTime > 0.0 && nowMT > _lastStateMediaTime) {
        estimatedPrevPosSec += (nowMT - _lastStateMediaTime);
    }

    // Same track URI: accumulate any elapsed playback segment first.
    if (_isAccumulating) {
        [self accumulateElapsedNow];
    }
    [self populateMetadataFromState:state];

    // Deduplicate rapid seeks / scrub-backs:
    // Only open a new play session for the same track when the prior listen already finished
    // (>= 85% duration or completed) and playback genuinely restarted near the beginning.
    double durSec = (double)_durationMs / 1000.0;
    BOOL genuineReplay = _sessionLogged
        && (_sessionCompleted || (_durationMs >= 15000 && _accumulatedMs >= (int64_t)(_durationMs * 0.85)))
        && posSec < 5.0
        && estimatedPrevPosSec > MAX(15.0, durSec * 0.70);

    if (genuineReplay) {
        _sessionCompleted = YES;
        [self persistSessionIfQualifiedFlushDB:YES];
        [self startNewSessionForState:state trackURI:trackURI activePlaying:activePlaying];
        return;
    }

    _lastObservedPositionSec = posSec;
    _lastStateMediaTime = nowMT;

    if (activePlaying) {
        if (!_isAccumulating) {
            _isAccumulating = YES;
            _segmentStartMediaTime = CACurrentMediaTime();
        }
        [self armCheckpointTimerIfNeeded];
        [self armRepeatEndTimerIfNeededWithPositionSec:posSec];
    } else {
        if (_isAccumulating) {
            _isAccumulating = NO;
            _segmentStartMediaTime = 0.0;
            [self cancelTimers];
            [self persistSessionIfQualifiedFlushDB:NO];
        }
    }
}

#pragma mark - Lifecycle & Audio Session Notifications

- (void)flushCurrentSessionFlushDB:(BOOL)flushDB {
    if (_isAccumulating) {
        // Snapshot elapsed listening time up to now without stopping background playback accumulation.
        [self accumulateElapsedNow];
    }
    [self persistSessionIfQualifiedFlushDB:flushDB];
    if (flushDB) {
        [SGListeningStatsDB.shared flushPendingWritesWithCompletion:nil];
    }
}

- (void)resetActiveSession {
    [self cancelTimers];
    BOOL wasPlaying = _isAccumulating;
    NSString *curURI = _trackURI;
    if (!curURI.length) {
        [self finalizeCurrentSessionFlushDB:NO];
        return;
    }
    int64_t nowEpochSec = (int64_t)floor(NSDate.date.timeIntervalSince1970);
    int64_t nowEpochMs = (int64_t)llround(NSDate.date.timeIntervalSince1970 * 1000.0);
    sg_sessionSeq++;
    _sessionKey = [NSString stringWithFormat:@"%@|%lld|%llu", curURI, (long long)nowEpochMs, (unsigned long long)sg_sessionSeq];
    _sessionStartEpochSec = nowEpochSec;
    _accumulatedMs = 0;
    _lastPersistedMs = 0;
    _sessionLogged = NO;
    _sessionCompleted = NO;
    _lastPersistedCompleted = NO;
    if (wasPlaying) {
        _segmentStartMediaTime = CACurrentMediaTime();
        [self armCheckpointTimerIfNeeded];
        [self armRepeatEndTimerIfNeededWithPositionSec:_lastObservedPositionSec];
    } else {
        _segmentStartMediaTime = 0.0;
    }
}

- (void)handleAppResignOrBackground:(__unused NSNotification *)note {
    [self flushCurrentSessionFlushDB:YES];
}

- (void)handleAppTerminate:(__unused NSNotification *)note {
    [self finalizeCurrentSessionFlushDB:YES];
}

- (void)handleAudioInterruption:(NSNotification *)note {
    NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (!typeNum) return;
    AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)typeNum.unsignedIntegerValue;
    if (type == AVAudioSessionInterruptionTypeBegan) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_isAccumulating) {
                [self accumulateElapsedNow];
                self->_isAccumulating = NO;
                self->_segmentStartMediaTime = 0.0;
                [self cancelTimers];
                [self persistSessionIfQualifiedFlushDB:YES];
            }
        });
    }
}

- (void)handleAudioRouteChange:(NSNotification *)note {
    NSNumber *reasonNum = note.userInfo[AVAudioSessionRouteChangeReasonKey];
    if (!reasonNum) return;
    AVAudioSessionRouteChangeReason reason = (AVAudioSessionRouteChangeReason)reasonNum.unsignedIntegerValue;
    if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SPTPlayerState *live = SGPlayerState();
            if (self->_isAccumulating && (!live || live.isPaused || !live.isPlaying)) {
                [self accumulateElapsedNow];
                self->_isAccumulating = NO;
                self->_segmentStartMediaTime = 0.0;
                [self cancelTimers];
                [self persistSessionIfQualifiedFlushDB:NO];
            }
        });
    }
}

@end

static SGListeningStatsTracker *sg_statsTracker;

void SGListeningStatsFlushActiveSessionWithCompletion(void (^completion)(void)) {
    dispatch_block_t work = ^{
        [sg_statsTracker flushCurrentSessionFlushDB:YES];
        if (completion) completion();
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

void SGListeningStatsFlushActiveSession(void) {
    SGListeningStatsFlushActiveSessionWithCompletion(nil);
}

void SGListeningStatsResetTrackerSession(void) {
    dispatch_block_t work = ^{
        [sg_statsTracker resetActiveSession];
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

%ctor {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!sg_statsTracker) {
            sg_statsTracker = [SGListeningStatsTracker new];
        }
        SGAddPlayerStateObserver(sg_statsTracker);
        [SGListeningStatsDB.shared warmCacheAsync];
        SPTPlayerState *initial = SGPlayerState();
        if (initial) {
            [sg_statsTracker playerStateDidChange:initial];
        }
    });
}

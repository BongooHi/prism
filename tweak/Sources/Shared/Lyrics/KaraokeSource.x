// Where the karaoke page gets its lines and its clock. The color-lyrics body is copied as it passes
// Spotify's URLSession delegates, untouched, and kept per track, since the
// page may open long after the request finished. The clock is SPTEsperantoPlayer's state, asked for on
// every frame: the player is caught the first time the app asks it, and its position runs on by itself.
// With a source of the mod's on, the color-lyrics body is Shared/LyricsSources' to answer and it
// hands the lines over.
#import "Core/SGCore.h"
#import "Lyrics.h"
#import "SGSpicyBridge.h"
#import "Shared/LockScreenLyrics/LockScreenLyrics.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/Player/PlayerState.h"
#import "Headers/SPTPlayer.h"

static const NSUInteger kKeptTracks = 40;
static const NSUInteger kSeenTracks = 200;
// A track whose request was lost may be asked for again after this long, twice as long after each loss
// in a row up to the most: soon enough for the song still playing, not so soon that a busy server is pressed.
static const NSTimeInterval kRetryPause = 10, kRetryPauseMost = 60;
// What spclient needs from a request to answer it as the signed-in app.
static NSString *const kSpclientHeaders[] = {@"authorization", @"client-token", @"app-platform", @"spotify-app-version", @"user-agent", @"accept-language"};

static NSMutableDictionary<NSString *, NSArray<SGKaraokeLine *> *> *sg_lyrics;
static NSMutableSet<NSString *> *sg_requested;
// Of those, the ones with a request still out or waiting out its pause. A full cache spares their lines
// and leaves them asked for, so no second request runs beside the first.
static NSMutableSet<NSString *> *sg_asking;
static NSMutableSet<NSString *> *sg_spotifyAsking;
static NSMutableSet<NSString *> *sg_spotifyExhausted;
static NSMutableDictionary<NSString *, NSNumber *> *sg_losses;   // requests lost in a row, by track
static NSDictionary<NSString *, NSString *> *sg_spclientHeaders;

NSDictionary<NSString *, NSString *> *SGKaraokeSpclientHeaders(void) {
    @synchronized (@"sg_spclientHeaders") {
        return [sg_spclientHeaders copy];
    }
}
static NSString *sg_pendingSpotifyTrack;
static NSURLSessionDataTask *sg_spotifyTask;
static NSString *sg_spotifyTaskTrack;
static __weak id sg_player;
// Every track the player has reported, by id, so a source can name a track that is not the one
// playing at the moment it is asked: a lyrics request routinely lands a beat before the player
// moves on to its track. The last object seen is kept by pointer so the check on each call is free,
// and its id behind it, since the player hands out a fresh object with every state it reports.
static NSMutableDictionary<NSString *, SPTPlayerTrack *> *sg_seenTracks;
static __weak SPTPlayerTrack *sg_lastSeen;
static NSString *sg_lastSeenID;   // the player makes a new track object on every state it reports, so the id is what tells a change
static BOOL sg_ownSources;   // a source of the mod's answers the color-lyrics request, not Spotify
static char kBodyKey;

static NSString *trackInURL(NSURL *url) {
    NSString *path = url.path;
    NSRange marker = [path rangeOfString:@"/color-lyrics/v2/track/"];
    if (marker.location == NSNotFound) return nil;
    NSString *track = [[path substringFromIndex:NSMaxRange(marker)] componentsSeparatedByString:@"/"].firstObject;
    return track.length ? track : nil;
}

static void rememberHeaders(NSURLSession *session, NSURLRequest *request) {
    if (![request.URL.host containsString:@"spclient"]) return;
    NSMutableDictionary<NSString *, NSString *> *all = [NSMutableDictionary dictionary];
    [session.configuration.HTTPAdditionalHeaders enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if ([key isKindOfClass:NSString.class] && [value isKindOfClass:NSString.class]) all[[key lowercaseString]] = value;
    }];
    [request.allHTTPHeaderFields enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
        all[key.lowercaseString] = value;
    }];
    if (!all[@"authorization"]) return;
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < sizeof(kSpclientHeaders) / sizeof(*kSpclientHeaders); i++) {
        NSString *name = kSpclientHeaders[i];
        if (all[name]) headers[name] = all[name];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (@"sg_spclientHeaders") {
            sg_spclientHeaders = [headers copy];
        }
        NSString *pending = sg_pendingSpotifyTrack;
        if (pending.length) {
            if (sg_spotifyTask) {
            [sg_spotifyTask cancel];
            sg_spotifyTask = nil;
            sg_spotifyTaskTrack = nil;
        }
        sg_pendingSpotifyTrack = nil;
            SGKaraokeRequestLyrics(pending);
        }
    });
}

static SPTPlayerState *playerState(void);
static NSString *idOf(SPTPlayerTrack *track);

// The track after this one, when the player knows it.
static SPTPlayerTrack *upNextIn(SPTPlayerState *state) {
    id future = [state respondsToSelector:@selector(future)] ? state.future : nil;
    id next = [future isKindOfClass:NSArray.class] ? [(NSArray *)future firstObject] : nil;
    return [next isKindOfClass:objc_getClass("SPTPlayerTrack")] ? next : nil;
}

// Main queue only. A full cache is emptied but for the track playing, the one up next and those still
// being asked for; what goes can be asked for again.
static void keep(NSString *track, NSArray<SGKaraokeLine *> *lines) {
    if (sg_lyrics.count >= kKeptTracks && !sg_lyrics[track]) {
        NSMutableSet<NSString *> *spared = [sg_asking mutableCopy];
        SPTPlayerState *state = playerState();
        NSString *playing = idOf(state.track), *next = idOf(upNextIn(state));
        if (playing) [spared addObject:playing];
        if (next) [spared addObject:next];
        for (NSString *kept in sg_lyrics.allKeys) {
            if ([spared containsObject:kept]) continue;
            [sg_lyrics removeObjectForKey:kept];
            [sg_requested removeObject:kept];
        }
        if (sg_requested.count > 300) {
            [sg_requested intersectSet:spared];
        }
        if (sg_losses.count > 300) {
            [sg_losses removeAllObjects];
        }
        @synchronized (sg_spotifyExhausted) {
            if (sg_spotifyExhausted.count > 300) [sg_spotifyExhausted removeAllObjects];
        }
    }
    sg_lyrics[track] = lines;
}

void SGKaraokeKeepLines(NSString *track, NSArray<SGKaraokeLine *> *lines) {
    dispatch_async(dispatch_get_main_queue(), ^{
        keep(track, lines);
        @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted removeObject:track]; }
        SGLyricsNotifyStatusChange();
    });
}

static void received(NSURLSession *session, NSURLSessionTask *task, NSData *data) {
    rememberHeaders(session, task.currentRequest);
    NSString *track = trackInURL(task.currentRequest.URL);
    if (sg_ownSources || !track) return;
    NSMutableData *body = objc_getAssociatedObject(task, &kBodyKey);
    if (!body) {
        objc_setAssociatedObject(task, &kBodyKey, (body = [NSMutableData data]), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @synchronized (sg_spotifyAsking) { [sg_spotifyAsking addObject:track]; }
        @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted removeObject:track]; }
        SGLyricsNotifyStatusChange();
    }
    [body appendData:data];
}

static void completed(NSURLSessionTask *task, NSError *error) {
    NSMutableData *body = objc_getAssociatedObject(task, &kBodyKey);
    NSString *track = trackInURL(task.currentRequest.URL);
    if (!body) {
        NSString *path = task.currentRequest.URL.path;
        if (!sg_ownSources && track) {
            @synchronized (sg_spotifyAsking) { [sg_spotifyAsking removeObject:track]; }
            if (!error) {
                @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted addObject:track]; }
            }
            SGLyricsNotifyStatusChange();
        }
        if (!sg_ownSources && [path.lowercaseString containsString:@"lyrics"]) SGLog(@"karaoke: lyrics request not read: %@ (error %@)", path, error);
        return;
    }
    objc_setAssociatedObject(task, &kBodyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (track) {
        @synchronized (sg_spotifyAsking) { [sg_spotifyAsking removeObject:track]; }
    }
    if (error || !track) {
        SGLyricsNotifyStatusChange();
        return;
    }
    NSArray<SGKaraokeLine *> *lines = SGKaraokeLinesFromBody(body);
    SGLog(@"karaoke: lyrics for %@, %lu bytes, %lu synced lines", track, (unsigned long)body.length, (unsigned long)lines.count);
    if (lines) {
        SGKaraokeKeepLines(track, lines);
        SGSpicyLyricDocument *doc = SGSpicyDocumentFromKaraokeLines(track, lines, @"spotify", @"Spotify", nil);
        if (doc) {
            SGSpicyKeepDocument(track, doc);
            SGLyricsSetCredit(track, @"Spotify");
            SGLyricsSetAttribution(track, doc.attributionFooterText);
        }
    } else {
        @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted addObject:track]; }
        SGLyricsNotifyStatusChange();
    }
}

NSArray<SGKaraokeLine *> *SGKaraokeLinesForTrack(NSString *trackID) {
    return trackID ? sg_lyrics[trackID] : nil;
}

// Main queue only. The track stays asked for through the pause, so the readers asking on every tick
// send nothing until it is over.
static void askAgainLater(NSString *trackID) {
    NSUInteger losses = sg_losses[trackID].unsignedIntegerValue;
    sg_losses[trackID] = @(losses + 1);
    NSTimeInterval pause = MIN(kRetryPause * pow(2, losses), kRetryPauseMost);
    SGLog(@"karaoke: lyrics for %@ not answered, may ask again in %.0fs", trackID, pause);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(pause * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [sg_asking removeObject:trackID];
        [sg_requested removeObject:trackID];
    });
}

static void requestFromSpotify(NSString *trackID) {
    NSDictionary<NSString *, NSString *> *headers = sg_spclientHeaders;
    if (!headers) {
        sg_pendingSpotifyTrack = trackID;
        return;
    }
    if (sg_spotifyTask && ![sg_spotifyTaskTrack isEqualToString:trackID]) {
        [sg_spotifyTask cancel];
        sg_spotifyTask = nil;
        sg_spotifyTaskTrack = nil;
    }
    [sg_requested addObject:trackID];
    [sg_asking addObject:trackID];
    @synchronized (sg_spotifyAsking) { [sg_spotifyAsking addObject:trackID]; }
    @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted removeObject:trackID]; }
    if ([trackID isEqualToString:SGKaraokePlayingTrack()]) SGLyricsNotifyStatusChange();
    NSString *address = [NSString stringWithFormat:@"https://spclient.wg.spotify.com/color-lyrics/v2/track/%@?format=json&vocalRemoval=false&market=from_token", trackID];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:address]];
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:name];
    }];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    // The mod's own, so LyricsHook's request hook does not send it to the donor.
    [NSURLProtocol setProperty:@YES forKey:SGLyricsOwnRequestKey inRequest:request];
    __block NSURLSessionDataTask *task = nil;
    task = [SGLyricsSharedURLSession() dataTaskWithRequest:request completionHandler:^(NSData *body, NSURLResponse *response, NSError *error) {
        BOOL cancelled = ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled);
        NSArray<SGKaraokeLine *> *lines = cancelled ? nil : SGKaraokeLinesFromBody(body);
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (!cancelled) {
            SGLog(@"karaoke: fetched lyrics for %@: status %ld, %lu lines (%@), error %@", trackID,
                  (long)status, (unsigned long)lines.count,
                  SGKaraokeLinesTiming(lines) == SGKaraokeTimingNone ? @"untimed" : @"line timed", error);
        }
        // A refused authorization is lost too: the captured one may have expired, and Spotify's next
        // spclient request brings a fresh one.
        BOOL lost = !cancelled && (SGLyricsReplyFailed(response, error) || status == 401 || status == 403);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (sg_spotifyTask == task) {
                sg_spotifyTask = nil;
                sg_spotifyTaskTrack = nil;
            }
            @synchronized (sg_spotifyAsking) { [sg_spotifyAsking removeObject:trackID]; }
            if (cancelled) {
                [sg_asking removeObject:trackID];
                [sg_requested removeObject:trackID];
                return;
            }
            BOOL isCurrentTrack = [trackID isEqualToString:SGKaraokePlayingTrack()];
            if (lost) {
                askAgainLater(trackID);
                if (isCurrentTrack) SGLyricsNotifyStatusChange();
                return;
            }
            [sg_asking removeObject:trackID];
            [sg_losses removeObjectForKey:trackID];
            if (!lines) {
                @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted addObject:trackID]; }
                if (isCurrentTrack) SGLyricsNotifyStatusChange();
                return;
            }
            @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted removeObject:trackID]; }
            // Asked after the chain found plain text only: Spotify's replace it only when they are timed.
            NSArray<SGKaraokeLine *> *kept = sg_lyrics[trackID];
            if (kept && SGKaraokeLinesTiming(kept) <= SGKaraokeLinesTiming(lines)) {
                if (isCurrentTrack) SGLyricsNotifyStatusChange();
                return;
            }
            keep(trackID, lines);
            SGLyricsSetCredit(trackID, @"Spotify");
            SGSpicyLyricDocument *spotifyDoc = SGSpicyDocumentFromKaraokeLines(trackID, lines, @"spotify", @"Spotify", nil);
            if (spotifyDoc) {
                SGSpicyKeepDocument(trackID, spotifyDoc);
                SGLyricsSetAttribution(trackID, spotifyDoc.attributionFooterText);
            }
            if (isCurrentTrack) SGLyricsNotifyStatusChange();
        });
    }];
    sg_spotifyTask = task;
    sg_spotifyTaskTrack = trackID;
    [task resume];
}

void SGKaraokeAskSpotifyForTiming(NSString *trackID) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!trackID || [sg_requested containsObject:trackID]) return;
        requestFromSpotify(trackID);
    });
}

void SGKaraokeRequestLyrics(NSString *trackID) {
    if (!trackID || sg_lyrics[trackID] || [sg_requested containsObject:trackID]) return;
    if (!sg_ownSources) {
        requestFromSpotify(trackID);
        return;
    }
    [sg_requested addObject:trackID];
    [sg_asking addObject:trackID];
    SGLyricsNotifyStatusChange();
    SGLyricsFetch(trackID, ^(SGLyricsResult *lyrics) {
        [sg_asking removeObject:trackID];
        BOOL isCurrentTrack = [trackID isEqualToString:SGKaraokePlayingTrack()];
        if (lyrics.karaokeLines) {
            keep(trackID, lyrics.karaokeLines);   // on the main queue, where the fetch answers
            SGLyricsSetCredit(trackID, lyrics.provider);
            SGSpicyLyricDocument *doc = lyrics.spicyDocument ?: SGSpicyDocumentFromKaraokeLines(trackID, lyrics.karaokeLines, lyrics.providerKey ?: @"prism", lyrics.provider ?: @"Prism", lyrics.mapperCredit);
            if (doc) {
                SGSpicyKeepDocument(trackID, doc);
                SGLyricsSetAttribution(trackID, doc.attributionFooterText);
            }
            if (isCurrentTrack) SGLyricsNotifyStatusChange();
            // Plain text is shown while Spotify is asked whether it has the song timed.
            if (SGKaraokeLinesTiming(lyrics.karaokeLines) != SGKaraokeTimingNone) return;
        }
        [sg_requested removeObject:trackID];
        if (!isCurrentTrack) return;
        // Never query Spotify spclient if the track is a confirmed instrumental (0 network requests on cached instrumentals).
        if (SGLyricsIsInstrumentalForTrack(trackID)) {
            SGLyricsNotifyStatusChange();
            return;
        }
        requestFromSpotify(trackID);
    });
}

void SGKaraokeResetTrackForRefetch(NSString *trackID) {
    if (!trackID.length) return;
    void (^resetBlock)(void) = ^{
        if (sg_spotifyTask && [sg_spotifyTaskTrack isEqualToString:trackID]) {
            [sg_spotifyTask cancel];
            sg_spotifyTask = nil;
            sg_spotifyTaskTrack = nil;
        }
        if ([sg_pendingSpotifyTrack isEqualToString:trackID]) {
            sg_pendingSpotifyTrack = nil;
        }
        [sg_lyrics removeObjectForKey:trackID];
        [sg_requested removeObject:trackID];
        [sg_asking removeObject:trackID];
        [sg_losses removeObjectForKey:trackID];
        @synchronized (sg_spotifyAsking) { [sg_spotifyAsking removeObject:trackID]; }
        @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted removeObject:trackID]; }
    };
    if (NSThread.isMainThread) resetBlock();
    else dispatch_async(dispatch_get_main_queue(), resetBlock);
}

void SGKaraokeForceSpotifyForTrack(NSString *trackID) {
    if (!trackID.length) return;
    void (^go)(void) = ^{
        SGKaraokeResetTrackForRefetch(trackID);
        requestFromSpotify(trackID);
    };
    if (NSThread.isMainThread) go();
    else dispatch_async(dispatch_get_main_queue(), go);
}

void SGKaraokeCancelFetchForTrack(NSString *trackID) {
    if (!trackID.length) return;
    void (^cancelBlock)(void) = ^{
        if (sg_spotifyTask && [sg_spotifyTaskTrack isEqualToString:trackID]) {
            [sg_spotifyTask cancel];
            sg_spotifyTask = nil;
            sg_spotifyTaskTrack = nil;
        }
        if ([sg_pendingSpotifyTrack isEqualToString:trackID]) {
            sg_pendingSpotifyTrack = nil;
        }
        [sg_asking removeObject:trackID];
        [sg_requested removeObject:trackID];
        @synchronized (sg_spotifyAsking) { [sg_spotifyAsking removeObject:trackID]; }
        SGLyricsCancelFetchForTrack(trackID);
    };
    if (NSThread.isMainThread) cancelBlock();
    else dispatch_async(dispatch_get_main_queue(), cancelBlock);
}

BOOL SGKaraokeIsFetchingSpotify(NSString *trackID) {
    if (!trackID.length || !sg_spotifyAsking) return NO;
    @synchronized (sg_spotifyAsking) {
        return [sg_spotifyAsking containsObject:trackID];
    }
}

BOOL SGKaraokeDidExhaustSpotify(NSString *trackID) {
    if (!trackID.length || !sg_spotifyExhausted) return NO;
    @synchronized (sg_spotifyExhausted) {
        return [sg_spotifyExhausted containsObject:trackID];
    }
}

void SGKaraokeClearMemoryCache(void) {
    void (^clearBlock)(void) = ^{
        [sg_lyrics removeAllObjects];
        [sg_requested removeAllObjects];
        [sg_asking removeAllObjects];
        [sg_losses removeAllObjects];
        if (sg_spotifyTask) {
            [sg_spotifyTask cancel];
            sg_spotifyTask = nil;
            sg_spotifyTaskTrack = nil;
        }
        sg_pendingSpotifyTrack = nil;
        @synchronized (sg_spotifyAsking) { [sg_spotifyAsking removeAllObjects]; }
        @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted removeAllObjects]; }
    };
    if (NSThread.isMainThread) clearBlock();
    else dispatch_async(dispatch_get_main_queue(), clearBlock);
}

void SGKaraokeRefreshIfNeeded(void) {
    void (^refreshBlock)(void) = ^{
        if (!sg_lyrics) return;
        SPTPlayerState *state = playerState();
        SPTPlayerTrack *track = state.track;
        NSString *trackID = track ? idOf(track) : SGKaraokePlayingTrack();
        if (!trackID.length) return;
        if (track) {
            sg_lastSeen = track;
            sg_lastSeenID = trackID;
            SGKaraokeRememberTrack(track);
        }
        if (sg_lyrics[trackID].count > 0 || [sg_asking containsObject:trackID]) return;
        [sg_requested removeObject:trackID];
        @synchronized (sg_spotifyExhausted) { [sg_spotifyExhausted removeObject:trackID]; }
        SGKaraokeRequestLyrics(trackID);
    };
    if (NSThread.isMainThread) refreshBlock();
    else dispatch_async(dispatch_get_main_queue(), refreshBlock);
}

id SGKaraokePlayer(void) {
    return sg_player;
}

static SPTPlayerState *playerState(void) {
    id player = sg_player;
    return [player respondsToSelector:@selector(state)] ? [(id<SPTPlayer>)player state] : nil;
}

NSString *SGKaraokePlayingTrack(void) {
    id uri = playerState().track.URI;
    NSString *text = [uri isKindOfClass:NSURL.class] ? ((NSURL *)uri).absoluteString : [uri description];
    return [text hasPrefix:@"spotify:track:"] ? [text substringFromIndex:@"spotify:track:".length] : nil;
}

NSInteger SGKaraokePositionMs(void) {
    SPTPlayerState *state = playerState();
    if (!state) return -1;
    return (NSInteger)((state.isPaused ? state.positionAsOfTimestamp : state.position) * 1000);
}

void SGKaraokeSeek(NSInteger ms) {
    id player = sg_player;
    if (![player respondsToSelector:@selector(seekTo:)]) return;
    [(id<SPTPlayer>)player seekTo:ms / 1000.0];
}

static NSString *idOf(SPTPlayerTrack *track) {
    id uri = track.URI;
    NSString *text = [uri isKindOfClass:NSURL.class] ? ((NSURL *)uri).absoluteString : [uri description];
    return [text hasPrefix:@"spotify:track:"] ? [text substringFromIndex:@"spotify:track:".length] : nil;
}

// Tracks come in from the player and from every list that reads their metadata, so when the table
// is full it is emptied, all but the track playing, whose name the next lyrics request needs.
static void remember(SPTPlayerTrack *track, NSString *trackID) {
    @synchronized (sg_seenTracks) {
        if (sg_seenTracks.count >= kSeenTracks) {
            [sg_seenTracks removeAllObjects];
            SPTPlayerTrack *playing = sg_lastSeen;
            NSString *playingID = playing ? idOf(playing) : nil;
            if (playingID) sg_seenTracks[playingID] = playing;
        }
        sg_seenTracks[trackID] = track;
    }
}

SPTPlayerTrack *SGKaraokeTrackFor(NSString *trackID) {
    if (!trackID) return nil;
    @synchronized (sg_seenTracks) { return sg_seenTracks[trackID]; }
}

void SGKaraokeRememberTrack(SPTPlayerTrack *track) {
    if (!sg_seenTracks) return;
    NSString *trackID = idOf(track);
    if (trackID) remember(track, trackID);
}

// With a source of the mod's on, the walk for a track starts the moment the player moves to it and,
// for the track after it, while this one still plays: Spotify asks for a track's lyrics within a
// beat of starting it and gives its card list about a second to load, so an answer that is already
// in is what puts the card there. The track is named here, so no walk waits for a name.
// Strict 350ms track-change debounce so rapid skipping never fires overlapping lyrics waterfalls
// or spawns Swift Concurrency storms for abandoned tracks.
static NSUInteger sg_prefetchGen;
static dispatch_block_t sg_trackDebounceBlock;

static void cancelPendingKaraokeDebounce(void) {
    sg_prefetchGen++;
    if (sg_trackDebounceBlock) {
        dispatch_block_cancel(sg_trackDebounceBlock);
        sg_trackDebounceBlock = nil;
    }
}

static void prefetch(SPTPlayerTrack *track, NSString *trackID, SPTPlayerState *state) {
    if (!sg_ownSources) return;
    cancelPendingKaraokeDebounce();
    SPTPlayerTrack *next = upNextIn(state);
    NSString *nextID = idOf(next);
    if (nextID && ![nextID isEqualToString:trackID]) remember(next, nextID);

    // If lyrics for this track are already warm in memory, don't delay; otherwise debounce 350ms.
    if (sg_lyrics[trackID].count > 0) return;

    NSUInteger gen = ++sg_prefetchGen;
    uint64_t trackGen = SGTrackGeneration();
    NSString *tidCopy = [trackID copy];
    NSString *nextCopy = (nextID && ![nextID isEqualToString:trackID]) ? [nextID copy] : nil;

    dispatch_block_t work = dispatch_block_create(0, ^{
        if (gen != sg_prefetchGen || SGTrackGeneration() != trackGen) return;
        sg_trackDebounceBlock = nil;
        if (SGAppIsBackgrounded()) return;
        SGLyricsPrefetch(tidCopy);
        if (nextCopy.length) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (gen != sg_prefetchGen || SGTrackGeneration() != trackGen || SGAppIsBackgrounded()) return;
                // Only prefetch upNext once current track isn't actively saturating the single pipeline.
                if (!SGLyricsIsFetchingForTrack(tidCopy)) {
                    SGLyricsPrefetch(nextCopy);
                }
            });
        }
    });
    sg_trackDebounceBlock = work;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), work);
}

%hook SPTEsperantoPlayer
- (id)state {
    if (!sg_player) sg_player = self;
    SPTPlayerState *state = %orig;
    SPTPlayerTrack *track = state.track;
    if (track && track != sg_lastSeen) {
        sg_lastSeen = track;
        NSString *trackID = idOf(track);
        if (trackID && ![trackID isEqualToString:sg_lastSeenID]) {
            NSString *prevID = sg_lastSeenID;
            sg_lastSeenID = trackID;
            NSString *fullURI = SGURIString(track.URI) ?: [@"spotify:track:" stringByAppendingString:trackID];
            SGTrackGenerationNoteURI(fullURI);
            cancelPendingKaraokeDebounce();
            if (prevID.length) SGKaraokeCancelFetchForTrack(prevID);
            SGLyricsCancelAllFetchesExcept(trackID);
            remember(track, trackID);
            prefetch(track, trackID, state);
        }
    }
    return state;
}
%end

%hook SPTDataLoaderService
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    received(session, task, data);
    %orig;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    completed(task, error);
    %orig;
}
%end

%hook _TtC26Connectivity_HttpClientKit20HttpClientURLSession
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    received(session, task, data);
    %orig;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    completed(task, error);
    %orig;
}
%end

%ctor {
    // The sources that search by name learn the name from the player, so the player is caught
    // whenever one is on, not only for the redesign's lyrics and the lock screen.
    if (!SGRedesignedUI() && !SGFlag(SGKeyLockScreenLyrics, NO) && !SGLyricsEnabled()) return;
    sg_seenTracks = [NSMutableDictionary dictionary];
    sg_lyrics = [NSMutableDictionary dictionary];
    sg_requested = [NSMutableSet set];
    sg_asking = [NSMutableSet set];
    sg_spotifyAsking = [NSMutableSet set];
    sg_spotifyExhausted = [NSMutableSet set];
    sg_losses = [NSMutableDictionary dictionary];
    sg_ownSources = SGLyricsEnabled();
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        SGKaraokeRefreshIfNeeded();
    }];
    %init;
    SGLog(@"karaoke: on");
    SGRequireClasses(@[
        @"SPTEsperantoPlayer", @"SPTPlayerState",
        @"SPTDataLoaderService", @"_TtC26Connectivity_HttpClientKit20HttpClientURLSession",
    ]);
}

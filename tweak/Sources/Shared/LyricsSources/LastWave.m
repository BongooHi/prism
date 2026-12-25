// LastWave Lyrics API (clashgram.org/v1/lyrics): open catalog supporting Spotify Track ID, ISRC,
// and title/artist lookups for word-synced JSON/TTML and line-synced LRC.
// Identifies Prism via an explicit User-Agent header per LastWave guidelines.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"

static NSString *const kLastWaveAPI = @"https://clashgram.org/v1/lyrics";
static const NSInteger kLastWaveLengthSlack = 5;

static NSDictionary<NSString *, NSString *> *lastWaveHeaders(void) {
    return @{
        @"User-Agent": @"Prism/" @SG_VERSION @" (https://github.com/BongooHi/prism)",
        @"Accept": @"application/json",
    };
}

static void parseLastWavePayload(id root, SGLyricsQuery *query, BOOL enforceDuration, void (^done)(SGLyricsResult *result)) {
    if (![root isKindOfClass:NSDictionary.class]) {
        done(nil);
        return;
    }
    NSDictionary *dict = (NSDictionary *)root;
    if (enforceDuration && query.seconds > 0) {
        NSInteger durMs = SGLyricsInteger(dict[@"durationMs"]);
        NSInteger durSec = durMs > 0 ? durMs / 1000 : (NSInteger)llround(SGLyricsDouble(dict[@"duration"]));
        if (durSec > 0 && labs(durSec - query.seconds) > kLastWaveLengthSlack) {
            SGLog(@"lastwave: skipping duration mismatch (%lds vs %lds) for %@", (long)durSec, (long)query.seconds, query.title);
            done(nil);
            return;
        }
    }
    NSString *trackID = query.trackID;
    NSString *lang = SGLyricsTranslationLanguage();
    SGLyricsRunOffMain(^{
        NSData *rawData = [NSJSONSerialization isValidJSONObject:dict]
            ? [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil] : nil;
        NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:trackID ?: @""];
        SGSpicyLyricDocument *doc = rawData.length
            ? [SGSpicyLyricsParser parseJSON:rawData trackURI:trackURI sourceId:@"lastwave" sourceName:@"LastWave" preferredTranslationLang:lang]
            : nil;
        SGLyricsResult *result = SGLyricsResultFromSpicyDocument(doc);
        if (result) {
            SGLog(@"lastwave: %@ yielded %lu %@ lines", trackID ?: query.title,
                  (unsigned long)result.karaokeLines.count, result.wordTimed ? @"word" : @"line");
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(result); });
    });
}

SGLyricsAsk SGLastWaveAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    NSDictionary<NSString *, NSString *> *headers = lastWaveHeaders();
    NSString *trackID = query.trackID;

    void (^byMetadata)(void) = ^{
        if (!query.title.length || !query.artist.length) {
            done(nil);
            return;
        }
        NSMutableDictionary<NSString *, NSString *> *params = [NSMutableDictionary dictionaryWithDictionary:@{
            @"title": query.title,
            @"artist": query.artist,
        }];
        if (query.seconds > 0) params[@"duration"] = @(query.seconds).stringValue;
        SGLyricsGetJSONForTrack(trackID, SGLyricsURL(kLastWaveAPI, params), headers, NO, ^(id root, __unused NSInteger status) {
            parseLastWavePayload(root, query, YES, done);
        });
    };

    void (^byISRC)(void) = ^{
        if (!query.isrc.length) {
            byMetadata();
            return;
        }
        NSURL *url = SGLyricsURL(kLastWaveAPI, @{@"isrc": query.isrc});
        SGLyricsGetJSONForTrack(trackID, url, headers, NO, ^(id root, __unused NSInteger status) {
            parseLastWavePayload(root, query, NO, ^(SGLyricsResult *res) {
                if (res) { done(res); return; }
                byMetadata();
            });
        });
    };

    if (trackID.length) {
        NSURL *url = SGLyricsURL(kLastWaveAPI, @{@"spotify_id": trackID});
        SGLyricsGetJSONForTrack(trackID, url, headers, NO, ^(id root, __unused NSInteger status) {
            parseLastWavePayload(root, query, NO, ^(SGLyricsResult *res) {
                if (res) { done(res); return; }
                byISRC();
            });
        });
        return;
    }

    byISRC();
};

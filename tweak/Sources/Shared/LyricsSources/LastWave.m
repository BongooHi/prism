// LastWave Lyrics API (clashgram.org/v1/lyrics): open catalog supporting Spotify Track ID, ISRC,
// and title/artist lookups for word-synced JSON/TTML and line-synced LRC.
// Identifies Prism via an explicit User-Agent header per LastWave guidelines. Parsed off-main
// directly from raw NSData (no double JSON roundtrip).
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

static SGLyricsResult *parseLastWaveDataOffMain(NSData *body, SGLyricsQuery *query, BOOL enforceDuration, NSString *lang) {
    if (!body.length) return nil;
    if (enforceDuration && query.seconds > 0) {
        id root = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
        NSDictionary *dict = [root isKindOfClass:NSDictionary.class] ? (NSDictionary *)root : nil;
        if (dict) {
            NSInteger durMs = SGLyricsInteger(dict[@"durationMs"]);
            NSInteger durSec = durMs > 0 ? durMs / 1000 : (NSInteger)llround(SGLyricsDouble(dict[@"duration"]));
            if (durSec > 0 && labs(durSec - query.seconds) > kLastWaveLengthSlack) {
                SGLog(@"lastwave: skipping duration mismatch (%lds vs %lds) for %@", (long)durSec, (long)query.seconds, query.title);
                return nil;
            }
        }
    }
    NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:query.trackID ?: @""];
    SGSpicyLyricDocument *doc = [SGSpicyLyricsParser parseJSON:body trackURI:trackURI sourceId:@"lastwave" sourceName:@"LastWave" preferredTranslationLang:lang];
    SGLyricsResult *result = SGLyricsResultFromSpicyDocument(doc);
    if (result) {
        SGLog(@"lastwave: %@ yielded %lu %@ lines", query.trackID ?: query.title,
              (unsigned long)result.karaokeLines.count, result.wordTimed ? @"word" : @"line");
    }
    return result;
}

SGLyricsAsk SGLastWaveAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    NSDictionary<NSString *, NSString *> *headers = lastWaveHeaders();
    NSString *trackID = query.trackID;
    NSString *lang = SGLyricsTranslationLanguage();

    void (^byMetadata)(void) = ^{
        if (!query.title.length || !query.artist.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
            return;
        }
        NSMutableDictionary<NSString *, NSString *> *params = [NSMutableDictionary dictionaryWithDictionary:@{
            @"title": query.title,
            @"artist": query.artist,
        }];
        if (query.seconds > 0) params[@"duration"] = @(query.seconds).stringValue;
        SGLyricsGetDataForTrack(trackID, SGLyricsURL(kLastWaveAPI, params), headers, NO, ^(NSData *body, __unused NSInteger status) {
            SGLyricsResult *res = parseLastWaveDataOffMain(body, query, YES, lang);
            dispatch_async(dispatch_get_main_queue(), ^{ done(res); });
        });
    };

    void (^byISRC)(void) = ^{
        if (!query.isrc.length) {
            byMetadata();
            return;
        }
        NSURL *url = SGLyricsURL(kLastWaveAPI, @{@"isrc": query.isrc});
        SGLyricsGetDataForTrack(trackID, url, headers, NO, ^(NSData *body, NSInteger status) {
            if (status == NSURLErrorCancelled) {
                dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
                return;
            }
            SGLyricsResult *res = parseLastWaveDataOffMain(body, query, NO, lang);
            if (res) {
                dispatch_async(dispatch_get_main_queue(), ^{ done(res); });
                return;
            }
            byMetadata();
        });
    };

    if (trackID.length) {
        NSURL *url = SGLyricsURL(kLastWaveAPI, @{@"spotify_id": trackID});
        SGLyricsGetDataForTrack(trackID, url, headers, NO, ^(NSData *body, NSInteger status) {
            if (status == NSURLErrorCancelled) {
                dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
                return;
            }
            SGLyricsResult *res = parseLastWaveDataOffMain(body, query, NO, lang);
            if (res) {
                dispatch_async(dispatch_get_main_queue(), ^{ done(res); });
                return;
            }
            byISRC();
        });
        return;
    }

    byISRC();
};

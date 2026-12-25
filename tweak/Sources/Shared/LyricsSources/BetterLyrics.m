// BetterLyrics public cache provider (api.betterlyrics.org/ttml/getLyrics & /getLyrics).
// Strictly keyless cache hits only: skips HTTP 401 (cache miss requiring auth) and 429 (rate limit)
// silently without marking the waterfall as failed.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"

static NSString *const kBetterTTMLAPI = @"https://api.betterlyrics.org/ttml/getLyrics";
static NSString *const kBetterLegacyAPI = @"https://api.betterlyrics.org/getLyrics";

static NSDictionary<NSString *, NSString *> *betterHeaders(void) {
    return @{
        @"User-Agent": @"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)",
        @"Accept": @"application/json",
    };
}

static void parseBetterPayload(id root, SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    if (![root isKindOfClass:NSDictionary.class]) {
        done(nil);
        return;
    }
    NSDictionary *dict = (NSDictionary *)root;
    NSString *trackID = query.trackID;
    NSString *lang = SGLyricsTranslationLanguage();
    SGLyricsRunOffMain(^{
        NSData *rawData = [NSJSONSerialization isValidJSONObject:dict]
            ? [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil] : nil;
        NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:trackID ?: @""];
        SGSpicyLyricDocument *doc = rawData.length
            ? [SGSpicyLyricsParser parseJSON:rawData trackURI:trackURI sourceId:@"betterlyrics" sourceName:@"BetterLyrics" preferredTranslationLang:lang]
            : nil;
        SGLyricsResult *result = SGLyricsResultFromSpicyDocument(doc);
        if (result) {
            SGLog(@"betterlyrics: cache hit for %@ by %@ (%lu %@ lines)", query.title, query.artist,
                  (unsigned long)result.karaokeLines.count, result.wordTimed ? @"syllable" : @"line");
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(result); });
    });
}

SGLyricsAsk SGBetterLyricsAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    if (!query.title.length || !query.artist.length) {
        done(nil);
        return;
    }
    NSMutableDictionary<NSString *, NSString *> *params = [NSMutableDictionary dictionaryWithDictionary:@{
        @"s": query.title,
        @"a": query.artist,
    }];
    if (query.seconds > 0) params[@"d"] = @(query.seconds).stringValue;
    if (query.album.length) params[@"al"] = query.album;

    NSString *trackID = query.trackID;
    NSDictionary<NSString *, NSString *> *headers = betterHeaders();

    SGLyricsGetJSONForTrack(trackID, SGLyricsURL(kBetterTTMLAPI, params), headers, YES, ^(id root, NSInteger statusCode) {
        // Keyless cache hits only: immediately skip 401/429 without hitting secondary endpoint.
        if (statusCode == 401 || statusCode == 429) {
            done(nil);
            return;
        }
        if (root) {
            parseBetterPayload(root, query, ^(SGLyricsResult *res) {
                if (res) { done(res); return; }
                SGLyricsGetJSONForTrack(trackID, SGLyricsURL(kBetterLegacyAPI, params), headers, YES, ^(id fallbackRoot, NSInteger fallbackStatus) {
                    if (fallbackStatus == 401 || fallbackStatus == 429 || !fallbackRoot) {
                        done(nil);
                        return;
                    }
                    parseBetterPayload(fallbackRoot, query, done);
                });
            });
            return;
        }
        SGLyricsGetJSONForTrack(trackID, SGLyricsURL(kBetterLegacyAPI, params), headers, YES, ^(id fallbackRoot, NSInteger fallbackStatus) {
            if (fallbackStatus == 401 || fallbackStatus == 429 || !fallbackRoot) {
                done(nil);
                return;
            }
            parseBetterPayload(fallbackRoot, query, done);
        });
    });
};

// BetterLyrics public cache provider (api.betterlyrics.org/ttml/getLyrics & /getLyrics).
// Strictly keyless cache hits only: skips HTTP 401 (cache miss requiring auth) and 429 (rate limit)
// silently without marking the waterfall as failed. Parsed off-main directly from raw NSData.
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

static SGLyricsResult *parseBetterDataOffMain(NSData *body, SGLyricsQuery *query, NSString *lang) {
    if (!body.length) return nil;
    NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:query.trackID ?: @""];
    SGSpicyLyricDocument *doc = [SGSpicyLyricsParser parseJSON:body trackURI:trackURI sourceId:@"betterlyrics" sourceName:@"BetterLyrics" preferredTranslationLang:lang];
    SGLyricsResult *result = SGLyricsResultFromSpicyDocument(doc);
    if (result) {
        SGLog(@"betterlyrics: cache hit for %@ by %@ (%lu %@ lines)", query.title, query.artist,
              (unsigned long)result.karaokeLines.count, result.wordTimed ? @"syllable" : @"line");
    }
    return result;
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
    NSString *lang = SGLyricsTranslationLanguage();

    SGLyricsGetDataForTrack(trackID, SGLyricsURL(kBetterTTMLAPI, params), headers, YES, ^(NSData *body, NSInteger statusCode) {
        // Keyless cache hits only: immediately skip 401/429 or cancelled fetches without hitting secondary endpoint.
        if (statusCode == 401 || statusCode == 429 || statusCode == NSURLErrorCancelled) {
            dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
            return;
        }
        SGLyricsResult *res = parseBetterDataOffMain(body, query, lang);
        if (res) {
            dispatch_async(dispatch_get_main_queue(), ^{ done(res); });
            return;
        }
        SGLyricsGetDataForTrack(trackID, SGLyricsURL(kBetterLegacyAPI, params), headers, YES, ^(NSData *fallbackBody, NSInteger fallbackStatus) {
            if (fallbackStatus == 401 || fallbackStatus == 429 || !fallbackBody.length) {
                dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
                return;
            }
            SGLyricsResult *fallbackRes = parseBetterDataOffMain(fallbackBody, query, lang);
            dispatch_async(dispatch_get_main_queue(), ^{ done(fallbackRes); });
        });
    });
};

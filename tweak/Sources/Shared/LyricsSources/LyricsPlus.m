// Lyrics+ (KPOE syllable & word-synced lyrics aggregator via lyricsplus.binimum.org).
// Keyless GET /v2/lyrics/get returning structured KPOE JSON with syllable timings, duet singer
// tags, background vocals, and songwriter metadata. Parsed off-main directly from raw NSData.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"

static NSString *const kLyricsPlusAPI = @"https://lyricsplus.binimum.org/v2/lyrics/get";
static const NSInteger kLyricsPlusLengthSlack = 5;

static NSDictionary<NSString *, NSString *> *lyricsPlusHeaders(void) {
    return @{
        @"User-Agent": @"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)",
        @"Accept": @"application/json",
    };
}

static NSInteger parseTotalDurationSec(id raw) {
    if ([raw isKindOfClass:NSNumber.class]) return (NSInteger)llround([(NSNumber *)raw doubleValue]);
    if (![raw isKindOfClass:NSString.class]) return 0;
    NSInteger ms = [SGSpicyLyricsParser parseClockMs:(NSString *)raw];
    return ms > 0 ? ms / 1000 : 0;
}

SGLyricsAsk SGLyricsPlusAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    if (!query.title.length || !query.artist.length) {
        done(nil);
        return;
    }
    NSMutableDictionary<NSString *, NSString *> *params = [NSMutableDictionary dictionaryWithDictionary:@{
        @"title": query.title,
        @"artist": query.artist,
        @"source": @"apple,lyricsplus,musixmatch,spotify",
    }];
    if (query.album.length) params[@"album"] = query.album;
    if (query.seconds > 0) params[@"duration"] = @(query.seconds).stringValue;

    NSURL *url = SGLyricsURL(kLyricsPlusAPI, params);
    NSString *trackID = query.trackID;
    NSInteger wantSec = query.seconds;
    NSString *lang = SGLyricsTranslationLanguage();

    SGLyricsGetDataForTrack(trackID, url, lyricsPlusHeaders(), NO, ^(NSData *body, __unused NSInteger statusCode) {
        if (!body.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
            return;
        }
        if (wantSec > 0) {
            id root = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
            NSDictionary *dict = [root isKindOfClass:NSDictionary.class] ? (NSDictionary *)root : nil;
            NSDictionary *meta = [dict[@"metadata"] isKindOfClass:NSDictionary.class] ? dict[@"metadata"] : nil;
            NSInteger totalSec = parseTotalDurationSec(meta[@"totalDuration"]);
            if (totalSec > 0 && labs(totalSec - wantSec) > kLyricsPlusLengthSlack) {
                SGLog(@"lyricsplus: skipping duration mismatch (%lds vs %lds) for %@", (long)totalSec, (long)wantSec, query.title);
                dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
                return;
            }
        }
        NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:trackID ?: @""];
        SGSpicyLyricDocument *doc = [SGSpicyLyricsParser parseJSON:body trackURI:trackURI sourceId:@"lyricsplus" sourceName:@"Lyrics+" preferredTranslationLang:lang];
        SGLyricsResult *result = SGLyricsResultFromSpicyDocument(doc);
        if (result) {
            SGLog(@"lyricsplus: %@ by %@ yielded %lu %@ lines", query.title, query.artist,
                  (unsigned long)result.karaokeLines.count, result.wordTimed ? @"syllable" : @"line");
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(result); });
    });
};

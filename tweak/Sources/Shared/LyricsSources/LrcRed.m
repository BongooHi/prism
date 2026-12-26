// LRC.RED: ISRC & metadata-indexed Apple Music word-synced TTML archive (lrc.red).
// Distinct from legacy BiniLyrics (lyrics-api.binimum.org).
// Tries direct ISRC lookup (/s/{ISRC}.ttml) first; falls back to /search.json?q=... with
// duration & metadata matching when ISRC is missing or unindexed.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"

static NSString *const kLrcRedBase = @"https://lrc.red/s/";
static NSString *const kLrcRedSearch = @"https://lrc.red/search.json";
static const NSInteger kLrcRedLengthSlack = 4;

static NSDictionary<NSString *, NSString *> *lrcRedHeaders(void) {
    return @{
        @"User-Agent": @"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)",
        @"Accept": @"application/ttml+xml, application/json, text/plain, */*",
    };
}

static NSString *normLrcRed(NSString *s) {
    if (!s.length) return @"";
    NSString *folded = [[s lowercaseString] stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:NSLocale.currentLocale];
    NSMutableString *out = [NSMutableString stringWithCapacity:folded.length];
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    for (NSUInteger i = 0; i < folded.length; i++) {
        unichar c = [folded characterAtIndex:i];
        if ([alnum characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return out;
}

static NSString *bestISRCHit(id root, SGLyricsQuery *query) {
    NSArray *hits = [root isKindOfClass:NSDictionary.class] ? root[@"hits"] : nil;
    if (![hits isKindOfClass:NSArray.class] || !hits.count) return nil;

    NSString *wantTitle = normLrcRed(query.title);
    NSString *leadArtist = [query.artist componentsSeparatedByString:@" feat"].firstObject ?: query.artist;
    leadArtist = [leadArtist componentsSeparatedByString:@","].firstObject ?: leadArtist;
    NSString *wantArtist = normLrcRed(leadArtist);
    NSString *wantAlbum = normLrcRed(query.album);

    NSString *bestISRC = nil;
    NSInteger bestScore = NSIntegerMin;

    for (NSDictionary *hit in hits) {
        if (![hit isKindOfClass:NSDictionary.class]) continue;
        NSString *isrc = SGLyricsString(hit[@"isrc"]);
        if (!isrc.length) continue;

        NSInteger dur = (NSInteger)llround(SGLyricsDouble(hit[@"duration"]));
        NSInteger diff = (query.seconds > 0 && dur > 0) ? labs(dur - query.seconds) : 0;
        if (query.seconds > 0 && dur > 0 && diff > kLrcRedLengthSlack) continue;

        NSString *candTitle = normLrcRed(SGLyricsString(hit[@"title"]));
        NSString *candArtist = normLrcRed(SGLyricsString(hit[@"artist"]));
        NSString *candAlbum = normLrcRed(SGLyricsString(hit[@"album"]));

        if (wantArtist.length && candArtist.length &&
            ![candArtist containsString:wantArtist] && ![wantArtist containsString:candArtist]) {
            continue;
        }

        NSInteger score = 100 - diff * 12;
        if (wantTitle.length && [candTitle isEqualToString:wantTitle]) score += 40;
        else if (wantTitle.length && ([candTitle containsString:wantTitle] || [wantTitle containsString:candTitle])) score += 15;
        else if (wantTitle.length) continue;

        if (wantAlbum.length && candAlbum.length &&
            ([candAlbum isEqualToString:wantAlbum] || [candAlbum containsString:wantAlbum])) {
            score += 20;
        }

        if (score > bestScore) {
            bestScore = score;
            bestISRC = isrc;
        }
    }
    return bestISRC;
}

static void fetchTTMLForISRC(SGLyricsQuery *query, NSString *isrc, void (^done)(SGLyricsResult *result, BOOL cancelled)) {
    NSString *cleanISRC = [[isrc stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] uppercaseString];
    if (!cleanISRC.length) {
        done(nil, NO);
        return;
    }
    NSString *escaped = [cleanISRC stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@.ttml", kLrcRedBase, escaped]];
    NSString *trackID = query.trackID;
    SGLyricsGetTextForTrack(trackID, url, lrcRedHeaders(), NO, ^(NSString *xml, NSInteger statusCode) {
        if (statusCode == NSURLErrorCancelled) {
            done(nil, YES);
            return;
        }
        if (!xml.length || ![xml containsString:@"<tt"]) {
            done(nil, NO);
            return;
        }
        SGLyricsRunOffMain(^{
            SGSpicyLyricDocument *doc = SGTTMLDocument(xml, trackID, @"lrcred", @"LRC.RED");
            SGLyricsResult *result = SGLyricsResultFromSpicyDocument(doc);
            if (result && !result.isrc.length) result.isrc = cleanISRC;
            if (result) {
                SGLog(@"lrcred: %@ (%@) yielded %lu %@ lines", trackID, cleanISRC,
                      (unsigned long)result.karaokeLines.count, result.wordTimed ? @"syllable" : @"line");
            }
            dispatch_async(dispatch_get_main_queue(), ^{ done(result, NO); });
        });
    });
}

SGLyricsAsk SGLrcRedAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    void (^searchAndFetch)(void) = ^{
        if (!query.title.length || !query.artist.length) {
            done(nil);
            return;
        }
        NSString *leadArtist = [query.artist componentsSeparatedByString:@" feat"].firstObject ?: query.artist;
        NSString *q = [NSString stringWithFormat:@"%@ %@", query.title, leadArtist];
        NSURL *searchURL = SGLyricsURL(kLrcRedSearch, @{@"q": q});
        SGLyricsGetJSONForTrack(query.trackID, searchURL, lrcRedHeaders(), NO, ^(id root, NSInteger statusCode) {
            if (statusCode == NSURLErrorCancelled) {
                done(nil);
                return;
            }
            NSString *matchedISRC = bestISRCHit(root, query);
            if (!matchedISRC.length || (query.isrc.length && [matchedISRC caseInsensitiveCompare:query.isrc] == NSOrderedSame)) {
                done(nil);
                return;
            }
            fetchTTMLForISRC(query, matchedISRC, ^(SGLyricsResult *res, __unused BOOL cancelled) {
                done(res);
            });
        });
    };

    if (query.isrc.length) {
        fetchTTMLForISRC(query, query.isrc, ^(SGLyricsResult *direct, BOOL cancelled) {
            if (direct || cancelled) {
                done(direct);
                return;
            }
            searchAndFetch();
        });
        return;
    }

    searchAndFetch();
};

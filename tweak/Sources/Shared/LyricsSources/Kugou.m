// Kugou Music (KRC) native syllable-synced lyric provider.
// Strictly gated by track duration matching (±3s) so mismatched recordings fall through cleanly.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"

static const NSInteger kKugouLengthSlackSec = 3;
static const NSUInteger kKugouTriedSongs = 3;
static const NSUInteger kKugouTriedCandidates = 3;

static NSDictionary<NSString *, NSString *> *kugouHeaders(void) {
    return @{
        @"User-Agent": @"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)",
        @"Accept": @"application/json",
    };
}

static NSString *kugouNorm(NSString *s) {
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

static void tryDownloadCandidates(NSArray<NSDictionary *> *candidates, NSUInteger index, NSString *trackURI, void (^done)(SGLyricsResult *)) {
    if (index >= candidates.count || index >= kKugouTriedCandidates) {
        done(nil);
        return;
    }
    NSDictionary *cand = candidates[index];
    NSString *cid = SGLyricsString(cand[@"id"]);
    NSString *accessKey = SGLyricsString(cand[@"accesskey"]);
    if (!cid.length || !accessKey.length) {
        tryDownloadCandidates(candidates, index + 1, trackURI, done);
        return;
    }
    NSURL *dlURL = SGLyricsURL(@"https://krcs.kugou.com/download", @{
        @"ver": @"1",
        @"client": @"pc",
        @"id": cid,
        @"accesskey": accessKey,
        @"fmt": @"krc",
        @"charset": @"utf8",
    });
    SGLyricsGetJSON(dlURL, kugouHeaders(), ^(id root) {
        NSString *content = [root isKindOfClass:NSDictionary.class] ? SGLyricsString(root[@"content"]) : nil;
        if (content.length) {
            SGSpicyLyricDocument *doc = [SGRegionalLyricsDecoder decodeKRC:content trackURI:trackURI];
            SGLyricsResult *res = SGLyricsResultFromSpicyDocument(doc);
            if (res) {
                SGLog(@"kugou: candidate %@ yielded %lu syllable lines", cid, (unsigned long)doc.lines.count);
                done(res);
                return;
            }
        }
        tryDownloadCandidates(candidates, index + 1, trackURI, done);
    });
}

static void tryKugouSongs(NSArray<NSDictionary *> *songs, NSUInteger index, SGLyricsQuery *query, NSString *trackURI, void (^done)(SGLyricsResult *)) {
    if (index >= songs.count || index >= kKugouTriedSongs) {
        done(nil);
        return;
    }
    NSDictionary *song = songs[index];
    NSString *hash = SGLyricsString(song[@"hash"]);
    NSInteger durationMs = SGLyricsInteger(song[@"duration"]) * 1000;
    if (!hash.length) {
        tryKugouSongs(songs, index + 1, query, trackURI, done);
        return;
    }
    NSString *keyword = [NSString stringWithFormat:@"%@ - %@", query.artist ?: @"", query.title ?: @""];
    NSURL *searchCandURL = SGLyricsURL(@"https://krcs.kugou.com/search", @{
        @"ver": @"1",
        @"man": @"yes",
        @"client": @"mobi",
        @"keyword": keyword,
        @"duration": [NSString stringWithFormat:@"%ld", (long)durationMs],
        @"hash": hash,
    });
    SGLyricsGetJSON(searchCandURL, kugouHeaders(), ^(id root) {
        NSArray *rawCands = [root isKindOfClass:NSDictionary.class] && [root[@"candidates"] isKindOfClass:NSArray.class] ? root[@"candidates"] : nil;
        NSMutableArray<NSDictionary *> *fitting = [NSMutableArray array];
        for (NSDictionary *cand in rawCands ?: @[]) {
            if (![cand isKindOfClass:NSDictionary.class]) continue;
            NSInteger candSec = SGLyricsInteger(cand[@"duration"]) / 1000;
            if (query.seconds > 0 && candSec > 0 && labs(candSec - query.seconds) > kKugouLengthSlackSec) {
                continue;
            }
            [fitting addObject:cand];
        }
        [fitting sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger da = labs(SGLyricsInteger(a[@"duration"]) / 1000 - query.seconds);
            NSInteger db = labs(SGLyricsInteger(b[@"duration"]) / 1000 - query.seconds);
            return [@(da) compare:@(db)];
        }];
        if (!fitting.count) {
            tryKugouSongs(songs, index + 1, query, trackURI, done);
            return;
        }
        tryDownloadCandidates(fitting, 0, trackURI, ^(SGLyricsResult *res) {
            if (res) done(res);
            else tryKugouSongs(songs, index + 1, query, trackURI, done);
        });
    });
}

SGLyricsAsk SGKugouAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    NSString *title = query.title;
    NSString *lead = [query.artist componentsSeparatedByString:@" feat"].firstObject ?: query.artist;
    lead = [lead componentsSeparatedByString:@","].firstObject ?: lead;
    NSInteger seconds = query.seconds;
    if (!title.length || !lead.length || seconds <= 0) {
        done(nil);
        return;
    }

    NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:query.trackID ?: @""];
    NSString *wantTitle = kugouNorm(title);
    NSString *wantArtist = kugouNorm(lead);

    NSURL *searchURL = SGLyricsURL(@"https://mobileservice.kugou.com/api/v3/search/song", @{
        @"format": @"json",
        @"keyword": [NSString stringWithFormat:@"%@ %@", title, lead],
        @"page": @"1",
        @"pagesize": @"10",
        @"showtype": @"1",
    });
    SGLyricsGetJSON(searchURL, kugouHeaders(), ^(id root) {
        NSDictionary *data = [root isKindOfClass:NSDictionary.class] && [root[@"data"] isKindOfClass:NSDictionary.class] ? root[@"data"] : nil;
        NSArray *info = [data[@"info"] isKindOfClass:NSArray.class] ? data[@"info"] : nil;
        NSMutableArray<NSDictionary *> *fitting = [NSMutableArray array];
        for (NSDictionary *song in info ?: @[]) {
            if (![song isKindOfClass:NSDictionary.class]) continue;
            NSInteger durSec = SGLyricsInteger(song[@"duration"]);
            if (durSec <= 0 || labs(durSec - seconds) > kKugouLengthSlackSec) continue;
            NSString *candArtist = kugouNorm(SGLyricsString(song[@"singername"]));
            NSString *candTitle = kugouNorm(SGLyricsString(song[@"songname"]));
            if (wantArtist.length && candArtist.length &&
                ![candArtist containsString:wantArtist] && ![wantArtist containsString:candArtist]) {
                continue;
            }
            if (wantTitle.length && candTitle.length &&
                ![candTitle containsString:wantTitle] && ![wantTitle containsString:candTitle]) {
                continue;
            }
            [fitting addObject:song];
        }
        [fitting sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger da = labs(SGLyricsInteger(a[@"duration"]) - seconds);
            NSInteger db = labs(SGLyricsInteger(b[@"duration"]) - seconds);
            return [@(da) compare:@(db)];
        }];
        if (!fitting.count) {
            SGLog(@"kugou: no recording of %@ by %@ within %lds of %lds", title, lead, (long)kKugouLengthSlackSec, (long)seconds);
            done(nil);
            return;
        }
        tryKugouSongs(fitting, 0, query, trackURI, done);
    });
};

// Slot #2: AMLL TTML DB (https://github.com/amll-dev/amll-ttml-db)
// Fast 2-tier lookup:
//   1) Direct O(1) GitHub raw fetch: spotify-lyrics/<spotifyTrackID>.ttml
//   2) Cached metadata/raw-lyrics-index.jsonl lookup by Spotify ID, ISRC, or (title + artist)
//      resolving raw-lyrics/<rawLyricFile>, preserving ttmlAuthorGithubLogin mapper credits.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import <os/lock.h>

static NSString *const kAMLLBase = @"https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/";
static NSString *const kAMLLIndexURL = @"https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/metadata/raw-lyrics-index.jsonl";
static const NSTimeInterval kAMLLIndexTTL = 24 * 60 * 60;
static const NSInteger kAMLLMetadataLengthSlack = 6;

@interface SGAMLLIndexRecord : NSObject
@property (nonatomic, copy) NSString *rawFile;
@property (nonatomic, copy) NSString *author;
@end

@implementation SGAMLLIndexRecord
@end

static os_unfair_lock sg_amllLock = OS_UNFAIR_LOCK_INIT;
static BOOL sg_amllIndexLoaded;
static BOOL sg_amllIndexLoading;
static NSMutableArray<void (^)(void)> *sg_amllWaiters;
static NSDictionary<NSString *, SGAMLLIndexRecord *> *sg_bySpotifyID;
static NSDictionary<NSString *, SGAMLLIndexRecord *> *sg_byISRC;
static NSDictionary<NSString *, SGAMLLIndexRecord *> *sg_byTitleArtist;

static dispatch_queue_t amllIndexQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.prism.lyrics.amll", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0));
    });
    return q;
}

static void clearAMLLIndexMemory(void) {
    os_unfair_lock_lock(&sg_amllLock);
    sg_bySpotifyID = nil;
    sg_byISRC = nil;
    sg_byTitleArtist = nil;
    sg_amllIndexLoaded = NO;
    os_unfair_lock_unlock(&sg_amllLock);
    SGCacheReportExternalRAMBytes(@"amll-index", 0);
}

__attribute__((constructor)) static void sg_amllMemoryInit(void) {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
        clearAMLLIndexMemory();
    }];
    [nc addObserverForName:SGCacheDidClearNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
        clearAMLLIndexMemory();
    }];
}

static NSString *amllNorm(NSString *raw) {
    if (!raw.length) return @"";
    NSString *folded = [[raw lowercaseString] stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:NSLocale.currentLocale];
    NSMutableString *out = [NSMutableString stringWithCapacity:folded.length];
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    for (NSUInteger i = 0; i < folded.length; i++) {
        unichar c = [folded characterAtIndex:i];
        if ([alnum characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return out;
}

static void buildAMLLIndexFromData(NSData *data) {
    NSString *jsonl = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (!jsonl.length) return;

    NSMutableDictionary<NSString *, SGAMLLIndexRecord *> *bySpotify = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, SGAMLLIndexRecord *> *byISRC = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, SGAMLLIndexRecord *> *byTA = [NSMutableDictionary dictionary];

    [jsonl enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        @autoreleasepool {
        if (!line.length || [line characterAtIndex:0] != '{') return;
        NSData *rowData = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *obj = rowData ? [NSJSONSerialization JSONObjectWithData:rowData options:0 error:nil] : nil;
        if (![obj isKindOfClass:NSDictionary.class]) return;
        NSString *rawFile = obj[@"rawLyricFile"];
        NSArray *meta = obj[@"metadata"];
        if (![rawFile isKindOfClass:NSString.class] || !rawFile.length || ![meta isKindOfClass:NSArray.class]) return;

        NSArray *spotifyIDs = nil, *isrcs = nil, *titles = nil, *artists = nil, *authors = nil;
        for (NSArray *pair in meta) {
            if (![pair isKindOfClass:NSArray.class] || pair.count < 2) continue;
            NSString *k = pair[0];
            NSArray *vals = [pair[1] isKindOfClass:NSArray.class] ? pair[1] : nil;
            if (![k isKindOfClass:NSString.class] || !vals.count) continue;
            if ([k isEqualToString:@"spotifyId"]) spotifyIDs = vals;
            else if ([k isEqualToString:@"isrc"]) isrcs = vals;
            else if ([k isEqualToString:@"musicName"]) titles = vals;
            else if ([k isEqualToString:@"artists"]) artists = vals;
            else if ([k isEqualToString:@"ttmlAuthorGithubLogin"]) authors = vals;
        }

        SGAMLLIndexRecord *rec = [SGAMLLIndexRecord new];
        rec.rawFile = rawFile;
        if ([authors.firstObject isKindOfClass:NSString.class] && [authors.firstObject length]) {
            NSString *login = authors.firstObject;
            rec.author = [login hasPrefix:@"@"] ? login : [@"@" stringByAppendingString:login];
        }

        for (id sid in spotifyIDs) {
            if ([sid isKindOfClass:NSString.class] && [sid length]) bySpotify[sid] = rec;
        }
        for (id code in isrcs) {
            if ([code isKindOfClass:NSString.class]) {
                NSString *normCode = amllNorm(code);
                if (normCode.length) byISRC[normCode] = rec;
            }
        }
        for (id t in titles) {
            if (![t isKindOfClass:NSString.class]) continue;
            NSString *nt = amllNorm(t);
            if (!nt.length) continue;
            for (id a in artists) {
                if (![a isKindOfClass:NSString.class]) continue;
                NSString *na = amllNorm(a);
                if (na.length) {
                    byTA[[NSString stringWithFormat:@"%@|%@", nt, na]] = rec;
                }
            }
        }
        }
    }];

    os_unfair_lock_lock(&sg_amllLock);
    sg_bySpotifyID = [bySpotify copy];
    sg_byISRC = [byISRC copy];
    sg_byTitleArtist = [byTA copy];
    sg_amllIndexLoaded = YES;
    os_unfair_lock_unlock(&sg_amllLock);
    unsigned long long approxBytes = (unsigned long long)(bySpotify.count + byISRC.count + byTA.count) * 96ULL;
    SGCacheReportExternalRAMBytes(@"amll-index", approxBytes);
    SGLog(@"amll: indexed %lu spotify IDs, %lu ISRCs, %lu title/artist pairs",
          (unsigned long)bySpotify.count, (unsigned long)byISRC.count, (unsigned long)byTA.count);
}

static void withAMLLIndex(void (^ready)(void)) {
    os_unfair_lock_lock(&sg_amllLock);
    if (sg_amllIndexLoaded) {
        os_unfair_lock_unlock(&sg_amllLock);
        ready();
        return;
    }
    if (!sg_amllWaiters) sg_amllWaiters = [NSMutableArray array];
    [sg_amllWaiters addObject:[ready copy]];
    if (sg_amllIndexLoading) {
        os_unfair_lock_unlock(&sg_amllLock);
        return;
    }
    sg_amllIndexLoading = YES;
    os_unfair_lock_unlock(&sg_amllLock);

    void (^consumeData)(NSData *) = ^(NSData *data) {
        dispatch_async(amllIndexQueue(), ^{
            if (data.length) buildAMLLIndexFromData(data);
            os_unfair_lock_lock(&sg_amllLock);
            sg_amllIndexLoading = NO;
            sg_amllIndexLoaded = YES;   // don't hammer GitHub on every track if offline
            NSArray *waiters = [sg_amllWaiters copy];
            [sg_amllWaiters removeAllObjects];
            os_unfair_lock_unlock(&sg_amllLock);
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(void) in waiters) cb();
            });
        });
    };

    dispatch_async(amllIndexQueue(), ^{
        // Read disk-only so the multi-MB JSONL never evicts smaller items from SGCache's RAM dataCache.
        NSData *cached = SGCacheReadDiskData(@"amll-index", @"raw-lyrics-index-v1", kAMLLIndexTTL);
        if (cached.length) {
            consumeData(cached);
            return;
        }

        NSURL *url = [NSURL URLWithString:kAMLLIndexURL];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:8];
        [req setValue:@"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)" forHTTPHeaderField:@"User-Agent"];
        [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            NSInteger status = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
            SGLyricsNoteReply(resp, err);
            if (!err && status == 200 && data.length) {
                SGCacheWriteDiskData(@"amll-index", @"raw-lyrics-index-v1", data);
                consumeData(data);
            } else {
                SGLog(@"amll: index fetch failed (status %ld, err %@)", (long)status, err);
                consumeData(nil);
            }
        }] resume];
    });
}

static SGAMLLIndexRecord *lookupInAMLLIndex(SGLyricsQuery *query, BOOL *matchedByMetadataOnly) {
    if (matchedByMetadataOnly) *matchedByMetadataOnly = NO;
    os_unfair_lock_lock(&sg_amllLock);
    NSDictionary<NSString *, SGAMLLIndexRecord *> *bySpotify = sg_bySpotifyID;
    NSDictionary<NSString *, SGAMLLIndexRecord *> *byISRC = sg_byISRC;
    NSDictionary<NSString *, SGAMLLIndexRecord *> *byTA = sg_byTitleArtist;
    os_unfair_lock_unlock(&sg_amllLock);

    if (query.trackID.length && bySpotify[query.trackID]) {
        return bySpotify[query.trackID];
    }
    NSString *normCode = amllNorm(query.isrc);
    if (normCode.length && byISRC[normCode]) {
        return byISRC[normCode];
    }
    NSString *nt = amllNorm(query.title);
    NSString *leadArtist = [query.artist componentsSeparatedByString:@" feat"].firstObject ?: query.artist;
    leadArtist = [leadArtist componentsSeparatedByString:@","].firstObject ?: leadArtist;
    NSString *na = amllNorm(leadArtist);
    if (nt.length && na.length) {
        SGAMLLIndexRecord *hit = byTA[[NSString stringWithFormat:@"%@|%@", nt, na]];
        if (hit) {
            if (matchedByMetadataOnly) *matchedByMetadataOnly = YES;
            return hit;
        }
    }
    return nil;
}

static SGLyricsResult *parseAMLLTTML(NSString *ttml, SGLyricsQuery *query, NSString *fallbackAuthor, BOOL checkLength) {
    if (!ttml.length || ![ttml containsString:@"<tt"]) return nil;
    NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:query.trackID ?: @""];
    SGSpicyLyricDocument *doc = [SGSpicyLyricsParser parseTTML:ttml
                                                      trackURI:trackURI
                                                      sourceId:@"amll"
                                                    sourceName:@"AMLL TTML DB"
                                      preferredTranslationLang:SGLyricsTranslationLanguage()];
    if (!doc || !doc.lines.count) return nil;

    if (checkLength && query.seconds > 0) {
        NSInteger lastEndSec = doc.lines.lastObject.sungEndTimeMs / 1000;
        // Reject when lyrics run past the actual recording by more than slack (e.g., 4m full song vs 90s TV size)
        if (lastEndSec > query.seconds + kAMLLMetadataLengthSlack) {
            SGLog(@"amll: rejecting metadata match whose lyrics end at %lds vs track %lds", (long)lastEndSec, (long)query.seconds);
            return nil;
        }
    }

    if (!doc.mapperCredit.length && fallbackAuthor.length) {
        doc = [[SGSpicyLyricDocument alloc] initWithTrackURI:doc.trackURI
                                                    sourceId:doc.sourceId
                                                  sourceName:doc.sourceName
                                                    syncType:doc.syncType
                                                       lines:doc.lines
                                                 songwriters:doc.songwriters
                                                mapperCredit:fallbackAuthor
                                              isInstrumental:doc.isInstrumental
                                                        isrc:doc.isrc
                                                       title:doc.title
                                                      artist:doc.artist
                                                       album:doc.album];
    }
    return SGLyricsResultFromSpicyDocument(doc);
}

SGLyricsAsk SGAMLLAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    if (!query.trackID.length) {
        done(nil);
        return;
    }

    // Tier 1: Direct O(1) spotify-lyrics/<trackID>.ttml lookup
    NSString *escapedID = [query.trackID stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSURL *directURL = [NSURL URLWithString:[NSString stringWithFormat:@"%@spotify-lyrics/%@.ttml", kAMLLBase, escapedID]];
    SGLyricsGetText(directURL, ^(NSString *ttml) {
        SGLyricsResult *direct = parseAMLLTTML(ttml, query, nil, NO);
        if (direct) {
            SGLog(@"amll: matched spotify-lyrics/%@.ttml (%lu lines, mapper=%@)",
                  query.trackID, (unsigned long)direct.karaokeLines.count, direct.mapperCredit ?: @"none");
            done(direct);
            return;
        }

        // Tier 2: Index lookup by Spotify ID / ISRC / Title+Artist metadata
        if (!query.isrc.length && (!query.title.length || !query.artist.length)) {
            done(nil);
            return;
        }
        withAMLLIndex(^{
            BOOL byMetaOnly = NO;
            SGAMLLIndexRecord *rec = lookupInAMLLIndex(query, &byMetaOnly);
            if (!rec.rawFile.length) {
                done(nil);
                return;
            }
            NSString *escapedRaw = [rec.rawFile stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
            NSURL *rawURL = [NSURL URLWithString:[NSString stringWithFormat:@"%@raw-lyrics/%@", kAMLLBase, escapedRaw]];
            SGLyricsGetText(rawURL, ^(NSString *rawTTML) {
                SGLyricsResult *res = parseAMLLTTML(rawTTML, query, rec.author, byMetaOnly);
                if (res) {
                    SGLog(@"amll: matched raw-lyrics/%@ (%lu lines, mapper=%@)",
                          rec.rawFile, (unsigned long)res.karaokeLines.count, res.mapperCredit ?: @"none");
                }
                done(res);
            });
        });
    });
};

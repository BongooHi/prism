// Slot #0: Local Custom TTML (and .json / .lrc) from Documents/Lyrics and Documents/Prism/Lyrics.
// Matches by Spotify track ID, ISRC, "Artist - Title" filename, or embedded <amll:meta> tags.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import <os/lock.h>

@interface SGLocalLyricFileEntry : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *ext;
@property (nonatomic, copy) NSString *stemLower;
@property (nonatomic, copy) NSString *stemNorm;
@property (nonatomic, copy) NSString *spotifyID;
@property (nonatomic, copy) NSString *isrcNorm;
@property (nonatomic, copy) NSString *titleNorm;
@property (nonatomic, copy) NSString *artistNorm;
@property (nonatomic) long long mtimeSec;
@end

@implementation SGLocalLyricFileEntry
@end

static os_unfair_lock sg_localIndexLock = OS_UNFAIR_LOCK_INIT;
static NSString *sg_indexedSignature;
static NSArray<SGLocalLyricFileEntry *> *sg_indexedEntries;

static NSString *normalizeKey(NSString *raw) {
    if (!raw.length) return @"";
    NSString *folded = [[raw lowercaseString] stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:NSLocale.currentLocale];
    NSMutableString *out = [NSMutableString stringWithCapacity:folded.length];
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    BOOL lastSpace = YES;
    for (NSUInteger i = 0; i < folded.length; i++) {
        unichar c = [folded characterAtIndex:i];
        if ([alnum characterIsMember:c]) {
            [out appendFormat:@"%C", c];
            lastSpace = NO;
        } else if (!lastSpace) {
            [out appendString:@" "];
            lastSpace = YES;
        }
    }
    return [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
}

static NSString *normalizeISRC(NSString *raw) {
    if (!raw.length) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:raw.length];
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    NSString *upper = raw.uppercaseString;
    for (NSUInteger i = 0; i < upper.length; i++) {
        unichar c = [upper characterAtIndex:i];
        if ([alnum characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return out;
}

NSArray<NSString *> *SGLocalLyricsDirectories(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) return @[];
    NSString *primary = [docs stringByAppendingPathComponent:@"Lyrics"];
    NSString *prismSub = [[docs stringByAppendingPathComponent:@"Prism"] stringByAppendingPathComponent:@"Lyrics"];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSFileManager.defaultManager createDirectoryAtPath:primary withIntermediateDirectories:YES attributes:nil error:nil];
    });
    return @[primary, prismSub];
}

static void inspectTTMLHeaderMeta(NSString *path, SGLocalLyricFileEntry *entry) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return;
    NSData *head = [fh readDataOfLength:4096];
    [fh closeFile];
    if (!head.length) return;
    NSString *snippet = [[NSString alloc] initWithData:head encoding:NSUTF8StringEncoding]
                     ?: [[NSString alloc] initWithData:head encoding:NSISOLatin1StringEncoding];
    if (!snippet.length) return;

    static NSRegularExpression *metaRegex;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        metaRegex = [NSRegularExpression regularExpressionWithPattern:@"key\\s*=\\s*\"([^\"]+)\"\\s+value\\s*=\\s*\"([^\"]+)\""
                                                              options:NSRegularExpressionCaseInsensitive
                                                                error:nil];
    });
    NSArray<NSTextCheckingResult *> *matches = [metaRegex matchesInString:snippet options:0 range:NSMakeRange(0, snippet.length)];
    for (NSTextCheckingResult *m in matches) {
        NSString *k = [[snippet substringWithRange:[m rangeAtIndex:1]] lowercaseString];
        NSString *v = [snippet substringWithRange:[m rangeAtIndex:2]];
        if ([k isEqualToString:@"spotifyid"] && !entry.spotifyID.length) entry.spotifyID = v;
        else if ([k isEqualToString:@"isrc"] && !entry.isrcNorm.length) entry.isrcNorm = normalizeISRC(v);
        else if ([k isEqualToString:@"musicname"] && !entry.titleNorm.length) entry.titleNorm = normalizeKey(v);
        else if ([k isEqualToString:@"artists"] && !entry.artistNorm.length) entry.artistNorm = normalizeKey(v);
    }
}

static NSArray<SGLocalLyricFileEntry *> *indexedLocalFiles(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *dirs = SGLocalLyricsDirectories();
    NSMutableString *sig = [NSMutableString string];
    for (NSString *dir in dirs) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:dir error:nil];
        NSDate *mtime = attrs[NSFileModificationDate];
        NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil];
        [sig appendFormat:@"%@:%.0f:%lu|", dir.lastPathComponent, mtime.timeIntervalSince1970, (unsigned long)names.count];
    }

    os_unfair_lock_lock(&sg_localIndexLock);
    if (sg_indexedEntries && [sg_indexedSignature isEqualToString:sig]) {
        NSArray<SGLocalLyricFileEntry *> *cached = sg_indexedEntries;
        os_unfair_lock_unlock(&sg_localIndexLock);
        return cached;
    }
    os_unfair_lock_unlock(&sg_localIndexLock);

    NSSet<NSString *> *allowed = [NSSet setWithArray:@[@"ttml", @"json", @"lrc"]];
    NSMutableArray<SGLocalLyricFileEntry *> *entries = [NSMutableArray array];
    for (NSString *dir in dirs) {
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *file in files) {
            if ([file hasPrefix:@"."]) continue;
            NSString *ext = file.pathExtension.lowercaseString;
            if (![allowed containsObject:ext]) continue;
            NSString *full = [dir stringByAppendingPathComponent:file];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            NSDate *mtime = attrs[NSFileModificationDate];
            NSString *stem = file.stringByDeletingPathExtension;

            SGLocalLyricFileEntry *entry = [SGLocalLyricFileEntry new];
            entry.path = full;
            entry.ext = ext;
            entry.stemLower = stem.lowercaseString;
            entry.stemNorm = normalizeKey(stem);
            entry.mtimeSec = (long long)mtime.timeIntervalSince1970;
            if ([ext isEqualToString:@"ttml"]) {
                inspectTTMLHeaderMeta(full, entry);
            }
            [entries addObject:entry];
        }
    }
    // Prefer .ttml over .json over .lrc when multiple files match the same song
    [entries sortUsingComparator:^NSComparisonResult(SGLocalLyricFileEntry *a, SGLocalLyricFileEntry *b) {
        NSInteger rankA = [a.ext isEqualToString:@"ttml"] ? 0 : ([a.ext isEqualToString:@"json"] ? 1 : 2);
        NSInteger rankB = [b.ext isEqualToString:@"ttml"] ? 0 : ([b.ext isEqualToString:@"json"] ? 1 : 2);
        if (rankA != rankB) return rankA < rankB ? NSOrderedAscending : NSOrderedDescending;
        return [a.path compare:b.path];
    }];

    os_unfair_lock_lock(&sg_localIndexLock);
    sg_indexedSignature = [sig copy];
    sg_indexedEntries = [entries copy];
    os_unfair_lock_unlock(&sg_localIndexLock);
    return entries;
}

static SGLocalLyricFileEntry *findMatchingLocalFile(SGLyricsQuery *query) {
    if (!query) return nil;
    NSArray<SGLocalLyricFileEntry *> *entries = indexedLocalFiles();
    if (!entries.count) return nil;

    NSString *trackLower = query.trackID.lowercaseString;
    NSString *prefixedLower = trackLower.length ? [@"spotify_track_" stringByAppendingString:trackLower] : nil;

    // 1. Direct Spotify Track ID match (filename or embedded <amll:meta key="spotifyId">)
    if (trackLower.length) {
        for (SGLocalLyricFileEntry *e in entries) {
            if ([e.stemLower isEqualToString:trackLower] ||
                (prefixedLower && [e.stemLower isEqualToString:prefixedLower]) ||
                (e.spotifyID.length && [e.spotifyID caseInsensitiveCompare:query.trackID] == NSOrderedSame)) {
                return e;
            }
        }
    }

    // 2. ISRC match (filename or embedded <amll:meta key="isrc">)
    NSString *isrc = normalizeISRC(query.isrc);
    if (isrc.length) {
        for (SGLocalLyricFileEntry *e in entries) {
            if ([normalizeISRC(e.stemLower) isEqualToString:isrc] ||
                (e.isrcNorm.length && [e.isrcNorm isEqualToString:isrc])) {
                return e;
            }
        }
    }

    // 3. Title & Artist match ("Artist - Title", "Title - Artist", embedded meta, or exact Title)
    NSString *titleNorm = normalizeKey(query.title);
    NSString *artistNorm = normalizeKey([query.artist componentsSeparatedByString:@" feat"].firstObject ?: query.artist);
    if (!titleNorm.length) return nil;

    NSString *artistTitle = artistNorm.length ? [NSString stringWithFormat:@"%@ %@", artistNorm, titleNorm] : nil;
    NSString *titleArtist = artistNorm.length ? [NSString stringWithFormat:@"%@ %@", titleNorm, artistNorm] : nil;

    for (SGLocalLyricFileEntry *e in entries) {
        if (artistTitle && ([e.stemNorm isEqualToString:artistTitle] || [e.stemNorm isEqualToString:titleArtist])) {
            return e;
        }
        if (e.titleNorm.length && [e.titleNorm isEqualToString:titleNorm]) {
            if (!artistNorm.length || !e.artistNorm.length ||
                [e.artistNorm containsString:artistNorm] || [artistNorm containsString:e.artistNorm]) {
                return e;
            }
        }
    }

    // Fallback: stem contains both lead artist and title
    if (artistNorm.length) {
        for (SGLocalLyricFileEntry *e in entries) {
            if ([e.stemNorm containsString:titleNorm] && [e.stemNorm containsString:artistNorm]) {
                return e;
            }
        }
    }
    return nil;
}

NSString *SGLocalLyricsCacheTagFor(SGLyricsQuery *query) {
    SGLocalLyricFileEntry *match = findMatchingLocalFile(query);
    if (!match) return nil;
    NSString *lang = SGLyricsTranslationLanguage() ?: @"";
    return [NSString stringWithFormat:@"%@:%lld:%@", match.path.lastPathComponent, match.mtimeSec, lang];
}

SGLyricsAsk SGLocalTTMLAsk = ^(SGLyricsQuery *query, void (^done)(SGLyricsResult *result)) {
    SGLocalLyricFileEntry *match = findMatchingLocalFile(query);
    if (!match) {
        done(nil);
        return;
    }

    NSData *data = [NSData dataWithContentsOfFile:match.path options:NSDataReadingMappedIfSafe error:nil];
    if (!data.length) {
        done(nil);
        return;
    }

    NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:query.trackID ?: @""];
    NSString *lang = SGLyricsTranslationLanguage();
    SGSpicyLyricDocument *doc = nil;

    if ([match.ext isEqualToString:@"ttml"]) {
        NSString *xml = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (xml.length) {
            doc = [SGSpicyLyricsParser parseTTML:xml trackURI:trackURI sourceId:@"local" sourceName:@"Local Custom TTML" preferredTranslationLang:lang];
        }
    } else if ([match.ext isEqualToString:@"json"]) {
        doc = [SGSpicyLyricsParser parseJSON:data trackURI:trackURI sourceId:@"local" sourceName:@"Local Custom TTML" preferredTranslationLang:lang];
    } else if ([match.ext isEqualToString:@"lrc"]) {
        NSString *lrc = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (lrc.length) {
            doc = [SGSpicyLyricsParser parseLRC:lrc trackURI:trackURI sourceId:@"local" sourceName:@"Local Custom TTML"];
            if (!doc) doc = [SGSpicyLyricsParser parsePlain:lrc trackURI:trackURI sourceId:@"local" sourceName:@"Local Custom TTML"];
        }
    }

    SGLyricsResult *res = SGLyricsResultFromSpicyDocument(doc);
    if (res) {
        SGLog(@"local-ttml: loaded %@ (%lu lines, sync=%ld)", match.path.lastPathComponent,
              (unsigned long)doc.lines.count, (long)doc.syncType);
    }
    done(res);
};

// The multi-source priority waterfall:
//   0. Local Custom TTML -> 1. Unison -> 2. AMLL TTML DB -> 3. Spicy Lyrics (Apple Music) / BiniLyrics
//   -> 4. Musixmatch -> 5. NetEase -> 6. LRCLIB -> 7. Native Spotify (when all custom sources are off
//   or none has lyrics).
//
// Every source is backed by SGSpicyLyricsCache (SQLite + NSCache keyed by Spotify track URI + sourceId)
// so replays load parsed syllable timings instantaneously without re-fetching.
#import "Core/SGCore.h"
#import "LyricsSources.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import "Shared/Player/PlayerState.h"
#import "Headers/SPTPlayer.h"
#import <stdatomic.h>

static const NSTimeInterval kTimeout = 6;
static const NSUInteger kKeptTracks = 100;
static const NSTimeInterval kLyricsDiskCacheTTL = 7 * 24 * 60 * 60;

static NSString *const kLegacyMusixmatch = @"spotifyglass.musixmatchLyrics";
static NSString *const kLegacyAllTracks = @"spotifyglass.musixmatchAllTracks";
static NSString *const kLegacyNetEase = @"spotifyglass.neteaseWordTiming";
static NSString *const kWaterfallV2Migrated = @"spotifyglass.lyricsProviders.v2SpicyWaterfall";

@implementation SGLyricsResult
@end

@implementation SGLyricsQuery
@end

@implementation SGLyricsProvider
@end

#pragma mark - shared HTTP helpers

static _Atomic NSUInteger sg_failures;

BOOL SGLyricsReplyFailed(NSURLResponse *response, NSError *error) {
    NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    return error || status == 429 || status >= 500;
}

void SGLyricsNoteReply(NSURLResponse *response, NSError *error) {
    if (SGLyricsReplyFailed(response, error)) atomic_fetch_add(&sg_failures, 1);
}

NSURL *SGLyricsURL(NSString *base, NSDictionary<NSString *, NSString *> *query) {
    NSURLComponents *url = [NSURLComponents componentsWithString:base];
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
    [query enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
        [items addObject:[NSURLQueryItem queryItemWithName:name value:value]];
    }];
    url.queryItems = items;
    return url.URL;
}

static NSMutableURLRequest *requestFor(NSURL *url, NSDictionary<NSString *, NSString *> *headers) {
    if (!url) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:kTimeout];
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:name];
    }];
    return request;
}

static NSString *cacheKeyForRequest(NSURLRequest *request) {
    NSString *method = request.HTTPMethod.uppercaseString;
    if (method.length && ![method isEqualToString:@"GET"]) return nil;
    NSString *urlString = request.URL.absoluteString;
    if (!urlString.length) return nil;
    NSString *lang = request.allHTTPHeaderFields[@"Accept-Language"];
    return lang.length ? [NSString stringWithFormat:@"%@|lang=%@", urlString, lang] : urlString;
}

static dispatch_queue_t lyricsParseQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.prism.lyrics.parse", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return q;
}

// Single shared URLSession across all lyrics providers (connection pooling & minimal cellular radio wakeups).
NSURLSession *SGLyricsSharedURLSession(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.URLCache = nil; // bounded SGCache handles disk HTTP caching
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        cfg.timeoutIntervalForRequest = 8.0;
        cfg.timeoutIntervalForResource = 12.0;
        cfg.waitsForConnectivity = NO;
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    return session;
}

static NSMutableDictionary<NSString *, NSMutableSet<NSURLSessionDataTask *> *> *sg_activeTasks;
static NSString *sg_currentTaskTrackID;

static void ensureTaskRegistry(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sg_activeTasks = [NSMutableDictionary dictionary]; });
}

static void setCurrentTaskTrackID(NSString *trackID) {
    ensureTaskRegistry();
    @synchronized (sg_activeTasks) {
        sg_currentTaskTrackID = [trackID copy];
    }
}

void SGLyricsRegisterTaskForTrack(NSString *trackID, NSURLSessionDataTask *task) {
    if (!task) return;
    ensureTaskRegistry();
    @synchronized (sg_activeTasks) {
        NSString *key = trackID.length ? trackID : sg_currentTaskTrackID;
        if (!key.length) return;
        NSMutableSet *set = sg_activeTasks[key];
        if (!set) {
            set = [NSMutableSet set];
            sg_activeTasks[key] = set;
        }
        [set addObject:task];
    }
}

void SGLyricsUnregisterTaskForTrack(NSString *trackID, NSURLSessionDataTask *task) {
    if (!task || !sg_activeTasks) return;
    @synchronized (sg_activeTasks) {
        if (trackID.length) {
            NSMutableSet *set = sg_activeTasks[trackID];
            [set removeObject:task];
            if (!set.count) [sg_activeTasks removeObjectForKey:trackID];
            return;
        }
        for (NSString *k in sg_activeTasks.allKeys) {
            NSMutableSet *set = sg_activeTasks[k];
            if ([set containsObject:task]) {
                [set removeObject:task];
                if (!set.count) [sg_activeTasks removeObjectForKey:k];
                break;
            }
        }
    }
}

static void cancelTasksForTrack(NSString *trackID) {
    if (!trackID.length || !sg_activeTasks) return;
    NSArray<NSURLSessionDataTask *> *tasks = nil;
    @synchronized (sg_activeTasks) {
        NSMutableSet *set = sg_activeTasks[trackID];
        if (set.count) tasks = set.allObjects;
        [sg_activeTasks removeObjectForKey:trackID];
    }
    for (NSURLSessionDataTask *t in tasks) [t cancel];
}

void SGLyricsRunOffMain(dispatch_block_t block) {
    if (!block) return;
    dispatch_async(lyricsParseQueue(), block);
}

static void sendOffMainTrackedWithResponse(NSString *trackID, NSURLRequest *request, BOOL silentFailure,
                                           void (^doneOffMain)(NSData *body, NSInteger statusCode, NSHTTPURLResponse *httpResponse)) {
    if (!request) {
        dispatch_async(lyricsParseQueue(), ^{ doneOffMain(nil, 0, nil); });
        return;
    }
    NSString *cacheKey = cacheKeyForRequest(request);
    dispatch_async(lyricsParseQueue(), ^{
        if (cacheKey) {
            NSData *cached = SGCacheReadData(@"lyrics-http", cacheKey, kLyricsDiskCacheTTL);
            if (cached.length) {
                doneOffMain(cached, 200, nil);
                return;
            }
        }
        NSURL *url = request.URL;
        SGTelemetryLyricsNetBegan();
        __block NSURLSessionDataTask *task = nil;
        task = [SGLyricsSharedURLSession() dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            SGTelemetryLyricsNetEnded();
            SGLyricsUnregisterTaskForTrack(trackID, task);
            NSHTTPURLResponse *httpResp = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
            NSInteger status = httpResp ? httpResp.statusCode : 0;
            BOOL cancelled = (error && error.code == NSURLErrorCancelled);
            if (!silentFailure && !cancelled) SGLyricsNoteReply(response, error);
            if (error || status >= 400) {
                if (!cancelled && !(silentFailure && (status == 401 || status == 404 || status == 429 || status == 503))) {
                    SGLog(@"lyrics: %@ answered %ld, error %@", url.host, (long)status, error);
                }
            } else if (cacheKey && data.length) {
                SGCacheWriteData(@"lyrics-http", cacheKey, data);
            }
            NSInteger outStatus = cancelled ? NSURLErrorCancelled : status;
            doneOffMain((error || status >= 400) ? nil : data, outStatus, httpResp);
        }];
        SGLyricsRegisterTaskForTrack(trackID, task);
        [task resume];
    });
}

static void sendOffMainTracked(NSString *trackID, NSURLRequest *request, BOOL silentFailure,
                               void (^doneOffMain)(NSData *body, NSInteger statusCode)) {
    sendOffMainTrackedWithResponse(trackID, request, silentFailure, ^(NSData *body, NSInteger statusCode, __unused NSHTTPURLResponse *httpResp) {
        doneOffMain(body, statusCode);
    });
}

static void sendOffMain(NSURLRequest *request, void (^doneOffMain)(NSData *body)) {
    sendOffMainTracked(nil, request, NO, ^(NSData *body, __unused NSInteger statusCode) {
        doneOffMain(body);
    });
}

static id sanitizeJSON(id obj) {
    if (!obj || obj == NSNull.null) return nil;
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSMutableDictionary *clean = [NSMutableDictionary dictionaryWithCapacity:dict.count];
        for (id key in dict) {
            id cleanVal = sanitizeJSON(dict[key]);
            if (cleanVal) clean[key] = cleanVal;
        }
        return clean;
    }
    if ([obj isKindOfClass:NSArray.class]) {
        NSArray *arr = (NSArray *)obj;
        NSMutableArray *clean = [NSMutableArray arrayWithCapacity:arr.count];
        for (id item in arr) {
            id cleanItem = sanitizeJSON(item);
            if (cleanItem) [clean addObject:cleanItem];
        }
        return clean;
    }
    return obj;
}

double SGLyricsDouble(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value doubleValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value doubleValue];
    return 0.0;
}

NSInteger SGLyricsInteger(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value integerValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value integerValue];
    return 0;
}

BOOL SGLyricsBool(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value boolValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value boolValue];
    return NO;
}

NSString *SGLyricsString(id value) {
    if ([value isKindOfClass:NSString.class]) return (NSString *)value;
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value stringValue];
    return nil;
}

static id jsonIn(NSData *body) {
    if (!body.length) return nil;
    id raw = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    return sanitizeJSON(raw);
}

void SGLyricsGetJSON(NSURL *url, NSDictionary<NSString *, NSString *> *headers, void (^done)(id root)) {
    sendOffMain(requestFor(url, headers), ^(NSData *body) {
        id parsed = jsonIn(body);
        dispatch_async(dispatch_get_main_queue(), ^{ done(parsed); });
    });
}

void SGLyricsGetJSONForTrack(NSString *trackID, NSURL *url, NSDictionary<NSString *, NSString *> *headers, BOOL silentFailure, void (^done)(id root, NSInteger statusCode)) {
    sendOffMainTracked(trackID, requestFor(url, headers), silentFailure, ^(NSData *body, NSInteger statusCode) {
        id parsed = jsonIn(body);
        dispatch_async(dispatch_get_main_queue(), ^{ done(parsed, statusCode); });
    });
}

void SGLyricsGetJSONWithResponseForTrack(NSString *trackID, NSURL *url, NSDictionary<NSString *, NSString *> *headers, BOOL silentFailure, void (^done)(id root, NSInteger statusCode, NSHTTPURLResponse *httpResponse)) {
    sendOffMainTrackedWithResponse(trackID, requestFor(url, headers), silentFailure, ^(NSData *body, NSInteger statusCode, NSHTTPURLResponse *httpResp) {
        id parsed = jsonIn(body);
        dispatch_async(dispatch_get_main_queue(), ^{ done(parsed, statusCode, httpResp); });
    });
}

void SGLyricsGetDataForTrack(NSString *trackID, NSURL *url, NSDictionary<NSString *, NSString *> *headers, BOOL silentFailure, void (^doneOffMain)(NSData *body, NSInteger statusCode)) {
    sendOffMainTracked(trackID, requestFor(url, headers), silentFailure, doneOffMain);
}

void SGLyricsGetText(NSURL *url, void (^done)(NSString *text)) {
    NSDictionary *headers = @{@"User-Agent": @"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)"};
    sendOffMain(requestFor(url, headers), ^(NSData *body) {
        NSString *text = body.length ? [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ done(text); });
    });
}

void SGLyricsGetTextForTrack(NSString *trackID, NSURL *url, NSDictionary<NSString *, NSString *> *headers, BOOL silentFailure, void (^done)(NSString *text, NSInteger statusCode)) {
    NSMutableDictionary *merged = [NSMutableDictionary dictionaryWithObject:@"Prism " @SG_VERSION @" (https://github.com/BongooHi/prism)" forKey:@"User-Agent"];
    if (headers) [merged addEntriesFromDictionary:headers];
    sendOffMainTracked(trackID, requestFor(url, merged), silentFailure, ^(NSData *body, NSInteger statusCode) {
        NSString *text = body.length ? [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ done(text, statusCode); });
    });
}

void SGLyricsPostJSON(NSURL *url, NSDictionary<NSString *, NSString *> *headers, id body, void (^done)(id root)) {
    NSData *written = [NSJSONSerialization isValidJSONObject:body]
        ? [NSJSONSerialization dataWithJSONObject:body options:0 error:nil] : nil;
    NSMutableURLRequest *request = written ? requestFor(url, headers) : nil;
    request.HTTPMethod = @"POST";
    request.HTTPBody = written;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    sendOffMain(request, ^(NSData *answer) {
        id parsed = jsonIn(answer);
        dispatch_async(dispatch_get_main_queue(), ^{ done(parsed); });
    });
}

static const NSInteger kBreakMs = 3000;

void SGLyricsPageLines(NSArray<SGKaraokeLine *> *lines, NSArray<NSNumber *> **starts, NSArray<NSString *> **texts) {
    NSMutableArray<NSNumber *> *at = [NSMutableArray array];
    NSMutableArray<NSString *> *said = [NSMutableArray array];
    SGKaraokeLine *last = nil;
    for (SGKaraokeLine *line in lines) {
        if (last && line.start - last.end >= kBreakMs) {
            [at addObject:@(last.end)];
            [said addObject:@"♪"];
        }
        NSString *text = SGKaraokeLineText(line);
        if (line.backing) text = [text stringByAppendingFormat:@" %@", SGKaraokeLineText(line.backing)];
        [at addObject:@(line.start)];
        [said addObject:text];
        last = line;
    }
    if (last) {
        [at addObject:@(last.end)];
        [said addObject:@""];
    }
    *starts = at;
    *texts = said;
}

BOOL SGLyricsResultIsBoilerplatePlaceholder(SGLyricsResult *result) {
    if (!result || result.instrumental) return NO;
    if (result.spicyDocument && [SGSpicyLyricsParser isBoilerplateDocument:result.spicyDocument]) {
        return YES;
    }
    NSMutableArray<NSString *> *samples = [NSMutableArray array];
    if (result.karaokeLines.count) {
        for (SGKaraokeLine *line in result.karaokeLines) {
            NSString *t = [SGKaraokeLineText(line) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (t.length && ![t isEqualToString:@"♪"] && ![t isEqualToString:@"♫"]) [samples addObject:t];
        }
    } else if (result.texts.count) {
        for (NSString *raw in result.texts) {
            NSString *t = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (t.length && ![t isEqualToString:@"♪"] && ![t isEqualToString:@"♫"]) [samples addObject:t];
        }
    }
    if (!samples.count) return NO;
    BOOL sawBoilerplate = NO;
    NSUInteger realLines = 0;
    NSArray<NSString *> *metaPrefixes = @[@"作词", @"作曲", @"编曲", @"词:", @"词：", @"曲:", @"曲：", @"制作人", @"混音", @"录音", @"演唱", @"lyrics by", @"composed by"];
    for (NSString *t in samples) {
        if ([SGSpicyLyricsParser isInstrumentalBoilerplateText:t]) {
            sawBoilerplate = YES;
            continue;
        }
        NSString *lower = t.lowercaseString;
        BOOL isMeta = NO;
        for (NSString *p in metaPrefixes) {
            if ([lower hasPrefix:p]) { isMeta = YES; break; }
        }
        if (!isMeta) realLines++;
    }
    if (sawBoilerplate && realLines == 0) return YES;
    if (sawBoilerplate && samples.count <= 3 && realLines <= 1) return YES;
    return NO;
}

SGLyricsResult *SGLyricsResultFromSpicyDocument(SGSpicyLyricDocument *document) {
    if (!document) return nil;
    if (!document.isInstrumental && [SGSpicyLyricsParser isBoilerplateDocument:document]) {
        return nil;
    }
    SGLyricsResult *res = [SGLyricsResult new];
    res.providerKey = document.sourceId;
    res.provider = document.sourceName;
    res.mapperCredit = document.mapperCredit;
    res.isrc = document.isrc;
    res.title = document.title;
    res.artist = document.artist;
    res.album = document.album;
    res.spicyDocument = document;
    if (document.isInstrumental) {
        res.instrumental = YES;
        return res;
    }
    NSArray<SGKaraokeLine *> *lines = SGKaraokeLinesFromSpicyDocument(document);
    if (!lines.count) return nil;
    res.karaokeLines = lines;
    res.synced = (document.syncType != 2);
    res.wordTimed = (document.syncType == 0);
    NSArray<NSNumber *> *starts = nil;
    NSArray<NSString *> *texts = nil;
    SGLyricsPageLines(lines, &starts, &texts);
    res.starts = starts;
    res.texts = texts;
    return res;
}

#pragma mark - canonical priority waterfall & user order

NSArray<SGLyricsProvider *> *SGLyricsAllProviders(void) {
    static NSArray<SGLyricsProvider *> *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGLyricsProvider *(^make)(NSString *, NSString *, NSString *, SGLyricsTier, NSString *, BOOL, SGLyricsAsk) =
        ^(NSString *key, NSString *name, NSString *detail, SGLyricsTier tier, NSString *badge, BOOL needsName, SGLyricsAsk ask) {
            SGLyricsProvider *provider = [SGLyricsProvider new];
            provider.key = key;
            provider.name = name;
            provider.detail = detail;
            provider.tier = tier;
            provider.tierBadge = badge;
            provider.needsName = needsName;
            provider.ask = ask;
            return provider;
        };
        all = @[
            make(@"local",        @"Local Custom TTML", @"Your .ttml, .json, or .lrc files in Documents/Lyrics.",                 SGLyricsTierPrimary,  @"TTML", NO,  SGLocalTTMLAsk),
            make(@"unison",       @"Unison",            @"Hand-timed community TTML syllable & word lyrics.",                     SGLyricsTierPrimary,  @"SYL",  YES, SGUnisonAsk),
            make(@"amll",         @"AMLL TTML DB",      @"Community-contributed TTML archive with rich timing & translations.",   SGLyricsTierPrimary,  @"SYL",  NO,  SGAMLLAsk),
            make(@"spicy",        @"Spicy Lyrics",      @"Apple Music syllable timing & optional sanctioned community API.",      SGLyricsTierPrimary,  @"SYL",  YES, SGSpicyLyricsAsk),
            make(@"lrcred",       @"LRC.RED",           @"ISRC & metadata-indexed Apple Music word-synced TTML archive.",         SGLyricsTierPrimary,  @"SYL",  NO,  SGLrcRedAsk),
            make(@"lyricsplus",   @"Lyrics+",           @"KPOE multi-source syllable & word-synced aggregator.",                  SGLyricsTierPrimary,  @"SYL",  YES, SGLyricsPlusAsk),
            make(@"lastwave",     @"LastWave",          @"Spotify Track ID & ISRC word-synced lyrics catalog (clashgram.org).",   SGLyricsTierPrimary,  @"WRD",  NO,  SGLastWaveAsk),
            make(@"binilyrics",   @"BiniLyrics",        @"Legacy binimum Apple Music syllable & TTML mirror.",                    SGLyricsTierPrimary,  @"SYL",  YES, SGBiniLyricsAsk),
            make(@"betterlyrics", @"BetterLyrics",      @"Public keyless TTML cache hits (skips 401/429 cleanly).",               SGLyricsTierPrimary,  @"SYL",  YES, SGBetterLyricsAsk),
            make(@"musixmatch",   @"Musixmatch",        @"Spotify's licensed line & word-synced catalogue.",                      SGLyricsTierPrimary,  @"WRD",  NO,  SGMusixmatchAsk),
            make(@"qrc",          @"QQ Music",          @"Native QRC syllable-synced lyrics (TripleDES + zlib, ±3s match).",      SGLyricsTierRegional, @"SYL",  YES, SGQQMusicAsk),
            make(@"krc",          @"Kugou",             @"Native KRC syllable-synced lyrics (XOR + zlib, ±3s match).",            SGLyricsTierRegional, @"SYL",  YES, SGKugouAsk),
            make(@"netease",      @"NetEase",           @"Community word timing (±3s match; censors profanity with asterisks).",  SGLyricsTierRegional, @"WRD",  YES, SGNetEaseAsk),
            make(@"lrclib",       @"LRCLIB",            @"Open-source line-synced fallback catalogue.",                           SGLyricsTierFallback, @"LRC",  YES, SGLrcLibAsk),
        ];
    });
    return all;
}

NSArray<SGLyricsProvider *> *SGLyricsProvidersInTier(SGLyricsTier tier) {
    NSMutableArray<SGLyricsProvider *> *out = [NSMutableArray array];
    for (SGLyricsProvider *p in SGLyricsAllProviders()) {
        if (p.tier == tier) [out addObject:p];
    }
    return out;
}

NSString *SGLyricsTierTitle(SGLyricsTier tier) {
    switch (tier) {
        case SGLyricsTierPrimary:  return @"Primary (Syllable / Word)";
        case SGLyricsTierRegional: return @"Extended / Regional";
        case SGLyricsTierFallback: return @"Fallback (Line-by-Line)";
    }
    return @"Providers";
}

SGLyricsPreset SGLyricsCurrentPreset(void) {
    NSInteger raw = SGInt(SGKeyLyricsPreset, SGLyricsPresetCustom);
    if (raw < SGLyricsPresetBalanced || raw > SGLyricsPresetCustom) return SGLyricsPresetCustom;
    return (SGLyricsPreset)raw;
}

void SGLyricsSetPreset(SGLyricsPreset preset) {
    SGSetInt(SGKeyLyricsPreset, preset);
}

NSArray<NSString *> *SGLyricsOrderForPreset(SGLyricsPreset preset) {
    switch (preset) {
        case SGLyricsPresetBalanced:
            return @[@"local", @"unison", @"amll", @"spicy", @"lrcred", @"lyricsplus", @"lastwave", @"binilyrics", @"betterlyrics", @"musixmatch", @"lrclib"];
        case SGLyricsPresetSyllableStrict:
            return @[@"local", @"unison", @"amll", @"spicy", @"lrcred", @"lyricsplus", @"lastwave", @"binilyrics", @"betterlyrics", @"musixmatch", @"qrc", @"krc", @"netease"];
        case SGLyricsPresetAsianAnime:
            return @[@"qrc", @"krc", @"amll", @"lyricsplus", @"lrcred", @"netease", @"spicy", @"lastwave", @"binilyrics", @"unison", @"betterlyrics", @"local", @"lrclib"];
        case SGLyricsPresetCustom:
            return SGLyricsOrder();
    }
    return @[];
}

NSString *SGLyricsPresetName(SGLyricsPreset preset) {
    switch (preset) {
        case SGLyricsPresetBalanced:       return @"Balanced";
        case SGLyricsPresetSyllableStrict: return @"Syllable Strict";
        case SGLyricsPresetAsianAnime:     return @"Asian / Anime";
        case SGLyricsPresetCustom:         return @"Custom";
    }
    return @"Custom";
}

SGLyricsProvider *SGLyricsProviderFor(NSString *key) {
    for (SGLyricsProvider *provider in SGLyricsAllProviders()) {
        if ([provider.key isEqualToString:key]) return provider;
    }
    return nil;
}

static NSArray<NSString *> *fromLegacyKeys(void) {
    NSUserDefaults *store = NSUserDefaults.standardUserDefaults;
    if ([store objectForKey:kLegacyMusixmatch]) {
        if (!SGFlag(kLegacyMusixmatch, NO)) return @[];
        NSMutableArray<NSString *> *order = [NSMutableArray arrayWithObject:@"musixmatch"];
        if (SGFlag(kLegacyNetEase, NO)) [order addObject:@"netease"];
        return order;
    }
    return nil;
}

NSArray<NSString *> *SGLyricsOrder(void) {
    NSUserDefaults *store = NSUserDefaults.standardUserDefaults;
    id stored = [store objectForKey:SGKeyLyricsProviders];
    NSArray *keys = nil;
    if ([stored isKindOfClass:NSArray.class]) {
        keys = (NSArray *)stored;
    } else {
        // Fresh installs default to None (@[]) until custom sources are enabled.
        keys = fromLegacyKeys() ?: @[];
    }
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (id key in keys) {
        if ([key isKindOfClass:NSString.class] && SGLyricsProviderFor(key) && ![order containsObject:key]) {
            [order addObject:key];
        }
    }
    return order;
}

void SGLyricsSetOrder(NSArray<NSString *> *keys) {
    [NSUserDefaults.standardUserDefaults setObject:keys ?: @[] forKey:SGKeyLyricsProviders];
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:kWaterfallV2Migrated];
}

BOOL SGLyricsEnabled(void) {
    return SGLyricsOrder().count > 0;
}

#pragma mark - track metadata query

static SGLyricsQuery *queryFor(NSString *trackID) {
    SGLyricsQuery *query = [SGLyricsQuery new];
    query.trackID = trackID;
    SPTPlayerTrack *track = SGKaraokeTrackFor(trackID);
    if (!track) return query;
    query.title = SGLyricsString(track.trackTitle);
    query.artist = SGLyricsString(track.artistName);
    NSDictionary *metadata = [track.metadata isKindOfClass:NSDictionary.class] ? track.metadata : nil;
    query.album = SGLyricsString(metadata[@"album_title"]);
    query.isrc = SGLyricsString(metadata[@"isrc"]) ?: SGLyricsString(metadata[@"external_id_isrc"]);
    NSInteger durationMs = SGLyricsInteger(metadata[@"duration"]);
    if (durationMs > 0) query.seconds = durationMs / 1000;
    return query;
}

static NSMutableDictionary<NSString *, NSString *> *sg_isrcs;

static void rememberISRC(NSString *trackID, NSString *rawISRC) {
    if (!trackID.length || !rawISRC.length) return;
    NSString *clean = [[rawISRC stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] uppercaseString];
    if (clean.length < 10) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sg_isrcs = [NSMutableDictionary dictionary]; });
    BOOL changed = NO;
    @synchronized (sg_isrcs) {
        if (![sg_isrcs[trackID] isEqualToString:clean]) {
            if (sg_isrcs.count > 200) [sg_isrcs removeAllObjects];
            sg_isrcs[trackID] = clean;
            changed = YES;
        }
    }
    if (changed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:SGLyricsISRCDidLearnNotification
                                                              object:nil
                                                            userInfo:@{@"trackID": trackID, @"isrc": clean}];
        });
    }
}

NSString *SGLyricsISRCForTrack(NSString *trackID) {
    if (!trackID.length || !sg_isrcs) return nil;
    @synchronized (sg_isrcs) { return sg_isrcs[trackID]; }
}

static void learnFrom(SGLyricsQuery *query, SGLyricsResult *result) {
    if (!query.title.length && result.title.length) query.title = result.title;
    if (!query.artist.length && result.artist.length) query.artist = result.artist;
    if (!query.album.length && result.album.length) query.album = result.album;
    if (!query.isrc.length && result.isrc.length) query.isrc = result.isrc;
    if (query.isrc.length) rememberISRC(query.trackID, query.isrc);
    if (query.seconds <= 0 && result.seconds > 0) query.seconds = result.seconds;
}

#pragma mark - waterfall execution + SQLite caching

NSString *const SGLyricsStatusDidChangeNotification = @"SGLyricsStatusDidChangeNotification";
NSString *const SGLyricsISRCDidLearnNotification = @"SGLyricsISRCDidLearnNotification";

static NSCache<NSString *, id> *sg_kept;
static NSMutableSet<NSString *> *sg_walkedSyllable;
static NSMutableDictionary<NSString *, NSMutableArray *> *sg_waiting;
static NSMutableSet<NSString *> *sg_missing;
static NSMutableSet<NSString *> *sg_inFlight;
static NSMutableSet<NSString *> *sg_exhausted;
static NSMutableSet<NSString *> *sg_instrumental;
static NSMutableDictionary<NSString *, id> *sg_activeWalks;
static NSMutableDictionary<NSString *, NSString *> *sg_credits;
static NSMutableDictionary<NSString *, NSString *> *sg_attributions;
static NSMutableDictionary<NSString *, NSNumber *> *sg_spotifyHas;
static const NSUInteger kNotedTracks = 200;

static void setUp(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sg_kept = [NSCache new];
        sg_kept.countLimit = kKeptTracks;
        sg_waiting = [NSMutableDictionary dictionary];
        sg_missing = [NSMutableSet set];
        sg_inFlight = [NSMutableSet set];
        sg_exhausted = [NSMutableSet set];
        sg_instrumental = [NSMutableSet set];
        sg_activeWalks = [NSMutableDictionary dictionary];
        sg_credits = [NSMutableDictionary dictionary];
        sg_attributions = [NSMutableDictionary dictionary];
        sg_spotifyHas = [NSMutableDictionary dictionary];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(__unused NSNotification *note) {
            [sg_kept removeAllObjects];
            @synchronized (sg_missing) { [sg_missing removeAllObjects]; }
            @synchronized (sg_exhausted) { [sg_exhausted removeAllObjects]; }
        }];
    });
}

void SGLyricsNotifyStatusChange(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SGLyricsStatusDidChangeNotification object:nil];
    });
}

BOOL SGLyricsIsFetchingForTrack(NSString *trackID) {
    setUp();
    if (!trackID.length) return NO;
    BOOL inFlight = NO;
    @synchronized (sg_inFlight) { inFlight = [sg_inFlight containsObject:trackID]; }
    return inFlight || SGKaraokeIsFetchingSpotify(trackID);
}

BOOL SGLyricsIsInstrumentalForTrack(NSString *trackID) {
    setUp();
    if (!trackID.length) return NO;
    BOOL memInst = NO;
    @synchronized (sg_instrumental) { memInst = [sg_instrumental containsObject:trackID]; }
    if (memInst) return YES;
    SGSpicyLyricDocument *doc = SGSpicyDocumentForTrack(trackID);
    if (doc && doc.isInstrumental) return YES;
    return [SGSpicyLyricsCache.shared isCachedInstrumentalForTrackURI:trackID];
}

NSString *SGLyricsProviderOverrideForTrack(NSString *trackID) {
    if (!trackID.length) return nil;
    return [SGSpicyLyricsCache.shared providerOverrideForTrackURI:trackID];
}

NSString *SGLyricsCurrentSourceSummary(NSString *trackID) {
    setUp();
    if (!trackID.length) return @"None";
    SGSpicyLyricDocument *doc = SGSpicyDocumentForTrack(trackID);
    NSArray<SGKaraokeLine *> *lines = SGKaraokeLinesForTrack(trackID);
    if (lines.count > 0 || (doc && doc.lines.count > 0)) {
        NSString *name = doc.sourceName.length ? doc.sourceName : (SGLyricsCreditFor(trackID) ?: @"Spotify");
        NSString *sync = @"Line";
        SGKaraokeTiming kt = lines.count ? SGKaraokeLinesTiming(lines) : SGKaraokeTimingNone;
        if (doc) {
            if (doc.syncType == 0) {
                SGLyricsProvider *prov = SGLyricsProviderFor(doc.sourceId);
                sync = (prov && [prov.tierBadge isEqualToString:@"WRD"]) ? @"Word" : @"Syllable";
            } else if (doc.syncType == 1) {
                sync = @"Line";
            } else {
                sync = @"Plain";
            }
        } else {
            sync = (kt == SGKaraokeTimingWords) ? @"Syllable" : (kt == SGKaraokeTimingLine ? @"Line" : @"Plain");
        }
        return [NSString stringWithFormat:@"%@ · %@", name, sync];
    }
    if (SGLyricsIsFetchingForTrack(trackID)) return @"Searching…";
    if (SGLyricsIsInstrumentalForTrack(trackID)) return @"Instrumental";
    if (SGLyricsDidExhaustForTrack(trackID)) return @"Not Found";
    return @"Auto";
}

BOOL SGLyricsDidExhaustForTrack(NSString *trackID) {
    setUp();
    if (!trackID.length) return NO;
    if (SGKaraokeLinesForTrack(trackID).count > 0) return NO;
    if (SGLyricsIsFetchingForTrack(trackID)) return NO;
    if (SGLyricsIsInstrumentalForTrack(trackID)) return YES;
    BOOL customExhausted = NO;
    @synchronized (sg_exhausted) { customExhausted = [sg_exhausted containsObject:trackID]; }
    if (customExhausted && SGKaraokeDidExhaustSpotify(trackID)) return YES;
    if (!SGLyricsEnabled() && SGKaraokeDidExhaustSpotify(trackID)) return YES;
    if (customExhausted && SGLyricsSpotifyHas(trackID) == 0) return YES;
    return NO;
}

NSString *SGLyricsCacheFormattedSize(void) {
    return [SGSpicyLyricsCache.shared formattedDiskUsage];
}

void SGLyricsCacheClearAll(void) {
    setUp();
    [SGSpicyLyricsCache.shared prepareForClear];
    [SGSpicyLyricsCache.shared clearAll];
    [sg_kept removeAllObjects];
    @synchronized (sg_missing) { [sg_missing removeAllObjects]; }
    @synchronized (sg_exhausted) { [sg_exhausted removeAllObjects]; }
    @synchronized (sg_instrumental) { [sg_instrumental removeAllObjects]; }
    @synchronized (sg_credits) { [sg_credits removeAllObjects]; }
    @synchronized (sg_attributions) { [sg_attributions removeAllObjects]; }
    SGSpicyClearMemoryDocuments();
    SGKaraokeClearMemoryCache();
    if (sg_walkedSyllable) {
        @synchronized (sg_walkedSyllable) { [sg_walkedSyllable removeAllObjects]; }
    }
    SGLyricsNotifyStatusChange();
}

void SGLyricsInvalidateNonSyllableTrackCache(void) {
    setUp();
    dispatch_async(dispatch_get_main_queue(), ^{
        [sg_kept removeAllObjects];
        @synchronized (sg_missing) { [sg_missing removeAllObjects]; }
        @synchronized (sg_exhausted) { [sg_exhausted removeAllObjects]; }
        if (sg_walkedSyllable) {
            @synchronized (sg_walkedSyllable) { [sg_walkedSyllable removeAllObjects]; }
        }
        NSString *playing = SGKaraokePlayingTrack();
        if (!playing.length) {
            SGLyricsNotifyStatusChange();
            return;
        }
        SGSpicyLyricDocument *cur = SGSpicyDocumentForTrack(playing);
        BOOL curIsSyllable = cur && cur.syncType == 0 && SGKaraokeLinesTiming(SGKaraokeLinesForTrack(playing)) == SGKaraokeTimingWords;
        if (!curIsSyllable && SGLyricsEnabled()) {
            SGLyricsFetch(playing, ^(SGLyricsResult *result) {
                if (!result || !result.karaokeLines.count) return;
                if (result.spicyDocument) {
                    SGSpicyKeepDocument(playing, result.spicyDocument);
                    SGLyricsSetAttribution(playing, result.spicyDocument.attributionFooterText);
                }
                if (result.provider.length) SGLyricsSetCredit(playing, result.provider);
                SGKaraokeKeepLines(playing, result.karaokeLines);
                SGLyricsNotifyStatusChange();
            });
        } else {
            SGLyricsNotifyStatusChange();
        }
    });
}

static BOOL betterLines(SGLyricsResult *merged, SGLyricsResult *fresh) {
    if (!fresh.karaokeLines.count) return NO;
    return !merged.karaokeLines.count || SGKaraokeLinesTiming(fresh.karaokeLines) < SGKaraokeLinesTiming(merged.karaokeLines);
}

static NSString *timingName(NSArray<SGKaraokeLine *> *lines) {
    switch (SGKaraokeLinesTiming(lines)) {
        case SGKaraokeTimingWords: return @"syllable/word timed";
        case SGKaraokeTimingLine: return @"line timed";
        default: return @"untimed";
    }
}

static BOOL betterTexts(SGLyricsResult *merged, SGLyricsResult *fresh) {
    if (!fresh.texts.count) return NO;
    return !merged.texts.count || (fresh.synced && !merged.synced);
}

static const NSTimeInterval kNameWait = 1.5, kNamePoll = 0.1;

static BOOL named(SGLyricsQuery *query) {
    return query.title.length && query.artist.length;
}

@interface SGLyricsWalk : NSObject
@property (nonatomic, copy) NSArray<NSString *> *order;
@property (nonatomic) NSUInteger index;
@property (nonatomic, copy) NSArray<NSString *> *tier1Keys;
@property (nonatomic, copy) NSArray<NSString *> *tier2Keys;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *tier1Done;
@property (nonatomic, strong) NSMutableArray<id> *tier1Results;
@property (nonatomic) BOOL tier1Settled;
@property (nonatomic) BOOL tier1TimedOut;
@property (nonatomic) BOOL tier1MissFinalized;
@property (nonatomic, copy) dispatch_block_t tier1TimerBlock;
@property (nonatomic, copy) dispatch_block_t probeTimerBlock;
@property (nonatomic) BOOL lrclibExplicitInstrumental;
@property (nonatomic) BOOL instrumentalProbeInFlight;
@property (nonatomic) BOOL waitingForInstrumentalProbe;
@property (nonatomic) BOOL bypassInstrumentalFastPath;
@property (nonatomic) BOOL bypassOverride;
@property (nonatomic) BOOL deliveredTier1Fallback;
@property (nonatomic) BOOL upgradingTier2ForSyllable;
@property (nonatomic, copy) NSString *forcedSingleProvider;
@property (nonatomic, strong) SGLyricsQuery *query;
@property (nonatomic, strong) SGLyricsResult *merged;
@property (nonatomic, strong) NSMutableArray<NSString *> *passedOver;
@property (nonatomic) NSUInteger failuresAtStart;
@property (nonatomic) uint64_t trackGeneration;
@property (nonatomic) BOOL retriedPassedOver;
@property (nonatomic) BOOL cancelled;
@end

@implementation SGLyricsWalk
@end

static void cancelWalkTimers(SGLyricsWalk *walk) {
    if (!walk) return;
    if (walk.tier1TimerBlock) {
        dispatch_block_cancel(walk.tier1TimerBlock);
        walk.tier1TimerBlock = nil;
    }
    if (walk.probeTimerBlock) {
        dispatch_block_cancel(walk.probeTimerBlock);
        walk.probeTimerBlock = nil;
    }
}

static void ensureSpicyDocument(SGLyricsResult *res, NSString *trackID, SGLyricsProvider *provider) {
    if (!res || res.spicyDocument || !res.karaokeLines.count) return;
    res.spicyDocument = SGSpicyDocumentFromKaraokeLines(
        trackID,
        res.karaokeLines,
        res.providerKey.length ? res.providerKey : provider.key,
        res.provider.length ? res.provider : provider.name,
        res.mapperCredit
    );
}

static BOOL shouldPreferSyllableOverLine(SGLyricsWalk *walk) {
    if (walk.forcedSingleProvider.length) return NO;
    if (SGLyricsPreferredSyncPriority() == SGLyricsSyncPriorityLine) return NO;
    return SGLyricsPreferSyllableOverLineEnabled();
}

static BOOL resultHasSyllableTiming(SGLyricsResult *res);

static void finish(SGLyricsWalk *walk) {
    if (walk.cancelled) return;
    cancelWalkTimers(walk);
    SGLyricsQuery *query = walk.query;
    SGLyricsResult *merged = walk.merged;
    NSString *trackID = query.trackID;
    [sg_activeWalks removeObjectForKey:trackID];
    SGLyricsResult *lyrics = (merged.karaokeLines.count || merged.texts.count) && !SGLyricsResultIsBoilerplatePlaceholder(merged) ? merged : nil;
    BOOL everyoneAsked = !walk.passedOver.count;
    BOOL failed = atomic_load(&sg_failures) != walk.failuresAtStart;
    BOOL preferSyl = shouldPreferSyllableOverLine(walk);
    if (lyrics || (everyoneAsked && !failed) || merged.instrumental) {
        [sg_kept setObject:(lyrics ?: NSNull.null) forKey:trackID];
        if (!sg_walkedSyllable) sg_walkedSyllable = [NSMutableSet set];
        if (preferSyl && everyoneAsked && (!walk.upgradingTier2ForSyllable || resultHasSyllableTiming(lyrics) || !failed)) {
            @synchronized (sg_walkedSyllable) { [sg_walkedSyllable addObject:trackID]; }
        }
        if (!lyrics) {
            @synchronized (sg_missing) {
                if (sg_missing.count > 300) [sg_missing removeAllObjects];
                [sg_missing addObject:trackID];
            }
            if (walk.order.count > 0 || walk.tier1Keys.count > 0 || merged.instrumental) {
                @synchronized (sg_exhausted) {
                    if (sg_exhausted.count > 300) [sg_exhausted removeAllObjects];
                    [sg_exhausted addObject:trackID];
                }
            }
            if (merged.instrumental) {
                @synchronized (sg_instrumental) { [sg_instrumental addObject:trackID]; }
            }
        } else {
            @synchronized (sg_exhausted) { [sg_exhausted removeObject:trackID]; }
            @synchronized (sg_instrumental) { [sg_instrumental removeObject:trackID]; }
        }
    }
    @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
    if (walk.upgradingTier2ForSyllable) {
        if (lyrics && resultHasSyllableTiming(lyrics)) {
            SGLog(@"lyrics: %@ upgraded from Tier-1 line fallback to Tier-2 syllable [%@] (%lu lines)",
                  trackID, lyrics.providerKey ?: lyrics.provider, (unsigned long)lyrics.karaokeLines.count);
            if (lyrics.karaokeLines.count) SGKaraokeKeepLines(trackID, lyrics.karaokeLines);
            if (lyrics.provider.length) SGLyricsSetCredit(trackID, lyrics.provider);
            if (lyrics.spicyDocument) {
                SGSpicyKeepDocument(trackID, lyrics.spicyDocument);
                SGLyricsSetAttribution(trackID, lyrics.spicyDocument.attributionFooterText);
            }
        } else {
            SGLog(@"lyrics: %@ Tier-2 syllable sweep found no syllable match; keeping Tier-1 fallback [%@]",
                  trackID, lyrics.providerKey ?: lyrics.provider ?: @"none");
        }
        NSArray *waiting = sg_waiting[trackID];
        [sg_waiting removeObjectForKey:trackID];
        for (void (^done)(SGLyricsResult *) in waiting) done(lyrics);
        SGLyricsNotifyStatusChange();
        return;
    }
    if (lyrics.spicyDocument) {
        SGSpicyKeepDocument(trackID, lyrics.spicyDocument);
        SGLyricsSetAttribution(trackID, lyrics.spicyDocument.attributionFooterText);
    }
    SGLog(@"lyrics: %@ ends with %@", trackID, lyrics
          ? [NSString stringWithFormat:@"%lu %@ lines from %@ (mapper=%@), %lu page lines",
             (unsigned long)lyrics.karaokeLines.count, timingName(lyrics.karaokeLines),
             lyrics.provider, lyrics.mapperCredit ?: @"none", (unsigned long)lyrics.texts.count]
          : merged.instrumental ? @"instrumental"
          : everyoneAsked && failed ? @"nothing, a request failed on the way; not kept"
          : everyoneAsked ? @"nothing"
          : [NSString stringWithFormat:@"nothing, %@ never knowing its name; not kept",
             [walk.passedOver componentsJoinedByString:@", "]]);
    NSArray *waiting = sg_waiting[trackID];
    [sg_waiting removeObjectForKey:trackID];
    for (void (^done)(SGLyricsResult *) in waiting) done(lyrics);
    SGLyricsNotifyStatusChange();
}

static void acceptProviderAnswer(SGLyricsWalk *walk, SGLyricsProvider *provider, SGLyricsResult *fresh, BOOL hadNameBefore) {
    SGLyricsQuery *query = walk.query;
    SGLyricsResult *merged = walk.merged;
    learnFrom(query, fresh);

    if (SGLyricsResultIsBoilerplatePlaceholder(fresh)) {
        SGLog(@"lyrics: rejected boilerplate placeholder from %@ for %@", provider.key, query.trackID);
        fresh = nil;
    }

    if (!fresh && !hadNameBefore && !walk.retriedPassedOver &&
        ([provider.key isEqualToString:@"local"] || [provider.key isEqualToString:@"amll"] ||
         [provider.key isEqualToString:@"lrcred"] || [provider.key isEqualToString:@"lastwave"])) {
        if (![walk.passedOver containsObject:provider.key]) [walk.passedOver addObject:provider.key];
    }

    if (fresh.instrumental) {
        // Record LRCLIB's exact /api/get instrumental signal only; never let a random Tier-2 provider's
        // flaky instrumental flag abort Tier 2 or poison the 14-day negative instrumental cache.
        if ([provider.key isEqualToString:@"lrclib"]) {
            walk.lrclibExplicitInstrumental = YES;
        }
        return;
    }

    ensureSpicyDocument(fresh, query.trackID, provider);

    if (betterLines(merged, fresh)) {
        merged.karaokeLines = fresh.karaokeLines;
        merged.wordTimed = fresh.wordTimed;
        merged.providerKey = fresh.providerKey.length ? fresh.providerKey : provider.key;
        merged.provider = fresh.provider.length ? fresh.provider : provider.name;
        merged.mapperCredit = fresh.mapperCredit;
        merged.spicyDocument = fresh.spicyDocument;
    }
    if (betterTexts(merged, fresh)) {
        merged.starts = fresh.starts;
        merged.texts = fresh.texts;
        merged.synced = fresh.synced;
        if (!merged.provider) {
            merged.providerKey = fresh.providerKey.length ? fresh.providerKey : provider.key;
            merged.provider = fresh.provider.length ? fresh.provider : provider.name;
            merged.mapperCredit = fresh.mapperCredit;
        }
    }
}

static BOOL resultHasSyllableTiming(SGLyricsResult *res) {
    if (!res) return NO;
    if (res.wordTimed) return YES;
    if (res.spicyDocument && res.spicyDocument.syncType == 0 && res.spicyDocument.lines.count > 0) {
        // Check actual karaoke timing so line-only docs aren't misclassified as syllable-timed.
        if (SGKaraokeLinesTiming(res.karaokeLines) == SGKaraokeTimingWords) return YES;
    }
    return res.karaokeLines.count > 0 && SGKaraokeLinesTiming(res.karaokeLines) == SGKaraokeTimingWords;
}

// Always drain pending SGLyricsFetch callbacks with nil when cancelling a walk so callers
// such as LyricsHook.x never leave a Spotify URLSession task hanging (which leaks Spotify's
// LyricsRepositoryImpl.AsyncSemaphore permit and pins cooperative threads in Task.yield()).
static void drainWaitingWithNil(NSString *trackID) {
    if (!trackID.length) return;
    NSArray *waiting = sg_waiting[trackID];
    [sg_waiting removeObjectForKey:trackID];
    for (void (^done)(SGLyricsResult *) in waiting) {
        done(nil);
    }
}

static void step(SGLyricsWalk *walk) {
    if (walk.cancelled) return;
    if (walk.trackGeneration != 0 && SGTrackGeneration() != walk.trackGeneration) {
        walk.cancelled = YES;
        cancelWalkTimers(walk);
        cancelTasksForTrack(walk.query.trackID);
        [sg_activeWalks removeObjectForKey:walk.query.trackID];
        @synchronized (sg_inFlight) { [sg_inFlight removeObject:walk.query.trackID]; }
        drainWaitingWithNil(walk.query.trackID);
        return;
    }
    SGLyricsQuery *query = walk.query;
    SGLyricsResult *merged = walk.merged;
    BOOL wantSyllable = shouldPreferSyllableOverLine(walk);
    // When Prefer Syllable Over Line-by-Line is ON, only short-circuit Tier 2 when a source returns
    // syllable/word-timed lyrics. On line-only hits, keep walking remaining Tier-2 sources so a richer
    // syllable provider can upgrade cleanly; otherwise keep the best line-timed answer.
    if (merged.synced && merged.texts.count && merged.karaokeLines.count) {
        if (!wantSyllable || resultHasSyllableTiming(merged)) {
            finish(walk);
            return;
        }
    }
    if (walk.index >= walk.order.count) {
        if (walk.passedOver.count && named(query) && !walk.retriedPassedOver) {
            SGLog(@"lyrics: %@ named partway as \"%@\" by \"%@\", asking %@ after all", query.trackID,
                  query.title, query.artist, [walk.passedOver componentsJoinedByString:@", "]);
            walk.order = walk.passedOver;
            walk.index = 0;
            walk.passedOver = [NSMutableArray array];
            walk.retriedPassedOver = YES;
            step(walk);
            return;
        }
        finish(walk);
        return;
    }

    SGLyricsProvider *provider = SGLyricsProviderFor(walk.order[walk.index++]);
    if (!provider) {
        step(walk);
        return;
    }

    BOOL requiresName = provider.needsName;
    if ([provider.key isEqualToString:@"spicy"] && SGSpicyDeveloperAPIKey().length > 0) {
        requiresName = NO;
    }

    BOOL hasNameNow = named(query);
    if (requiresName && !hasNameNow) {
        [walk.passedOver addObject:provider.key];
        step(walk);
        return;
    }

    void (^askProvider)(void) = ^{
        if (walk.cancelled) return;
        setCurrentTaskTrackID(query.trackID);
        provider.ask(query, ^(SGLyricsResult *fresh) {
            if (walk.cancelled) return;
            if (fresh && !fresh.instrumental && !SGLyricsResultIsBoilerplatePlaceholder(fresh)) {
                ensureSpicyDocument(fresh, query.trackID, provider);
                if (fresh.spicyDocument) {
                    NSString *writeTag = [provider.key isEqualToString:@"local"]
                        ? SGLocalLyricsCacheTagFor(query)
                        : (SGLyricsTranslationLanguage() ?: @"");
                    if (![provider.key isEqualToString:@"local"] || writeTag.length > 0) {
                        [SGSpicyLyricsCache.shared save:fresh.spicyDocument cacheSourceId:provider.key sourceTag:writeTag];
                    }
                }
            }
            acceptProviderAnswer(walk, provider, fresh, hasNameNow);
            if (!walk.cancelled && !walk.merged.instrumental) step(walk);
        });
    };

    // 1. Check SQLite cache asynchronously so main thread never blocks on disk/SQLite I/O.
    NSString *cacheTag = [provider.key isEqualToString:@"local"]
        ? SGLocalLyricsCacheTagFor(query)
        : (SGLyricsTranslationLanguage() ?: @"");
    BOOL canUseSQLite = ![provider.key isEqualToString:@"local"] || cacheTag.length > 0;
    if (canUseSQLite && query.trackID.length) {
        [SGSpicyLyricsCache.shared loadAsyncWithTrackURI:query.trackID
                                                sourceId:provider.key
                                             expectedTag:cacheTag
                                              completion:^(SGSpicyLyricDocument *cachedDoc) {
            if (walk.cancelled) return;
            if (cachedDoc) {
                SGLyricsResult *cachedRes = SGLyricsResultFromSpicyDocument(cachedDoc);
                if (cachedRes) {
                    SGLog(@"lyrics: SQLite cache hit for %@ [%@] (%lu lines)",
                          query.trackID, provider.key, (unsigned long)cachedDoc.lines.count);
                    acceptProviderAnswer(walk, provider, cachedRes, hasNameNow);
                    if (!walk.cancelled && !walk.merged.instrumental) step(walk);
                    return;
                }
            }
            askProvider();
        }];
        return;
    }

    // 2. Ask provider & persist parsed syllable timings to SQLite on hit
    askProvider();
}

static void finalizeTier1Miss(SGLyricsWalk *walk) {
    if (walk.cancelled || walk.tier1MissFinalized) return;
    walk.tier1MissFinalized = YES;
    cancelWalkTimers(walk);
    NSString *trackID = walk.query.trackID;
    if (walk.trackGeneration != 0 && SGTrackGeneration() != walk.trackGeneration) {
        walk.cancelled = YES;
        cancelTasksForTrack(trackID);
        [sg_activeWalks removeObjectForKey:trackID];
        @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
        drainWaitingWithNil(trackID);
        return;
    }
    cancelTasksForTrack(trackID);

    // Two-Signal Instrumental Fast-Path:
    // Only skip Tier 2 when ALL 3 hold:
    //   1. All Top-4 Tier-1 providers returned no valid lyrics
    //   2. LRCLIB explicitly returned instrumental: true (NEVER a 404)
    //   3. Spotify's in-memory has_lyrics metadata is explicitly false (0)
    BOOL fastInstOn = SGLyricsFastInstrumentalEnabled() && !walk.bypassInstrumentalFastPath;
    if (fastInstOn && walk.lrclibExplicitInstrumental && SGLyricsSpotifyHas(trackID) == 0) {
        SGLog(@"lyrics: %@ two-signal instrumental fast-path (Tier-1 empty + LRCLIB instrumental=true + Spotify has_lyrics=false); skipping Tier 2", trackID);
        [SGSpicyLyricsCache.shared saveInstrumentalForTrackURI:trackID];
        walk.merged.instrumental = YES;
        finish(walk);
        return;
    }

    // Fall through to Tier 2 (providers #5 onward in user's exact priority order).
    walk.order = walk.tier2Keys ?: @[];
    walk.index = 0;
    step(walk);
}

static void evaluateTier1(SGLyricsWalk *walk) {
    if (walk.cancelled || walk.tier1Settled) return;
    NSString *trackID = walk.query.trackID;
    if (walk.trackGeneration != 0 && SGTrackGeneration() != walk.trackGeneration) {
        walk.cancelled = YES;
        cancelWalkTimers(walk);
        cancelTasksForTrack(trackID);
        [sg_activeWalks removeObjectForKey:trackID];
        @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
        drainWaitingWithNil(trackID);
        return;
    }

    NSUInteger count = walk.tier1Keys.count;
    BOOL wantSyllable = shouldPreferSyllableOverLine(walk);

    if (wantSyllable) {
        // Syllable/Word-First Tier-1 resolution:
        // 1. Rank syllable/word-synced hits strictly in #1 > #2 > #3 > #4 order.
        NSUInteger bestSylIdx = NSNotFound;
        for (NSUInteger i = 0; i < count; i++) {
            id entry = walk.tier1Results[i];
            if (entry && entry != NSNull.null && resultHasSyllableTiming((SGLyricsResult *)entry)) {
                bestSylIdx = i;
                break;
            }
        }
        if (bestSylIdx != NSNotFound) {
            BOOL allHigherFinished = YES;
            for (NSUInteger j = 0; j < bestSylIdx; j++) {
                if (!walk.tier1Done[j].boolValue) {
                    allHigherFinished = NO;
                    break;
                }
            }
            if (allHigherFinished || walk.tier1TimedOut) {
                walk.tier1Settled = YES;
                cancelWalkTimers(walk);
                cancelTasksForTrack(trackID);
                SGLyricsResult *winner = (SGLyricsResult *)walk.tier1Results[bestSylIdx];
                SGLyricsProvider *prov = SGLyricsProviderFor(walk.tier1Keys[bestSylIdx]);
                SGLog(@"lyrics: %@ Tier-1 syllable winner #%lu (%@)%@", trackID, (unsigned long)(bestSylIdx + 1),
                      prov.key ?: winner.providerKey, walk.tier1TimedOut ? @" [timeout]" : @"");
                acceptProviderAnswer(walk, prov, winner, YES);
                finish(walk);
                return;
            }
            return;
        }

        // 2. No syllable hit yet — wait until all 4 Tier-1 slots finish or the Tier-1 timeout expires.
        BOOL allDone = YES;
        for (NSUInteger i = 0; i < count; i++) {
            if (!walk.tier1Done[i].boolValue) {
                allDone = NO;
                break;
            }
        }
        if (!allDone && !walk.tier1TimedOut) return;

        // 3. If Tier 1 found only line-by-line / plain lyrics, publish the highest-ranked hit immediately
        // as a safe fallback AND automatically sweep Tier 2 (#5 onward) for a syllable/word upgrade.
        NSUInteger bestFallbackIdx = NSNotFound;
        for (NSUInteger i = 0; i < count; i++) {
            id entry = walk.tier1Results[i];
            if (entry && entry != NSNull.null) {
                bestFallbackIdx = i;
                break;
            }
        }
        if (bestFallbackIdx != NSNotFound) {
            walk.tier1Settled = YES;
            cancelWalkTimers(walk);
            cancelTasksForTrack(trackID);
            SGLyricsResult *fallback = (SGLyricsResult *)walk.tier1Results[bestFallbackIdx];
            SGLyricsProvider *prov = SGLyricsProviderFor(walk.tier1Keys[bestFallbackIdx]);
            acceptProviderAnswer(walk, prov, fallback, YES);

            if (walk.tier2Keys.count == 0) {
                SGLog(@"lyrics: %@ Tier-1 line fallback #%lu (%@); no Tier-2 sources configured",
                      trackID, (unsigned long)(bestFallbackIdx + 1), prov.key ?: fallback.providerKey);
                finish(walk);
                return;
            }

            // Deliver safe fallback immediately so there is zero dead/blank screen while Tier 2 checks for syllables.
            SGLyricsResult *merged = walk.merged;
            [sg_kept setObject:merged forKey:trackID];
            @synchronized (sg_exhausted) { [sg_exhausted removeObject:trackID]; }
            @synchronized (sg_instrumental) { [sg_instrumental removeObject:trackID]; }
            if (merged.karaokeLines.count) SGKaraokeKeepLines(trackID, merged.karaokeLines);
            if (merged.provider.length) SGLyricsSetCredit(trackID, merged.provider);
            if (merged.spicyDocument) {
                SGSpicyKeepDocument(trackID, merged.spicyDocument);
                SGLyricsSetAttribution(trackID, merged.spicyDocument.attributionFooterText);
            }
            NSArray *waiting = sg_waiting[trackID];
            [sg_waiting removeObjectForKey:trackID];
            for (void (^done)(SGLyricsResult *) in waiting) done(merged);
            SGLyricsNotifyStatusChange();

            walk.deliveredTier1Fallback = YES;
            walk.upgradingTier2ForSyllable = YES;
            walk.order = walk.tier2Keys;
            walk.index = 0;
            SGLog(@"lyrics: %@ Tier-1 best is line-only #%lu (%@); displaying fallback and sweeping Tier-2 [%@] for syllable upgrade",
                  trackID, (unsigned long)(bestFallbackIdx + 1), prov.key ?: fallback.providerKey,
                  [walk.tier2Keys componentsJoinedByString:@" -> "]);
            step(walk);
            return;
        }
    } else {
        NSUInteger bestIdx = NSNotFound;
        for (NSUInteger i = 0; i < count; i++) {
            id entry = walk.tier1Results[i];
            if (entry && entry != NSNull.null) {
                bestIdx = i;
                break;
            }
        }

        if (bestIdx != NSNotFound) {
            BOOL allHigherFinished = YES;
            for (NSUInteger j = 0; j < bestIdx; j++) {
                if (!walk.tier1Done[j].boolValue) {
                    allHigherFinished = NO;
                    break;
                }
            }
            if (allHigherFinished || walk.tier1TimedOut) {
                walk.tier1Settled = YES;
                cancelWalkTimers(walk);
                cancelTasksForTrack(trackID);
                SGLyricsResult *winner = (SGLyricsResult *)walk.tier1Results[bestIdx];
                SGLyricsProvider *prov = SGLyricsProviderFor(walk.tier1Keys[bestIdx]);
                SGLog(@"lyrics: %@ Tier-1 winner #%lu (%@)%@", trackID, (unsigned long)(bestIdx + 1),
                      prov.key ?: winner.providerKey, walk.tier1TimedOut ? @" [timeout]" : @"");
                acceptProviderAnswer(walk, prov, winner, YES);
                finish(walk);
                return;
            }
            // Higher-ranked provider still running within Tier-1 timeout; hold best candidate.
            return;
        }
    }

    BOOL allDone = YES;
    for (NSUInteger i = 0; i < count; i++) {
        if (!walk.tier1Done[i].boolValue) {
            allDone = NO;
            break;
        }
    }
    if (!allDone && !walk.tier1TimedOut) return;

    walk.tier1Settled = YES;
    if (walk.tier1TimerBlock) {
        dispatch_block_cancel(walk.tier1TimerBlock);
        walk.tier1TimerBlock = nil;
    }

    // If all 4 Tier-1 providers missed quickly and the lightweight LRCLIB instrumental probe is
    // still in flight for a track where Spotify has_lyrics == false, give the probe a brief cap
    // so the two-signal fast-path can still skip Tier 2 cleanly.
    if (walk.instrumentalProbeInFlight && !walk.tier1TimedOut &&
        SGLyricsFastInstrumentalEnabled() && !walk.bypassInstrumentalFastPath &&
        SGLyricsSpotifyHas(trackID) == 0) {
        walk.waitingForInstrumentalProbe = YES;
        dispatch_block_t probeCap = dispatch_block_create(0, ^{
            if (walk.cancelled || walk.tier1MissFinalized) return;
            finalizeTier1Miss(walk);
        });
        walk.probeTimerBlock = probeCap;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), probeCap);
        return;
    }

    finalizeTier1Miss(walk);
}

static void launchTier1ParallelRace(SGLyricsWalk *walk, NSInteger cachedBestIdx, SGLyricsResult *cachedBestResult) {
    if (walk.cancelled) return;
    SGLyricsQuery *query = walk.query;
    NSString *trackID = query.trackID;
    NSUInteger tier1Count = walk.tier1Keys.count;
    if (tier1Count == 0) {
        finalizeTier1Miss(walk);
        return;
    }

    BOOL wantSyllable = shouldPreferSyllableOverLine(walk);
    BOOL cachedIsSyllable = cachedBestResult ? resultHasSyllableTiming(cachedBestResult) : NO;

    // If #1 is already warm in SQLite (and satisfies syllable preference when enabled), win with 0 network!
    if (cachedBestIdx == 0 && cachedBestResult && (!wantSyllable || cachedIsSyllable)) {
        SGLyricsProvider *p0 = SGLyricsProviderFor(walk.tier1Keys[0]);
        SGLog(@"lyrics: %@ Tier-1 #1 SQLite cache hit [%@] (0 network)", trackID, p0.key);
        walk.tier1Settled = YES;
        acceptProviderAnswer(walk, p0, cachedBestResult, YES);
        finish(walk);
        return;
    }

    walk.tier1Done = [NSMutableArray arrayWithCapacity:tier1Count];
    walk.tier1Results = [NSMutableArray arrayWithCapacity:tier1Count];
    for (NSUInteger i = 0; i < tier1Count; i++) {
        [walk.tier1Done addObject:@NO];
        [walk.tier1Results addObject:NSNull.null];
    }

    // If slot k was cached in SQLite:
    // - When it already satisfies syllable preference (or preference is off), only race higher slots 0..<k.
    // - When syllable preference is on and cached slot k is line-only, seed slot k as fallback and race all other Tier-1 slots.
    NSUInteger raceLimit = tier1Count;
    NSInteger skipCachedSlot = -1;
    if (cachedBestIdx >= 0 && cachedBestIdx < (NSInteger)tier1Count && cachedBestResult) {
        walk.tier1Done[(NSUInteger)cachedBestIdx] = @YES;
        walk.tier1Results[(NSUInteger)cachedBestIdx] = cachedBestResult;
        if (!wantSyllable || cachedIsSyllable) {
            for (NSUInteger j = (NSUInteger)cachedBestIdx + 1; j < tier1Count; j++) {
                walk.tier1Done[j] = @YES;
            }
            raceLimit = (NSUInteger)cachedBestIdx;
            SGLog(@"lyrics: %@ Tier-1 #%ld SQLite cache candidate [%@]; racing top %lu only",
                  trackID, (long)(cachedBestIdx + 1), walk.tier1Keys[(NSUInteger)cachedBestIdx], (unsigned long)raceLimit);
        } else {
            skipCachedSlot = cachedBestIdx;
            SGLog(@"lyrics: %@ Tier-1 #%ld SQLite line-only fallback [%@]; racing sibling Tier-1 slots for syllable upgrade",
                  trackID, (long)(cachedBestIdx + 1), walk.tier1Keys[(NSUInteger)cachedBestIdx]);
        }
    }

    // Start the user-configurable Tier-1 race timeout (1.5s–6.0s, default 2.5s).
    double timeoutSec = SGLyricsTier1TimeoutSeconds();
    dispatch_block_t timeoutBlock = dispatch_block_create(0, ^{
        if (walk.cancelled || walk.tier1Settled) return;
        walk.tier1TimedOut = YES;
        SGLog(@"lyrics: %@ Tier-1 race timeout reached (%.1fs)", trackID, timeoutSec);
        evaluateTier1(walk);
    });
    walk.tier1TimerBlock = timeoutBlock;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSec * NSEC_PER_SEC)), dispatch_get_main_queue(), timeoutBlock);

    // Parallel LRCLIB /api/get instrumental signal probe (ONLY if Fast Instrumental Detection is ON,
    // LRCLIB is NOT already in Tier 1, we don't already have a cached candidate, and metadata is ready).
    BOOL lrclibInTier1 = [walk.tier1Keys containsObject:@"lrclib"];
    if (SGLyricsFastInstrumentalEnabled() && !walk.bypassInstrumentalFastPath &&
        cachedBestIdx < 0 && !lrclibInTier1 && named(query) && query.seconds > 0) {
        walk.instrumentalProbeInFlight = YES;
        setCurrentTaskTrackID(trackID);
        SGLrcLibProbeInstrumental(query, ^(BOOL isExplicitInstrumental) {
            walk.instrumentalProbeInFlight = NO;
            if (walk.cancelled) return;
            if (isExplicitInstrumental) {
                walk.lrclibExplicitInstrumental = YES;
            }
            if (walk.waitingForInstrumentalProbe && !walk.tier1MissFinalized) {
                finalizeTier1Miss(walk);
            }
        });
    }

    // Fire all needed Tier-1 providers simultaneously on the shared URLSession.
    BOOL hasNameNow = named(query);
    setCurrentTaskTrackID(trackID);
    for (NSUInteger i = 0; i < raceLimit; i++) {
        if ((NSInteger)i == skipCachedSlot) continue;
        NSString *key = walk.tier1Keys[i];
        SGLyricsProvider *provider = SGLyricsProviderFor(key);
        if (!provider) {
            walk.tier1Done[i] = @YES;
            continue;
        }
        BOOL requiresName = provider.needsName;
        if ([provider.key isEqualToString:@"spicy"] && SGSpicyDeveloperAPIKey().length > 0) {
            requiresName = NO;
        }
        if (requiresName && !hasNameNow) {
            if (![walk.passedOver containsObject:provider.key]) [walk.passedOver addObject:provider.key];
            walk.tier1Done[i] = @YES;
            continue;
        }

        NSUInteger slotIdx = i;
        provider.ask(query, ^(SGLyricsResult *fresh) {
            if (walk.cancelled || walk.tier1Settled) return;
            if (walk.trackGeneration != 0 && SGTrackGeneration() != walk.trackGeneration) {
                walk.cancelled = YES;
                cancelWalkTimers(walk);
                cancelTasksForTrack(trackID);
                [sg_activeWalks removeObjectForKey:trackID];
                @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
                drainWaitingWithNil(trackID);
                return;
            }
            learnFrom(query, fresh);

            if (fresh.instrumental) {
                if ([provider.key isEqualToString:@"lrclib"]) {
                    walk.lrclibExplicitInstrumental = YES;
                }
                fresh = nil;
            } else if (SGLyricsResultIsBoilerplatePlaceholder(fresh)) {
                SGLog(@"lyrics: rejected boilerplate placeholder from Tier-1 #%lu (%@) for %@",
                      (unsigned long)(slotIdx + 1), provider.key, trackID);
                fresh = nil;
            }

            if (fresh && (fresh.karaokeLines.count > 0 || fresh.texts.count > 0)) {
                ensureSpicyDocument(fresh, trackID, provider);
                if (fresh.spicyDocument) {
                    NSString *writeTag = [provider.key isEqualToString:@"local"]
                        ? SGLocalLyricsCacheTagFor(query)
                        : (SGLyricsTranslationLanguage() ?: @"");
                    if (![provider.key isEqualToString:@"local"] || writeTag.length > 0) {
                        [SGSpicyLyricsCache.shared save:fresh.spicyDocument cacheSourceId:provider.key sourceTag:writeTag];
                    }
                }
                walk.tier1Results[slotIdx] = fresh;
            } else if (!fresh && !hasNameNow &&
                       ([provider.key isEqualToString:@"local"] || [provider.key isEqualToString:@"amll"] ||
                        [provider.key isEqualToString:@"lrcred"] || [provider.key isEqualToString:@"lastwave"])) {
                if (![walk.passedOver containsObject:provider.key]) [walk.passedOver addObject:provider.key];
            }

            walk.tier1Done[slotIdx] = @YES;
            evaluateTier1(walk);
        });
    }

    // Re-evaluate immediately in case all raced slots were skipped due to missing metadata.
    evaluateTier1(walk);
}

static void startWalkWithOptions(NSString *trackID, SGLyricsQuery *query, uint64_t trackGen,
                                 BOOL bypassInstrumentalFastPath, BOOL bypassOverride, NSString *forcedSingleProvider) {
    if (!sg_waiting[trackID]) return;
    if (trackGen != 0 && SGTrackGeneration() != trackGen) {
        @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
        drainWaitingWithNil(trackID);
        return;
    }
    // Strictly max 1 active lyrics fetch pipeline at a time: cancel any lingering walks for skipped tracks.
    SGLyricsCancelAllFetchesExcept(trackID);
    NSArray<NSString *> *fullOrder = SGLyricsOrder();
    SGLyricsWalk *walk = [SGLyricsWalk new];
    walk.query = query;
    walk.merged = [SGLyricsResult new];
    walk.passedOver = [NSMutableArray array];
    walk.failuresAtStart = atomic_load(&sg_failures);
    walk.trackGeneration = trackGen;
    walk.bypassInstrumentalFastPath = bypassInstrumentalFastPath;
    walk.bypassOverride = bypassOverride;
    walk.forcedSingleProvider = forcedSingleProvider;
    sg_activeWalks[trackID] = walk;

    if (forcedSingleProvider.length) {
        SGLog(@"lyrics: manual single-provider fetch [%@] for %@", forcedSingleProvider, trackID);
        walk.order = @[forcedSingleProvider];
        walk.index = 0;
        step(walk);
        return;
    }

    NSUInteger t1Count = MIN((NSUInteger)4, fullOrder.count);
    walk.tier1Keys = t1Count > 0 ? [fullOrder subarrayWithRange:NSMakeRange(0, t1Count)] : @[];
    walk.tier2Keys = fullOrder.count > t1Count ? [fullOrder subarrayWithRange:NSMakeRange(t1Count, fullOrder.count - t1Count)] : @[];
    walk.order = walk.tier2Keys;

    NSString *expectedTag = SGLyricsTranslationLanguage() ?: @"";
    NSString *localTag = SGLocalLyricsCacheTagFor(query) ?: @"";

    // Single async SQLite inspection: checks per-track provider override, 14-day instrumental
    // negative cache, and warm Tier-1 cached documents in strict #1..#4 order.
    [SGSpicyLyricsCache.shared inspectTier1CacheAsyncWithTrackURI:trackID
                                                        tier1Keys:walk.tier1Keys
                                                      expectedTag:expectedTag
                                                         localTag:localTag
                                                   bypassNegative:bypassInstrumentalFastPath
                                                       completion:^(NSString *overrideProvider,
                                                                    BOOL cachedInstrumental,
                                                                    NSInteger bestTier1Index,
                                                                    SGSpicyLyricDocument *bestTier1Doc) {
        if (walk.cancelled) return;
        if (walk.trackGeneration != 0 && SGTrackGeneration() != walk.trackGeneration) {
            walk.cancelled = YES;
            cancelTasksForTrack(trackID);
            [sg_activeWalks removeObjectForKey:trackID];
            @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
            drainWaitingWithNil(trackID);
            return;
        }

        // 1. Honor manual per-track provider override persisted in SQLite.
        if (!walk.bypassOverride && overrideProvider.length) {
            if ([overrideProvider isEqualToString:@"spotify"]) {
                SGLog(@"lyrics: %@ using saved manual override [spotify]", trackID);
                walk.order = @[];
                walk.tier1Keys = @[];
                walk.tier2Keys = @[];
                finish(walk);
                return;
            }
            if (SGLyricsProviderFor(overrideProvider)) {
                SGLog(@"lyrics: %@ using saved manual override [%@]", trackID, overrideProvider);
                walk.order = @[overrideProvider];
                walk.index = 0;
                step(walk);
                return;
            }
        }

        // 2. Instant <1ms 14-day SQLite negative instrumental cache hit (zero network requests!).
        if (!walk.bypassInstrumentalFastPath && cachedInstrumental) {
            SGLog(@"lyrics: %@ SQLite 14-day negative instrumental cache hit (0 network)", trackID);
            walk.merged.instrumental = YES;
            finish(walk);
            return;
        }

        // 3. Launch Tier-1 parallel race over exact top 4 user-ordered providers.
        SGLog(@"lyrics: Tier-1 parallel [%@] (timeout %.1fs) + Tier-2 [%@] for %@ \"%@\" by \"%@\"",
              [walk.tier1Keys componentsJoinedByString:@", "], SGLyricsTier1TimeoutSeconds(),
              [walk.tier2Keys componentsJoinedByString:@" -> "], trackID, query.title, query.artist);
        SGLyricsResult *cachedRes = bestTier1Doc ? SGLyricsResultFromSpicyDocument(bestTier1Doc) : nil;
        launchTier1ParallelRace(walk, cachedRes ? bestTier1Index : -1, cachedRes);
    }];
}

static void startWalk(NSString *trackID, SGLyricsQuery *query, uint64_t trackGen) {
    startWalkWithOptions(trackID, query, trackGen, NO, NO, nil);
}

static void whenNamed(NSString *trackID, NSTimeInterval waited, uint64_t trackGen) {
    if (!sg_waiting[trackID]) return;
    if (trackGen != 0 && SGTrackGeneration() != trackGen) {
        @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
        drainWaitingWithNil(trackID);
        return;
    }
    SGLyricsQuery *query = queryFor(trackID);
    if (named(query) || waited >= kNameWait) {
        if (!named(query)) SGLog(@"lyrics: the player never named %@ in %.1fs", trackID, waited);
        startWalk(trackID, query, trackGen);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kNamePoll * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        whenNamed(trackID, waited + kNamePoll, trackGen);
    });
}

void SGLyricsCancelAllFetchesExcept(NSString *keepTrackID) {
    setUp();
    void (^cancelBlock)(void) = ^{
        NSArray<NSString *> *activeKeys = sg_activeWalks.allKeys;
        for (NSString *tid in activeKeys) {
            if (keepTrackID.length && [tid isEqualToString:keepTrackID]) continue;
            SGLyricsWalk *w = sg_activeWalks[tid];
            w.cancelled = YES;
            cancelWalkTimers(w);
            [sg_activeWalks removeObjectForKey:tid];
            @synchronized (sg_inFlight) { [sg_inFlight removeObject:tid]; }
            cancelTasksForTrack(tid);
            drainWaitingWithNil(tid);
        }
        NSArray<NSString *> *waitingKeys = sg_waiting.allKeys;
        for (NSString *tid in waitingKeys) {
            if (keepTrackID.length && [tid isEqualToString:keepTrackID]) continue;
            @synchronized (sg_inFlight) { [sg_inFlight removeObject:tid]; }
            cancelTasksForTrack(tid);
            drainWaitingWithNil(tid);
        }
    };
    if (NSThread.isMainThread) cancelBlock();
    else dispatch_async(dispatch_get_main_queue(), cancelBlock);
}

void SGLyricsCancelFetchForTrack(NSString *trackID) {
    setUp();
    if (!trackID.length) return;
    cancelTasksForTrack(trackID);
    void (^cancelBlock)(void) = ^{
        SGLyricsWalk *walk = sg_activeWalks[trackID];
        if (walk) {
            walk.cancelled = YES;
            cancelWalkTimers(walk);
            [sg_activeWalks removeObjectForKey:trackID];
        }
        @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
        drainWaitingWithNil(trackID);
    };
    if (NSThread.isMainThread) cancelBlock();
    else dispatch_async(dispatch_get_main_queue(), cancelBlock);
}

void SGLyricsForceSearchAllSourcesForTrack(NSString *trackID) {
    setUp();
    if (!trackID.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGLyricsCancelFetchForTrack(trackID);
        [SGSpicyLyricsCache.shared clearInstrumentalForTrackURI:trackID];
        [sg_kept removeObjectForKey:trackID];
        @synchronized (sg_missing) { [sg_missing removeObject:trackID]; }
        @synchronized (sg_exhausted) { [sg_exhausted removeObject:trackID]; }
        @synchronized (sg_instrumental) { [sg_instrumental removeObject:trackID]; }
        if (sg_walkedSyllable) {
            @synchronized (sg_walkedSyllable) { [sg_walkedSyllable removeObject:trackID]; }
        }
        SGKaraokeResetTrackForRefetch(trackID);
        SGSpicyKeepDocument(trackID, nil);

        if (!SGLyricsEnabled()) {
            SGKaraokeForceSpotifyForTrack(trackID);
            return;
        }

        sg_waiting[trackID] = [NSMutableArray arrayWithObject:[^(SGLyricsResult *lyrics) {
            if (lyrics && lyrics.karaokeLines.count > 0) {
                SGKaraokeKeepLines(trackID, lyrics.karaokeLines);
                SGLyricsSetCredit(trackID, lyrics.provider);
                SGSpicyLyricDocument *doc = lyrics.spicyDocument
                    ?: SGSpicyDocumentFromKaraokeLines(trackID, lyrics.karaokeLines, lyrics.providerKey ?: @"prism", lyrics.provider ?: @"Prism", lyrics.mapperCredit);
                if (doc) {
                    SGSpicyKeepDocument(trackID, doc);
                    SGLyricsSetAttribution(trackID, doc.attributionFooterText);
                }
                SGLyricsNotifyStatusChange();
            } else {
                // Full manual sweep also checks native Spotify if custom sources found nothing.
                SGKaraokeForceSpotifyForTrack(trackID);
            }
        } copy]];
        @synchronized (sg_inFlight) { [sg_inFlight addObject:trackID]; }
        SGLyricsNotifyStatusChange();

        NSString *playingID = SGKaraokePlayingTrack();
        uint64_t trackGen = (playingID.length && [trackID isEqualToString:playingID]) ? SGTrackGeneration() : 0;
        SGLyricsQuery *query = queryFor(trackID);
        startWalkWithOptions(trackID, query, trackGen, YES, YES, nil);
    });
}

void SGLyricsSwitchProviderForTrack(NSString *trackID, NSString *providerKey) {
    setUp();
    if (!trackID.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGLyricsCancelFetchForTrack(trackID);
        [SGSpicyLyricsCache.shared clearInstrumentalForTrackURI:trackID];
        [SGSpicyLyricsCache.shared setProviderOverride:providerKey forTrackURI:trackID];
        [sg_kept removeObjectForKey:trackID];
        @synchronized (sg_missing) { [sg_missing removeObject:trackID]; }
        @synchronized (sg_exhausted) { [sg_exhausted removeObject:trackID]; }
        @synchronized (sg_instrumental) { [sg_instrumental removeObject:trackID]; }
        if (sg_walkedSyllable) {
            @synchronized (sg_walkedSyllable) { [sg_walkedSyllable removeObject:trackID]; }
        }
        SGKaraokeResetTrackForRefetch(trackID);
        SGSpicyKeepDocument(trackID, nil);

        // Reset to Auto
        if (!providerKey.length) {
            SGLyricsNotifyStatusChange();
            SGKaraokeRequestLyrics(trackID);
            return;
        }

        // Manual switch to Native Spotify
        if ([providerKey isEqualToString:@"spotify"]) {
            SGLyricsNotifyStatusChange();
            SGKaraokeForceSpotifyForTrack(trackID);
            return;
        }

        // Manual switch to one specific custom provider
        sg_waiting[trackID] = [NSMutableArray arrayWithObject:[^(SGLyricsResult *lyrics) {
            if (lyrics && lyrics.karaokeLines.count > 0) {
                SGKaraokeKeepLines(trackID, lyrics.karaokeLines);
                SGLyricsSetCredit(trackID, lyrics.provider);
                SGSpicyLyricDocument *doc = lyrics.spicyDocument
                    ?: SGSpicyDocumentFromKaraokeLines(trackID, lyrics.karaokeLines, lyrics.providerKey ?: providerKey, lyrics.provider ?: @"Prism", lyrics.mapperCredit);
                if (doc) {
                    SGSpicyKeepDocument(trackID, doc);
                    SGLyricsSetAttribution(trackID, doc.attributionFooterText);
                }
            } else {
                @synchronized (sg_exhausted) { [sg_exhausted addObject:trackID]; }
            }
            SGLyricsNotifyStatusChange();
        } copy]];
        @synchronized (sg_inFlight) { [sg_inFlight addObject:trackID]; }
        SGLyricsNotifyStatusChange();

        NSString *playingID = SGKaraokePlayingTrack();
        uint64_t trackGen = (playingID.length && [trackID isEqualToString:playingID]) ? SGTrackGeneration() : 0;
        SGLyricsQuery *query = queryFor(trackID);
        startWalkWithOptions(trackID, query, trackGen, YES, YES, providerKey);
    });
}

void SGLyricsFetch(NSString *trackID, void (^done)(SGLyricsResult *result)) {
    setUp();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!trackID.length) {
            done(nil);
            return;
        }
        id kept = [sg_kept objectForKey:trackID];
        if (kept) {
            BOOL wantSyllable = (SGLyricsPreferredSyncPriority() != SGLyricsSyncPriorityLine) && SGLyricsPreferSyllableOverLineEnabled();
            BOOL walkedFull = NO;
            if (sg_walkedSyllable) {
                @synchronized (sg_walkedSyllable) { walkedFull = [sg_walkedSyllable containsObject:trackID]; }
            }
            BOOL isSyllable = (kept != NSNull.null) && resultHasSyllableTiming((SGLyricsResult *)kept);
            // Don't let a stale line-only cached result block a syllable-timed source when
            // Syllable > Word > Line is active.
            if (!wantSyllable || isSyllable || walkedFull) {
                done(kept == NSNull.null ? nil : kept);
                return;
            }
            [sg_kept removeObjectForKey:trackID];
        }
        NSMutableArray *waiting = sg_waiting[trackID];
        if (waiting) {
            [waiting addObject:[done copy]];
            return;
        }
        sg_waiting[trackID] = [NSMutableArray arrayWithObject:[done copy]];
        @synchronized (sg_inFlight) { [sg_inFlight addObject:trackID]; }
        @synchronized (sg_exhausted) { [sg_exhausted removeObject:trackID]; }
        SGLyricsNotifyStatusChange();
        NSString *playingID = SGKaraokePlayingTrack();
        uint64_t trackGen = (playingID.length && [trackID isEqualToString:playingID]) ? SGTrackGeneration() : 0;
        whenNamed(trackID, 0, trackGen);
    });
}

BOOL SGLyricsMayHave(NSString *trackID) {
    setUp();
    @synchronized (sg_missing) { return ![sg_missing containsObject:trackID]; }
}

void SGLyricsPrefetch(NSString *trackID) {
    if (!trackID.length) return;
    SGLyricsFetch(trackID, ^(SGLyricsResult *result) {});
}

NSInteger SGLyricsSpotifyHas(NSString *trackID) {
    setUp();
    if (!trackID) return -1;
    @synchronized (sg_spotifyHas) {
        NSNumber *has = sg_spotifyHas[trackID];
        return has ? has.integerValue : -1;
    }
}

void SGLyricsNoteSpotifyHas(NSString *trackID, BOOL has) {
    setUp();
    if (!trackID.length) return;
    @synchronized (sg_spotifyHas) {
        NSNumber *noted = sg_spotifyHas[trackID];
        if (noted && noted.boolValue == has) return;
        if (sg_spotifyHas.count >= kNotedTracks) [sg_spotifyHas removeAllObjects];
        sg_spotifyHas[trackID] = @(has);
    }
}

NSString *const SGLyricsOwnRequestKey = @"spotifyglass.ownRequest";

id SGLyricsForcedFlag(NSString *key) {
    static BOOL on;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ on = SGLyricsEnabled(); });
    if (!on) return nil;
    if ([key isEqualToString:@"ios-nowplaying-scroll-impl.scroll_cards_async_loading_timeout_ms"]) return @5000;
    return nil;
}

__attribute__((constructor)) static void registerForcer(void) {
    SGRegisterFlagForcer(NO, ^id(NSString *key) { return SGLyricsForcedFlag(key); }, nil);
}

#pragma mark - translations & source credits

NSArray<NSString *> *SGLyricsTranslationLanguages(void) {
    return @[@"", @"ar", @"zh-Hans", @"zh-Hant", @"cs", @"da", @"nl", @"en", @"fi", @"fr", @"de", @"el", @"he",
             @"hi", @"hu", @"id", @"it", @"ja", @"ko", @"nb", @"pl", @"pt", @"ro", @"ru", @"sk", @"es", @"sv",
             @"th", @"tr", @"uk", @"vi"];
}

NSArray<NSString *> *SGLyricsTranslationLanguageNames(void) {
    NSLocale *english = [NSLocale localeWithLocaleIdentifier:@"en"];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *tag in SGLyricsTranslationLanguages()) {
        [names addObject:tag.length ? [english localizedStringForLocaleIdentifier:tag] ?: tag : @"Any"];
    }
    return names;
}

NSString *SGLyricsTranslationLanguage(void) {
    NSArray<NSString *> *tags = SGLyricsTranslationLanguages();
    NSInteger index = SGInt(SGKeyLyricsTranslationLanguage, 0);
    return index > 0 && index < (NSInteger)tags.count ? tags[(NSUInteger)index] : nil;
}

NSString *SGLyricsCreditFor(NSString *trackID) {
    setUp();
    @synchronized (sg_credits) { return trackID ? sg_credits[trackID] : nil; }
}

void SGLyricsSetCredit(NSString *trackID, NSString *name) {
    setUp();
    if (!trackID.length) return;
    @synchronized (sg_credits) {
        if (sg_credits.count >= kKeptTracks) [sg_credits removeAllObjects];
        sg_credits[trackID] = name ?: @"Spotify";
    }
}

NSString *SGLyricsAttributionFor(NSString *trackID) {
    setUp();
    if (!trackID.length) return nil;
    @synchronized (sg_attributions) {
        NSString *attr = sg_attributions[trackID];
        if (attr.length) return attr;
    }
    SGSpicyLyricDocument *doc = SGSpicyDocumentForTrack(trackID);
    if (doc) return doc.attributionFooterText;
    NSString *credit = SGLyricsCreditFor(trackID);
    if (!credit.length) return nil;
    return [SGSpicyLyricDocument formatAttributionWithSourceId:credit.lowercaseString
                                                    sourceName:credit
                                                  mapperCredit:nil
                                                   songwriters:@[]];
}

void SGLyricsSetAttribution(NSString *trackID, NSString *attribution) {
    setUp();
    if (!trackID.length) return;
    @synchronized (sg_attributions) {
        if (sg_attributions.count >= kKeptTracks) [sg_attributions removeAllObjects];
        if (attribution.length) sg_attributions[trackID] = attribution;
        else [sg_attributions removeObjectForKey:trackID];
    }
}

void SGLyricsMigrateLegacyKeys(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    id existing = [defaults objectForKey:SGKeyLyricsProviders];
    if (!existing) {
        NSArray<NSString *> *legacy = fromLegacyKeys();
        if (legacy) {
            SGLyricsSetOrder(legacy);
            SGSetEnabled(SGKeyLyricsAllTracks, SGFlag(kLegacyAllTracks, NO));
            SGLog(@"lyrics: carried legacy Musixmatch switches over as %@", [legacy componentsJoinedByString:@", "]);
        } else {
            [defaults setBool:YES forKey:kWaterfallV2Migrated];
        }
        return;
    }

    // One-time upgrade for existing users who had a non-empty v1 source list before Local/AMLL/Spicy existed:
    // keep any source they turned off disabled, while ordering active + new waterfall sources cleanly.
    if (![defaults boolForKey:kWaterfallV2Migrated] && [existing isKindOfClass:NSArray.class]) {
        NSArray *oldList = (NSArray *)existing;
        if (oldList.count > 0 && ![oldList containsObject:@"local"] && ![oldList containsObject:@"amll"] && ![oldList containsObject:@"spicy"]) {
            NSSet *oldAll = [NSSet setWithArray:@[@"binilyrics", @"musixmatch", @"unison", @"netease", @"lrclib"]];
            NSMutableSet *disabledOld = [oldAll mutableCopy];
            for (id k in oldList) {
                if ([k isKindOfClass:NSString.class]) [disabledOld removeObject:k];
            }
            NSArray<NSString *> *v2Order = @[@"local", @"unison", @"amll", @"spicy", @"binilyrics", @"musixmatch", @"netease", @"lrclib"];
            NSMutableArray<NSString *> *upgraded = [NSMutableArray array];
            for (NSString *cand in v2Order) {
                if (![disabledOld containsObject:cand]) [upgraded addObject:cand];
            }
            [defaults setObject:upgraded forKey:SGKeyLyricsProviders];
            SGLog(@"lyrics: upgraded source waterfall to %@", [upgraded componentsJoinedByString:@" -> "]);
        }
        [defaults setBool:YES forKey:kWaterfallV2Migrated];
    }
}

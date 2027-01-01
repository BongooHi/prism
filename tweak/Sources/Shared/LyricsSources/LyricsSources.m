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
#import <QuartzCore/QuartzCore.h>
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
static NSMutableDictionary<NSString *, NSString *> *sg_loadingProviders;
static NSMutableDictionary<NSString *, id> *sg_activeWalks;
static NSMutableDictionary<NSString *, NSString *> *sg_credits;
static NSMutableDictionary<NSString *, NSString *> *sg_attributions;
static NSMutableDictionary<NSString *, NSNumber *> *sg_spotifyHas;
static _Atomic uint64_t sg_requestToken = 0;
static const NSUInteger kNotedTracks = 200;

// Rolling per-provider latency EMA storage (blended with realistic provider baselines).
static NSString *const kLatencyEMAPrefsKey = @"spotifyglass.lyricsProviderLatencyEMA";
static NSMutableDictionary<NSString *, NSDictionary *> *sg_latencyEMA;

static double baselineLatencyMsForProvider(NSString *key) {
    if (!key.length) return 750.0;
    if ([key isEqualToString:@"local"])        return 15.0;
    if ([key isEqualToString:@"spotify"])      return 250.0;
    if ([key isEqualToString:@"lrclib"])       return 450.0;
    if ([key isEqualToString:@"unison"])       return 520.0;
    if ([key isEqualToString:@"amll"])         return 560.0;
    if ([key isEqualToString:@"spicy"])        return 620.0;
    if ([key isEqualToString:@"lrcred"])       return 680.0;
    if ([key isEqualToString:@"lyricsplus"])   return 740.0;
    if ([key isEqualToString:@"binilyrics"])   return 780.0;
    if ([key isEqualToString:@"betterlyrics"]) return 820.0;
    if ([key isEqualToString:@"lastwave"])     return 960.0;
    if ([key isEqualToString:@"musixmatch"])   return 1050.0;
    if ([key isEqualToString:@"netease"])      return 1150.0;
    if ([key isEqualToString:@"qrc"])          return 1250.0;
    if ([key isEqualToString:@"krc"])          return 1350.0;
    return 750.0;
}

static double hitProbabilityForProvider(NSString *key) {
    if ([key isEqualToString:@"local"]) return 0.15;
    SGLyricsProvider *p = SGLyricsProviderFor(key);
    if (!p) return 0.40;
    switch (p.tier) {
        case SGLyricsTierPrimary:  return 0.48;
        case SGLyricsTierFallback: return 0.42;
        case SGLyricsTierRegional: return 0.32;
    }
    return 0.40;
}

static void ensureLatencyEMA(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:kLatencyEMAPrefsKey];
        sg_latencyEMA = [saved isKindOfClass:NSDictionary.class] ? [saved mutableCopy] : [NSMutableDictionary dictionary];
    });
}

static void recordProviderLatencyMs(NSString *providerKey, double elapsedMs) {
    if (!providerKey.length || !isfinite(elapsedMs) || elapsedMs <= 0.0) return;
    ensureLatencyEMA();
    BOOL isLocal = [providerKey isEqualToString:@"local"];
    double clamped = isLocal ? MAX(5.0, MIN(500.0, elapsedMs)) : MAX(30.0, MIN(4500.0, elapsedMs));
    NSDictionary *snapshot = nil;
    @synchronized (sg_latencyEMA) {
        NSDictionary *prev = sg_latencyEMA[providerKey];
        double prevEMA = [prev[@"ema"] respondsToSelector:@selector(doubleValue)] ? [prev[@"ema"] doubleValue] : baselineLatencyMsForProvider(providerKey);
        NSInteger count = [prev[@"n"] respondsToSelector:@selector(integerValue)] ? [prev[@"n"] integerValue] : 0;
        double updated = (count <= 0) ? clamped : (0.25 * clamped + 0.75 * prevEMA);
        NSInteger nextCount = MIN(count + 1, 200);
        sg_latencyEMA[providerKey] = @{@"ema": @(round(updated)), @"n": @(nextCount)};
        snapshot = [sg_latencyEMA copy];
    }
    if (snapshot) {
        [NSUserDefaults.standardUserDefaults setObject:snapshot forKey:kLatencyEMAPrefsKey];
    }
}

double SGLyricsEstimatedProviderLatencyMs(NSString *providerKey) {
    ensureLatencyEMA();
    double base = baselineLatencyMsForProvider(providerKey);
    NSDictionary *entry = nil;
    @synchronized (sg_latencyEMA) {
        entry = sg_latencyEMA[providerKey];
    }
    if (![entry isKindOfClass:NSDictionary.class]) return base;
    double ema = [entry[@"ema"] respondsToSelector:@selector(doubleValue)] ? [entry[@"ema"] doubleValue] : base;
    NSInteger n = [entry[@"n"] respondsToSelector:@selector(integerValue)] ? [entry[@"n"] integerValue] : 0;
    if (n <= 0) return base;
    double weight = (MIN((double)n, 8.0) / 8.0) * 0.70;
    return base * (1.0 - weight) + ema * weight;
}

SGLyricsLookupSpeedEstimate SGLyricsEstimateLookupSpeed(NSArray<NSString *> *orderedKeys) {
    SGLyricsLookupSpeedEstimate est = { SGLyricsLookupSpeedInstant, 0, 0.25, 0.50, 320.0 };
    NSUInteger count = orderedKeys.count;
    est.activeCount = count;
    if (count == 0) {
        double spMs = SGLyricsEstimatedProviderLatencyMs(@"spotify");
        est.typicalSeconds = spMs / 1000.0;
        est.maxFallbackSeconds = (spMs * 2.0) / 1000.0;
        est.scoreMs = spMs * 0.72 + (spMs * 2.0) * 0.28;
        est.tier = SGLyricsLookupSpeedInstant;
        return est;
    }

    double spFallbackMs = SGLyricsEstimatedProviderLatencyMs(@"spotify");
    double cumulativeMs = 0.0;
    double survival = 1.0;
    double expectedMs = 0.0;
    for (NSUInteger i = 0; i < count; i++) {
        NSString *key = orderedKeys[i];
        double lat = SGLyricsEstimatedProviderLatencyMs(key);
        cumulativeMs += lat;
        double pHit = hitProbabilityForProvider(key);
        expectedMs += survival * pHit * cumulativeMs;
        survival *= (1.0 - pHit);
    }
    double maxFallbackMs = cumulativeMs + spFallbackMs;
    expectedMs += survival * maxFallbackMs;

    double scoreMs = expectedMs * 0.72 + maxFallbackMs * 0.28;
    est.typicalSeconds = MAX(0.05, expectedMs / 1000.0);
    est.maxFallbackSeconds = MAX(est.typicalSeconds, maxFallbackMs / 1000.0);
    est.scoreMs = scoreMs;

    if (scoreMs <= 650.0)       est.tier = SGLyricsLookupSpeedInstant;
    else if (scoreMs <= 1450.0) est.tier = SGLyricsLookupSpeedFast;
    else if (scoreMs <= 2500.0) est.tier = SGLyricsLookupSpeedModerate;
    else if (scoreMs <= 3800.0) est.tier = SGLyricsLookupSpeedSlow;
    else                        est.tier = SGLyricsLookupSpeedVerySlow;
    return est;
}

NSString *SGLyricsLookupSpeedTierLabel(SGLyricsLookupSpeedTier tier) {
    switch (tier) {
        case SGLyricsLookupSpeedInstant:  return @"Instant";
        case SGLyricsLookupSpeedFast:     return @"Fast";
        case SGLyricsLookupSpeedModerate: return @"Moderate";
        case SGLyricsLookupSpeedSlow:     return @"Slow";
        case SGLyricsLookupSpeedVerySlow: return @"Very Slow";
    }
    return @"Moderate";
}

UIColor *SGLyricsLookupSpeedTierColor(SGLyricsLookupSpeedTier tier) {
    switch (tier) {
        case SGLyricsLookupSpeedInstant:  return UIColor.systemCyanColor;
        case SGLyricsLookupSpeedFast:     return UIColor.systemGreenColor;
        case SGLyricsLookupSpeedModerate: return UIColor.systemYellowColor;
        case SGLyricsLookupSpeedSlow:     return UIColor.systemOrangeColor;
        case SGLyricsLookupSpeedVerySlow: return UIColor.systemRedColor;
    }
    return UIColor.systemYellowColor;
}

static void setUp(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sg_kept = [NSCache new];
        sg_kept.countLimit = kKeptTracks;
        sg_waiting = [NSMutableDictionary dictionary];
        sg_missing = [NSMutableSet set];
        sg_inFlight = [NSMutableSet set];
        sg_exhausted = [NSMutableSet set];
        sg_loadingProviders = [NSMutableDictionary dictionary];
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

static void setActiveLoadingProvider(NSString *trackID, NSString *providerName) {
    setUp();
    if (!trackID.length) return;
    BOOL changed = NO;
    @synchronized (sg_loadingProviders) {
        NSString *prev = sg_loadingProviders[trackID];
        if (providerName.length) {
            if (![prev isEqualToString:providerName]) {
                sg_loadingProviders[trackID] = providerName;
                changed = YES;
            }
        } else if (prev != nil) {
            [sg_loadingProviders removeObjectForKey:trackID];
            changed = YES;
        }
    }
    if (changed) SGLyricsNotifyStatusChange();
}

NSString *SGLyricsActiveLoadingProviderForTrack(NSString *trackID) {
    setUp();
    if (!trackID.length) return nil;
    NSString *name = nil;
    @synchronized (sg_loadingProviders) {
        name = sg_loadingProviders[trackID];
    }
    if (name.length) return name;
    if (SGKaraokeIsFetchingSpotify(trackID)) return @"Spotify";
    return nil;
}

BOOL SGLyricsIsFetchingForTrack(NSString *trackID) {
    setUp();
    if (!trackID.length) return NO;
    BOOL inFlight = NO;
    @synchronized (sg_inFlight) { inFlight = [sg_inFlight containsObject:trackID]; }
    return inFlight || SGKaraokeIsFetchingSpotify(trackID);
}

NSString *SGLyricsProviderOverrideForTrack(NSString *trackID) {
    if (!trackID.length) return nil;
    return [SGSpicyLyricsCache.shared providerOverrideForTrackURI:trackID];
}

static NSString *displayNameForProviderKey(NSString *providerKey) {
    if (!providerKey.length) return nil;
    if ([providerKey isEqualToString:@"spotify"]) return @"Spotify";
    return SGLyricsProviderFor(providerKey).name ?: providerKey;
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
    NSString *overrideKey = SGLyricsProviderOverrideForTrack(trackID);
    if (SGLyricsIsFetchingForTrack(trackID)) {
        NSString *activeName = SGLyricsActiveLoadingProviderForTrack(trackID);
        if (!activeName.length && overrideKey.length) activeName = displayNameForProviderKey(overrideKey);
        return activeName.length
            ? [NSString stringWithFormat:@"%@ · Loading...", activeName]
            : @"Searching...";
    }
    if (SGLyricsDidExhaustForTrack(trackID)) {
        if (overrideKey.length) {
            NSString *overrideName = displayNameForProviderKey(overrideKey);
            if (overrideName.length) return [NSString stringWithFormat:@"%@ · Not Found", overrideName];
        }
        return @"Not Found";
    }
    return @"Auto";
}

BOOL SGLyricsDidExhaustForTrack(NSString *trackID) {
    setUp();
    if (!trackID.length) return NO;
    if (SGKaraokeLinesForTrack(trackID).count > 0) return NO;
    if (SGLyricsIsFetchingForTrack(trackID)) return NO;
    BOOL customExhausted = NO;
    @synchronized (sg_exhausted) { customExhausted = [sg_exhausted containsObject:trackID]; }
    NSString *overrideKey = SGLyricsProviderOverrideForTrack(trackID);
    if (overrideKey.length) {
        if ([overrideKey isEqualToString:@"spotify"]) return SGKaraokeDidExhaustSpotify(trackID);
        return customExhausted;
    }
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
    @synchronized (sg_loadingProviders) { [sg_loadingProviders removeAllObjects]; }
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
@property (nonatomic) BOOL bypassOverride;
@property (nonatomic, copy) NSString *forcedSingleProvider;
@property (nonatomic, strong) SGLyricsQuery *query;
@property (nonatomic, strong) SGLyricsResult *merged;
@property (nonatomic, strong) NSMutableArray<NSString *> *passedOver;
@property (nonatomic) NSUInteger failuresAtStart;
@property (nonatomic) uint64_t trackGeneration;
@property (nonatomic) uint64_t requestToken;
@property (nonatomic) BOOL retriedPassedOver;
@property (nonatomic) BOOL cancelled;
@end

@implementation SGLyricsWalk
@end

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

static BOOL resultHasSyllableTiming(SGLyricsResult *res);

static BOOL walkWantsWordTiming(SGLyricsWalk *walk) {
    if (walk.forcedSingleProvider.length) return NO;
    return SGLyricsPreferredSyncPriority() != SGLyricsSyncPriorityLine;
}

static BOOL walkIsStale(SGLyricsWalk *walk) {
    if (!walk || walk.cancelled) return YES;
    if (walk.trackGeneration != 0 && SGTrackGeneration() != walk.trackGeneration) return YES;
    if (walk.requestToken != 0 && atomic_load(&sg_requestToken) != walk.requestToken) return YES;
    return NO;
}

static void finish(SGLyricsWalk *walk) {
    if (walkIsStale(walk)) return;
    SGLyricsQuery *query = walk.query;
    SGLyricsResult *merged = walk.merged;
    NSString *trackID = query.trackID;
    [sg_activeWalks removeObjectForKey:trackID];
    setActiveLoadingProvider(trackID, nil);
    SGLyricsResult *lyrics = (merged.karaokeLines.count || merged.texts.count) && !SGLyricsResultIsBoilerplatePlaceholder(merged) ? merged : nil;
    BOOL everyoneAsked = !walk.passedOver.count;
    BOOL failed = atomic_load(&sg_failures) != walk.failuresAtStart;
    if (lyrics || (everyoneAsked && !failed)) {
        [sg_kept setObject:(lyrics ?: NSNull.null) forKey:trackID];
        if (!sg_walkedSyllable) sg_walkedSyllable = [NSMutableSet set];
        if (walkWantsWordTiming(walk) && everyoneAsked && (resultHasSyllableTiming(lyrics) || !failed)) {
            @synchronized (sg_walkedSyllable) { [sg_walkedSyllable addObject:trackID]; }
        }
        if (!lyrics) {
            @synchronized (sg_missing) {
                if (sg_missing.count > 300) [sg_missing removeAllObjects];
                [sg_missing addObject:trackID];
            }
            if (walk.order.count > 0 || walk.forcedSingleProvider.length) {
                @synchronized (sg_exhausted) {
                    if (sg_exhausted.count > 300) [sg_exhausted removeAllObjects];
                    [sg_exhausted addObject:trackID];
                }
            }
        } else {
            @synchronized (sg_exhausted) { [sg_exhausted removeObject:trackID]; }
        }
    }
    @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
    if (lyrics.spicyDocument) {
        SGSpicyKeepDocument(trackID, lyrics.spicyDocument);
        SGLyricsSetAttribution(trackID, lyrics.spicyDocument.attributionFooterText);
    }
    SGLog(@"lyrics: %@ ends with %@", trackID, lyrics
          ? [NSString stringWithFormat:@"%lu %@ lines from %@ (mapper=%@), %lu page lines",
             (unsigned long)lyrics.karaokeLines.count, timingName(lyrics.karaokeLines),
             lyrics.provider, lyrics.mapperCredit ?: @"none", (unsigned long)lyrics.texts.count]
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

    if (SGLyricsResultIsBoilerplatePlaceholder(fresh) || fresh.instrumental) {
        if (SGLyricsResultIsBoilerplatePlaceholder(fresh)) {
            SGLog(@"lyrics: rejected boilerplate placeholder from %@ for %@", provider.key, query.trackID);
        }
        fresh = nil;
    }

    if (!fresh && !hadNameBefore && !walk.retriedPassedOver &&
        ([provider.key isEqualToString:@"local"] || [provider.key isEqualToString:@"amll"] ||
         [provider.key isEqualToString:@"lrcred"] || [provider.key isEqualToString:@"lastwave"])) {
        if (![walk.passedOver containsObject:provider.key]) [walk.passedOver addObject:provider.key];
    }

    if (!fresh) return;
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
    NSString *trackID = walk.query.trackID;
    if (walkIsStale(walk)) {
        walk.cancelled = YES;
        cancelTasksForTrack(trackID);
        if (sg_activeWalks[trackID] == walk) {
            [sg_activeWalks removeObjectForKey:trackID];
            setActiveLoadingProvider(trackID, nil);
            @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
            drainWaitingWithNil(trackID);
        }
        return;
    }
    SGLyricsQuery *query = walk.query;
    SGLyricsResult *merged = walk.merged;
    BOOL wantWordTiming = walkWantsWordTiming(walk);
    if (merged.synced && merged.texts.count && merged.karaokeLines.count) {
        if (!wantWordTiming || resultHasSyllableTiming(merged)) {
            finish(walk);
            return;
        }
    }
    if (walk.index >= walk.order.count) {
        if (walk.passedOver.count && named(query) && !walk.retriedPassedOver) {
            SGLog(@"lyrics: %@ named partway as \"%@\" by \"%@\", asking %@ after all", trackID,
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
        if (walkIsStale(walk)) {
            walk.cancelled = YES;
            cancelTasksForTrack(trackID);
            if (sg_activeWalks[trackID] == walk) {
                [sg_activeWalks removeObjectForKey:trackID];
                setActiveLoadingProvider(trackID, nil);
                @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
                drainWaitingWithNil(trackID);
            }
            return;
        }
        setActiveLoadingProvider(trackID, provider.name);
        setCurrentTaskTrackID(trackID);
        CFTimeInterval startedAt = CACurrentMediaTime();
        provider.ask(query, ^(SGLyricsResult *fresh) {
            if (walk.cancelled) return;
            if (walkIsStale(walk)) {
                walk.cancelled = YES;
                cancelTasksForTrack(trackID);
                if (sg_activeWalks[trackID] == walk) {
                    [sg_activeWalks removeObjectForKey:trackID];
                    setActiveLoadingProvider(trackID, nil);
                    @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
                    drainWaitingWithNil(trackID);
                }
                return;
            }
            double elapsedMs = (CACurrentMediaTime() - startedAt) * 1000.0;
            recordProviderLatencyMs(provider.key, elapsedMs);
            if (fresh && !fresh.instrumental && !SGLyricsResultIsBoilerplatePlaceholder(fresh)) {
                ensureSpicyDocument(fresh, trackID, provider);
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
            if (!walk.cancelled) step(walk);
        });
    };

    // 1. Check SQLite cache asynchronously so main thread never blocks on disk/SQLite I/O.
    NSString *cacheTag = [provider.key isEqualToString:@"local"]
        ? SGLocalLyricsCacheTagFor(query)
        : (SGLyricsTranslationLanguage() ?: @"");
    BOOL canUseSQLite = ![provider.key isEqualToString:@"local"] || cacheTag.length > 0;
    if (canUseSQLite && trackID.length) {
        [SGSpicyLyricsCache.shared loadAsyncWithTrackURI:trackID
                                                sourceId:provider.key
                                             expectedTag:cacheTag
                                              completion:^(SGSpicyLyricDocument *cachedDoc) {
            if (walk.cancelled) return;
            if (walkIsStale(walk)) {
                walk.cancelled = YES;
                cancelTasksForTrack(trackID);
                if (sg_activeWalks[trackID] == walk) {
                    [sg_activeWalks removeObjectForKey:trackID];
                    setActiveLoadingProvider(trackID, nil);
                    @synchronized (sg_inFlight) { [sg_inFlight removeObject:trackID]; }
                    drainWaitingWithNil(trackID);
                }
                return;
            }
            if (cachedDoc && !cachedDoc.isInstrumental && ![SGSpicyLyricsParser isBoilerplateDocument:cachedDoc]) {
                SGLyricsResult *cachedRes = SGLyricsResultFromSpicyDocument(cachedDoc);
                if (cachedRes) {
                    SGLog(@"lyrics: SQLite cache hit for %@ [%@] (%lu lines)",
                          trackID, provider.key, (unsigned long)cachedDoc.lines.count);
                    acceptProviderAnswer(walk, provider, cachedRes, hasNameNow);
                    if (!walk.cancelled) step(walk);
                    return;
                }
            }
            askProvider();
        }];
        return;
    }

    // 2. Ask provider & persist parsed timings to SQLite on hit.
    askProvider();
}

static void startWalkWithOptions(NSString *trackID, SGLyricsQuery *query, uint64_t trackGen,
                                 BOOL bypassOverride, NSString *forcedSingleProvider, uint64_t requestToken) {
    if (!sg_waiting[trackID]) return;
    if ((trackGen != 0 && SGTrackGeneration() != trackGen) ||
        (requestToken != 0 && atomic_load(&sg_requestToken) != requestToken)) {
        setActiveLoadingProvider(trackID, nil);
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
    walk.requestToken = requestToken;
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

    // Honor saved per-track manual provider override from SQLite (fast lock-free RAM mirror).
    NSString *overrideProvider = bypassOverride ? nil : [SGSpicyLyricsCache.shared providerOverrideForTrackURI:trackID];
    if (overrideProvider.length) {
        if ([overrideProvider isEqualToString:@"spotify"]) {
            SGLog(@"lyrics: %@ using saved manual override [spotify]", trackID);
            walk.order = @[];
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

    SGLog(@"lyrics: waterfall [%@] for %@ \"%@\" by \"%@\"",
          [fullOrder componentsJoinedByString:@" -> "], trackID, query.title, query.artist);
    walk.order = fullOrder ?: @[];
    walk.index = 0;
    step(walk);
}

static void startWalk(NSString *trackID, SGLyricsQuery *query, uint64_t trackGen) {
    startWalkWithOptions(trackID, query, trackGen, NO, nil, 0);
}

static void whenNamed(NSString *trackID, NSTimeInterval waited, uint64_t trackGen) {
    if (!sg_waiting[trackID]) return;
    if (trackGen != 0 && SGTrackGeneration() != trackGen) {
        setActiveLoadingProvider(trackID, nil);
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
            [sg_activeWalks removeObjectForKey:tid];
            setActiveLoadingProvider(tid, nil);
            @synchronized (sg_inFlight) { [sg_inFlight removeObject:tid]; }
            cancelTasksForTrack(tid);
            drainWaitingWithNil(tid);
        }
        NSArray<NSString *> *waitingKeys = sg_waiting.allKeys;
        for (NSString *tid in waitingKeys) {
            if (keepTrackID.length && [tid isEqualToString:keepTrackID]) continue;
            setActiveLoadingProvider(tid, nil);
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
            [sg_activeWalks removeObjectForKey:trackID];
        }
        setActiveLoadingProvider(trackID, nil);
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
        [sg_kept removeObjectForKey:trackID];
        @synchronized (sg_missing) { [sg_missing removeObject:trackID]; }
        @synchronized (sg_exhausted) { [sg_exhausted removeObject:trackID]; }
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

        uint64_t reqToken = atomic_fetch_add(&sg_requestToken, 1) + 1;
        NSString *playingID = SGKaraokePlayingTrack();
        uint64_t trackGen = (playingID.length && [trackID isEqualToString:playingID]) ? SGTrackGeneration() : 0;
        SGLyricsQuery *query = queryFor(trackID);
        startWalkWithOptions(trackID, query, trackGen, YES, nil, reqToken);
    });
}

void SGLyricsSwitchProviderForTrack(NSString *trackID, NSString *providerKey) {
    setUp();
    if (!trackID.length) return;
    // Stamp a monotonic request token immediately so rapid back-to-back swipes invalidate
    // any previous in-flight SQLite/HTTP fetch before it can race or overwrite the newest selection.
    uint64_t reqToken = atomic_fetch_add(&sg_requestToken, 1) + 1;
    void (^switchWork)(void) = ^{
        if (atomic_load(&sg_requestToken) != reqToken) return;
        SGLyricsCancelFetchForTrack(trackID);
        [SGSpicyLyricsCache.shared setProviderOverride:providerKey forTrackURI:trackID];
        [sg_kept removeObjectForKey:trackID];
        @synchronized (sg_missing) { [sg_missing removeObject:trackID]; }
        @synchronized (sg_exhausted) { [sg_exhausted removeObject:trackID]; }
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
            setActiveLoadingProvider(trackID, @"Spotify");
            SGLyricsNotifyStatusChange();
            SGKaraokeForceSpotifyForTrack(trackID);
            return;
        }

        // Manual switch to one specific custom provider
        NSString *playingID = SGKaraokePlayingTrack();
        uint64_t trackGen = (playingID.length && [trackID isEqualToString:playingID]) ? SGTrackGeneration() : 0;
        sg_waiting[trackID] = [NSMutableArray arrayWithObject:[^(SGLyricsResult *lyrics) {
            if (atomic_load(&sg_requestToken) != reqToken) return;
            if (trackGen != 0 && SGTrackGeneration() != trackGen) return;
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
        setActiveLoadingProvider(trackID, displayNameForProviderKey(providerKey));
        SGLyricsNotifyStatusChange();

        SGLyricsQuery *query = queryFor(trackID);
        startWalkWithOptions(trackID, query, trackGen, YES, providerKey, reqToken);
    };
    if (NSThread.isMainThread) switchWork();
    else dispatch_async(dispatch_get_main_queue(), switchWork);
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
            BOOL wantWord = SGLyricsPreferredSyncPriority() != SGLyricsSyncPriorityLine;
            BOOL walkedFull = NO;
            if (sg_walkedSyllable) {
                @synchronized (sg_walkedSyllable) { walkedFull = [sg_walkedSyllable containsObject:trackID]; }
            }
            BOOL isSyllable = (kept != NSNull.null) && resultHasSyllableTiming((SGLyricsResult *)kept);
            if (!wantWord || isSyllable || walkedFull) {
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

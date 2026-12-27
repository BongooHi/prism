// Off-main-thread fetcher for both Animated Artwork sources:
//   1. Apple Music Animated Artwork (motionDetailSquare 1:1 + motionDetailTall 3:4 HLS .m3u8)
//      resolved via ISRC / track metadata -> iTunes Search -> public music.apple.com album page.
//   2. Direct Spotify Canvas (track.metadata canvas.url OR spclient /canvaz-cache/v0/canvases protobuf).
//
// Bounded memory (NSCache) + disk caching via SGMediaCache ensures repeat plays hit zero network.
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Lyrics/Protobuf.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/Player/PlayerState.h"
#import "SGCanvasFetcher.h"

static NSString *const kSpotifyCanvazEndpoint = @"https://spclient.wg.spotify.com/canvaz-cache/v0/canvases";
static NSString *const kITunesSearchEndpoint  = @"https://itunes.apple.com/search";
static NSString *const kDeezerISRCEndpoint    = @"https://api.deezer.com/2.0/track/isrc:";

static const NSTimeInterval kApplePositiveTTL   = 7.0 * 24.0 * 3600.0;
static const NSTimeInterval kAppleNegativeTTL   = 24.0 * 3600.0;
static const NSTimeInterval kSpotifyPositiveTTL = 24.0 * 3600.0;
static const NSTimeInterval kSpotifyNegativeTTL = 12.0 * 3600.0;

@implementation SGCanvasAsset
@end

#pragma mark - Helpers

static NSString *extractTrackID(NSString *uri) {
    if (![uri isKindOfClass:NSString.class]) return nil;
    if ([uri hasPrefix:@"spotify:track:"] && uri.length > 14) {
        return [uri substringFromIndex:14];
    }
    return nil;
}

static NSString *normalizeText(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || !raw.length) return @"";
    NSString *folded = [raw.lowercaseString stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:NSLocale.currentLocale];
    NSMutableString *out = [NSMutableString stringWithCapacity:folded.length];
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    for (NSUInteger i = 0; i < folded.length; i++) {
        unichar c = [folded characterAtIndex:i];
        if ([alnum characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return out;
}

static NSString *cleanTitle(NSString *raw) {
    if (!raw.length) return @"";
    // Strip trailing " - Remastered", " (feat. ...)" noise for broader album matching while keeping core title.
    NSString *s = raw;
    NSRange featRange = [s rangeOfString:@" (feat." options:NSCaseInsensitiveSearch];
    if (featRange.location != NSNotFound) s = [s substringToIndex:featRange.location];
    NSRange ftRange = [s rangeOfString:@" (ft." options:NSCaseInsensitiveSearch];
    if (ftRange.location != NSNotFound) s = [s substringToIndex:ftRange.location];
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *leadArtistOf(NSString *artist) {
    if (!artist.length) return @"";
    NSString *lead = [artist componentsSeparatedByString:@","].firstObject ?: artist;
    lead = [lead componentsSeparatedByString:@" feat"].firstObject ?: lead;
    return [lead stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *normalizeISRC(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || !raw.length) return nil;
    NSMutableString *out = [NSMutableString stringWithCapacity:12];
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ([alnum characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    NSString *up = out.uppercaseString;
    return up.length == 12 ? up : nil;
}

static UIColor *colorFromHex6(NSString *hex) {
    if (![hex isKindOfClass:NSString.class] || hex.length < 6) return nil;
    NSString *clean = [hex hasPrefix:@"#"] ? [hex substringFromIndex:1] : hex;
    if (clean.length < 6) return nil;
    unsigned int val = 0;
    if (![[NSScanner scannerWithString:[clean substringToIndex:6]] scanHexInt:&val]) return nil;
    return [UIColor colorWithRed:((val >> 16) & 0xFF) / 255.0
                           green:((val >> 8) & 0xFF) / 255.0
                            blue:(val & 0xFF) / 255.0
                           alpha:1.0];
}

static NSString *storefrontCode(void) {
    NSString *code = [NSLocale.currentLocale objectForKey:NSLocaleCountryCode];
    if ([code isKindOfClass:NSString.class] && code.length == 2) {
        return code.lowercaseString;
    }
    return @"us";
}

#pragma mark - Serialization for bounded SGMediaCache

static NSDictionary *serializeAsset(SGCanvasAsset *asset) {
    if (!asset) return @{@"none": @YES};
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"source"] = @(asset.sourceKind);
    if (asset.identifier.length) d[@"id"] = asset.identifier;
    if (asset.tallURL.absoluteString.length) d[@"tall"] = asset.tallURL.absoluteString;
    if (asset.squareURL.absoluteString.length) d[@"square"] = asset.squareURL.absoluteString;
    if (asset.previewImageURL.absoluteString.length) d[@"preview"] = asset.previewImageURL.absoluteString;
    return d;
}

static SGCanvasAsset *deserializeAsset(NSDictionary *d, NSString *trackURI, NSString *trackID, BOOL *wasNegative) {
    if (wasNegative) *wasNegative = NO;
    if (![d isKindOfClass:NSDictionary.class]) return nil;
    if ([d[@"none"] boolValue]) {
        if (wasNegative) *wasNegative = YES;
        return nil;
    }
    NSString *tall = [d[@"tall"] isKindOfClass:NSString.class] ? d[@"tall"] : nil;
    NSString *sq = [d[@"square"] isKindOfClass:NSString.class] ? d[@"square"] : nil;
    if (!tall.length && !sq.length) {
        if (wasNegative) *wasNegative = YES;
        return nil;
    }
    SGCanvasAsset *a = [SGCanvasAsset new];
    a.trackURI = trackURI;
    a.trackID = trackID;
    a.sourceKind = (SGCanvasSourceKind)[d[@"source"] integerValue];
    a.identifier = [d[@"id"] isKindOfClass:NSString.class] ? d[@"id"] : (trackID ?: @"");
    if (tall.length) a.tallURL = [NSURL URLWithString:tall];
    if (sq.length) a.squareURL = [NSURL URLWithString:sq];
    NSString *prev = [d[@"preview"] isKindOfClass:NSString.class] ? d[@"preview"] : nil;
    if (prev.length) a.previewImageURL = [NSURL URLWithString:prev];
    if (a.sourceKind == SGCanvasSourceAppleMusic) {
        a.coverMatched = YES;
        a.coverMatchEvaluated = YES;
        a.coverMatchPercent = 100;
    } else {
        a.coverMatched = NO;
        a.coverMatchEvaluated = NO;
        a.coverMatchPercent = -1;
    }
    return a;
}

#pragma mark - Apple Music HTML / JSON Motion Extractor

// Parses a JSON object starting at the `{` following `"<key>":` inside serialized-server-data.
static NSDictionary *extractJSONObjectForKey(NSString *html, NSString *key) {
    NSString *needle = [NSString stringWithFormat:@"\"%@\":{", key];
    NSRange start = [html rangeOfString:needle];
    if (start.location == NSNotFound) return nil;

    NSUInteger braceStart = NSMaxRange(start) - 1;
    NSUInteger len = html.length;
    NSInteger depth = 0;
    BOOL inString = NO;
    BOOL escaped = NO;
    NSUInteger limit = MIN(len, braceStart + 65536);

    for (NSUInteger i = braceStart; i < limit; i++) {
        unichar c = [html characterAtIndex:i];
        if (inString) {
            if (escaped) {
                escaped = NO;
            } else if (c == '\\') {
                escaped = YES;
            } else if (c == '"') {
                inString = NO;
            }
            continue;
        }
        if (c == '"') {
            inString = YES;
        } else if (c == '{') {
            depth++;
        } else if (c == '}') {
            depth--;
            if (depth == 0) {
                NSString *sub = [html substringWithRange:NSMakeRange(braceStart, i - braceStart + 1)];
                NSData *data = [sub dataUsingEncoding:NSUTF8StringEncoding];
                if (!data.length) return nil;
                id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
            }
        }
    }
    return nil;
}

static NSURL *hlsURLFromMotionDict(NSDictionary *dict, NSURL **previewOut, UIColor **bgOut) {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    NSString *raw = [dict[@"video"] isKindOfClass:NSString.class] ? dict[@"video"]
                  : ([dict[@"videoUrl"] isKindOfClass:NSString.class] ? dict[@"videoUrl"] : nil);
    if (!raw.length || ![raw hasPrefix:@"https://"] || ![raw containsString:@".m3u8"]) return nil;
    NSDictionary *pf = [dict[@"previewFrame"] isKindOfClass:NSDictionary.class] ? dict[@"previewFrame"] : nil;
    if (pf) {
        if (bgOut && !*bgOut) *bgOut = colorFromHex6(pf[@"bgColor"]);
        NSString *pUrl = [pf[@"url"] isKindOfClass:NSString.class] ? pf[@"url"] : nil;
        if (previewOut && !*previewOut && pUrl.length) {
            NSString *resolved = [[pUrl stringByReplacingOccurrencesOfString:@"{w}" withString:@"600"]
                                        stringByReplacingOccurrencesOfString:@"{h}" withString:@"600"];
            resolved = [resolved stringByReplacingOccurrencesOfString:@"{f}" withString:@"jpg"];
            *previewOut = [NSURL URLWithString:resolved];
        }
    }
    return [NSURL URLWithString:raw];
}

static SGCanvasAsset *parseAppleAlbumHTML(NSString *html, NSString *collectionID, NSString *trackURI, NSString *trackID) {
    if (html.length < 256) return nil;
    NSURL *previewURL = nil;
    UIColor *bgColor = nil;

    NSDictionary *tallDict = extractJSONObjectForKey(html, @"motionDetailTall")
                          ?: extractJSONObjectForKey(html, @"motionTallVideo3x4");
    NSDictionary *squareDict = extractJSONObjectForKey(html, @"motionDetailSquare")
                            ?: extractJSONObjectForKey(html, @"motionSquareVideo1x1");

    NSURL *tallURL = hlsURLFromMotionDict(tallDict, &previewURL, &bgColor);
    NSURL *squareURL = hlsURLFromMotionDict(squareDict, &previewURL, &bgColor);
    if (!tallURL && !squareURL) return nil;

    SGCanvasAsset *asset = [SGCanvasAsset new];
    asset.trackURI = trackURI;
    asset.trackID = trackID;
    asset.identifier = [NSString stringWithFormat:@"am:%@", collectionID ?: (trackID ?: @"")];
    asset.sourceKind = SGCanvasSourceAppleMusic;
    asset.tallURL = tallURL;
    asset.squareURL = squareURL;
    asset.previewImageURL = previewURL;
    asset.bgColor = bgColor;
    // Apple Music 1:1 / editorial motion art matches the original album cover by design.
    asset.coverMatched = YES;
    asset.coverMatchEvaluated = YES;
    asset.coverMatchPercent = 100;
    return asset;
}

#pragma mark - Direct Spotify Canvas Protobuf Helpers

static SGCanvasAsset *spotifyCanvasFromMetadata(NSDictionary *meta, NSString *trackURI, NSString *trackID) {
    if (![meta isKindOfClass:NSDictionary.class]) return nil;
    NSString *addr = [meta[@"canvas.url"] isKindOfClass:NSString.class] ? meta[@"canvas.url"] : nil;
    if (!addr.length || ![addr hasPrefix:@"https://"]) return nil;
    NSString *type = [meta[@"canvas.type"] isKindOfClass:NSString.class] ? meta[@"canvas.type"] : nil;
    BOOL isVideo = [type hasPrefix:@"VIDEO"] || [addr.lowercaseString containsString:@".mp4"];
    if (!isVideo) return nil;
    NSString *cid = [meta[@"canvas.id"] isKindOfClass:NSString.class] ? meta[@"canvas.id"]
                  : ([meta[@"canvas.fileId"] isKindOfClass:NSString.class] ? meta[@"canvas.fileId"] : nil);

    SGCanvasAsset *asset = [SGCanvasAsset new];
    asset.trackURI = trackURI;
    asset.trackID = trackID;
    asset.identifier = cid.length ? [NSString stringWithFormat:@"sp:%@", cid] : [NSString stringWithFormat:@"sp:%lu", (unsigned long)addr.hash];
    asset.sourceKind = SGCanvasSourceSpotify;
    asset.tallURL = [NSURL URLWithString:addr];
    asset.coverMatched = NO;
    asset.coverMatchEvaluated = NO;
    asset.coverMatchPercent = -1;
    return asset;
}

// EntityCanvazRequest { repeated Entity entities = 1 { string entity_uri = 1; } }
static NSData *canvazRequestBody(NSString *trackURI) {
    if (!trackURI.length) return nil;
    NSData *entity = SGPBSerialize(@[SGPBString(1, trackURI)]);
    return SGPBSerialize(@[SGPBBytes(1, entity)]);
}

// EntityCanvazResponse { repeated Canvaz canvases = 1 { id = 1, url = 2, file_id = 3, type = 4 } }
static SGCanvasAsset *spotifyCanvasFromProtobuf(NSData *body, NSString *trackURI, NSString *trackID) {
    if (!body.length) return nil;
    NSArray<SGPBField *> *fields = SGPBParse(body);
    SGPBField *first = SGPBFirst(fields, 1);
    NSArray<SGPBField *> *canvaz = (first && first.wire == 2) ? SGPBParse(first.payload) : nil;
    if (!canvaz.count) return nil;
    uint64_t type = SGPBFirst(canvaz, 4).varint;
    NSString *urlStr = SGPBText(SGPBFirst(canvaz, 2));
    if (!urlStr.length || ![urlStr hasPrefix:@"https://"]) return nil;
    BOOL isVideo = (type >= 1 && type <= 3) || [urlStr.lowercaseString containsString:@".mp4"];
    if (!isVideo) return nil;
    NSString *cid = SGPBText(SGPBFirst(canvaz, 1)) ?: SGPBText(SGPBFirst(canvaz, 3));

    SGCanvasAsset *asset = [SGCanvasAsset new];
    asset.trackURI = trackURI;
    asset.trackID = trackID;
    asset.identifier = cid.length ? [NSString stringWithFormat:@"sp:%@", cid] : [NSString stringWithFormat:@"sp:%lu", (unsigned long)urlStr.hash];
    asset.sourceKind = SGCanvasSourceSpotify;
    asset.tallURL = [NSURL URLWithString:urlStr];
    asset.coverMatched = NO;
    asset.coverMatchEvaluated = NO;
    asset.coverMatchPercent = -1;
    return asset;
}

#pragma mark - SGCanvasFetcher

@implementation SGCanvasFetcher {
    dispatch_queue_t _queue;
    NSURLSession *_session;
    NSCache<NSString *, NSDictionary *> *_memCache;
    NSUInteger _generation;
    NSMutableArray<NSURLSessionTask *> *_activeTasks;
}

+ (instancetype)shared {
    static SGCanvasFetcher *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SGCanvasFetcher new]; });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _queue = dispatch_queue_create("com.prism.canvas.fetch",
                                   dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    cfg.timeoutIntervalForRequest = 8.0;
    cfg.timeoutIntervalForResource = 12.0;
    cfg.HTTPMaximumConnectionsPerHost = 2;
    _session = [NSURLSession sessionWithConfiguration:cfg];

    _memCache = [NSCache new];
    _memCache.countLimit = 128;
    _activeTasks = [NSMutableArray array];

    __weak typeof(self) weakSelf = self;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(__unused NSNotification *n) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) [strongSelf->_memCache removeAllObjects];
    }];
    return self;
}

- (void)cancelCurrentFetch {
    dispatch_async(_queue, ^{
        self->_generation++;
        for (NSURLSessionTask *t in self->_activeTasks) [t cancel];
        [self->_activeTasks removeAllObjects];
    });
}

- (void)trackTask:(NSURLSessionTask *)task {
    if (!task) return;
    dispatch_async(_queue, ^{
        [self->_activeTasks addObject:task];
    });
}

- (void)untrackTask:(NSURLSessionTask *)task {
    if (!task) return;
    dispatch_async(_queue, ^{
        [self->_activeTasks removeObject:task];
    });
}

- (NSDictionary *)readCachedDictForSpace:(NSString *)space key:(NSString *)key posTTL:(NSTimeInterval)posTTL negTTL:(NSTimeInterval)negTTL {
    if (!key.length) return nil;
    NSString *mk = [NSString stringWithFormat:@"%@::%@", space, key];
    NSDictionary *mem = [_memCache objectForKey:mk];
    if (mem) return mem;

    NSData *raw = SGMediaCacheReadData(space, key, posTTL);
    if (!raw.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *dict = obj;
    if ([dict[@"none"] boolValue]) {
        double savedAt = [dict[@"ts"] doubleValue];
        if (savedAt > 0 && (CFAbsoluteTimeGetCurrent() - savedAt) > negTTL) return nil;
    }
    [_memCache setObject:dict forKey:mk];
    return dict;
}

- (void)writeCachedAsset:(SGCanvasAsset *)asset space:(NSString *)space key:(NSString *)key {
    if (!key.length) return;
    NSMutableDictionary *d = [serializeAsset(asset) mutableCopy];
    d[@"ts"] = @(CFAbsoluteTimeGetCurrent());
    NSString *mk = [NSString stringWithFormat:@"%@::%@", space, key];
    [_memCache setObject:d forKey:mk];
    NSData *json = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    if (json.length) SGMediaCacheWriteData(space, key, json);
}

- (void)runSourceOrder:(NSArray<NSString *> *)order
                 index:(NSUInteger)idx
              trackURI:(NSString *)trackURI
               trackID:(NSString *)trackID
                 title:(NSString *)title
                artist:(NSString *)artist
                 album:(NSString *)album
           durationSec:(NSInteger)durationSec
                  isrc:(NSString *)isrc
              metadata:(NSDictionary *)meta
                   gen:(NSUInteger)gen
               deliver:(void (^)(SGCanvasAsset *asset))deliver {
    if (gen != 0 && gen != _generation) return;
    if (idx >= order.count) {
        deliver(nil);
        return;
    }
    NSString *srcKey = order[idx];
    __weak typeof(self) weakSelf = self;
    void (^nextOrDeliver)(SGCanvasAsset *) = ^(SGCanvasAsset *hit) {
        if (hit) {
            deliver(hit);
            return;
        }
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(strongSelf->_queue, ^{
            [strongSelf runSourceOrder:order index:idx + 1 trackURI:trackURI trackID:trackID
                                 title:title artist:artist album:album durationSec:durationSec
                                  isrc:isrc metadata:meta gen:gen deliver:deliver];
        });
    };
    if ([srcKey isEqualToString:SGCanvasSourceKeyAppleMusic]) {
        [self fetchAppleMusicForTrackURI:trackURI trackID:trackID title:title artist:artist album:album
                             durationSec:durationSec isrc:isrc gen:gen completion:nextOrDeliver];
    } else if ([srcKey isEqualToString:SGCanvasSourceKeySpotify]) {
        [self fetchSpotifyForTrackURI:trackURI trackID:trackID metadata:meta gen:gen completion:nextOrDeliver];
    } else {
        nextOrDeliver(nil);
    }
}

- (void)fetchForTrack:(SPTPlayerTrack *)track
          sourceOrder:(NSArray<NSString *> *)sourceOrder
           completion:(void (^)(SGCanvasAsset *asset))completion {
    if (!completion) return;
    if (!track || !sourceOrder.count) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    NSString *trackURI = SGURIString(track.URI);
    NSString *trackID = extractTrackID(trackURI);
    if (!trackURI.length || !trackID.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }

    NSArray<NSString *> *orderCopy = [sourceOrder copy];
    NSDictionary *meta = [track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]
        ? [track.metadata copy] : @{};
    NSString *title = [track.trackTitle copy] ?: @"";
    NSString *artist = [track.artistName copy] ?: @"";
    NSString *album = [meta[@"album_title"] isKindOfClass:NSString.class] ? [meta[@"album_title"] copy] : @"";
    NSInteger durationSec = ([meta[@"duration"] isKindOfClass:NSString.class] ? (NSInteger)([meta[@"duration"] doubleValue] / 1000.0) : 0);
    NSString *isrc = normalizeISRC(meta[@"isrc"])
                  ?: normalizeISRC(meta[@"external_id_isrc"])
                  ?: normalizeISRC(SGLyricsISRCForTrack(trackID));

    dispatch_async(_queue, ^{
        NSUInteger gen = ++self->_generation;
        for (NSURLSessionTask *t in self->_activeTasks) [t cancel];
        [self->_activeTasks removeAllObjects];

        void (^deliver)(SGCanvasAsset *) = ^(SGCanvasAsset *asset) {
            dispatch_async(self->_queue, ^{
                if (gen != 0 && gen != self->_generation) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(asset);
                });
            });
        };

        [self runSourceOrder:orderCopy index:0 trackURI:trackURI trackID:trackID
                       title:title artist:artist album:album durationSec:durationSec
                        isrc:isrc metadata:meta gen:gen deliver:deliver];
    });
}

- (void)prefetchForTrack:(SPTPlayerTrack *)track
             sourceOrder:(NSArray<NSString *> *)sourceOrder
              completion:(void (^)(SGCanvasAsset *asset))completion {
    if (!completion) return;
    if (!track || !sourceOrder.count) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    NSString *trackURI = SGURIString(track.URI);
    NSString *trackID = extractTrackID(trackURI);
    if (!trackURI.length || !trackID.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }

    NSArray<NSString *> *orderCopy = [sourceOrder copy];
    NSDictionary *meta = [track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]
        ? [track.metadata copy] : @{};
    NSString *title = [track.trackTitle copy] ?: @"";
    NSString *artist = [track.artistName copy] ?: @"";
    NSString *album = [meta[@"album_title"] isKindOfClass:NSString.class] ? [meta[@"album_title"] copy] : @"";
    NSInteger durationSec = ([meta[@"duration"] isKindOfClass:NSString.class] ? (NSInteger)([meta[@"duration"] doubleValue] / 1000.0) : 0);
    NSString *isrc = normalizeISRC(meta[@"isrc"])
                  ?: normalizeISRC(meta[@"external_id_isrc"])
                  ?: normalizeISRC(SGLyricsISRCForTrack(trackID));

    dispatch_async(_queue, ^{
        void (^deliver)(SGCanvasAsset *) = ^(SGCanvasAsset *asset) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(asset);
            });
        };
        [self runSourceOrder:orderCopy index:0 trackURI:trackURI trackID:trackID
                       title:title artist:artist album:album durationSec:durationSec
                        isrc:isrc metadata:meta gen:0 deliver:deliver];
    });
}

#pragma mark - Direct Spotify Canvas Fetch

- (void)fetchSpotifyForTrackURI:(NSString *)trackURI
                        trackID:(NSString *)trackID
                       metadata:(NSDictionary *)meta
                            gen:(NSUInteger)gen
                     completion:(void (^)(SGCanvasAsset *asset))completion {
    // 1. Direct from track.metadata (zero network!)
    SGCanvasAsset *metaAsset = spotifyCanvasFromMetadata(meta, trackURI, trackID);
    if (metaAsset) {
        [self writeCachedAsset:metaAsset space:@"canvas-sp-v1" key:trackURI];
        completion(metaAsset);
        return;
    }

    // 2. Bounded memory/disk cache check
    NSDictionary *cached = [self readCachedDictForSpace:@"canvas-sp-v1" key:trackURI posTTL:kSpotifyPositiveTTL negTTL:kSpotifyNegativeTTL];
    if (cached) {
        BOOL neg = NO;
        SGCanvasAsset *a = deserializeAsset(cached, trackURI, trackID, &neg);
        if (a || neg) {
            completion(a);
            return;
        }
    }

    // 3. Direct spclient /canvaz-cache/v0/canvases protobuf query
    NSDictionary<NSString *, NSString *> *headers = SGKaraokeSpclientHeaders();
    NSString *auth = headers[@"authorization"];
    NSData *body = canvazRequestBody(trackURI);
    if (!auth.length || !body.length) {
        completion(nil);
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kSpotifyCanvazEndpoint]];
    req.HTTPMethod = @"POST";
    req.HTTPBody = body;
    req.timeoutInterval = 7.0;
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, __unused BOOL *stop) {
        [req setValue:v forHTTPHeaderField:k];
    }];
    [req setValue:@"application/x-protobuf" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/x-protobuf" forHTTPHeaderField:@"Accept"];

    __block NSURLSessionDataTask *task = nil;
    task = [_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [self untrackTask:task];
        dispatch_async(self->_queue, ^{
            if (gen != 0 && gen != self->_generation) return;
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            if (!error && status >= 200 && status < 300) {
                SGCanvasAsset *asset = spotifyCanvasFromProtobuf(data, trackURI, trackID);
                [self writeCachedAsset:asset space:@"canvas-sp-v1" key:trackURI];
                if (asset) SGLog(@"canvas: Spotify canvaz hit for %@ (%@)", trackID, asset.identifier);
                completion(asset);
            } else {
                completion(nil);
            }
        });
    }];
    [self trackTask:task];
    [task resume];
}

#pragma mark - Apple Music Animated Artwork Fetch

- (NSArray<NSString *> *)rankAppleAlbumCandidates:(NSArray *)results
                                            title:(NSString *)title
                                           artist:(NSString *)artist
                                            album:(NSString *)album
                                      durationSec:(NSInteger)durationSec {
    if (![results isKindOfClass:NSArray.class] || !results.count) return @[];

    NSString *wantTitle = normalizeText(cleanTitle(title));
    NSString *wantArtist = normalizeText(leadArtistOf(artist));
    NSString *wantAlbum = normalizeText(album);

    NSMutableArray<NSDictionary *> *scored = [NSMutableArray array];
    NSMutableSet<NSString *> *seenAlbums = [NSMutableSet set];

    for (NSDictionary *item in results) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *cid = SGLyricsString(item[@"collectionId"]);
        if (!cid.length || [seenAlbums containsObject:cid]) continue;

        NSString *candArtist = normalizeText(SGLyricsString(item[@"artistName"]));
        NSString *candTitle = normalizeText(cleanTitle(SGLyricsString(item[@"trackName"])));
        NSString *candAlbum = normalizeText(SGLyricsString(item[@"collectionName"]));
        NSInteger dur = SGLyricsInteger(item[@"trackTimeMillis"]) / 1000;

        if (wantArtist.length && candArtist.length &&
            ![candArtist containsString:wantArtist] && ![wantArtist containsString:candArtist]) {
            continue;
        }

        NSInteger score = 0;
        if (wantTitle.length && candTitle.length) {
            if ([candTitle isEqualToString:wantTitle]) score += 60;
            else if ([candTitle containsString:wantTitle] || [wantTitle containsString:candTitle]) score += 25;
            else continue;
        }
        if (wantAlbum.length && candAlbum.length) {
            if ([candAlbum isEqualToString:wantAlbum]) score += 50;
            else if ([candAlbum containsString:wantAlbum] || [wantAlbum containsString:candAlbum]) score += 25;
        }
        if (durationSec > 0 && dur > 0) {
            NSInteger diff = labs(dur - durationSec);
            if (diff > 10) continue;
            score += MAX(0, 30 - diff * 4);
        }
        // Prefer standard explicit/master albums over singles/remixes when album name is known.
        NSString *rawColl = SGLyricsString(item[@"collectionName"]).lowercaseString;
        if ([rawColl containsString:@"remix"] && ![album.lowercaseString containsString:@"remix"]) score -= 35;
        if ([rawColl hasSuffix:@"- single"] && wantAlbum.length && ![wantAlbum isEqualToString:wantTitle]) score -= 15;
        if ([SGLyricsString(item[@"collectionExplicitness"]) isEqualToString:@"explicit"]) score += 4;

        [seenAlbums addObject:cid];
        [scored addObject:@{@"id": cid, @"score": @(score)}];
    }

    [scored sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"score"] compare:a[@"score"]];
    }];

    NSMutableArray<NSString *> *topIDs = [NSMutableArray array];
    for (NSUInteger i = 0; i < MIN((NSUInteger)2, scored.count); i++) {
        [topIDs addObject:scored[i][@"id"]];
    }
    return topIDs;
}

- (void)probeAppleAlbumIDs:(NSArray<NSString *> *)albumIDs
                     index:(NSUInteger)index
                storefront:(NSString *)storefront
                  triedUS:(BOOL)triedUS
                  trackURI:(NSString *)trackURI
                   trackID:(NSString *)trackID
                  cacheKey:(NSString *)cacheKey
                       gen:(NSUInteger)gen
                completion:(void (^)(SGCanvasAsset *asset))completion {
    if (gen != 0 && gen != _generation) return;
    if (index >= albumIDs.count) {
        if (!triedUS && ![storefront isEqualToString:@"us"] && albumIDs.count > 0) {
            [self probeAppleAlbumIDs:albumIDs index:0 storefront:@"us" triedUS:YES
                            trackURI:trackURI trackID:trackID cacheKey:cacheKey gen:gen completion:completion];
            return;
        }
        [self writeCachedAsset:nil space:@"canvas-am-v1" key:cacheKey];
        completion(nil);
        return;
    }

    NSString *cid = albumIDs[index];
    // Reuse album-level cache so every song on the same album resolves instantaneously!
    NSString *albumCacheKey = [NSString stringWithFormat:@"album:%@", cid];
    NSDictionary *albumHit = [self readCachedDictForSpace:@"canvas-am-v1" key:albumCacheKey posTTL:kApplePositiveTTL negTTL:kAppleNegativeTTL];
    if (albumHit) {
        BOOL neg = NO;
        SGCanvasAsset *a = deserializeAsset(albumHit, trackURI, trackID, &neg);
        if (a) {
            [self writeCachedAsset:a space:@"canvas-am-v1" key:cacheKey];
            completion(a);
            return;
        }
        if (neg) {
            [self probeAppleAlbumIDs:albumIDs index:index + 1 storefront:storefront triedUS:triedUS
                            trackURI:trackURI trackID:trackID cacheKey:cacheKey gen:gen completion:completion];
            return;
        }
    }

    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://music.apple.com/%@/album/%@", storefront, cid]];
    if (!url) {
        [self probeAppleAlbumIDs:albumIDs index:index + 1 storefront:storefront triedUS:triedUS
                        trackURI:trackURI trackID:trackID cacheKey:cacheKey gen:gen completion:completion];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 8.0;
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
forHTTPHeaderField:@"User-Agent"];

    __block NSURLSessionDataTask *task = nil;
    task = [_session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [self untrackTask:task];
        dispatch_async(self->_queue, ^{
            if (gen != 0 && gen != self->_generation) return;
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            SGCanvasAsset *asset = nil;
            if (!error && status >= 200 && status < 300 && data.length) {
                NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                asset = parseAppleAlbumHTML(html, cid, trackURI, trackID);
            }
            if (asset) {
                [self writeCachedAsset:asset space:@"canvas-am-v1" key:albumCacheKey];
                [self writeCachedAsset:asset space:@"canvas-am-v1" key:cacheKey];
                SGLog(@"canvas: Apple Music HLS hit for %@ (album %@, tall=%d sq=%d)",
                      trackID, cid, asset.tallURL != nil, asset.squareURL != nil);
                completion(asset);
                return;
            }
            if (status >= 200 && status < 300) {
                [self writeCachedAsset:nil space:@"canvas-am-v1" key:albumCacheKey];
            }
            [self probeAppleAlbumIDs:albumIDs index:index + 1 storefront:storefront triedUS:triedUS
                            trackURI:trackURI trackID:trackID cacheKey:cacheKey gen:gen completion:completion];
        });
    }];
    [self trackTask:task];
    [task resume];
}

- (void)searchITunesWithTitle:(NSString *)title
                       artist:(NSString *)artist
                        album:(NSString *)album
                  durationSec:(NSInteger)durationSec
                     trackURI:(NSString *)trackURI
                      trackID:(NSString *)trackID
                     cacheKey:(NSString *)cacheKey
                          gen:(NSUInteger)gen
                   completion:(void (^)(SGCanvasAsset *asset))completion {
    if (!title.length || !artist.length) {
        completion(nil);
        return;
    }
    NSString *lead = leadArtistOf(artist);
    NSString *sf = storefrontCode();
    NSString *term = album.length
        ? [NSString stringWithFormat:@"%@ %@ %@", cleanTitle(title), lead, album]
        : [NSString stringWithFormat:@"%@ %@", cleanTitle(title), lead];

    NSURLComponents *comps = [NSURLComponents componentsWithString:kITunesSearchEndpoint];
    comps.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"term" value:term],
        [NSURLQueryItem queryItemWithName:@"entity" value:@"song"],
        [NSURLQueryItem queryItemWithName:@"country" value:sf],
        [NSURLQueryItem queryItemWithName:@"limit" value:@"15"],
    ];
    if (!comps.URL) { completion(nil); return; }

    __block NSURLSessionDataTask *task = nil;
    task = [_session dataTaskWithURL:comps.URL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        [self untrackTask:task];
        dispatch_async(self->_queue, ^{
            if (gen != 0 && gen != self->_generation) return;
            NSArray<NSString *> *cids = nil;
            if (!error && data.length) {
                id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                NSArray *results = [root isKindOfClass:NSDictionary.class] ? root[@"results"] : nil;
                cids = [self rankAppleAlbumCandidates:results title:title artist:artist album:album durationSec:durationSec];
            }
            if (cids.count) {
                [self probeAppleAlbumIDs:cids index:0 storefront:sf triedUS:[sf isEqualToString:@"us"]
                                trackURI:trackURI trackID:trackID cacheKey:cacheKey gen:gen completion:completion];
                return;
            }
            // Retry once with title + artist only (omitting localized/deluxe album suffix) if album was included.
            if (album.length) {
                [self searchITunesWithTitle:title artist:artist album:@"" durationSec:durationSec
                                   trackURI:trackURI trackID:trackID cacheKey:cacheKey gen:gen completion:completion];
                return;
            }
            [self writeCachedAsset:nil space:@"canvas-am-v1" key:cacheKey];
            completion(nil);
        });
    }];
    [self trackTask:task];
    [task resume];
}

- (void)fetchAppleMusicForTrackURI:(NSString *)trackURI
                           trackID:(NSString *)trackID
                             title:(NSString *)title
                            artist:(NSString *)artist
                             album:(NSString *)album
                       durationSec:(NSInteger)durationSec
                              isrc:(NSString *)isrc
                               gen:(NSUInteger)gen
                        completion:(void (^)(SGCanvasAsset *asset))completion {
    // Check disk ISRC cache if not already provided.
    NSString *resolvedISRC = isrc;
    if (!resolvedISRC.length) {
        NSData *isrcData = SGCacheReadData(@"isrc-v1", trackID, 30.0 * 24.0 * 3600.0);
        if (isrcData.length) {
            resolvedISRC = normalizeISRC([[NSString alloc] initWithData:isrcData encoding:NSUTF8StringEncoding]);
        }
    }

    NSString *cacheKey = resolvedISRC.length ? [NSString stringWithFormat:@"isrc:%@", resolvedISRC] : [NSString stringWithFormat:@"tid:%@", trackID];
    NSDictionary *cached = [self readCachedDictForSpace:@"canvas-am-v1" key:cacheKey posTTL:kApplePositiveTTL negTTL:kAppleNegativeTTL];
    if (cached) {
        BOOL neg = NO;
        SGCanvasAsset *a = deserializeAsset(cached, trackURI, trackID, &neg);
        if (a || neg) {
            completion(a);
            return;
        }
    }

    // If we have an ISRC and album metadata is missing, enrich title/artist/album via Deezer ISRC lookup first.
    if (resolvedISRC.length && !album.length) {
        NSURL *dzURL = [NSURL URLWithString:[kDeezerISRCEndpoint stringByAppendingString:resolvedISRC]];
        if (dzURL) {
            __block NSURLSessionDataTask *dzTask = nil;
            dzTask = [_session dataTaskWithURL:dzURL completionHandler:^(NSData *data, __unused NSURLResponse *resp, NSError *err) {
                [self untrackTask:dzTask];
                dispatch_async(self->_queue, ^{
                    if (gen != 0 && gen != self->_generation) return;
                    NSString *bestTitle = title;
                    NSString *bestArtist = artist;
                    NSString *bestAlbum = album;
                    if (!err && data.length) {
                        id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                        if ([root isKindOfClass:NSDictionary.class] && !root[@"error"]) {
                            NSString *t = SGLyricsString(root[@"title"]);
                            NSDictionary *ar = [root[@"artist"] isKindOfClass:NSDictionary.class] ? root[@"artist"] : nil;
                            NSDictionary *al = [root[@"album"] isKindOfClass:NSDictionary.class] ? root[@"album"] : nil;
                            if (t.length && !bestTitle.length) bestTitle = t;
                            if (ar && !bestArtist.length) bestArtist = SGLyricsString(ar[@"name"]);
                            if (al) bestAlbum = SGLyricsString(al[@"title"]);
                        }
                    }
                    [self searchITunesWithTitle:bestTitle artist:bestArtist album:bestAlbum durationSec:durationSec
                                       trackURI:trackURI trackID:trackID cacheKey:cacheKey gen:gen completion:completion];
                });
            }];
            [self trackTask:dzTask];
            [dzTask resume];
            return;
        }
    }

    [self searchITunesWithTitle:title artist:artist album:album durationSec:durationSec
                       trackURI:trackURI trackID:trackID cacheKey:cacheKey gen:gen completion:completion];
}

@end

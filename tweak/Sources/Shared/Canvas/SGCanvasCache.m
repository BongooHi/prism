// Dual-tier persistent local disk cache for Animated Artwork / Canvas:
//   - Full-res local .mp4 (remuxed from Apple Music HLS CMAF fMP4 or saved directly for Spotify MP4)
//     used exclusively by Now Playing and iOS 26+ Lock Screen MPMediaItemAnimatedArtwork.
//   - Tiny 144x144, 15 fps, ~165 kbps muted center-square .mp4 proxy (~80-140 KB) generated once
//     off-main via AVAssetReader + AVAssetWriter, used exclusively by Mini Bar & Queue thumbnails.
//   - Bounded LRU eviction in Library/Caches/PrismCanvas; pinned items live in
//     Application Support/Prism/PinnedCanvas and are exempt from LRU eviction.
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <unistd.h>
#import "Core/SGCore.h"
#import "SGCanvasCache.h"

typedef BOOL (^SGCanvasCancelCheck)(void);

// Lock-protected registries for active track-scoped network tasks and AVAssetExportSessions so
// rapid track skips abort abandoned downloads/exports immediately instead of waiting out timeouts.
static os_unfair_lock sg_cancelRegistryLock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSURLSessionTask *> *sg_activeDownloadTasks;
static NSMutableSet<AVAssetExportSession *> *sg_activeExportSessions;

static void registerActiveDownloadTask(NSURLSessionTask *task) {
    if (!task) return;
    os_unfair_lock_lock(&sg_cancelRegistryLock);
    if (!sg_activeDownloadTasks) sg_activeDownloadTasks = [NSMutableSet set];
    [sg_activeDownloadTasks addObject:task];
    os_unfair_lock_unlock(&sg_cancelRegistryLock);
}

static void unregisterActiveDownloadTask(NSURLSessionTask *task) {
    if (!task) return;
    os_unfair_lock_lock(&sg_cancelRegistryLock);
    [sg_activeDownloadTasks removeObject:task];
    os_unfair_lock_unlock(&sg_cancelRegistryLock);
}

static void registerActiveExportSession(AVAssetExportSession *exporter) {
    if (!exporter) return;
    os_unfair_lock_lock(&sg_cancelRegistryLock);
    if (!sg_activeExportSessions) sg_activeExportSessions = [NSMutableSet set];
    [sg_activeExportSessions addObject:exporter];
    os_unfair_lock_unlock(&sg_cancelRegistryLock);
}

static void unregisterActiveExportSession(AVAssetExportSession *exporter) {
    if (!exporter) return;
    os_unfair_lock_lock(&sg_cancelRegistryLock);
    [sg_activeExportSessions removeObject:exporter];
    os_unfair_lock_unlock(&sg_cancelRegistryLock);
}

static void cancelAllTrackedCanvasJobs(void) {
    NSArray<NSURLSessionTask *> *tasks = nil;
    NSArray<AVAssetExportSession *> *exports = nil;
    os_unfair_lock_lock(&sg_cancelRegistryLock);
    if (sg_activeDownloadTasks.count) {
        tasks = sg_activeDownloadTasks.allObjects;
        [sg_activeDownloadTasks removeAllObjects];
    }
    if (sg_activeExportSessions.count) {
        exports = sg_activeExportSessions.allObjects;
        [sg_activeExportSessions removeAllObjects];
    }
    os_unfair_lock_unlock(&sg_cancelRegistryLock);
    for (NSURLSessionTask *t in tasks) [t cancel];
    for (AVAssetExportSession *e in exports) [e cancelExport];
}

NSNotificationName const SGCanvasCacheDidUpdateNotification = @"spotifyglass.canvas.cacheDidUpdate";

@interface SGCanvasCacheEntry : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *tallFile;
@property (nonatomic, copy) NSString *squareFile;
@property (nonatomic, copy) NSString *proxyFile;
@property (nonatomic) BOOL pinned;
@property (nonatomic) NSTimeInterval lastAccess;
@property (nonatomic) unsigned long long bytes;
@end

@implementation SGCanvasCacheEntry
@end

static NSString *sanitizeCacheKey(NSString *raw) {
    if (!raw.length) return nil;
    NSMutableString *out = [NSMutableString stringWithCapacity:MIN((NSUInteger)64, raw.length)];
    for (NSUInteger i = 0; i < raw.length && out.length < 64; i++) {
        unichar c = [raw characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') {
            [out appendFormat:@"%C", c];
        } else {
            [out appendString:@"_"];
        }
    }
    return out.length ? out : nil;
}

static unsigned long long fileSizeAtURL(NSURL *url) {
    if (!url) return 0ULL;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
    return [attrs[NSFileSize] unsignedLongLongValue];
}

static BOOL fileExistsNonEmpty(NSURL *url) {
    return url && fileSizeAtURL(url) > 2048ULL;
}

#pragma mark - HLS (.m3u8) -> Local .mp4 Helper

static NSURL *pickBestHLSVariantURL(NSString *masterText, NSURL *masterURL, NSInteger maxShortEdge, BOOL preferLowest) {
    if (!masterText.length || !masterURL) return nil;
    NSArray<NSString *> *lines = [masterText componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];

    NSMutableArray<NSDictionary *> *variants = [NSMutableArray array];
    NSInteger pendingW = 0, pendingH = 0;
    long long pendingBW = 0;
    BOOL pendingAVC = NO;
    BOOL expectingURI = NO;

    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!line.length) continue;
        if ([line hasPrefix:@"#EXT-X-STREAM-INF:"]) {
            expectingURI = YES;
            pendingW = 0;
            pendingH = 0;
            pendingBW = 0;
            pendingAVC = [line.lowercaseString containsString:@"avc1"];

            NSRange resRange = [line rangeOfString:@"RESOLUTION="];
            if (resRange.location != NSNotFound) {
                NSString *tail = [line substringFromIndex:NSMaxRange(resRange)];
                NSScanner *sc = [NSScanner scannerWithString:tail];
                NSInteger w = 0, h = 0;
                if ([sc scanInteger:&w] && [sc scanString:@"x" intoString:nil] && [sc scanInteger:&h]) {
                    pendingW = w;
                    pendingH = h;
                }
            }
            NSRange bwRange = [line rangeOfString:@"BANDWIDTH="];
            if (bwRange.location != NSNotFound) {
                NSString *tail = [line substringFromIndex:NSMaxRange(bwRange)];
                NSScanner *sc = [NSScanner scannerWithString:tail];
                long long bw = 0;
                if ([sc scanLongLong:&bw]) pendingBW = bw;
            }
        } else if (expectingURI && ![line hasPrefix:@"#"]) {
            expectingURI = NO;
            NSURL *resolved = [NSURL URLWithString:line relativeToURL:masterURL].absoluteURL;
            if (resolved) {
                NSInteger shortEdge = (pendingW > 0 && pendingH > 0) ? MIN(pendingW, pendingH) : MAX(pendingW, pendingH);
                [variants addObject:@{
                    @"url": resolved,
                    @"short": @(shortEdge),
                    @"bw": @(pendingBW),
                    @"avc": @(pendingAVC),
                }];
            }
        }
    }

    if (!variants.count) return nil;

    // Filter to variants within maxShortEdge if any exist; otherwise take the smallest available.
    NSMutableArray<NSDictionary *> *pool = [NSMutableArray array];
    for (NSDictionary *v in variants) {
        NSInteger sh = [v[@"short"] integerValue];
        if (sh > 0 && sh <= maxShortEdge) [pool addObject:v];
    }
    if (!pool.count) pool = [variants mutableCopy];

    // Prefer H.264 (avc1) when available for universal Lock Screen + AVPlayer compatibility.
    NSMutableArray<NSDictionary *> *avcPool = [NSMutableArray array];
    for (NSDictionary *v in pool) {
        if ([v[@"avc"] boolValue]) [avcPool addObject:v];
    }
    if (avcPool.count) pool = avcPool;

    [pool sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger sa = [a[@"short"] integerValue];
        NSInteger sb = [b[@"short"] integerValue];
        if (sa != sb) {
            return preferLowest
                ? ((sa < sb) ? NSOrderedAscending : NSOrderedDescending)
                : ((sa > sb) ? NSOrderedAscending : NSOrderedDescending);
        }
        long long ba = [a[@"bw"] longLongValue];
        long long bb = [b[@"bw"] longLongValue];
        if (ba != bb) {
            return preferLowest
                ? ((ba < bb) ? NSOrderedAscending : NSOrderedDescending)
                : ((ba > bb) ? NSOrderedAscending : NSOrderedDescending);
        }
        return NSOrderedSame;
    }];

    return pool.firstObject[@"url"];
}

static NSData *syncDownloadURLWithRange(NSURLSession *session, NSURL *url, NSString *rangeHeader, NSTimeInterval timeoutSec, BOOL allowBackground, SGCanvasCancelCheck isCancelled) {
    if (!session || !url) return nil;
    for (int attempt = 0; attempt < 2; attempt++) {
        if (isCancelled && isCancelled()) return nil;
        if (attempt > 0) {
            if (!allowBackground && SGAppIsBackgrounded()) return nil;
            usleep(350000);
            if (isCancelled && isCancelled()) return nil;
        }
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData *result = nil;
        __block NSInteger statusCode = 0;
        __block NSError *lastErr = nil;
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                       timeoutInterval:timeoutSec];
        if (rangeHeader.length) {
            [req setValue:rangeHeader forHTTPHeaderField:@"Range"];
        }
        __block NSURLSessionDataTask *task = nil;
        task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            unregisterActiveDownloadTask(task);
            statusCode = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 200;
            lastErr = err;
            if (!err && statusCode >= 200 && statusCode < 300 && data.length > 0) {
                result = data;
            }
            dispatch_semaphore_signal(sem);
        }];
        if (!allowBackground) registerActiveDownloadTask(task);
        [task resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeoutSec + 2.0) * NSEC_PER_SEC)));
        unregisterActiveDownloadTask(task);
        if (lastErr && [lastErr.domain isEqualToString:NSURLErrorDomain] && lastErr.code == NSURLErrorCancelled) {
            return nil;
        }
        if (isCancelled && isCancelled()) return nil;
        if (result.length > 0) return result;
        if (statusCode == 403 || statusCode == 404 || statusCode == 410) {
            SGLog(@"canvas-cache: HTTP %ld for %@", (long)statusCode, url.lastPathComponent ?: url.absoluteString);
            return nil;
        }
        if (attempt == 1) {
            SGLog(@"canvas-cache: download failed (HTTP %ld, err=%@) for %@",
                  (long)statusCode, lastErr.localizedDescription ?: @"empty", url.lastPathComponent ?: url.absoluteString);
        }
    }
    return nil;
}

static NSData *syncDownloadURL(NSURLSession *session, NSURL *url, NSTimeInterval timeoutSec, BOOL allowBackground, SGCanvasCancelCheck isCancelled) {
    return syncDownloadURLWithRange(session, url, nil, timeoutSec, allowBackground, isCancelled);
}

static BOOL parseHLSByteRange(NSString *spec, long long *lenOut, long long *offOut, BOOL *hasOffOut) {
    if (!spec.length) return NO;
    NSString *clean = [spec stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\" \t\r\n"]];
    NSArray<NSString *> *parts = [clean componentsSeparatedByString:@"@"];
    if (!parts.count) return NO;
    long long len = [parts[0] longLongValue];
    if (len <= 0) return NO;
    if (lenOut) *lenOut = len;
    if (parts.count >= 2 && parts[1].length > 0) {
        if (offOut) *offOut = [parts[1] longLongValue];
        if (hasOffOut) *hasOffOut = YES;
    } else {
        if (hasOffOut) *hasOffOut = NO;
    }
    return YES;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static BOOL remuxTempFileToCleanMP4(NSURL *rawTempURL, NSURL *destURL, BOOL allowBackground, SGCanvasCancelCheck isCancelled) {
    if (isCancelled && isCancelled()) return NO;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:rawTempURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @NO}];
    NSArray<AVAssetTrack *> *videoTracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    if (!videoTracks.count) return NO;

    AVMutableComposition *comp = [AVMutableComposition composition];
    AVAssetTrack *srcTrack = videoTracks.firstObject;
    AVMutableCompositionTrack *dstTrack = [comp addMutableTrackWithMediaType:AVMediaTypeVideo
                                                            preferredTrackID:kCMPersistentTrackID_Invalid];
    CMTimeRange range = CMTimeRangeMake(kCMTimeZero, asset.duration);
    if (CMTIME_IS_INVALID(asset.duration) || CMTimeGetSeconds(asset.duration) <= 0.1) {
        range = srcTrack.timeRange;
    }
    NSError *insErr = nil;
    if (![dstTrack insertTimeRange:range ofTrack:srcTrack atTime:kCMTimeZero error:&insErr]) {
        return NO;
    }
    dstTrack.preferredTransform = srcTrack.preferredTransform;

    [NSFileManager.defaultManager removeItemAtURL:destURL error:nil];
    AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:comp presetName:AVAssetExportPresetPassthrough];
    if (!exporter) return NO;
    exporter.outputURL = destURL;
    exporter.outputFileType = AVFileTypeMPEG4;
    exporter.shouldOptimizeForNetworkUse = YES;

    if (!allowBackground) registerActiveExportSession(exporter);
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        unregisterActiveExportSession(exporter);
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.0 * NSEC_PER_SEC)));
    unregisterActiveExportSession(exporter);
    if (isCancelled && isCancelled()) {
        [NSFileManager.defaultManager removeItemAtURL:destURL error:nil];
        return NO;
    }
    return exporter.status == AVAssetExportSessionStatusCompleted && fileExistsNonEmpty(destURL);
}

// Downloads either a direct .mp4 OR an Apple Music CMAF HLS (.m3u8) stream to a single local .mp4 file.
static BOOL downloadVideoToLocalMP4(NSURLSession *session, NSURL *remoteURL, NSURL *destURL, NSInteger maxShortEdge, BOOL preferLowest, BOOL allowBackground, SGCanvasCancelCheck isCancelled) {
    if (!session || !remoteURL || !destURL) return NO;
    if (isCancelled && isCancelled()) return NO;
    NSString *abs = remoteURL.absoluteString.lowercaseString;
    BOOL isHLS = [abs containsString:@".m3u8"];

    if (!isHLS) {
        NSData *mp4 = syncDownloadURL(session, remoteURL, 15.0, allowBackground, isCancelled);
        if (mp4.length < 4096 || (isCancelled && isCancelled())) return NO;
        NSURL *tmp = [destURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.part", NSUUID.UUID.UUIDString]];
        BOOL wrote = [mp4 writeToURL:tmp options:NSDataWritingAtomic error:nil];
        if (!wrote) return NO;
        // Strip any audio track & ensure moov-at-front fast start if passthrough succeeds; else keep direct MP4.
        if (remuxTempFileToCleanMP4(tmp, destURL, allowBackground, isCancelled)) {
            [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
            return YES;
        }
        if (isCancelled && isCancelled()) {
            [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
            return NO;
        }
        [NSFileManager.defaultManager removeItemAtURL:destURL error:nil];
        BOOL moved = [NSFileManager.defaultManager moveItemAtURL:tmp toURL:destURL error:nil];
        if (!moved) [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
        return moved && fileExistsNonEmpty(destURL);
    }

    // HLS (.m3u8): resolve master playlist -> best capped variant -> download init + fMP4 segments -> remux to clean .mp4.
    NSData *plData = syncDownloadURL(session, remoteURL, 12.0, allowBackground, isCancelled);
    if (!plData.length || (isCancelled && isCancelled())) return NO;
    NSString *plText = [[NSString alloc] initWithData:plData encoding:NSUTF8StringEncoding];
    if (!plText.length) return NO;

    NSURL *mediaURL = remoteURL;
    NSString *mediaText = plText;
    if ([plText containsString:@"#EXT-X-STREAM-INF"]) {
        NSURL *picked = pickBestHLSVariantURL(plText, remoteURL, maxShortEdge, preferLowest);
        if (!picked) return NO;
        mediaURL = picked;
        NSData *mData = syncDownloadURL(session, mediaURL, 12.0, allowBackground, isCancelled);
        if (!mData.length || (isCancelled && isCancelled())) return NO;
        mediaText = [[NSString alloc] initWithData:mData encoding:NSUTF8StringEncoding];
        if (!mediaText.length) return NO;
    }

    // Parse #EXT-X-MAP (with optional BYTERANGE="len@off"), #EXT-X-BYTERANGE:len[@off], and media segment URIs.
    NSURL *initURL = nil;
    NSString *initRangeHdr = nil;
    NSMutableArray<NSDictionary *> *segments = [NSMutableArray array];
    BOOL pendingHasRange = NO;
    long long pendingLen = 0;
    long long runningOffset = 0;
    long long pendingOff = 0;
    BOOL sawByteRange = NO;
    NSMutableSet<NSString *> *uniqueSegURIs = [NSMutableSet set];

    NSArray<NSString *> *lines = [mediaText componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!line.length) continue;
        if ([line hasPrefix:@"#EXT-X-MAP:"]) {
            NSRange uStart = [line rangeOfString:@"URI=\""];
            if (uStart.location != NSNotFound) {
                NSString *rest = [line substringFromIndex:NSMaxRange(uStart)];
                NSRange uEnd = [rest rangeOfString:@"\""];
                if (uEnd.location != NSNotFound) {
                    NSString *uStr = [rest substringToIndex:uEnd.location];
                    initURL = [NSURL URLWithString:uStr relativeToURL:mediaURL].absoluteURL;
                    if (initURL.absoluteString.length) [uniqueSegURIs addObject:initURL.absoluteString];
                }
            }
            NSRange brStart = [line rangeOfString:@"BYTERANGE=\""];
            if (brStart.location != NSNotFound) {
                NSString *rest = [line substringFromIndex:NSMaxRange(brStart)];
                NSRange brEnd = [rest rangeOfString:@"\""];
                if (brEnd.location != NSNotFound) {
                    long long mLen = 0, mOff = 0;
                    BOOL mHasOff = NO;
                    if (parseHLSByteRange([rest substringToIndex:brEnd.location], &mLen, &mOff, &mHasOff)) {
                        long long start = mHasOff ? mOff : 0;
                        initRangeHdr = [NSString stringWithFormat:@"bytes=%lld-%lld", start, start + mLen - 1];
                        sawByteRange = YES;
                    }
                }
            }
        } else if ([line hasPrefix:@"#EXT-X-BYTERANGE:"]) {
            NSString *spec = [line substringFromIndex:17];
            long long sLen = 0, sOff = 0;
            BOOL sHasOff = NO;
            if (parseHLSByteRange(spec, &sLen, &sOff, &sHasOff)) {
                pendingLen = sLen;
                pendingOff = sHasOff ? sOff : runningOffset;
                runningOffset = pendingOff + pendingLen;
                pendingHasRange = YES;
                sawByteRange = YES;
            }
        } else if (![line hasPrefix:@"#"]) {
            NSURL *seg = [NSURL URLWithString:line relativeToURL:mediaURL].absoluteURL;
            if (seg) {
                if (seg.absoluteString.length) [uniqueSegURIs addObject:seg.absoluteString];
                NSString *rng = pendingHasRange
                    ? [NSString stringWithFormat:@"bytes=%lld-%lld", pendingOff, pendingOff + pendingLen - 1]
                    : @"";
                [segments addObject:@{@"url": seg, @"range": rng}];
            }
            pendingHasRange = NO;
            if (segments.count >= 16) break; // safety cap (~16-24s max)
        }
    }

    if (!segments.count) return NO;

    NSMutableData *combined = [NSMutableData dataWithCapacity:512 * 1024];
    if (sawByteRange && uniqueSegURIs.count == 1) {
        // Single-file CMAF byte-range MP4 (very common in Apple Music motion artwork): fetch the file once!
        NSURL *singleURL = initURL ?: segments.firstObject[@"url"];
        NSData *whole = syncDownloadURL(session, singleURL, 15.0, allowBackground, isCancelled);
        if (whole.length >= 4096) {
            [combined appendData:whole];
        }
    }

    if (combined.length < 4096) {
        if (isCancelled && isCancelled()) return NO;
        [combined setLength:0];
        if (initURL) {
            NSData *initData = syncDownloadURLWithRange(session, initURL, initRangeHdr, 10.0, allowBackground, isCancelled);
            if (!initData.length) return NO;
            [combined appendData:initData];
        }
        for (NSDictionary *segInfo in segments) {
            if (isCancelled && isCancelled()) return NO;
            NSURL *seg = segInfo[@"url"];
            NSString *rng = segInfo[@"range"];
            NSData *segData = syncDownloadURLWithRange(session, seg, rng.length ? rng : nil, 10.0, allowBackground, isCancelled);
            if (!segData.length) return NO;
            [combined appendData:segData];
            if (combined.length > 18 * 1024 * 1024) break; // hard 18 MB single-file ceiling
        }
    }
    if (combined.length < 4096 || (isCancelled && isCancelled())) return NO;

    NSURL *tmp = [destURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.raw.mp4", NSUUID.UUID.UUIDString]];
    if (![combined writeToURL:tmp options:NSDataWritingAtomic error:nil]) return NO;

    BOOL remuxed = remuxTempFileToCleanMP4(tmp, destURL, allowBackground, isCancelled);
    if (remuxed) {
        [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
        return YES;
    }
    if (isCancelled && isCancelled()) {
        [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
        return NO;
    }

    // If passthrough failed (e.g. non-fMP4 TS), verify if raw file itself is playable or discard.
    AVURLAsset *probe = [AVURLAsset URLAssetWithURL:tmp options:nil];
    if ([probe tracksWithMediaType:AVMediaTypeVideo].count > 0) {
        [NSFileManager.defaultManager removeItemAtURL:destURL error:nil];
        BOOL moved = [NSFileManager.defaultManager moveItemAtURL:tmp toURL:destURL error:nil];
        if (!moved) [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
        return moved && fileExistsNonEmpty(destURL);
    }
    [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
    return NO;
}

#pragma mark - Aspect MP4 Transcoder (144x144 Proxy, 540x540 1:1 & 540x720 3:4 Lock Screen)

static BOOL isCleanAspectVideoOnlyMP4(NSURL *url, CGFloat targetAspect, CGFloat tolerance) {
    if (!url || !fileExistsNonEmpty(url)) return NO;
    AVURLAsset *av = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @NO}];
    if ([av tracksWithMediaType:AVMediaTypeAudio].count > 0) return NO;
    AVAssetTrack *vt = [av tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!vt || vt.formatDescriptions.count == 0) return NO;
    CMFormatDescriptionRef desc = (__bridge CMFormatDescriptionRef)vt.formatDescriptions.firstObject;
    FourCharCode fcc = CMFormatDescriptionGetMediaSubType(desc);
    if (fcc != kCMVideoCodecType_H264 && fcc != kCMVideoCodecType_HEVC && fcc != 'hev1') return NO;
    CGRect tr = CGRectApplyAffineTransform(CGRectMake(0, 0, vt.naturalSize.width, vt.naturalSize.height), vt.preferredTransform);
    CGFloat w = fabs(tr.size.width), h = fabs(tr.size.height);
    if (w < 64.0 || h < 64.0) return NO;
    CGFloat aspect = w / h;
    return fabs(aspect - targetAspect) <= tolerance;
}

static BOOL exportAspectWithSessionFallback(AVURLAsset *asset, AVMutableVideoComposition *vc, CMTime dur, NSURL *destURL, CGFloat maxDim, BOOL allowBackground, SGCanvasCancelCheck isCancelled) {
    if (isCancelled && isCancelled()) return NO;
    // Strip audio tracks via video-only composition so Lock Screen MP4s never carry audio.
    AVAssetTrack *srcTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    AVAsset *exportAsset = asset;
    if (srcTrack && [asset tracksWithMediaType:AVMediaTypeAudio].count > 0) {
        AVMutableComposition *comp = [AVMutableComposition composition];
        AVMutableCompositionTrack *dstTrack = [comp addMutableTrackWithMediaType:AVMediaTypeVideo
                                                                preferredTrackID:kCMPersistentTrackID_Invalid];
        if ([dstTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, dur) ofTrack:srcTrack atTime:kCMTimeZero error:nil]) {
            dstTrack.preferredTransform = srcTrack.preferredTransform;
            exportAsset = comp;
        }
    }
    NSString *preset = (maxDim >= 360.0) ? AVAssetExportPresetMediumQuality : AVAssetExportPresetLowQuality;
    AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:exportAsset presetName:preset];
    if (!exporter) return NO;
    NSURL *tmpDest = [destURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.exp.mp4", NSUUID.UUID.UUIDString]];
    [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];
    exporter.outputURL = tmpDest;
    exporter.outputFileType = AVFileTypeMPEG4;
    exporter.videoComposition = vc;
    exporter.timeRange = CMTimeRangeMake(kCMTimeZero, dur);
    exporter.shouldOptimizeForNetworkUse = YES;

    if (!allowBackground) registerActiveExportSession(exporter);
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        unregisterActiveExportSession(exporter);
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(22.0 * NSEC_PER_SEC)));
    unregisterActiveExportSession(exporter);
    if (isCancelled && isCancelled()) {
        [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];
        return NO;
    }
    BOOL ok = (exporter.status == AVAssetExportSessionStatusCompleted) && fileExistsNonEmpty(tmpDest);
    if (ok) {
        [NSFileManager.defaultManager removeItemAtURL:destURL error:nil];
        ok = [NSFileManager.defaultManager moveItemAtURL:tmpDest toURL:destURL error:nil];
    } else if (exporter.status != AVAssetExportSessionStatusCancelled) {
        SGLog(@"canvas-cache: export fallback failed (dim=%.0f, err=%@)", maxDim, exporter.error.localizedDescription ?: @"unknown");
    }
    if (!ok) [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];
    return ok;
}

static BOOL transcodeAspectMP4Once(NSURL *srcURL, NSURL *destURL, CGFloat targetW, CGFloat targetH, NSInteger fps, NSInteger bitrate, NSTimeInterval maxSeconds, BOOL allowBackground, SGCanvasCancelCheck isCancelled) {
    if (!srcURL || !destURL) return NO;
    if (isCancelled && isCancelled()) return NO;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:srcURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @NO}];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) {
        SGLog(@"canvas-cache: transcode no video track for %@", srcURL.lastPathComponent);
        return NO;
    }

    CGAffineTransform pref = track.preferredTransform;
    CGSize nat = track.naturalSize;
    CGRect transformedRect = CGRectApplyAffineTransform(CGRectMake(0, 0, nat.width, nat.height), pref);
    CGFloat dispW = fabs(transformedRect.size.width);
    CGFloat dispH = fabs(transformedRect.size.height);
    if (dispW < 4.0 || dispH < 4.0) return NO;

    // Normalize preferredTransform origin to (0, 0), then aspect-fill & center-crop to targetW x targetH.
    CGAffineTransform norm = CGAffineTransformConcat(
        pref,
        CGAffineTransformMakeTranslation(-transformedRect.origin.x, -transformedRect.origin.y)
    );
    CGFloat scale = MAX(targetW / dispW, targetH / dispH);
    CGFloat scaledW = dispW * scale;
    CGFloat scaledH = dispH * scale;
    CGFloat tx = (targetW - scaledW) * 0.5;
    CGFloat ty = (targetH - scaledH) * 0.5;
    CGAffineTransform finalTx = CGAffineTransformConcat(
        CGAffineTransformConcat(norm, CGAffineTransformMakeScale(scale, scale)),
        CGAffineTransformMakeTranslation(tx, ty)
    );

    AVMutableVideoComposition *vc = [AVMutableVideoComposition videoComposition];
    vc.renderSize = CGSizeMake(targetW, targetH);
    vc.frameDuration = CMTimeMake(1, (int32_t)MAX(10, fps));

    AVMutableVideoCompositionLayerInstruction *layerInstr = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:track];
    [layerInstr setTransform:finalTx atTime:kCMTimeZero];

    AVMutableVideoCompositionInstruction *instr = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    CMTime dur = asset.duration;
    if (CMTIME_IS_INVALID(dur) || CMTimeGetSeconds(dur) <= 0.1) dur = track.timeRange.duration;
    if (CMTIME_IS_INVALID(dur) || CMTimeGetSeconds(dur) <= 0.1) dur = CMTimeMakeWithSeconds(10.0, 600);
    CMTime maxDur = CMTimeMakeWithSeconds(maxSeconds, 600);
    if (CMTimeCompare(dur, maxDur) > 0) dur = maxDur;
    instr.timeRange = CMTimeRangeMake(kCMTimeZero, dur);
    instr.layerInstructions = @[layerInstr];
    vc.instructions = @[instr];

    CGFloat maxDim = MAX(targetW, targetH);
    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    if (!reader || err) {
        return exportAspectWithSessionFallback(asset, vc, dur, destURL, maxDim, allowBackground, isCancelled);
    }
    reader.timeRange = CMTimeRangeMake(kCMTimeZero, dur);

    NSDictionary *readerSettings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
    };
    AVAssetReaderVideoCompositionOutput *readerOut = [AVAssetReaderVideoCompositionOutput assetReaderVideoCompositionOutputWithVideoTracks:@[track]
                                                                                                                            videoSettings:readerSettings];
    readerOut.videoComposition = vc;
    readerOut.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:readerOut]) {
        return exportAspectWithSessionFallback(asset, vc, dur, destURL, maxDim, allowBackground, isCancelled);
    }
    [reader addOutput:readerOut];

    NSURL *tmpDest = [destURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.%.0fx%.0f.mp4", NSUUID.UUID.UUIDString, targetW, targetH]];
    [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];

    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:tmpDest fileType:AVFileTypeMPEG4 error:&err];
    if (!writer || err) {
        return exportAspectWithSessionFallback(asset, vc, dur, destURL, maxDim, allowBackground, isCancelled);
    }
    writer.shouldOptimizeForNetworkUse = YES;

    NSDictionary *writerSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @((NSInteger)targetW),
        AVVideoHeightKey: @((NSInteger)targetH),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(bitrate),
            AVVideoExpectedSourceFrameRateKey: @(fps),
            AVVideoMaxKeyFrameIntervalKey: @(fps * 2),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel,
        },
    };
    AVAssetWriterInput *writerIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:writerSettings];
    writerIn.expectsMediaDataInRealTime = NO;
    if (![writer canAddInput:writerIn]) {
        return exportAspectWithSessionFallback(asset, vc, dur, destURL, maxDim, allowBackground, isCancelled);
    }
    [writer addInput:writerIn];

    if (![reader startReading] || ![writer startWriting]) {
        SGLog(@"canvas-cache: reader/writer start failed (r=%@, w=%@), falling back to export session",
              reader.error.localizedDescription ?: @"ok", writer.error.localizedDescription ?: @"ok");
        [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];
        return exportAspectWithSessionFallback(asset, vc, dur, destURL, maxDim, allowBackground, isCancelled);
    }
    [writer startSessionAtSourceTime:kCMTimeZero];

    dispatch_queue_t pumpQ = dispatch_queue_create("com.prism.canvas.proxyPump",
                                                   dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    dispatch_semaphore_t doneSem = dispatch_semaphore_create(0);
    __block BOOL aborted = NO;

    [writerIn requestMediaDataWhenReadyOnQueue:pumpQ usingBlock:^{
        while (writerIn.isReadyForMoreMediaData) {
            if ((isCancelled && isCancelled()) || (!allowBackground && SGAppIsBackgrounded())) {
                aborted = YES;
                [reader cancelReading];
                [writerIn markAsFinished];
                dispatch_semaphore_signal(doneSem);
                return;
            }
            CMSampleBufferRef sb = [readerOut copyNextSampleBuffer];
            if (sb) {
                BOOL ok = [writerIn appendSampleBuffer:sb];
                CFRelease(sb);
                if (!ok) {
                    aborted = YES;
                    [reader cancelReading];
                    [writerIn markAsFinished];
                    dispatch_semaphore_signal(doneSem);
                    return;
                }
            } else {
                [writerIn markAsFinished];
                dispatch_semaphore_signal(doneSem);
                return;
            }
        }
    }];

    dispatch_semaphore_wait(doneSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18.0 * NSEC_PER_SEC)));
    if (aborted || reader.status == AVAssetReaderStatusFailed) {
        [writer cancelWriting];
        [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];
        if (isCancelled && isCancelled()) return NO;
        SGLog(@"canvas-cache: reader/writer aborted (r=%@, w=%@)",
              reader.error.localizedDescription ?: @"none", writer.error.localizedDescription ?: @"none");
        if (allowBackground || !SGAppIsBackgrounded()) {
            return exportAspectWithSessionFallback(asset, vc, dur, destURL, maxDim, allowBackground, isCancelled);
        }
        return NO;
    }

    dispatch_semaphore_t finSem = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(finSem);
    }];
    dispatch_semaphore_wait(finSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)));

    if (isCancelled && isCancelled()) {
        [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];
        return NO;
    }

    BOOL ok = (writer.status == AVAssetWriterStatusCompleted) && fileExistsNonEmpty(tmpDest);
    if (ok) {
        [NSFileManager.defaultManager removeItemAtURL:destURL error:nil];
        ok = [NSFileManager.defaultManager moveItemAtURL:tmpDest toURL:destURL error:nil];
    } else {
        SGLog(@"canvas-cache: writer finish failed (err=%@), trying export fallback", writer.error.localizedDescription ?: @"none");
        [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];
        if (allowBackground || !SGAppIsBackgrounded()) {
            return exportAspectWithSessionFallback(asset, vc, dur, destURL, maxDim, allowBackground, isCancelled);
        }
    }
    if (!ok) [NSFileManager.defaultManager removeItemAtURL:tmpDest error:nil];
    return ok;
}

static BOOL transcodeSquareProxy144(NSURL *srcURL, NSURL *destURL, SGCanvasCancelCheck isCancelled) {
    if (isCancelled && isCancelled()) return NO;
    if (transcodeAspectMP4Once(srcURL, destURL, 144.0, 144.0, 16, 150000, 12.0, NO, isCancelled)) return YES;
    if (SGAppIsBackgrounded() || (isCancelled && isCancelled())) return NO;
    usleep(250000);
    if (isCancelled && isCancelled()) return NO;
    SGLog(@"canvas-cache: retrying 144x144 proxy transcode for %@", srcURL.lastPathComponent);
    return transcodeAspectMP4Once(srcURL, destURL, 144.0, 144.0, 16, 150000, 12.0, NO, isCancelled);
}

static BOOL transcodeSquareLockScreen540(NSURL *srcURL, NSURL *destURL, SGCanvasCancelCheck isCancelled) {
    return transcodeAspectMP4Once(srcURL, destURL, 540.0, 540.0, 24, 900000, 15.0, YES, isCancelled);
}

static BOOL transcodeTall3x4LockScreen(NSURL *srcURL, NSURL *destURL, SGCanvasCancelCheck isCancelled) {
    return transcodeAspectMP4Once(srcURL, destURL, 540.0, 720.0, 24, 1200000, 15.0, YES, isCancelled);
}
#pragma clang diagnostic pop

#pragma mark - SGCanvasCache Implementation

@implementation SGCanvasCache {
    os_unfair_lock _lock;
    NSURL *_cacheDir;
    NSURL *_pinnedDir;
    NSURL *_lockScreenDir;
    NSURL *_manifestURL;
    NSMutableDictionary<NSString *, SGCanvasCacheEntry *> *_entries;
    NSMutableSet<NSString *> *_inFlightKeys;
    NSMutableDictionary<NSString *, NSMutableArray<dispatch_block_t> *> *_fullWaitersByKey;
    dispatch_queue_t _workQueue;
    dispatch_semaphore_t _concurrencySem;
    NSURLSession *_session;
    _Atomic uint64_t _activeTrackJobGen;
}

+ (instancetype)shared {
    static SGCanvasCache *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SGCanvasCache new]; });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _lock = OS_UNFAIR_LOCK_INIT;
    _entries = [NSMutableDictionary dictionary];
    _inFlightKeys = [NSMutableSet set];
    _fullWaitersByKey = [NSMutableDictionary dictionary];
    _workQueue = dispatch_queue_create("com.prism.canvas.cache",
                                       dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_UTILITY, 0));
    // Strictly max 1 active Canvas download/transcode/export pipeline at a time so rapid skips
    // never stack VideoToolbox encoders or saturate cooperative background threads.
    _concurrencySem = dispatch_semaphore_create(1);
    atomic_store(&_activeTrackJobGen, 0);

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.timeoutIntervalForRequest = 15.0;
    cfg.timeoutIntervalForResource = 30.0;
    cfg.HTTPMaximumConnectionsPerHost = 4;
    _session = [NSURLSession sessionWithConfiguration:cfg];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *cachesBase = [fm URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject
        ?: [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    NSURL *supportBase = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
        ?: cachesBase;

    NSURL *rawCacheDir = [cachesBase URLByAppendingPathComponent:@"PrismCanvas" isDirectory:YES];
    NSURL *rawPinnedDir = [[supportBase URLByAppendingPathComponent:@"Prism" isDirectory:YES]
                           URLByAppendingPathComponent:@"PinnedCanvas" isDirectory:YES];
    // Stage Lock Screen handoff .mp4 files inside real NSTemporaryDirectory() (symlink-resolved)
    // so mediaremoted can open them via sandbox extension on stock iOS AND inside LiveContainer.
    NSURL *tmpBase = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    NSURL *rawLSDir = [tmpBase URLByAppendingPathComponent:@"PrismLockScreenArt" isDirectory:YES];

    [fm createDirectoryAtURL:rawCacheDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtURL:rawPinnedDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtURL:rawLSDir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0755} error:nil];

    // Resolve symlinks (e.g. /var -> /private/var and LiveContainer container links) for out-of-process mediaremoted.
    _cacheDir = rawCacheDir.URLByResolvingSymlinksInPath ?: rawCacheDir;
    _pinnedDir = rawPinnedDir.URLByResolvingSymlinksInPath ?: rawPinnedDir;
    _lockScreenDir = rawLSDir.URLByResolvingSymlinksInPath ?: rawLSDir;
    _manifestURL = [[supportBase URLByAppendingPathComponent:@"Prism" isDirectory:YES]
                    URLByAppendingPathComponent:@"canvas-cache-manifest.json"];

    [self loadManifest];
    return self;
}

- (NSURL *)dirForPinned:(BOOL)pinned {
    return pinned ? _pinnedDir : _cacheDir;
}

- (NSURL *)fileURLForName:(NSString *)fileName pinned:(BOOL)pinned {
    if (!fileName.length) return nil;
    return [[self dirForPinned:pinned] URLByAppendingPathComponent:fileName];
}

- (void)loadManifest {
    NSData *data = [NSData dataWithContentsOfURL:_manifestURL];
    if (!data.length) return;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:NSDictionary.class]) return;
    NSArray *items = root[@"entries"];
    if (![items isKindOfClass:NSArray.class]) return;

    os_unfair_lock_lock(&_lock);
    for (NSDictionary *d in items) {
        if (![d isKindOfClass:NSDictionary.class]) continue;
        NSString *key = d[@"key"];
        if (![key isKindOfClass:NSString.class] || !key.length) continue;
        BOOL pinned = [d[@"pinned"] boolValue];
        SGCanvasCacheEntry *e = [SGCanvasCacheEntry new];
        e.key = key;
        e.pinned = pinned;
        e.lastAccess = [d[@"lastAccess"] doubleValue];
        NSString *tf = [d[@"tall"] isKindOfClass:NSString.class] ? d[@"tall"] : nil;
        NSString *sf = [d[@"square"] isKindOfClass:NSString.class] ? d[@"square"] : nil;
        NSString *pf = [d[@"proxy"] isKindOfClass:NSString.class] ? d[@"proxy"] : nil;
        if (tf.length && fileExistsNonEmpty([self fileURLForName:tf pinned:pinned])) e.tallFile = tf;
        if (sf.length && fileExistsNonEmpty([self fileURLForName:sf pinned:pinned])) e.squareFile = sf;
        if (pf.length && fileExistsNonEmpty([self fileURLForName:pf pinned:pinned])) e.proxyFile = pf;
        e.bytes = fileSizeAtURL([self fileURLForName:e.tallFile pinned:pinned])
                + fileSizeAtURL([self fileURLForName:e.squareFile pinned:pinned])
                + fileSizeAtURL([self fileURLForName:e.proxyFile pinned:pinned]);
        if (e.bytes > 0) _entries[key] = e;
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)saveManifestLocked {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:_entries.count];
    for (SGCanvasCacheEntry *e in _entries.allValues) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        d[@"key"] = e.key;
        d[@"pinned"] = @(e.pinned);
        d[@"lastAccess"] = @(e.lastAccess);
        if (e.tallFile.length) d[@"tall"] = e.tallFile;
        if (e.squareFile.length) d[@"square"] = e.squareFile;
        if (e.proxyFile.length) d[@"proxy"] = e.proxyFile;
        [arr addObject:d];
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"entries": arr} options:0 error:nil];
    if (json.length) [json writeToURL:_manifestURL options:NSDataWritingAtomic error:nil];
}

- (NSString *)cacheKeyForAsset:(SGCanvasAsset *)asset {
    if (!asset) return nil;
    NSString *ident = asset.identifier.length ? asset.identifier : asset.trackID;
    if (!ident.length) return nil;
    return sanitizeCacheKey([NSString stringWithFormat:@"%ld_%@", (long)asset.sourceKind, ident]);
}

- (NSURL *)localFullTallURLForAsset:(SGCanvasAsset *)asset {
    NSString *key = [self cacheKeyForAsset:asset];
    if (!key.length) return nil;
    NSURL *url = nil;
    os_unfair_lock_lock(&_lock);
    SGCanvasCacheEntry *e = _entries[key];
    if (e && e.tallFile.length) {
        NSURL *cand = [self fileURLForName:e.tallFile pinned:e.pinned];
        if (fileExistsNonEmpty(cand)) {
            e.lastAccess = NSDate.date.timeIntervalSince1970;
            url = cand.URLByResolvingSymlinksInPath ?: cand;
        }
    }
    os_unfair_lock_unlock(&_lock);
    return url;
}

- (NSURL *)localFullSquareURLForAsset:(SGCanvasAsset *)asset {
    NSString *key = [self cacheKeyForAsset:asset];
    if (!key.length) return nil;
    NSURL *url = nil;
    os_unfair_lock_lock(&_lock);
    SGCanvasCacheEntry *e = _entries[key];
    if (e && e.squareFile.length) {
        NSURL *cand = [self fileURLForName:e.squareFile pinned:e.pinned];
        if (fileExistsNonEmpty(cand)) {
            e.lastAccess = NSDate.date.timeIntervalSince1970;
            url = cand.URLByResolvingSymlinksInPath ?: cand;
        }
    }
    os_unfair_lock_unlock(&_lock);
    return url;
}

- (NSURL *)localProxy144URLForAsset:(SGCanvasAsset *)asset {
    NSString *key = [self cacheKeyForAsset:asset];
    if (!key.length) return nil;
    NSURL *url = nil;
    os_unfair_lock_lock(&_lock);
    SGCanvasCacheEntry *e = _entries[key];
    if (e && e.proxyFile.length) {
        NSURL *cand = [self fileURLForName:e.proxyFile pinned:e.pinned];
        if (fileExistsNonEmpty(cand)) {
            e.lastAccess = NSDate.date.timeIntervalSince1970;
            url = cand.URLByResolvingSymlinksInPath ?: cand;
        }
    }
    os_unfair_lock_unlock(&_lock);
    return url;
}

- (BOOL)isAssetPinned:(SGCanvasAsset *)asset {
    NSString *key = [self cacheKeyForAsset:asset];
    if (!key.length) return NO;
    os_unfair_lock_lock(&_lock);
    BOOL pinned = _entries[key].pinned;
    os_unfair_lock_unlock(&_lock);
    return pinned;
}

- (void)migrateEntryToPinnedLocked:(SGCanvasCacheEntry *)e pinned:(BOOL)pinned {
    if (!e || e.pinned == pinned) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *fn in @[e.tallFile ?: @"", e.squareFile ?: @"", e.proxyFile ?: @""]) {
        if (!fn.length) continue;
        NSURL *src = [self fileURLForName:fn pinned:e.pinned];
        NSURL *dst = [self fileURLForName:fn pinned:pinned];
        if ([fm fileExistsAtPath:src.path]) {
            [fm removeItemAtURL:dst error:nil];
            [fm moveItemAtURL:src toURL:dst error:nil];
        }
    }
    e.pinned = pinned;
}

- (void)signalFullWaitersForKey:(NSString *)key {
    if (!key.length) return;
    NSArray<dispatch_block_t> *waiters = nil;
    os_unfair_lock_lock(&_lock);
    NSMutableArray<dispatch_block_t> *list = _fullWaitersByKey[key];
    if (list.count) {
        waiters = [list copy];
        [_fullWaitersByKey removeObjectForKey:key];
    }
    os_unfair_lock_unlock(&_lock);
    for (dispatch_block_t blk in waiters) {
        dispatch_async(_workQueue, blk);
    }
}

- (NSURL *)stageLockScreenMP4FromSource:(NSURL *)srcURL artworkID:(NSString *)artworkID cacheKey:(NSString *)key aspectTag:(NSString *)aspectTag {
    if (!srcURL || !fileExistsNonEmpty(srcURL) || !key.length || !aspectTag.length) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtURL:_lockScreenDir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0755} error:nil];

    // Stable filename derived from artworkID so mediaremoted always sees a clean, permanent path
    // inside real NSTemporaryDirectory()/PrismLockScreenArt/ for the lifetime of the artworkID.
    NSString *baseName = sanitizeCacheKey(artworkID) ?: [NSString stringWithFormat:@"%@_%@", key, aspectTag];
    NSURL *dst = [_lockScreenDir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.mp4", baseName]];
    if (fileExistsNonEmpty(dst)) {
        // Touch mtime so the active file is never pruned while mediaremoted is reading it.
        [fm setAttributes:@{NSFileModificationDate: NSDate.date, NSFilePosixPermissions: @0644} ofItemAtPath:dst.path error:nil];
    } else {
        // Stage to a temp sibling and move atomically so mediaremoted never observes a half-written file.
        NSURL *tmp = [_lockScreenDir URLByAppendingPathComponent:[NSString stringWithFormat:@".stage_%@.mp4", NSUUID.UUID.UUIDString]];
        [fm removeItemAtURL:tmp error:nil];
        NSError *copyErr = nil;
        if (![fm copyItemAtURL:srcURL toURL:tmp error:&copyErr]) {
            [fm removeItemAtURL:tmp error:nil];
            return srcURL.URLByResolvingSymlinksInPath ?: srcURL;
        }
        [fm setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:tmp.path error:nil];
        [fm removeItemAtURL:dst error:nil];
        if (![fm moveItemAtURL:tmp toURL:dst error:nil]) {
            [fm removeItemAtURL:tmp error:nil];
            return srcURL.URLByResolvingSymlinksInPath ?: srcURL;
        }
    }
    // Keep the 12 most recent Lock Screen files, never deleting the active artworkID or cacheKey.
    NSString *keepExact = dst.lastPathComponent;
    NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:_lockScreenDir
                                includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                                                     error:nil];
    if (files.count > 12) {
        NSArray<NSURL *> *sorted = [files sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
            NSDate *da = nil, *db = nil;
            [a getResourceValue:&da forKey:NSURLContentModificationDateKey error:nil];
            [b getResourceValue:&db forKey:NSURLContentModificationDateKey error:nil];
            return [(da ?: [NSDate distantPast]) compare:(db ?: [NSDate distantPast])];
        }];
        NSUInteger toDelete = sorted.count - 12;
        for (NSUInteger i = 0; i < toDelete; i++) {
            NSString *nm = sorted[i].lastPathComponent;
            if (![nm isEqualToString:keepExact] && ![nm containsString:key]) {
                [fm removeItemAtURL:sorted[i] error:nil];
            }
        }
    }
    return dst.URLByResolvingSymlinksInPath ?: dst;
}

- (void)cancelActiveTrackJobs {
    atomic_fetch_add(&_activeTrackJobGen, 1);
    cancelAllTrackedCanvasJobs();
}

- (NSURL *)ensure3x4LockScreenFileForSource:(NSURL *)srcURL cacheKey:(NSString *)key pinned:(BOOL)pinned isCancelled:(SGCanvasCancelCheck)isCancelled {
    if (!srcURL || !fileExistsNonEmpty(srcURL) || !key.length) return nil;
    if (isCancelled && isCancelled()) return nil;
    // If source is already a clean video-only 3:4 faststart MP4 (e.g. Apple Music motionDetailTall),
    // reuse it directly with zero extra transcoding.
    if (isCleanAspectVideoOnlyMP4(srcURL, 0.75, 0.06)) {
        return srcURL;
    }
    NSURL *dir = [self dirForPinned:pinned];
    NSURL *ls3x4Dest = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_ls3x4.mp4", key]];
    if (fileExistsNonEmpty(ls3x4Dest)) {
        return ls3x4Dest;
    }
    if (transcodeTall3x4LockScreen(srcURL, ls3x4Dest, isCancelled)) {
        return ls3x4Dest;
    }
    return srcURL;
}

- (void)postCacheUpdatedForKey:(NSString *)key trackURI:(NSString *)uri tier:(NSString *)tier proxyURL:(NSURL *)proxyURL {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *info = [@{
            @"cacheKey": key ?: @"",
            @"trackURI": uri ?: @"",
            @"tier": tier ?: @"",
        } mutableCopy];
        if (proxyURL) info[@"proxyURL"] = proxyURL;
        [NSNotificationCenter.defaultCenter postNotificationName:SGCanvasCacheDidUpdateNotification
                                                          object:self
                                                        userInfo:info];
    });
}

- (void)postCacheUpdatedForKey:(NSString *)key trackURI:(NSString *)uri tier:(NSString *)tier {
    [self postCacheUpdatedForKey:key trackURI:uri tier:tier proxyURL:nil];
}

- (void)cacheFullAndProxyForAsset:(SGCanvasAsset *)asset
                         forcePin:(BOOL)forcePin
                  allowBackground:(BOOL)allowBackground
                       completion:(void (^)(NSURL *fullTallURL, NSURL *fullSquareURL, NSURL *proxy144URL))completion {
    NSString *key = [self cacheKeyForAsset:asset];
    if (!key.length || (!SGCanvasCacheEnabled() && !SGCanvasLockScreenEnabled() && !forcePin)) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil, nil); });
        }
        return;
    }

    NSURL *existTall = [self localFullTallURLForAsset:asset];
    NSURL *existSquare = [self localFullSquareURLForAsset:asset];
    NSURL *existProxy = [self localProxy144URLForAsset:asset];

    BOOL needTall = (asset.tallURL != nil && existTall == nil);
    BOOL needSquare = (asset.squareURL != nil && existSquare == nil);
    BOOL needProxy = (existProxy == nil);

    if (!needTall && !needSquare && !needProxy) {
        if (forcePin) {
            os_unfair_lock_lock(&_lock);
            SGCanvasCacheEntry *e = _entries[key];
            if (e && !e.pinned) {
                [self migrateEntryToPinnedLocked:e pinned:YES];
                [self saveManifestLocked];
                existTall = [self fileURLForName:e.tallFile pinned:YES];
                existSquare = [self fileURLForName:e.squareFile pinned:YES];
                existProxy = [self fileURLForName:e.proxyFile pinned:YES];
            }
            os_unfair_lock_unlock(&_lock);
            [self postCacheUpdatedForKey:key trackURI:asset.trackURI tier:@"pin"];
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(existTall, existSquare, existProxy); });
        }
        return;
    }

    NSString *flightKey = [NSString stringWithFormat:@"full:%@", key];
    os_unfair_lock_lock(&_lock);
    if ([_inFlightKeys containsObject:flightKey]) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    [_inFlightKeys addObject:flightKey];
    BOOL targetPinned = forcePin || _entries[key].pinned;
    os_unfair_lock_unlock(&_lock);

    NSURL *tallRemote = asset.tallURL;
    NSURL *squareRemote = asset.squareURL;
    NSString *trackURI = [asset.trackURI copy];
    uint64_t jobGen = atomic_load(&_activeTrackJobGen);
    SGCanvasCancelCheck isCancelled = (allowBackground || forcePin) ? nil : ^BOOL {
        return atomic_load(&self->_activeTrackJobGen) != jobGen;
    };

    dispatch_async(_workQueue, ^{
        if (isCancelled && isCancelled()) {
            os_unfair_lock_lock(&self->_lock);
            [self->_inFlightKeys removeObject:flightKey];
            os_unfair_lock_unlock(&self->_lock);
            [self signalFullWaitersForKey:key];
            return;
        }
        dispatch_semaphore_wait(self->_concurrencySem, DISPATCH_TIME_FOREVER);
        if (isCancelled && isCancelled()) {
            os_unfair_lock_lock(&self->_lock);
            [self->_inFlightKeys removeObject:flightKey];
            os_unfair_lock_unlock(&self->_lock);
            [self signalFullWaitersForKey:key];
            dispatch_semaphore_signal(self->_concurrencySem);
            return;
        }

        NSURL *dir = [self dirForPinned:targetPinned];
        NSString *tallName = [NSString stringWithFormat:@"%@_tall.mp4", key];
        NSString *sqName   = [NSString stringWithFormat:@"%@_square.mp4", key];
        NSString *pxName   = [NSString stringWithFormat:@"%@_proxy144.mp4", key];

        NSURL *tallURL = existTall;
        NSURL *sqURL = existSquare;
        NSURL *pxURL = existProxy;
        BOOL fullUpdated = NO;
        BOOL proxyUpdated = NO;

        if (!tallURL && tallRemote && (allowBackground || !SGAppIsBackgrounded()) && !(isCancelled && isCancelled())) {
            NSURL *dest = [dir URLByAppendingPathComponent:tallName];
            if (downloadVideoToLocalMP4(self->_session, tallRemote, dest, 720, NO, allowBackground, isCancelled)) {
                tallURL = dest;
                fullUpdated = YES;
            }
        }
        if (!sqURL && squareRemote && (allowBackground || !SGAppIsBackgrounded()) && !(isCancelled && isCancelled())) {
            NSURL *dest = [dir URLByAppendingPathComponent:sqName];
            if (downloadVideoToLocalMP4(self->_session, squareRemote, dest, 720, NO, allowBackground, isCancelled)) {
                sqURL = dest;
                fullUpdated = YES;
            }
        }

        // Eagerly prepare the 3:4 Lock Screen .mp4 while full-res is warm so locking the phone
        // serves a valid 3:4 faststart MP4 in <1ms without waiting for background transcoding.
        if (SGCanvasLockScreenEnabled() && (tallURL || sqURL) && !(isCancelled && isCancelled())) {
            [self ensure3x4LockScreenFileForSource:(tallURL ?: sqURL) cacheKey:key pinned:targetPinned isCancelled:isCancelled];
        }

        // Persist full-res entry immediately so Now Playing & iOS 26 Lock Screen can use it without waiting for proxy!
        if (fullUpdated || forcePin) {
            os_unfair_lock_lock(&self->_lock);
            SGCanvasCacheEntry *e = self->_entries[key] ?: [SGCanvasCacheEntry new];
            e.key = key;
            if (targetPinned && !e.pinned) [self migrateEntryToPinnedLocked:e pinned:YES];
            if (tallURL) e.tallFile = tallURL.lastPathComponent;
            if (sqURL) e.squareFile = sqURL.lastPathComponent;
            if (pxURL) e.proxyFile = pxURL.lastPathComponent;
            e.lastAccess = NSDate.date.timeIntervalSince1970;
            e.bytes = fileSizeAtURL([self fileURLForName:e.tallFile pinned:e.pinned])
                    + fileSizeAtURL([self fileURLForName:e.squareFile pinned:e.pinned])
                    + fileSizeAtURL([self fileURLForName:e.proxyFile pinned:e.pinned]);
            if (e.bytes > 0) self->_entries[key] = e;
            [self saveManifestLocked];
            os_unfair_lock_unlock(&self->_lock);
            [self signalFullWaitersForKey:key];
            [self postCacheUpdatedForKey:key trackURI:trackURI tier:@"full"];
        }

        // Generate tiny 144x144 square proxy (~80-140 KB) from square (preferred) or tall local MP4.
        NSURL *proxySource = sqURL ?: tallURL;
        if (!pxURL && proxySource && !SGAppIsBackgrounded() && !(isCancelled && isCancelled())) {
            NSURL *pxDest = [dir URLByAppendingPathComponent:pxName];
            if (transcodeSquareProxy144(proxySource, pxDest, isCancelled)) {
                pxURL = pxDest;
                proxyUpdated = YES;
            }
        }

        os_unfair_lock_lock(&self->_lock);
        if (proxyUpdated) {
            SGCanvasCacheEntry *e = self->_entries[key] ?: [SGCanvasCacheEntry new];
            e.key = key;
            e.pinned = targetPinned;
            e.proxyFile = pxURL.lastPathComponent;
            e.lastAccess = NSDate.date.timeIntervalSince1970;
            e.bytes = fileSizeAtURL([self fileURLForName:e.tallFile pinned:e.pinned])
                    + fileSizeAtURL([self fileURLForName:e.squareFile pinned:e.pinned])
                    + fileSizeAtURL([self fileURLForName:e.proxyFile pinned:e.pinned]);
            self->_entries[key] = e;
            [self saveManifestLocked];
        }
        [self->_inFlightKeys removeObject:flightKey];
        os_unfair_lock_unlock(&self->_lock);

        // Wake any Lock Screen waiter even if download failed so it never sits until timeout.
        [self signalFullWaitersForKey:key];

        if (proxyUpdated) {
            [self postCacheUpdatedForKey:key trackURI:trackURI tier:@"proxy" proxyURL:pxURL.URLByResolvingSymlinksInPath ?: pxURL];
        }
        [self enforceLRULimit];
        dispatch_semaphore_signal(self->_concurrencySem);

        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(tallURL, sqURL, pxURL);
            });
        }
    });
}

- (void)cacheFullAndProxyForAsset:(SGCanvasAsset *)asset
                         forcePin:(BOOL)forcePin
                       completion:(void (^)(NSURL *fullTallURL, NSURL *fullSquareURL, NSURL *proxy144URL))completion {
    [self cacheFullAndProxyForAsset:asset forcePin:forcePin allowBackground:NO completion:completion];
}

- (void)cacheProxy144OnlyForAsset:(SGCanvasAsset *)asset
                       completion:(void (^)(NSURL *proxy144URL))completion {
    NSString *key = [self cacheKeyForAsset:asset];
    if (!key.length) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }

    NSURL *existProxy = [self localProxy144URLForAsset:asset];
    if (existProxy) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(existProxy); });
        return;
    }

    NSString *flightKey = [NSString stringWithFormat:@"px:%@", key];
    os_unfair_lock_lock(&_lock);
    if ([_inFlightKeys containsObject:flightKey] || [_inFlightKeys containsObject:[NSString stringWithFormat:@"full:%@", key]]) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    [_inFlightKeys addObject:flightKey];
    os_unfair_lock_unlock(&_lock);

    NSURL *existingFull = [self localFullSquareURLForAsset:asset] ?: [self localFullTallURLForAsset:asset];
    NSURL *remote = asset.squareURL ?: asset.tallURL;
    NSString *trackURI = [asset.trackURI copy];
    uint64_t jobGen = atomic_load(&_activeTrackJobGen);
    SGCanvasCancelCheck isCancelled = ^BOOL {
        return atomic_load(&self->_activeTrackJobGen) != jobGen;
    };

    dispatch_async(_workQueue, ^{
        if (isCancelled()) {
            os_unfair_lock_lock(&self->_lock);
            [self->_inFlightKeys removeObject:flightKey];
            os_unfair_lock_unlock(&self->_lock);
            return;
        }
        dispatch_semaphore_wait(self->_concurrencySem, DISPATCH_TIME_FOREVER);

        NSURL *pxURL = nil;
        if (!SGAppIsBackgrounded() && !isCancelled()) {
            NSURL *src = existingFull;
            NSURL *tempSrc = nil;
            if (!src && remote) {
                tempSrc = [self->_cacheDir URLByAppendingPathComponent:[NSString stringWithFormat:@"tmp_%@.mp4", NSUUID.UUID.UUIDString]];
                if (downloadVideoToLocalMP4(self->_session, remote, tempSrc, 360, YES, NO, isCancelled)) {
                    src = tempSrc;
                }
            }
            if (src && !isCancelled()) {
                NSString *pxName = [NSString stringWithFormat:@"%@_proxy144.mp4", key];
                NSURL *pxDest = [self->_cacheDir URLByAppendingPathComponent:pxName];
                if (transcodeSquareProxy144(src, pxDest, isCancelled)) {
                    pxURL = pxDest;
                    os_unfair_lock_lock(&self->_lock);
                    SGCanvasCacheEntry *e = self->_entries[key] ?: [SGCanvasCacheEntry new];
                    e.key = key;
                    e.proxyFile = pxName;
                    e.lastAccess = NSDate.date.timeIntervalSince1970;
                    e.bytes = fileSizeAtURL([self fileURLForName:e.tallFile pinned:e.pinned])
                            + fileSizeAtURL([self fileURLForName:e.squareFile pinned:e.pinned])
                            + fileSizeAtURL([self fileURLForName:e.proxyFile pinned:e.pinned]);
                    self->_entries[key] = e;
                    [self saveManifestLocked];
                    os_unfair_lock_unlock(&self->_lock);
                    [self postCacheUpdatedForKey:key trackURI:trackURI tier:@"proxy" proxyURL:pxURL.URLByResolvingSymlinksInPath ?: pxURL];
                }
            }
            if (tempSrc) [NSFileManager.defaultManager removeItemAtURL:tempSrc error:nil];
        }

        os_unfair_lock_lock(&self->_lock);
        [self->_inFlightKeys removeObject:flightKey];
        os_unfair_lock_unlock(&self->_lock);

        [self enforceLRULimit];
        dispatch_semaphore_signal(self->_concurrencySem);

        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(pxURL); });
        }
    });
}

- (void)waitForLocalFullMP4ForAsset:(SGCanvasAsset *)asset
                            want1x1:(BOOL)want1x1
                          artworkID:(NSString *)artworkID
                         timeoutSec:(NSTimeInterval)timeoutSec
                         completion:(void (^)(NSURL *fileURL, NSString *errorReason))completion {
    if (!completion) return;
    NSString *key = [self cacheKeyForAsset:asset];
    if (!key.length || (!asset.tallURL && !asset.squareURL)) {
        completion(nil, @"no-asset");
        return;
    }

    NSString *aspectTag = want1x1 ? @"1x1" : @"3x4";
    NSString *artIDCopy = [artworkID copy];
    NSURL * (^resolveReady)(void) = ^NSURL *{
        NSURL *sq = [self localFullSquareURLForAsset:asset];
        NSURL *tall = [self localFullTallURLForAsset:asset];
        BOOL pinned = [self isAssetPinned:asset];
        if (want1x1) {
            if (sq) return [self stageLockScreenMP4FromSource:sq artworkID:artIDCopy cacheKey:key aspectTag:aspectTag];
            if (tall) {
                // Generate a clean 540x540 center-cropped 1:1 faststart .mp4 from tall Canvas for Lock Screen 1x1.
                NSURL *dir = [self dirForPinned:pinned];
                NSString *sqName = [NSString stringWithFormat:@"%@_square.mp4", key];
                NSURL *sqDest = [dir URLByAppendingPathComponent:sqName];
                if (transcodeSquareLockScreen540(tall, sqDest, nil)) {
                    os_unfair_lock_lock(&self->_lock);
                    SGCanvasCacheEntry *e = self->_entries[key] ?: [SGCanvasCacheEntry new];
                    e.key = key;
                    e.squareFile = sqName;
                    e.lastAccess = NSDate.date.timeIntervalSince1970;
                    e.bytes = fileSizeAtURL([self fileURLForName:e.tallFile pinned:e.pinned])
                            + fileSizeAtURL([self fileURLForName:e.squareFile pinned:e.pinned])
                            + fileSizeAtURL([self fileURLForName:e.proxyFile pinned:e.pinned]);
                    self->_entries[key] = e;
                    [self saveManifestLocked];
                    os_unfair_lock_unlock(&self->_lock);
                    return [self stageLockScreenMP4FromSource:sqDest artworkID:artIDCopy cacheKey:key aspectTag:aspectTag];
                }
                return [self stageLockScreenMP4FromSource:tall artworkID:artIDCopy cacheKey:key aspectTag:aspectTag];
            }
            return nil;
        } else {
            // For 3:4 (the ONLY animated artwork key iPhone Lock Screen supports), ALWAYS guarantee
            // a clean, video-only, faststart 3:4 .mp4 — transcoding 1:1 Apple Music covers or 9:16
            // Spotify Canvases to 540x720 when needed so mediaremoted never rejects the aspect ratio.
            NSURL *src = tall ?: sq;
            if (!src) return nil;
            NSURL *ready3x4 = [self ensure3x4LockScreenFileForSource:src cacheKey:key pinned:pinned isCancelled:nil];
            return ready3x4 ? [self stageLockScreenMP4FromSource:ready3x4 artworkID:artIDCopy cacheKey:key aspectTag:aspectTag] : nil;
        }
    };

    dispatch_async(_workQueue, ^{
        NSURL *immediate = resolveReady();
        if (immediate) {
            completion(immediate, nil);
            return;
        }

        // Kick off full download with allowBackground=YES (Lock Screen invokes this while locked!)
        // and await completion well under Apple's 30s timeout.
        __block BOOL finished = NO;
        void (^finishOnce)(NSURL *, NSString *) = ^(NSURL *url, NSString *err) {
            BOOL shouldCall = NO;
            os_unfair_lock_lock(&self->_lock);
            if (!finished) {
                finished = YES;
                shouldCall = YES;
            }
            os_unfair_lock_unlock(&self->_lock);
            if (shouldCall) completion(url, err);
        };

        os_unfair_lock_lock(&self->_lock);
        NSMutableArray<dispatch_block_t> *list = self->_fullWaitersByKey[key];
        if (!list) {
            list = [NSMutableArray array];
            self->_fullWaitersByKey[key] = list;
        }
        [list addObject:^{
            NSURL *u = resolveReady();
            finishOnce(u, u ? nil : @"download-failed");
        }];
        os_unfair_lock_unlock(&self->_lock);

        [self cacheFullAndProxyForAsset:asset forcePin:NO allowBackground:YES completion:nil];

        NSTimeInterval waitSec = MAX(2.0, MIN(20.0, timeoutSec));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitSec * NSEC_PER_SEC)), self->_workQueue, ^{
            NSURL *u = resolveReady();
            finishOnce(u, u ? nil : @"timeout");
        });
    });
}

- (void)unpinAsset:(SGCanvasAsset *)asset {
    NSString *key = [self cacheKeyForAsset:asset];
    if (!key.length) return;
    os_unfair_lock_lock(&_lock);
    SGCanvasCacheEntry *e = _entries[key];
    if (e && e.pinned) {
        [self migrateEntryToPinnedLocked:e pinned:NO];
        [self saveManifestLocked];
    }
    os_unfair_lock_unlock(&_lock);
    [self enforceLRULimit];
    [self postCacheUpdatedForKey:key trackURI:asset.trackURI tier:@"unpin"];
}

- (void)enforceLRULimit {
    NSInteger limitMB = SGCanvasCacheLimitMB();
    if (limitMB <= 0) return; // Unlimited
    unsigned long long maxBytes = (unsigned long long)limitMB * 1024ULL * 1024ULL;

    os_unfair_lock_lock(&_lock);
    NSMutableArray<SGCanvasCacheEntry *> *evictable = [NSMutableArray array];
    unsigned long long totalNonPinned = 0;
    for (SGCanvasCacheEntry *e in _entries.allValues) {
        if (e.pinned) continue; // pinned artworks are permanently exempt from LRU eviction
        totalNonPinned += e.bytes;
        [evictable addObject:e];
    }
    if (totalNonPinned > maxBytes) {
        [evictable sortUsingComparator:^NSComparisonResult(SGCanvasCacheEntry *a, SGCanvasCacheEntry *b) {
            if (a.lastAccess < b.lastAccess) return NSOrderedAscending;
            if (a.lastAccess > b.lastAccess) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        NSFileManager *fm = NSFileManager.defaultManager;
        for (SGCanvasCacheEntry *e in evictable) {
            if (totalNonPinned <= maxBytes) break;
            for (NSString *fn in @[e.tallFile ?: @"", e.squareFile ?: @"", e.proxyFile ?: @"", [NSString stringWithFormat:@"%@_ls3x4.mp4", e.key]]) {
                if (fn.length) [fm removeItemAtURL:[self fileURLForName:fn pinned:NO] error:nil];
            }
            totalNonPinned = (totalNonPinned >= e.bytes) ? (totalNonPinned - e.bytes) : 0;
            [_entries removeObjectForKey:e.key];
        }
        [self saveManifestLocked];
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)clearCacheIncludingPinned:(BOOL)includePinned {
    NSFileManager *fm = NSFileManager.defaultManager;
    os_unfair_lock_lock(&_lock);
    NSArray<NSString *> *keys = _entries.allKeys;
    for (NSString *k in keys) {
        SGCanvasCacheEntry *e = _entries[k];
        if (!includePinned && e.pinned) continue;
        for (NSString *fn in @[e.tallFile ?: @"", e.squareFile ?: @"", e.proxyFile ?: @"", [NSString stringWithFormat:@"%@_ls3x4.mp4", e.key]]) {
            if (fn.length) [fm removeItemAtURL:[self fileURLForName:fn pinned:e.pinned] error:nil];
        }
        [_entries removeObjectForKey:k];
    }
    [self saveManifestLocked];
    os_unfair_lock_unlock(&_lock);
    [self postCacheUpdatedForKey:@"" trackURI:@"" tier:@"clear"];
}

- (void)statsCachedCount:(NSUInteger *)countOut pinnedCount:(NSUInteger *)pinnedOut totalBytes:(unsigned long long *)bytesOut {
    NSUInteger count = 0, pinned = 0;
    unsigned long long bytes = 0;
    os_unfair_lock_lock(&_lock);
    for (SGCanvasCacheEntry *e in _entries.allValues) {
        count++;
        if (e.pinned) pinned++;
        bytes += e.bytes;
    }
    os_unfair_lock_unlock(&_lock);
    if (countOut) *countOut = count;
    if (pinnedOut) *pinnedOut = pinned;
    if (bytesOut) *bytesOut = bytes;
}

- (NSString *)formattedUsageSummary {
    NSUInteger count = 0, pinned = 0;
    unsigned long long bytes = 0;
    [self statsCachedCount:&count pinnedCount:&pinned totalBytes:&bytes];
    NSString *sizeStr = bytes < 1024ULL * 1024ULL
        ? [NSString stringWithFormat:@"%llu KB", bytes / 1024ULL]
        : [NSString stringWithFormat:@"%.1f MB", (double)bytes / (1024.0 * 1024.0)];
    if (pinned > 0) {
        return [NSString stringWithFormat:@"%lu (%lu pinned) · %@", (unsigned long)count, (unsigned long)pinned, sizeStr];
    }
    return [NSString stringWithFormat:@"%lu · %@", (unsigned long)count, sizeStr];
}

@end

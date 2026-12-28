// Native iOS 26+ Lock Screen Animated Artwork (MPMediaItemAnimatedArtwork):
//   - Hooks MPNowPlayingInfoCenter -setNowPlayingInfo: cleanly alongside MusicHaptics ISRC injection.
//   - Retains & reuses the exact same MPMediaItemAnimatedArtwork instance per (cacheKey, version) across
//     all of Spotify's frequent elapsed-time setNowPlayingInfo: ticks so iOS / mediaremoted never has
//     an in-flight artwork request cancelled by mid-load deallocation.
//   - Populates MPNowPlayingInfoPropertyExternalContentIdentifier (stable per track URI) alongside
//     MPMediaItemPropertyArtwork and both 1x1 + 3x4 animated artwork keys.
//   - Copies Obj-C completion-handler blocks cleanly ([block copy]) with exact ABI:
//       (CGSize, void (^)(UIImage * _Nullable)) and (CGSize, void (^)(NSURL * _Nullable)).
//   - Inspects returned local faststart .mp4 size & codec (H264/HEVC) and publishes crystal-clear
//     telemetry (keys, inj, prev, vid, result + size + codec) to Resource Monitor.
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <os/lock.h>
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Canvas.h"
#import "SGCanvasCache.h"

typedef void (^SGPreviewImageCompletion)(UIImage * _Nullable image);
typedef void (^SGPreviewImageHandler)(CGSize size, SGPreviewImageCompletion completion);
typedef void (^SGVideoURLCompletion)(NSURL * _Nullable fileURL);
typedef void (^SGVideoURLHandler)(CGSize size, SGVideoURLCompletion completion);

static NSString *resolveMPConstant(const char *symbolName) {
    NSString * __unsafe_unretained *ptr = (NSString * __unsafe_unretained *)dlsym(RTLD_DEFAULT, symbolName);
    if (ptr && *ptr && [*ptr isKindOfClass:NSString.class] && (*ptr).length > 0) return *ptr;
    return nil;
}

static NSString *key1x1AnimatedArtwork(void) {
    static NSString *k;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        k = resolveMPConstant("MPNowPlayingInfoProperty1x1AnimatedArtwork");
    });
    return k;
}

static NSString *key3x4AnimatedArtwork(void) {
    static NSString *k;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        k = resolveMPConstant("MPNowPlayingInfoProperty3x4AnimatedArtwork");
    });
    return k;
}

static NSSet<NSString *> *supportedAnimatedKeys(MPNowPlayingInfoCenter *center) {
    SEL sel = NSSelectorFromString(@"supportedAnimatedArtworkKeys");
    id raw = nil;
    if (center && [center respondsToSelector:sel]) {
        raw = ((id (*)(id, SEL))objc_msgSend)(center, sel);
    } else if ([MPNowPlayingInfoCenter respondsToSelector:sel]) {
        raw = ((id (*)(id, SEL))objc_msgSend)(MPNowPlayingInfoCenter.class, sel);
    }
    if ([raw isKindOfClass:NSSet.class]) return (NSSet<NSString *> *)raw;
    if ([raw isKindOfClass:NSArray.class]) return [NSSet setWithArray:(NSArray *)raw];
    return nil;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static void inspectLockScreenMP4(NSURL *fileURL, uint32_t *kbOut, int32_t *codecOut, int32_t *wOut, int32_t *hOut) {
    uint32_t kb = 0;
    int32_t codec = SGTelemetryLockScreenCodecUnknown;
    int32_t vw = 0, vh = 0;
    if (fileURL.isFileURL) {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:fileURL.path error:nil];
        unsigned long long bytes = [attrs[NSFileSize] unsignedLongLongValue];
        kb = (uint32_t)MAX(1ULL, (bytes + 512ULL) / 1024ULL);

        AVURLAsset *av = [AVURLAsset URLAssetWithURL:fileURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @NO}];
        AVAssetTrack *vt = [av tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (vt) {
            CGRect tr = CGRectApplyAffineTransform(CGRectMake(0, 0, vt.naturalSize.width, vt.naturalSize.height), vt.preferredTransform);
            vw = (int32_t)llround(fabs(tr.size.width));
            vh = (int32_t)llround(fabs(tr.size.height));
            if (vt.formatDescriptions.count > 0) {
                CMFormatDescriptionRef desc = (__bridge CMFormatDescriptionRef)vt.formatDescriptions.firstObject;
                FourCharCode fcc = CMFormatDescriptionGetMediaSubType(desc);
                if (fcc == kCMVideoCodecType_H264) {
                    codec = SGTelemetryLockScreenCodecH264;
                } else if (fcc == kCMVideoCodecType_HEVC || fcc == 'hev1') {
                    codec = SGTelemetryLockScreenCodecHEVC;
                } else {
                    codec = SGTelemetryLockScreenCodecOther;
                }
            }
        }
    }
    if (kbOut) *kbOut = kb;
    if (codecOut) *codecOut = codec;
    if (wOut) *wOut = vw;
    if (hOut) *hOut = vh;
}
#pragma clang diagnostic pop

static NSString *compactPathForStatus(NSURL *url) {
    NSString *p = url.path;
    if (!p.length) return @"";
    NSRange r = [p rangeOfString:@"/tmp/" options:NSBackwardsSearch];
    if (r.location != NSNotFound) {
        return [p substringFromIndex:r.location + 1]; // "tmp/PrismLockScreenArt/..."
    }
    NSArray<NSString *> *parts = p.pathComponents;
    if (parts.count >= 2) {
        return [NSString stringWithFormat:@"%@/%@", parts[parts.count - 2], parts.lastObject];
    }
    return p.lastPathComponent ?: p;
}

// Renders a crisp aspect-matched preview image (3:4 for 3x4 Lock Screen, 1:1 for 1x1) so iOS
// receives an exact-aspect still matching the looping video asset instead of a mismatched square.
static UIImage *renderAspectPreviewImage(UIImage *src, CGSize requestedSize, BOOL want1x1) {
    CGFloat targetW = want1x1 ? 600.0 : 600.0;
    CGFloat targetH = want1x1 ? 600.0 : 800.0;
    if (requestedSize.width >= 120.0 && requestedSize.height >= 120.0) {
        if (want1x1) {
            CGFloat side = MIN(900.0, MAX(240.0, round(MAX(requestedSize.width, requestedSize.height))));
            targetW = side;
            targetH = side;
        } else {
            CGFloat w = MIN(750.0, MAX(240.0, round(requestedSize.width)));
            CGFloat h = round(w * (4.0 / 3.0));
            if (h > 1000.0) {
                h = 1000.0;
                w = 750.0;
            }
            targetW = w;
            targetH = h;
        }
    }

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = YES;
    fmt.scale = 1.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(targetW, targetH) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        [[UIColor colorWithRed:0.06 green:0.06 blue:0.08 alpha:1.0] setFill];
        [rc fillRect:CGRectMake(0, 0, targetW, targetH)];
        if (src && src.size.width > 1.0 && src.size.height > 1.0) {
            CGFloat scale = MAX(targetW / src.size.width, targetH / src.size.height);
            CGFloat dw = src.size.width * scale;
            CGFloat dh = src.size.height * scale;
            [src drawInRect:CGRectMake((targetW - dw) * 0.5, (targetH - dh) * 0.5, dw, dh)];
        }
    }];
}

static os_unfair_lock sg_lsLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary<NSString *, id> *sg_lastSpotifyNPInfo;
static NSString *sg_lastInjectedSignature;
static NSMutableDictionary<NSString *, NSNumber *> *sg_artworkVersionByKey;
static NSString *sg_retainedSig;
static NSString *sg_retainedTrackURI;
static SGCanvasAsset *sg_retainedAsset;
static id sg_retained1x1Artwork;
static id sg_retained3x4Artwork;
static BOOL sg_injectingLockScreen;

static NSUInteger artworkVersionForKey(NSString *cacheKey, BOOL bump) {
    if (!cacheKey.length) return 1;
    os_unfair_lock_lock(&sg_lsLock);
    if (!sg_artworkVersionByKey) sg_artworkVersionByKey = [NSMutableDictionary dictionary];
    NSUInteger ver = [sg_artworkVersionByKey[cacheKey] unsignedIntegerValue];
    if (ver == 0) ver = 1;
    if (bump) ver++;
    sg_artworkVersionByKey[cacheKey] = @(ver);
    os_unfair_lock_unlock(&sg_lsLock);
    return ver;
}

static id makeAnimatedArtwork(NSString *artworkID,
                              UIImage *previewImage,
                              SGCanvasAsset *asset,
                              BOOL want1x1) {
    if (!artworkID.length || !asset) return nil;
    Class cls = NSClassFromString(@"MPMediaItemAnimatedArtwork");
    if (!cls) return nil;
    SEL initSel = NSSelectorFromString(@"initWithArtworkID:previewImageRequestHandler:videoAssetFileURLRequestHandler:");
    if (![cls instancesRespondToSelector:initSel]) return nil;

    UIImage *capturedPreview = previewImage;
    SGCanvasAsset *capturedAsset = asset;
    NSString *capturedID = [artworkID copy];
    __block UIImage *cachedFormattedPreview = nil;
    __block CGSize cachedPreviewSize = CGSizeZero;

    SGPreviewImageHandler previewBlock = [^(CGSize size, SGPreviewImageCompletion completion) {
        SGTelemetryLockScreenNotePreviewCall();
        if (!completion) return;
        UIImage *src = capturedPreview ?: [SGCanvasManager shared].currentStaticCover;
        if (cachedFormattedPreview && CGSizeEqualToSize(cachedPreviewSize, size)) {
            completion(cachedFormattedPreview);
            return;
        }
        UIImage *formatted = renderAspectPreviewImage(src, size, want1x1);
        if (src) {
            cachedFormattedPreview = formatted;
            cachedPreviewSize = size;
        }
        completion(formatted ?: src);
    } copy];

    SGVideoURLHandler videoBlock = [^(__unused CGSize size, SGVideoURLCompletion completion) {
        if (!completion) return;
        SGTelemetryLockScreenNoteVideoCallEx(SGTelemetryLockScreenWaiting, 0, SGTelemetryLockScreenCodecUnknown, 0, 0, nil);
        SGLog(@"lockscreen-art: iOS requested %@ (id=%@)", want1x1 ? @"1x1" : @"3x4", capturedID);

        [[SGCanvasCache shared] waitForLocalFullMP4ForAsset:capturedAsset
                                                    want1x1:want1x1
                                                  artworkID:capturedID
                                                 timeoutSec:16.0
                                                 completion:^(NSURL *fileURL, NSString *errorReason) {
            NSURL *resolved = fileURL.URLByResolvingSymlinksInPath ?: fileURL;
            BOOL ok = resolved.isFileURL && [NSFileManager.defaultManager fileExistsAtPath:resolved.path];
            if (ok) {
                uint32_t kb = 0;
                int32_t codec = SGTelemetryLockScreenCodecUnknown;
                int32_t vw = 0, vh = 0;
                inspectLockScreenMP4(resolved, &kb, &codec, &vw, &vh);
                SGTelemetryLockScreenNoteVideoCallEx(SGTelemetryLockScreenOK, kb, codec, vw, vh, compactPathForStatus(resolved));
                SGLog(@"lockscreen-art: returned %@ (%u KB, %dx%d, codec=%d) -> %@",
                      want1x1 ? @"1x1" : @"3x4", (unsigned)kb, (int)vw, (int)vh, (int)codec, resolved.path);
                completion(resolved);
            } else {
                SGTelemetryLockScreenNoteVideoCallEx(errorReason.length ? SGTelemetryLockScreenError : SGTelemetryLockScreenNil,
                                                     0, SGTelemetryLockScreenCodecUnknown, 0, 0, errorReason ?: @"nil");
                SGLog(@"lockscreen-art: unavailable for %@ (id=%@, reason=%@)",
                      want1x1 ? @"1x1" : @"3x4", capturedID, errorReason ?: @"nil");
                completion(nil);
            }
        }];
    } copy];

    id allocObj = [cls alloc];
    return ((id (*)(id, SEL, NSString *, SGPreviewImageHandler, SGVideoURLHandler))objc_msgSend)(
        allocObj, initSel, artworkID, previewBlock, videoBlock
    );
}

static NSDictionary<NSString *, id> *augmentNowPlayingInfo(MPNowPlayingInfoCenter *center,
                                                           NSDictionary<NSString *, id> *info,
                                                           NSString * __autoreleasing *sigOut) {
    if (sigOut) *sigOut = nil;
    BOOL hasAPI = (NSClassFromString(@"MPMediaItemAnimatedArtwork") != nil);
    NSString *k1x1 = hasAPI ? key1x1AnimatedArtwork() : nil;
    NSString *k3x4 = hasAPI ? key3x4AnimatedArtwork() : nil;

    NSSet<NSString *> *supported = hasAPI ? supportedAnimatedKeys(center) : nil;
    BOOL allow1x1 = hasAPI && k1x1.length && (!supported || [supported containsObject:k1x1]);
    BOOL allow3x4 = hasAPI && k3x4.length && (!supported || [supported containsObject:k3x4]);
    SGTelemetryLockScreenSetSupported(hasAPI, allow1x1, allow3x4);

    if (!info.count || !SGCanvasLockScreenEnabled() || (!allow1x1 && !allow3x4)) {
        SGTelemetryLockScreenSetInjected(NO, NO);
        return info;
    }

    SGCanvasManager *mgr = [SGCanvasManager shared];
    SGCanvasAsset *asset = mgr.currentAsset;
    NSString *liveTrackURI = SGURIString(SGPlayerState().track.URI);
    if (!asset || (!asset.tallURL && !asset.squareURL)) {
        // Keep reusing the retained asset & MPMediaItemAnimatedArtwork for the SAME active track
        // across pause/throttle/transient ticks so Spotify metadata updates never wipe inj=Y -> N.
        os_unfair_lock_lock(&sg_lsLock);
        BOOL sameActiveTrack = sg_retainedAsset != nil
            && sg_retainedTrackURI.length > 0
            && (!liveTrackURI.length || [sg_retainedTrackURI isEqualToString:liveTrackURI]);
        if (sameActiveTrack) {
            asset = sg_retainedAsset;
        }
        os_unfair_lock_unlock(&sg_lsLock);
    }
    if (!asset || (!asset.tallURL && !asset.squareURL)) {
        SGTelemetryLockScreenSetInjected(NO, NO);
        return info;
    }

    SGCanvasCache *cache = [SGCanvasCache shared];
    NSString *cacheKey = [cache cacheKeyForAsset:asset];
    if (!cacheKey.length) {
        SGTelemetryLockScreenSetInjected(NO, NO);
        return info;
    }

    // Ensure full-res caching is started immediately so it is ready before or during the Lock Screen request.
    [cache cacheFullAndProxyForAsset:asset forcePin:NO completion:nil];

    NSUInteger ver = artworkVersionForKey(cacheKey, NO);
    NSString *sig = [NSString stringWithFormat:@"%@#v%lu|%d|%d", cacheKey, (unsigned long)ver, allow1x1 ? 1 : 0, allow3x4 ? 1 : 0];

    // Retain and reuse the exact same MPMediaItemAnimatedArtwork instances across all elapsed-time updates
    // for the active track so MediaPlayer / mediaremoted never deallocates them mid-load!
    id anim1x1 = nil;
    id anim3x4 = nil;
    os_unfair_lock_lock(&sg_lsLock);
    if ([sg_retainedSig isEqualToString:sig]) {
        anim1x1 = sg_retained1x1Artwork;
        anim3x4 = sg_retained3x4Artwork;
    }
    os_unfair_lock_unlock(&sg_lsLock);

    if (!anim1x1 && !anim3x4) {
        UIImage *preview = mgr.currentStaticCover;
        if (!preview) {
            MPMediaItemArtwork *mpArt = info[MPMediaItemPropertyArtwork];
            if ([mpArt isKindOfClass:MPMediaItemArtwork.class]) {
                preview = [mpArt imageWithSize:CGSizeMake(600, 600)];
            }
        }
        if (allow1x1) {
            NSString *artID = [NSString stringWithFormat:@"prism.1x1.%@#v%lu", cacheKey, (unsigned long)ver];
            anim1x1 = makeAnimatedArtwork(artID, preview, asset, YES);
        }
        if (allow3x4) {
            NSString *artID = [NSString stringWithFormat:@"prism.3x4.%@#v%lu", cacheKey, (unsigned long)ver];
            anim3x4 = makeAnimatedArtwork(artID, preview, asset, NO);
        }
        os_unfair_lock_lock(&sg_lsLock);
        sg_retainedSig = [sig copy];
        sg_retainedTrackURI = [asset.trackURI.length ? asset.trackURI : liveTrackURI copy];
        sg_retainedAsset = asset;
        sg_retained1x1Artwork = anim1x1;
        sg_retained3x4Artwork = anim3x4;
        os_unfair_lock_unlock(&sg_lsLock);
    }

    BOOL inj1x1 = (anim1x1 != nil);
    BOOL inj3x4 = (anim3x4 != nil);
    SGTelemetryLockScreenSetInjected(inj1x1, inj3x4);
    if (!inj1x1 && !inj3x4) return info;

    NSMutableDictionary *mut = [info mutableCopy];
    if (inj1x1) mut[k1x1] = anim1x1;
    if (inj3x4) mut[k3x4] = anim3x4;

    // Always supply a stable MPNowPlayingInfoPropertyExternalContentIdentifier per track URI so iOS
    // recognizes repeated elapsed-time updates as the same item instead of resetting Lock Screen artwork.
    if (![mut[MPNowPlayingInfoPropertyExternalContentIdentifier] length]) {
        NSString *extID = asset.trackURI.length ? asset.trackURI : SGURIString(SGPlayerState().track.URI);
        if (extID.length) {
            mut[MPNowPlayingInfoPropertyExternalContentIdentifier] = extID;
        }
    }

    if (sigOut) *sigOut = sig;
    return [mut copy];
}

static void clearRetainedArtworks(void) {
    os_unfair_lock_lock(&sg_lsLock);
    sg_retainedSig = nil;
    sg_retainedTrackURI = nil;
    sg_retainedAsset = nil;
    sg_retained1x1Artwork = nil;
    sg_retained3x4Artwork = nil;
    sg_lastInjectedSignature = nil;
    os_unfair_lock_unlock(&sg_lsLock);
}

static void repushLockScreenAnimatedArtworkIfNeeded(BOOL force) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ repushLockScreenAnimatedArtworkIfNeeded(force); });
        return;
    }
    if (!NSClassFromString(@"MPMediaItemAnimatedArtwork")) {
        SGTelemetryLockScreenSetSupported(NO, NO, NO);
        SGTelemetryLockScreenSetInjected(NO, NO);
        return;
    }
    MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
    if (!center) return;

    NSDictionary<NSString *, id> *base = center.nowPlayingInfo;
    if (!base.count) {
        os_unfair_lock_lock(&sg_lsLock);
        base = sg_lastSpotifyNPInfo;
        os_unfair_lock_unlock(&sg_lsLock);
    }
    if (!base.count) return;

    NSString *k1x1 = key1x1AnimatedArtwork();
    NSString *k3x4 = key3x4AnimatedArtwork();
    if (!SGCanvasLockScreenEnabled()) {
        SGTelemetryLockScreenSetInjected(NO, NO);
        clearRetainedArtworks();
        if ((k1x1.length && base[k1x1]) || (k3x4.length && base[k3x4])) {
            NSMutableDictionary *stripped = [base mutableCopy];
            if (k1x1.length) [stripped removeObjectForKey:k1x1];
            if (k3x4.length) [stripped removeObjectForKey:k3x4];
            sg_injectingLockScreen = YES;
            center.nowPlayingInfo = [stripped copy];
            sg_injectingLockScreen = NO;
        }
        return;
    }

    NSString *sig = nil;
    NSDictionary<NSString *, id> *augmented = augmentNowPlayingInfo(center, base, &sig);
    if (!sig.length) return;

    BOOL alreadyAttached = (k3x4.length && base[k3x4] != nil) || (k1x1.length && base[k1x1] != nil);
    os_unfair_lock_lock(&sg_lsLock);
    BOOL same = !force && alreadyAttached && sg_lastInjectedSignature && [sg_lastInjectedSignature isEqualToString:sig];
    if (!same) sg_lastInjectedSignature = [sig copy];
    os_unfair_lock_unlock(&sg_lsLock);
    if (same) return;

    sg_injectingLockScreen = YES;
    center.nowPlayingInfo = augmented;
    sg_injectingLockScreen = NO;
}

%hook MPNowPlayingInfoCenter
- (void)setNowPlayingInfo:(NSDictionary<NSString *, id> *)nowPlayingInfo {
    if (sg_injectingLockScreen || !nowPlayingInfo.count) {
        %orig;
        return;
    }
    os_unfair_lock_lock(&sg_lsLock);
    sg_lastSpotifyNPInfo = [nowPlayingInfo copy];
    os_unfair_lock_unlock(&sg_lsLock);

    NSString *sig = nil;
    NSDictionary<NSString *, id> *augmented = augmentNowPlayingInfo(self, nowPlayingInfo, &sig);
    if (sig.length) {
        os_unfair_lock_lock(&sg_lsLock);
        sg_lastInjectedSignature = [sig copy];
        os_unfair_lock_unlock(&sg_lsLock);
    }
    %orig(augmented);
}
%end

%ctor {
    BOOL hasAPI = (NSClassFromString(@"MPMediaItemAnimatedArtwork") != nil);
    if (!hasAPI) {
        SGTelemetryLockScreenSetSupported(NO, NO, NO);
        return;
    }
    %init;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *k1x1 = key1x1AnimatedArtwork();
        NSString *k3x4 = key3x4AnimatedArtwork();
        NSSet<NSString *> *sup = supportedAnimatedKeys(MPNowPlayingInfoCenter.defaultCenter);
        SGTelemetryLockScreenSetSupported(YES,
                                          k1x1.length && (!sup || [sup containsObject:k1x1]),
                                          k3x4.length && (!sup || [sup containsObject:k3x4]));
    });
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:SGCanvasCacheDidUpdateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        NSString *tier = note.userInfo[@"tier"];
        if (![tier isEqualToString:@"full"] && ![tier isEqualToString:@"pin"]) return;
        NSString *updatedKey = note.userInfo[@"cacheKey"];
        SGCanvasAsset *cur = [SGCanvasManager shared].currentAsset;
        NSString *curKey = cur ? [[SGCanvasCache shared] cacheKeyForAsset:cur] : nil;
        if (curKey.length && (!updatedKey.length || [updatedKey isEqualToString:curKey])) {
            // Bump artworkID version (#v2, #v3...) and re-push so iOS immediately re-requests the newly cached .mp4!
            artworkVersionForKey(curKey, YES);
            repushLockScreenAnimatedArtworkIfNeeded(YES);
        }
    }];
    [nc addObserverForName:SGCanvasDidUpdateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        repushLockScreenAnimatedArtworkIfNeeded(NO);
    }];
    [nc addObserverForName:SGCanvasSettingsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        clearRetainedArtworks();
        repushLockScreenAnimatedArtworkIfNeeded(YES);
    }];
}

// Native iOS 26+ Lock Screen Animated Artwork (MPMediaItemAnimatedArtwork):
//   - Hooks MPNowPlayingInfoCenter -setNowPlayingInfo: cleanly alongside MusicHaptics ISRC injection.
//   - Dynamically resolves MPNowPlayingInfoProperty1x1AnimatedArtwork / MPNowPlayingInfoProperty3x4AnimatedArtwork
//     via dlsym(RTLD_DEFAULT, ...) and inspects supportedAnimatedArtworkKeys at runtime.
//   - Injects MPMediaItemAnimatedArtwork immediately for the active Canvas asset (even while the local .mp4 is
//     still downloading) using the exact Obj-C initializer signature:
//       initWithArtworkID:previewImageRequestHandler:videoAssetFileURLRequestHandler:
//   - Awaits in-flight local .mp4 download (up to 12s) inside videoAssetFileURLRequestHandler, returns a
//     symlink-resolved faststart file:// .mp4 URL, supplies both 1x1 and 3x4 keys, and bumps artworkID (#vN)
//     when a freshly cached .mp4 completes so iOS immediately re-requests it.
//   - Publishes live LockScreen Art telemetry into SGTelemetry for Resource Monitor & Canvas Settings.
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <os/lock.h>
#import "Core/SGCore.h"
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

static os_unfair_lock sg_lsLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary<NSString *, id> *sg_lastSpotifyNPInfo;
static NSString *sg_lastInjectedSignature;
static NSMutableDictionary<NSString *, NSNumber *> *sg_artworkVersionByKey;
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

    SGPreviewImageHandler previewBlock = ^(__unused CGSize size, SGPreviewImageCompletion completion) {
        if (!completion) return;
        UIImage *img = capturedPreview ?: [SGCanvasManager shared].currentStaticCover;
        completion(img);
    };

    SGVideoURLHandler videoBlock = ^(__unused CGSize size, SGVideoURLCompletion completion) {
        if (!completion) return;
        SGTelemetryLockScreenNoteHandler(SGTelemetryLockScreenWaiting);
        SGLog(@"lockscreen-art: iOS requested %@ (id=%@)", want1x1 ? @"1x1" : @"3x4", capturedID);

        [[SGCanvasCache shared] waitForLocalFullMP4ForAsset:capturedAsset
                                                    want1x1:want1x1
                                                 timeoutSec:12.0
                                                 completion:^(NSURL *fileURL, NSString *errorReason) {
            NSURL *resolved = fileURL.URLByResolvingSymlinksInPath ?: fileURL;
            BOOL ok = resolved.isFileURL && [NSFileManager.defaultManager fileExistsAtPath:resolved.path];
            if (ok) {
                SGTelemetryLockScreenNoteHandler(SGTelemetryLockScreenOK);
                SGLog(@"lockscreen-art: returned %@ -> %@", want1x1 ? @"1x1" : @"3x4", resolved.path);
                completion(resolved);
            } else {
                SGTelemetryLockScreenNoteHandler(errorReason.length ? SGTelemetryLockScreenError : SGTelemetryLockScreenNil);
                SGLog(@"lockscreen-art: unavailable for %@ (id=%@, reason=%@)",
                      want1x1 ? @"1x1" : @"3x4", capturedID, errorReason ?: @"nil");
                completion(nil);
            }
        }];
    };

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

    UIImage *preview = mgr.currentStaticCover;
    if (!preview) {
        MPMediaItemArtwork *mpArt = info[MPMediaItemPropertyArtwork];
        if ([mpArt isKindOfClass:MPMediaItemArtwork.class]) {
            preview = [mpArt imageWithSize:CGSizeMake(600, 600)];
        }
    }

    NSUInteger ver = artworkVersionForKey(cacheKey, NO);
    NSMutableDictionary *mut = [info mutableCopy];
    BOOL inj1x1 = NO;
    BOOL inj3x4 = NO;

    // Supply BOTH 1x1 (Apple Music 1:1 or center-cropped 540x540 MP4) and 3x4 (3:4 Apple Music or Spotify Canvas)
    // alongside standard MPMediaItemPropertyArtwork.
    if (allow1x1) {
        NSString *artID = [NSString stringWithFormat:@"prism.1x1.%@#v%lu", cacheKey, (unsigned long)ver];
        id anim = makeAnimatedArtwork(artID, preview, asset, YES);
        if (anim) {
            mut[k1x1] = anim;
            inj1x1 = YES;
        }
    }
    if (allow3x4 && (asset.tallURL != nil || asset.squareURL != nil)) {
        NSString *artID = [NSString stringWithFormat:@"prism.3x4.%@#v%lu", cacheKey, (unsigned long)ver];
        id anim = makeAnimatedArtwork(artID, preview, asset, NO);
        if (anim) {
            mut[k3x4] = anim;
            inj3x4 = YES;
        }
    }

    SGTelemetryLockScreenSetInjected(inj1x1, inj3x4);
    if (!inj1x1 && !inj3x4) return info;

    if (sigOut) {
        *sigOut = [NSString stringWithFormat:@"%@|v%lu|%d|%d", cacheKey, (unsigned long)ver, inj1x1 ? 1 : 0, inj3x4 ? 1 : 0];
    }
    return [mut copy];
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
        if ((k1x1.length && base[k1x1]) || (k3x4.length && base[k3x4])) {
            NSMutableDictionary *stripped = [base mutableCopy];
            if (k1x1.length) [stripped removeObjectForKey:k1x1];
            if (k3x4.length) [stripped removeObjectForKey:k3x4];
            os_unfair_lock_lock(&sg_lsLock);
            sg_lastInjectedSignature = nil;
            os_unfair_lock_unlock(&sg_lsLock);
            sg_injectingLockScreen = YES;
            center.nowPlayingInfo = [stripped copy];
            sg_injectingLockScreen = NO;
        }
        return;
    }

    NSString *sig = nil;
    NSDictionary<NSString *, id> *augmented = augmentNowPlayingInfo(center, base, &sig);
    if (!sig.length) return;

    os_unfair_lock_lock(&sg_lsLock);
    BOOL same = !force && sg_lastInjectedSignature && [sg_lastInjectedSignature isEqualToString:sig];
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
            // Bump artworkID version (#v2, #v3...) so iOS immediately re-requests the newly cached local .mp4!
            artworkVersionForKey(curKey, YES);
            repushLockScreenAnimatedArtworkIfNeeded(YES);
        }
    }];
    [nc addObserverForName:SGCanvasDidUpdateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        repushLockScreenAnimatedArtworkIfNeeded(NO);
    }];
    [nc addObserverForName:SGCanvasSettingsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        repushLockScreenAnimatedArtworkIfNeeded(YES);
    }];
}

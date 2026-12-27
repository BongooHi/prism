// Native iOS 26+ Lock Screen Animated Artwork (MPMediaItemAnimatedArtwork):
//   - Hooks MPNowPlayingInfoCenter -setNowPlayingInfo: cleanly alongside MusicHaptics ISRC injection.
//   - Dynamically resolves MPMediaItemAnimatedArtwork and MPNowPlayingInfoProperty1x1AnimatedArtwork /
//     MPNowPlayingInfoProperty3x4AnimatedArtwork so it compiles cleanly on all SDKs and runs natively on iOS 26+.
//   - Supplies static cover synchronously in previewImageRequestHandler and the LOCAL cached full-res
//     file:// .mp4 URL in videoAssetFileURLRequestHandler (well within Apple's 30s timeout).
//   - Re-pushes nowPlayingInfo immediately when a full-res .mp4 finishes caching for the playing track.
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
    if (ptr && *ptr) return *ptr;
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

static id makeAnimatedArtwork(NSString *artworkID, UIImage *previewImage, NSURL *localMP4URL) {
    if (!artworkID.length || !localMP4URL.isFileURL) return nil;
    Class cls = NSClassFromString(@"MPMediaItemAnimatedArtwork");
    if (!cls) return nil;
    SEL initSel = NSSelectorFromString(@"initWithArtworkID:previewImageRequestHandler:videoAssetFileURLRequestHandler:");
    if (![cls instancesRespondToSelector:initSel]) return nil;

    UIImage *capturedPreview = previewImage;
    NSURL *capturedURL = localMP4URL;

    SGPreviewImageHandler previewBlock = ^(__unused CGSize size, SGPreviewImageCompletion completion) {
        if (!completion) return;
        UIImage *img = capturedPreview ?: [SGCanvasManager shared].currentStaticCover;
        completion(img);
    };
    SGVideoURLHandler videoBlock = ^(__unused CGSize size, SGVideoURLCompletion completion) {
        if (!completion) return;
        BOOL exists = capturedURL.isFileURL && [NSFileManager.defaultManager fileExistsAtPath:capturedURL.path];
        completion(exists ? capturedURL : nil);
    };

    id allocObj = [cls alloc];
    return ((id (*)(id, SEL, NSString *, SGPreviewImageHandler, SGVideoURLHandler))objc_msgSend)(
        allocObj, initSel, artworkID, previewBlock, videoBlock
    );
}

static os_unfair_lock sg_lsLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary<NSString *, id> *sg_lastSpotifyNPInfo;
static NSString *sg_lastInjectedSignature;
static BOOL sg_injectingLockScreen;

static NSDictionary<NSString *, id> *augmentNowPlayingInfo(MPNowPlayingInfoCenter *center,
                                                           NSDictionary<NSString *, id> *info,
                                                           NSString * __autoreleasing *sigOut) {
    if (sigOut) *sigOut = nil;
    if (!info.count || !SGCanvasLockScreenEnabled()) return info;
    if (!NSClassFromString(@"MPMediaItemAnimatedArtwork")) return info;

    NSString *k1x1 = key1x1AnimatedArtwork();
    NSString *k3x4 = key3x4AnimatedArtwork();
    if (!k1x1.length && !k3x4.length) return info;

    NSSet<NSString *> *supported = supportedAnimatedKeys(center);
    BOOL allow1x1 = k1x1.length && (!supported || [supported containsObject:k1x1]);
    BOOL allow3x4 = k3x4.length && (!supported || [supported containsObject:k3x4]);
    if (!allow1x1 && !allow3x4) return info;

    SGCanvasManager *mgr = [SGCanvasManager shared];
    SGCanvasAsset *asset = mgr.currentAsset;
    if (!asset) return info;

    SGCanvasCache *cache = [SGCanvasCache shared];
    NSString *cacheKey = [cache cacheKeyForAsset:asset];
    if (!cacheKey.length) return info;

    NSURL *sqURL = allow1x1 ? [cache localFullSquareURLForAsset:asset] : nil;
    NSURL *tallURL = allow3x4 ? [cache localFullTallURLForAsset:asset] : nil;
    // If only tall exists (e.g. Spotify Canvas), also offer it for 3x4; if only square exists, offer for 1x1.
    if (!sqURL && !tallURL) return info;

    UIImage *preview = mgr.currentStaticCover;
    if (!preview) {
        MPMediaItemArtwork *mpArt = info[MPMediaItemPropertyArtwork];
        if ([mpArt isKindOfClass:MPMediaItemArtwork.class]) {
            preview = [mpArt imageWithSize:CGSizeMake(600, 600)];
        }
    }

    NSMutableDictionary *mut = [info mutableCopy];
    BOOL changed = NO;
    if (sqURL && allow1x1) {
        NSString *artID = [NSString stringWithFormat:@"prism.1x1.%@", cacheKey];
        id anim = makeAnimatedArtwork(artID, preview, sqURL);
        if (anim) {
            mut[k1x1] = anim;
            changed = YES;
        }
    }
    if (tallURL && allow3x4) {
        NSString *artID = [NSString stringWithFormat:@"prism.3x4.%@", cacheKey];
        id anim = makeAnimatedArtwork(artID, preview, tallURL);
        if (anim) {
            mut[k3x4] = anim;
            changed = YES;
        }
    }
    if (!changed) return info;
    if (sigOut) {
        *sigOut = [NSString stringWithFormat:@"%@|%d|%d", cacheKey, sqURL != nil ? 1 : 0, tallURL != nil ? 1 : 0];
    }
    return [mut copy];
}

static void repushLockScreenAnimatedArtworkIfNeeded(BOOL force) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ repushLockScreenAnimatedArtworkIfNeeded(force); });
        return;
    }
    if (!NSClassFromString(@"MPMediaItemAnimatedArtwork")) return;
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
    if (!NSClassFromString(@"MPMediaItemAnimatedArtwork")) return;
    %init;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:SGCanvasCacheDidUpdateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        NSString *tier = note.userInfo[@"tier"];
        if ([tier isEqualToString:@"full"] || [tier isEqualToString:@"pin"]) {
            repushLockScreenAnimatedArtworkIfNeeded(NO);
        }
    }];
    [nc addObserverForName:SGCanvasDidUpdateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        repushLockScreenAnimatedArtworkIfNeeded(NO);
    }];
    [nc addObserverForName:SGCanvasSettingsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        repushLockScreenAnimatedArtworkIfNeeded(YES);
    }];
}

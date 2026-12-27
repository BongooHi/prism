#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Canvas.h"
#import "SGCanvasCache.h"
#import "SGCanvasFetcher.h"
#import "SGCanvasCoverMatcher.h"
#import "SGCanvasQueueProxy.h"

static const NSUInteger kMaxActiveProxyPlayers = 4;

@interface SGQueueProxySlot : NSObject
@property (nonatomic, copy) NSString *cellID;
@property (nonatomic, copy) NSString *trackURI;
@property (nonatomic, strong) SPTPlayerTrack *track;
@property (nonatomic, strong) UIImage *staticCover;
@property (nonatomic, strong) SGCanvasAsset *asset;
@property (nonatomic, weak) AVPlayerLayer *layer;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) NSURL *loadedProxyURL;
@property (nonatomic) BOOL playing;
@end

@implementation SGQueueProxySlot
@end

@implementation SGCanvasQueueProxyManager {
    NSMutableDictionary<NSString *, SGQueueProxySlot *> *_slots;
    NSMutableDictionary<NSString *, SGCanvasAsset *> *_assetByURI;
    NSMutableSet<NSString *> *_prefetchingURIs;
    BOOL _queueVisible;
    BOOL _scrolling;
}

+ (instancetype)shared {
    static SGCanvasQueueProxyManager *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SGCanvasQueueProxyManager new]; });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _slots = [NSMutableDictionary dictionary];
    _assetByURI = [NSMutableDictionary dictionary];
    _prefetchingURIs = [NSMutableSet set];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(onItemEnded:) name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [nc addObserver:self selector:@selector(onCacheUpdated:) name:SGCanvasCacheDidUpdateNotification object:nil];
    [nc addObserver:self selector:@selector(onSettingsChanged) name:SGCanvasSettingsDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onPowerOrLifecycleChanged) name:SGPowerThrottleDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onAppBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(onAppBackground) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(onPowerOrLifecycleChanged) name:UIApplicationDidBecomeActiveNotification object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self pauseAndReleaseAll];
}

- (BOOL)canAnimateNow {
    return _queueVisible
        && !_scrolling
        && SGCanvasQueueUpcomingEnabled()
        && !SGAppIsBackgrounded()
        && !SGPowerIsThrottled()
        && !UIAccessibilityIsReduceMotionEnabled()
        && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

- (void)setQueueVisible:(BOOL)visible {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setQueueVisible:visible]; });
        return;
    }
    if (_queueVisible == visible) return;
    _queueVisible = visible;
    if (!visible) {
        [self pauseAndReleaseAll];
    } else {
        [self reconcileAllSlots];
    }
}

- (void)setQueueScrolling:(BOOL)scrolling {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setQueueScrolling:scrolling]; });
        return;
    }
    if (_scrolling == scrolling) return;
    _scrolling = scrolling;
    if (scrolling) {
        for (SGQueueProxySlot *slot in _slots.allValues) {
            if (slot.player && slot.playing) {
                [slot.player pause];
                slot.playing = NO;
            }
        }
    } else {
        [self reconcileAllSlots];
    }
}

- (void)pauseAndReleaseAll {
    for (SGQueueProxySlot *slot in _slots.allValues) {
        [self stopSlotPlayer:slot];
    }
    [_slots removeAllObjects];
}

- (void)stopSlotPlayer:(SGQueueProxySlot *)slot {
    if (!slot) return;
    if (slot.layer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        slot.layer.opacity = 0.0f;
        slot.layer.player = nil;
        [CATransaction commit];
    }
    if (slot.player) {
        [slot.player pause];
        [slot.player replaceCurrentItemWithPlayerItem:nil];
        slot.player = nil;
    }
    slot.loadedProxyURL = nil;
    slot.playing = NO;
}

- (void)unbindCellID:(NSString *)cellID {
    if (!cellID.length) return;
    SGQueueProxySlot *slot = _slots[cellID];
    if (!slot) return;
    [self stopSlotPlayer:slot];
    [_slots removeObjectForKey:cellID];
}

- (void)bindTrack:(SPTPlayerTrack *)track
      staticCover:(UIImage *)cover
          toLayer:(AVPlayerLayer *)layer
        forCellID:(NSString *)cellID {
    if (!cellID.length) return;
    if (!track || !layer || !SGCanvasQueueUpcomingEnabled()) {
        [self unbindCellID:cellID];
        return;
    }
    NSString *uri = SGURIString(track.URI);
    if (!uri.length) {
        [self unbindCellID:cellID];
        return;
    }

    SGQueueProxySlot *slot = _slots[cellID];
    if (slot && ![slot.trackURI isEqualToString:uri]) {
        [self stopSlotPlayer:slot];
        slot = nil;
    }
    if (!slot) {
        slot = [SGQueueProxySlot new];
        slot.cellID = cellID;
        slot.trackURI = uri;
        _slots[cellID] = slot;
    }
    slot.track = track;
    slot.layer = layer;
    if (cover) slot.staticCover = cover;

    SGCanvasAsset *known = _assetByURI[uri];
    if (known) {
        slot.asset = known;
        [self evaluateAndPrepareSlot:slot];
        return;
    }

    [self prefetchTrackIfNeeded:track uri:uri];
}

- (void)updateStaticCover:(UIImage *)cover forCellID:(NSString *)cellID {
    if (!cover || !cellID.length) return;
    SGQueueProxySlot *slot = _slots[cellID];
    if (!slot) return;
    slot.staticCover = cover;
    if (slot.asset) [self evaluateAndPrepareSlot:slot];
}

- (void)prefetchTrackIfNeeded:(SPTPlayerTrack *)track uri:(NSString *)uri {
    if (!track || !uri.length || ![self canAnimateNow]) return;
    if (_prefetchingURIs.count >= 2 || [_prefetchingURIs containsObject:uri]) return;
    NSArray<NSString *> *order = SGCanvasEnabledSourceOrder();
    if (!order.count) return;

    [_prefetchingURIs addObject:uri];
    __weak typeof(self) weakSelf = self;
    [[SGCanvasFetcher shared] prefetchForTrack:track sourceOrder:order completion:^(SGCanvasAsset *asset) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s->_prefetchingURIs removeObject:uri];
        if (!asset) return;
        if (s->_assetByURI.count > 96) [s->_assetByURI removeAllObjects];
        s->_assetByURI[uri] = asset;
        for (SGQueueProxySlot *slot in s->_slots.allValues) {
            if ([slot.trackURI isEqualToString:uri]) {
                slot.asset = asset;
                [s evaluateAndPrepareSlot:slot];
            }
        }
    }];
}

- (BOOL)assetEligibleForQueueSlot:(SGCanvasAsset *)asset {
    if (!asset) return NO;
    if (SGCanvasCurrentThumbnailMode() == SGCanvasThumbnailAlways) return YES;
    if (asset.sourceKind == SGCanvasSourceAppleMusic) return YES;
    return asset.coverMatchEvaluated && asset.coverMatched;
}

- (void)evaluateAndPrepareSlot:(SGQueueProxySlot *)slot {
    if (!slot || !slot.asset) return;
    SGCanvasAsset *asset = slot.asset;

    // Strict mode: verify Spotify Canvas against the Queue row's static cover before generating/playing proxy.
    if (SGCanvasCurrentThumbnailMode() == SGCanvasThumbnailStrict &&
        asset.sourceKind == SGCanvasSourceSpotify &&
        !asset.coverMatchEvaluated) {
        if (!slot.staticCover) return;
        __weak typeof(self) weakSelf = self;
        NSString *cid = [slot.cellID copy];
        [[SGCanvasCoverMatcher shared] evaluateAsset:asset staticCover:slot.staticCover completion:^(__unused BOOL matched, __unused NSInteger pct) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            SGQueueProxySlot *live = s->_slots[cid];
            if (live) [s evaluateAndPrepareSlot:live];
        }];
        return;
    }

    if (![self assetEligibleForQueueSlot:asset]) {
        [self stopSlotPlayer:slot];
        return;
    }

    // Strictly use ONLY the tiny 144x144 local proxy .mp4; generate off-main if not cached yet.
    NSURL *proxyURL = [[SGCanvasCache shared] localProxy144URLForAsset:asset];
    if (!proxyURL) {
        if (![self canAnimateNow]) return;
        [[SGCanvasCache shared] cacheProxy144OnlyForAsset:asset completion:nil];
        return;
    }
    [self reconcileAllSlots];
}

- (void)reconcileAllSlots {
    BOOL ok = [self canAnimateNow];
    if (!ok) {
        for (SGQueueProxySlot *slot in _slots.allValues) {
            if (slot.player && slot.playing) {
                [slot.player pause];
                slot.playing = NO;
            }
            if (!_queueVisible) [self stopSlotPlayer:slot];
        }
        return;
    }

    // Cap simultaneously active proxy players at kMaxActiveProxyPlayers (4) to stay feather-light.
    NSUInteger activeCount = 0;
    SGCanvasCache *cache = [SGCanvasCache shared];
    for (SGQueueProxySlot *slot in _slots.allValues) {
        AVPlayerLayer *layer = slot.layer;
        SGCanvasAsset *asset = slot.asset;
        NSURL *proxyURL = (asset && [self assetEligibleForQueueSlot:asset]) ? [cache localProxy144URLForAsset:asset] : nil;

        if (!layer || !proxyURL || activeCount >= kMaxActiveProxyPlayers) {
            [self stopSlotPlayer:slot];
            continue;
        }

        activeCount++;
        if (!slot.player || ![slot.loadedProxyURL isEqual:proxyURL]) {
            [self stopSlotPlayer:slot];
            AVPlayerItem *item = [AVPlayerItem playerItemWithURL:proxyURL];
            item.preferredForwardBufferDuration = 1.0;
            AVPlayer *p = [AVPlayer playerWithPlayerItem:item];
            p.muted = YES;
            p.volume = 0.0f;
            p.allowsExternalPlayback = NO;
            p.preventsDisplaySleepDuringVideoPlayback = NO;
            p.actionAtItemEnd = AVPlayerActionAtItemEndNone;
            slot.player = p;
            slot.loadedProxyURL = proxyURL;
        }

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (layer.player != slot.player) layer.player = slot.player;
        layer.opacity = 1.0f;
        [CATransaction commit];

        if (!slot.playing || slot.player.rate == 0.0f) {
            [slot.player play];
            slot.playing = YES;
        }
    }
}

- (void)onItemEnded:(NSNotification *)note {
    AVPlayerItem *finished = note.object;
    if (!finished) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self canAnimateNow]) return;
        for (SGQueueProxySlot *slot in self->_slots.allValues) {
            if (slot.player && slot.player.currentItem == finished && slot.playing) {
                [slot.player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL ok) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (slot.playing && slot.player && slot.player.rate == 0.0f) {
                            [slot.player play];
                        }
                    });
                }];
                break;
            }
        }
    });
}

- (void)onCacheUpdated:(NSNotification *)note {
    NSString *tier = note.userInfo[@"tier"];
    if (![tier isEqualToString:@"proxy"] && ![tier isEqualToString:@"clear"]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self reconcileAllSlots];
    });
}

- (void)onSettingsChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!SGCanvasQueueUpcomingEnabled()) [self pauseAndReleaseAll];
        else [self reconcileAllSlots];
    });
}

- (void)onAppBackground {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (SGQueueProxySlot *slot in self->_slots.allValues) {
            if (slot.player && slot.playing) {
                [slot.player pause];
                slot.playing = NO;
            }
        }
    });
}

- (void)onPowerOrLifecycleChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self reconcileAllSlots];
    });
}

@end

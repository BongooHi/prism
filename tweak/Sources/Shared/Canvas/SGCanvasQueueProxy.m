// Lightweight 144x144 square proxy playback manager for unplayed upcoming Queue rows.
// Guarantees:
//   - Strictly plays ONLY tiny 144x144 (~100 KB) square proxy .mp4s (never 1080p streams).
//   - Capped at kMaxActiveProxyPlayers (4) simultaneously playing top-down visible cells.
//   - Drains a pending FIFO prefetch queue (max 2 concurrent fetches) so visible rows are NEVER
//     dropped when Queue opens or scrolls; binds immediately on SGCanvasCacheDidUpdateNotification.
//   - Immediately pauses on fast scrolling, Queue close, backgrounding, or SGPowerIsThrottled().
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
static const NSUInteger kMaxConcurrentPrefetches = 2;

static NSInteger parseRowIndexFromCellID(NSString *cellID) {
    NSRange sep = [cellID rangeOfString:@"_" options:NSBackwardsSearch];
    if (sep.location == NSNotFound || sep.location + 1 >= cellID.length) return NSIntegerMax;
    return [[cellID substringFromIndex:sep.location + 1] integerValue];
}

@interface SGQueueProxySlot : NSObject
@property (nonatomic, copy) NSString *cellID;
@property (nonatomic) NSInteger rowIndex;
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
    NSMutableSet<NSString *> *_noAssetURIs;
    NSMutableSet<NSString *> *_prefetchingURIs;
    NSMutableOrderedSet<NSString *> *_pendingPrefetchURIs;
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *_pendingTrackByURI;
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
    _noAssetURIs = [NSMutableSet set];
    _prefetchingURIs = [NSMutableSet set];
    _pendingPrefetchURIs = [NSMutableOrderedSet orderedSet];
    _pendingTrackByURI = [NSMutableDictionary dictionary];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(onItemEnded:) name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [nc addObserver:self selector:@selector(onItemStalled:) name:AVPlayerItemPlaybackStalledNotification object:nil];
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
        [self drainPrefetchQueue];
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
        [self drainPrefetchQueue];
    }
}

- (void)pauseAndReleaseAll {
    for (SGQueueProxySlot *slot in _slots.allValues) {
        [self stopSlotPlayer:slot];
    }
    [_slots removeAllObjects];
    [_pendingPrefetchURIs removeAllObjects];
    [_pendingTrackByURI removeAllObjects];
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
    slot.rowIndex = parseRowIndexFromCellID(cellID);
    slot.track = track;
    slot.layer = layer;
    if (cover) slot.staticCover = cover;

    SGCanvasAsset *known = _assetByURI[uri];
    if (known) {
        slot.asset = known;
        [self evaluateAndPrepareSlot:slot];
        return;
    }

    if (![_noAssetURIs containsObject:uri]) {
        [self enqueuePrefetchForTrack:track uri:uri];
    }
}

- (void)updateStaticCover:(UIImage *)cover forCellID:(NSString *)cellID {
    if (!cover || !cellID.length) return;
    SGQueueProxySlot *slot = _slots[cellID];
    if (!slot) return;
    slot.staticCover = cover;
    if (slot.asset) [self evaluateAndPrepareSlot:slot];
}

- (void)enqueuePrefetchForTrack:(SPTPlayerTrack *)track uri:(NSString *)uri {
    if (!track || !uri.length) return;
    if (_assetByURI[uri] || [_noAssetURIs containsObject:uri] || [_prefetchingURIs containsObject:uri]) return;
    if (![_pendingPrefetchURIs containsObject:uri]) {
        if (_pendingPrefetchURIs.count >= 24) {
            NSString *oldest = _pendingPrefetchURIs.firstObject;
            [_pendingPrefetchURIs removeObjectAtIndex:0];
            if (oldest) [_pendingTrackByURI removeObjectForKey:oldest];
        }
        [_pendingPrefetchURIs addObject:uri];
    }
    _pendingTrackByURI[uri] = track;
    [self drainPrefetchQueue];
}

- (BOOL)hasBoundSlotForURI:(NSString *)uri {
    if (!uri.length) return NO;
    for (SGQueueProxySlot *slot in _slots.allValues) {
        if ([slot.trackURI isEqualToString:uri]) return YES;
    }
    return NO;
}

- (void)drainPrefetchQueue {
    if (![self canAnimateNow]) return;
    NSArray<NSString *> *order = SGCanvasEnabledSourceOrder();
    if (!order.count) return;

    while (_prefetchingURIs.count < kMaxConcurrentPrefetches && _pendingPrefetchURIs.count > 0) {
        NSString *uri = _pendingPrefetchURIs.firstObject;
        [_pendingPrefetchURIs removeObjectAtIndex:0];
        SPTPlayerTrack *track = _pendingTrackByURI[uri];
        [_pendingTrackByURI removeObjectForKey:uri];

        if (!track || !uri.length || _assetByURI[uri] || [_noAssetURIs containsObject:uri] || [_prefetchingURIs containsObject:uri]) {
            continue;
        }
        // Only spend network/CPU on rows that are still bound & visible in Queue.
        if (![self hasBoundSlotForURI:uri]) continue;

        [_prefetchingURIs addObject:uri];
        __weak typeof(self) weakSelf = self;
        [[SGCanvasFetcher shared] prefetchForTrack:track sourceOrder:order completion:^(SGCanvasAsset *asset) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            [s->_prefetchingURIs removeObject:uri];
            if (!asset) {
                if (s->_noAssetURIs.count > 128) [s->_noAssetURIs removeAllObjects];
                [s->_noAssetURIs addObject:uri];
                [s drainPrefetchQueue];
                return;
            }
            if (s->_assetByURI.count > 96) [s->_assetByURI removeAllObjects];
            s->_assetByURI[uri] = asset;
            for (SGQueueProxySlot *slot in s->_slots.allValues) {
                if ([slot.trackURI isEqualToString:uri]) {
                    slot.asset = asset;
                    [s evaluateAndPrepareSlot:slot];
                }
            }
            [s drainPrefetchQueue];
        }];
    }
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

    // Sort visible slots top-down by rowIndex so the top visible rows deterministically get
    // the kMaxActiveProxyPlayers (4) playback slots instead of random NSDictionary hash order.
    NSArray<SGQueueProxySlot *> *orderedSlots = [_slots.allValues sortedArrayUsingComparator:^NSComparisonResult(SGQueueProxySlot *a, SGQueueProxySlot *b) {
        if (a.rowIndex < b.rowIndex) return NSOrderedAscending;
        if (a.rowIndex > b.rowIndex) return NSOrderedDescending;
        return [a.cellID compare:b.cellID];
    }];

    NSUInteger activeCount = 0;
    SGCanvasCache *cache = [SGCanvasCache shared];
    for (SGQueueProxySlot *slot in orderedSlots) {
        AVPlayerLayer *layer = slot.layer;
        if (!layer) {
            [self stopSlotPlayer:slot];
            continue;
        }

        SGCanvasAsset *asset = slot.asset;
        if (!asset) {
            if (slot.track && slot.trackURI.length && ![_noAssetURIs containsObject:slot.trackURI]) {
                [self enqueuePrefetchForTrack:slot.track uri:slot.trackURI];
            }
            [self stopSlotPlayer:slot];
            continue;
        }

        if (![self assetEligibleForQueueSlot:asset]) {
            [self stopSlotPlayer:slot];
            continue;
        }

        NSURL *proxyURL = [cache localProxy144URLForAsset:asset];
        if (!proxyURL) {
            // Proxy still transcoding or not yet kicked off: ensure it runs off-main.
            [cache cacheProxy144OnlyForAsset:asset completion:nil];
            [self stopSlotPlayer:slot];
            continue;
        }

        if (activeCount >= kMaxActiveProxyPlayers) {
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

- (void)onItemStalled:(NSNotification *)note {
    AVPlayerItem *stalled = note.object;
    if (!stalled) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self canAnimateNow]) return;
        for (SGQueueProxySlot *slot in self->_slots.allValues) {
            if (slot.player && slot.player.currentItem == stalled && slot.playing) {
                [slot.player seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL ok) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (slot.playing && slot.player) [slot.player play];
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
    NSString *updatedURI = note.userInfo[@"trackURI"];
    NSString *updatedKey = note.userInfo[@"cacheKey"];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_slots.count) return;
        if ([tier isEqualToString:@"clear"] || (!updatedURI.length && !updatedKey.length)) {
            [self reconcileAllSlots];
            return;
        }
        SGCanvasCache *cache = [SGCanvasCache shared];
        for (SGQueueProxySlot *slot in self->_slots.allValues) {
            BOOL uriHit = updatedURI.length && [slot.trackURI isEqualToString:updatedURI];
            BOOL keyHit = updatedKey.length && slot.asset && [[cache cacheKeyForAsset:slot.asset] isEqualToString:updatedKey];
            if (uriHit || keyHit) {
                [self reconcileAllSlots];
                return;
            }
        }
    });
}

- (void)onSettingsChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_noAssetURIs removeAllObjects];
        if (!SGCanvasQueueUpcomingEnabled()) [self pauseAndReleaseAll];
        else {
            [self reconcileAllSlots];
            [self drainPrefetchQueue];
        }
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
        [self drainPrefetchQueue];
    });
}

@end

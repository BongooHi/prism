// Single shared AVQueuePlayer + AVPlayerLooper Canvas playback engine.
//
// Strict thermal & memory guardrails:
//   - Strictly ONE AVQueuePlayer + AVPlayerLooper process-wide; lightweight AVPlayerLayers are
//     attached only to the single currently visible eligible role (Fullscreen Lyrics OR Now Playing
//     OR Queue OR Mini Bar), plus an optional companion mirror layer referencing the exact same player.
//   - Caps HLS/MP4 resolution (max 720p Now Playing / Lyrics, 360p thumbnail) and peak bitrate (2 Mbps / 600 kbps).
//   - Audio tracks explicitly disabled + player muted + preventsDisplaySleepDuringVideoPlayback = NO.
//   - Immediately pauses / tears down on audio pause, background, screen lock, Moving Background Lyrics,
//     or SGPowerIsThrottled().
//   - Publishes SGTelemetryCanvasSetState(..., fullScreenActive, ...) so SGRFluidArtworkView
//     immediately pauses its Metal shader whenever full-bleed Canvas video is actively rendering.
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Shared/Player/PlayerState.h"
#import "Canvas.h"
#import "SGCanvasCache.h"
#import "SGCanvasFetcher.h"
#import "SGCanvasCoverMatcher.h"

NSString *const SGCanvasSourceKeyAppleMusic = @"apple_music";
NSString *const SGCanvasSourceKeySpotify    = @"spotify";

NSNotificationName const SGCanvasDidUpdateNotification = @"spotifyglass.canvas.didUpdate";
NSNotificationName const SGCanvasSettingsDidChangeNotification = @"spotifyglass.canvas.settingsDidChange";

enum {
    kCanvasSurfaceCount = 4,
};

static void *kPlayerCurrentItemCtx = &kPlayerCurrentItemCtx;
static void *kPlayerTimeControlCtx = &kPlayerTimeControlCtx;
static void *kItemStatusCtx = &kItemStatusCtx;
static void *kItemSizeCtx = &kItemSizeCtx;
static void *kItemTracksCtx = &kItemTracksCtx;
static void *kLayerReadyCtx = &kLayerReadyCtx;

BOOL SGCanvasEnabled(void) {
    return SGFlag(SGKeyCanvasEnabled, YES);
}

static NSArray<NSString *> *sanitizeSourceOrder(id raw) {
    if (![raw isKindOfClass:NSArray.class]) return nil;
    NSMutableArray<NSString *> *clean = [NSMutableArray arrayWithCapacity:2];
    for (id item in (NSArray *)raw) {
        if (![item isKindOfClass:NSString.class]) continue;
        NSString *s = (NSString *)item;
        if (([s isEqualToString:SGCanvasSourceKeyAppleMusic] || [s isEqualToString:SGCanvasSourceKeySpotify]) &&
            ![clean containsObject:s]) {
            [clean addObject:s];
        }
    }
    return clean;
}

NSArray<NSString *> *SGCanvasEnabledSourceOrder(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    id stored = [ud objectForKey:SGKeyCanvasSourceOrder];
    if (stored != nil) {
        NSArray<NSString *> *clean = sanitizeSourceOrder(stored);
        if (clean != nil) return clean;
    }
    // Migrate legacy 4-choice SGKeyCanvasSourcePriority once so existing preferences carry over cleanly.
    NSInteger legacy = SGInt(SGKeyCanvasSourcePriority, SGCanvasPriorityAppleFirst);
    NSArray<NSString *> *migrated = nil;
    if (legacy == SGCanvasPrioritySpotifyFirst) {
        migrated = @[SGCanvasSourceKeySpotify, SGCanvasSourceKeyAppleMusic];
    } else if (legacy == SGCanvasPriorityAppleOnly) {
        migrated = @[SGCanvasSourceKeyAppleMusic];
    } else if (legacy == SGCanvasPrioritySpotifyOnly) {
        migrated = @[SGCanvasSourceKeySpotify];
    } else {
        migrated = @[SGCanvasSourceKeyAppleMusic, SGCanvasSourceKeySpotify];
    }
    [ud setObject:migrated forKey:SGKeyCanvasSourceOrder];
    return migrated;
}

void SGCanvasSetSourceOrder(NSArray<NSString *> *enabledOrder) {
    NSArray<NSString *> *clean = sanitizeSourceOrder(enabledOrder) ?: @[];
    [NSUserDefaults.standardUserDefaults setObject:clean forKey:SGKeyCanvasSourceOrder];
    [[SGCanvasManager shared] settingsDidChange];
}

BOOL SGCanvasMiniBarEnabled(void) {
    return SGCanvasEnabled() && SGFlag(SGKeyCanvasMiniBar, YES);
}

BOOL SGCanvasQueueEnabled(void) {
    return SGCanvasEnabled() && SGFlag(SGKeyCanvasQueue, YES);
}

BOOL SGCanvasQueueUpcomingEnabled(void) {
    return SGCanvasEnabled() && SGFlag(SGKeyCanvasQueueUpcoming, YES);
}

BOOL SGCanvasLockScreenEnabled(void) {
    if (!SGCanvasEnabled() || !NSClassFromString(@"MPMediaItemAnimatedArtwork")) return NO;
    return SGFlag(SGKeyCanvasLockScreen, YES);
}

BOOL SGCanvasCacheEnabled(void) {
    return SGFlag(SGKeyCanvasCacheEnabled, YES);
}

NSInteger SGCanvasCacheLimitMB(void) {
    // 0 = Unlimited; default 250 MB.
    NSInteger v = SGInt(SGKeyCanvasCacheLimitMB, 250);
    if (v == 0 || v == 100 || v == 250 || v == 500 || v == 1024) return v;
    return 250;
}

SGCanvasThumbnailMode SGCanvasCurrentThumbnailMode(void) {
    NSInteger v = SGInt(SGKeyCanvasThumbnailMode, SGCanvasThumbnailStrict);
    return (v == SGCanvasThumbnailAlways) ? SGCanvasThumbnailAlways : SGCanvasThumbnailStrict;
}

SGCanvasLyricsBackgroundMode SGCanvasCurrentLyricsBackgroundMode(void) {
    NSInteger v = SGInt(SGKeyCanvasLyricsBackground, SGCanvasLyricsBackgroundMoving);
    return (v == SGCanvasLyricsBackgroundBlurredCanvas)
        ? SGCanvasLyricsBackgroundBlurredCanvas
        : SGCanvasLyricsBackgroundMoving;
}

NSString *SGCanvasSourceOrderSummary(void) {
    NSArray<NSString *> *order = SGCanvasEnabledSourceOrder();
    if (order.count == 0) return @"None";
    if (order.count == 1) {
        return [order[0] isEqualToString:SGCanvasSourceKeyAppleMusic] ? @"Apple Music only" : @"Spotify only";
    }
    return [order[0] isEqualToString:SGCanvasSourceKeyAppleMusic] ? @"Apple → Spotify" : @"Spotify → Apple";
}

NSString *SGCanvasSummary(void) {
    if (!SGCanvasEnabled()) return @"Off";
    return SGCanvasSourceOrderSummary();
}

void SGCanvasLayoutSquareLayer(AVPlayerLayer *layer, UIView *hostView, CGFloat cornerRadius) {
    if (!layer || !hostView) return;
    CGRect b = hostView.bounds;
    if (b.size.width < 1.0 || b.size.height < 1.0) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (![layer.videoGravity isEqualToString:AVLayerVideoGravityResizeAspectFill]) {
        layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    }
    if (!CGPointEqualToPoint(layer.anchorPoint, CGPointMake(0.5, 0.5))) {
        layer.anchorPoint = CGPointMake(0.5, 0.5);
    }
    if (!CATransform3DIsIdentity(layer.transform)) {
        layer.transform = CATransform3DIdentity;
    }
    CGRect targetBounds = CGRectMake(0.0, 0.0, b.size.width, b.size.height);
    CGPoint targetPos = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
    if (!CGRectEqualToRect(layer.bounds, targetBounds)) layer.bounds = targetBounds;
    if (!CGPointEqualToPoint(layer.position, targetPos)) layer.position = targetPos;
    layer.masksToBounds = YES;
    if (fabs(layer.cornerRadius - cornerRadius) > 0.01) layer.cornerRadius = cornerRadius;
    layer.cornerCurve = kCACornerCurveContinuous;
    [CATransaction commit];
}

@interface SGCanvasManager () <SGPlayerStateObserver>
- (void)cancelPendingTrackDebounce;
@end

@implementation SGCanvasManager {
    // Strictly ONE shared decoder & ONE AVPlayerItem process-wide (looped cleanly via
    // AVPlayerItemDidPlayToEndTimeNotification instead of AVPlayerLooper's 3x replica items).
    AVQueuePlayer *_queuePlayer;
    AVPlayerItem *_activeItem;
    __weak AVPlayerItem *_observedCurrentItem;
    NSURL *_loadedURL;
    BOOL _loadedFullScreenCap;
    dispatch_source_t _idleTeardownTimer;

    // Registered surface layers (weak) + optional companion mirror layer + visibility flags indexed by role (0..3).
    __weak AVPlayerLayer *_surfaceLayers[kCanvasSurfaceCount];
    __weak AVPlayerLayer *_companionLayers[kCanvasSurfaceCount];
    BOOL _surfaceVisible[kCanvasSurfaceCount];
    BOOL _surfaceAttached[kCanvasSurfaceCount];
    __weak AVPlayerLayer *_observedReadyLayer;

    SGCanvasAsset *_currentAsset;
    NSString *_currentTrackURI;
    NSArray<NSString *> *_lastFetchedSourceOrder;
    UIImage *_currentStaticCover;
    NSString *_currentStaticCoverURI;
    NSMutableOrderedSet<NSString *> *_verifiedReadyTrackURIs;

    BOOL _fullscreenLyricsOccluding;
    BOOL _inlineLyricsOccluding;
    BOOL _transitioning;
    BOOL _screenLocked;
    BOOL _playerItemReady;
    BOOL _layerReadyForDisplay;
    BOOL _isPlaying;
    CGSize _videoSize;

    // Self-healing playback recovery state (prevents random freezes without tight-looping).
    NSUInteger _recoveryAttempts;
    NSUInteger _recoveryGen;
    NSUInteger _transitionWatchdogGen;
    dispatch_block_t _trackDebounceBlock;
    NSUInteger _trackDebounceGen;

    // Telemetry deduplication to avoid spamming SGCanvasDidUpdateNotification on unchanged player ticks.
    BOOL _hasPublishedTelemetry;
    BOOL _lastPubActive;
    BOOL _lastPubFS;
    BOOL _lastPubReady;
    int32_t _lastPubSrc;
    int32_t _lastPubW;
    int32_t _lastPubH;
    int32_t _lastPubSurfaces;
    int32_t _lastPubMatch;
    NSString *_lastPubURI;
}

+ (instancetype)shared {
    static SGCanvasManager *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SGCanvasManager new]; });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _verifiedReadyTrackURIs = [NSMutableOrderedSet orderedSetWithCapacity:64];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(appWillResignOrBackground) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(screenDidLock) name:UIApplicationProtectedDataWillBecomeUnavailable object:nil];
    [nc addObserver:self selector:@selector(screenDidUnlock) name:UIApplicationProtectedDataDidBecomeAvailable object:nil];
    [nc addObserver:self selector:@selector(powerThrottleChanged) name:SGPowerThrottleDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(memoryWarning) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    [nc addObserver:self selector:@selector(modSettingsVisibilityChanged) name:SGModPageVisibilityDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(canvasCacheDidUpdate:) name:SGCanvasCacheDidUpdateNotification object:nil];
    [nc addObserver:self selector:@selector(itemDidPlayToEnd:) name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [nc addObserver:self selector:@selector(itemPlaybackStalled:) name:AVPlayerItemPlaybackStalledNotification object:nil];
    [nc addObserver:self selector:@selector(itemFailedToPlayToEnd:) name:AVPlayerItemFailedToPlayToEndTimeNotification object:nil];
    [nc addObserver:self selector:@selector(audioRouteChanged:) name:AVAudioSessionRouteChangeNotification object:nil];
    SGAddPlayerStateObserver(self);
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self teardownDecoder];
}

#pragma mark - Properties

- (SGCanvasAsset *)currentAsset { return _currentAsset; }
- (UIImage *)currentStaticCover { return _currentStaticCover; }
- (BOOL)isPlaying { return _isPlaying; }
- (BOOL)isCurrentAssetPinned { return _currentAsset ? [[SGCanvasCache shared] isAssetPinned:_currentAsset] : NO; }

- (void)togglePinCurrentAssetWithCompletion:(void (^)(BOOL pinned))completion {
    SGCanvasAsset *asset = _currentAsset;
    if (!asset) {
        if (completion) completion(NO);
        return;
    }
    SGCanvasCache *cache = [SGCanvasCache shared];
    if ([cache isAssetPinned:asset]) {
        [cache unpinAsset:asset];
        if (completion) completion(NO);
    } else {
        [cache cacheFullAndProxyForAsset:asset forcePin:YES completion:^(NSURL *tall, NSURL *sq, NSURL *px) {
            BOOL ok = (tall != nil || sq != nil || px != nil);
            if (completion) completion(ok);
        }];
    }
}
- (BOOL)isReadyToDisplay { return _playerItemReady && _layerReadyForDisplay; }

- (BOOL)isFullScreenNowPlayingActive {
    BOOL attachedFS = _surfaceAttached[SGCanvasSurfaceNowPlaying] || _surfaceAttached[SGCanvasSurfaceFullscreenLyrics];
    return _isPlaying && attachedFS && [self isReadyToDisplay];
}

- (BOOL)hasActiveCanvasForCurrentTrack {
    SPTPlayerState *state = SGPlayerState();
    BOOL front = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive && !_screenLocked;
    BOOL audioPlaying = (state != nil && !state.isPaused && state.isPlaying);
    BOOL featureOK = SGCanvasEnabled() && SGCanvasEnabledSourceOrder().count > 0
                  && !SGPowerIsThrottled() && !UIAccessibilityIsReduceMotionEnabled();
    return front && audioPlaying && featureOK && _currentAsset != nil && (_currentAsset.tallURL != nil || _currentAsset.squareURL != nil);
}

- (BOOL)hasCachedReadyCanvasForCurrentTrack {
    if (![self hasActiveCanvasForCurrentTrack]) return NO;
    NSString *uri = _currentAsset.trackURI ?: _currentTrackURI;
    if (!uri.length) return NO;
    return [self isReadyToDisplay] || [_verifiedReadyTrackURIs containsObject:uri];
}

- (void)markCurrentTrackVerifiedReady {
    NSString *uri = _currentAsset.trackURI ?: _currentTrackURI;
    if (!uri.length) return;
    if ([_verifiedReadyTrackURIs containsObject:uri]) return;
    if (_verifiedReadyTrackURIs.count >= 64) {
        [_verifiedReadyTrackURIs removeObjectAtIndex:0];
    }
    [_verifiedReadyTrackURIs addObject:uri];
}

- (void)prepareNowPlayingSurfaceForPresentation {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self prepareNowPlayingSurfaceForPresentation]; });
        return;
    }
    if (![self hasActiveCanvasForCurrentTrack]) return;
    _surfaceVisible[SGCanvasSurfaceNowPlaying] = YES;
    [self cancelIdleTeardownTimer];
    [self reconcilePlaybackState];
}

- (BOOL)isRoleActiveAndReady:(SGCanvasSurfaceRole)role {
    if (role < 0 || role >= kCanvasSurfaceCount) return NO;
    return _isPlaying && _surfaceAttached[role] && [self isReadyToDisplay];
}

- (BOOL)assetEligibleForThumbnail:(SGCanvasAsset *)asset {
    if (!asset) return NO;
    if (SGCanvasCurrentThumbnailMode() == SGCanvasThumbnailAlways) return YES;
    return asset.coverMatched;
}

#pragma mark - Surface Registration & Occlusion State

- (void)registerSurface:(AVPlayerLayer *)layer role:(SGCanvasSurfaceRole)role {
    if (role < 0 || role >= kCanvasSurfaceCount) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self registerSurface:layer role:role]; });
        return;
    }
    AVPlayerLayer *old = _surfaceLayers[role];
    if (old && old != layer) {
        if (old == _observedReadyLayer) [self stopObservingReadyLayer];
        old.player = nil;
        _surfaceAttached[role] = NO;
    }
    _surfaceLayers[role] = layer;
    layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [self reconcilePlaybackState];
}

- (void)unregisterSurfaceForRole:(SGCanvasSurfaceRole)role {
    if (role < 0 || role >= kCanvasSurfaceCount) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self unregisterSurfaceForRole:role]; });
        return;
    }
    AVPlayerLayer *old = _surfaceLayers[role];
    if (old) {
        if (old == _observedReadyLayer) [self stopObservingReadyLayer];
        old.player = nil;
    }
    AVPlayerLayer *comp = _companionLayers[role];
    if (comp) comp.player = nil;
    _surfaceLayers[role] = nil;
    _companionLayers[role] = nil;
    _surfaceVisible[role] = NO;
    _surfaceAttached[role] = NO;
    [self reconcilePlaybackState];
}

- (void)registerCompanionLayer:(AVPlayerLayer *)layer forRole:(SGCanvasSurfaceRole)role {
    if (role < 0 || role >= kCanvasSurfaceCount) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self registerCompanionLayer:layer forRole:role]; });
        return;
    }
    AVPlayerLayer *old = _companionLayers[role];
    if (old && old != layer) old.player = nil;
    _companionLayers[role] = layer;
    layer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    if (_surfaceAttached[role] && _queuePlayer) {
        layer.player = _queuePlayer;
    }
}

- (void)unregisterCompanionLayerForRole:(SGCanvasSurfaceRole)role {
    if (role < 0 || role >= kCanvasSurfaceCount) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self unregisterCompanionLayerForRole:role]; });
        return;
    }
    AVPlayerLayer *old = _companionLayers[role];
    if (old) old.player = nil;
    _companionLayers[role] = nil;
}

- (void)setSurfaceVisible:(BOOL)visible role:(SGCanvasSurfaceRole)role {
    if (role < 0 || role >= kCanvasSurfaceCount) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setSurfaceVisible:visible role:role]; });
        return;
    }
    if (_surfaceVisible[role] == visible) return;
    _surfaceVisible[role] = visible;
    [self reconcilePlaybackState];
}

- (void)setFullscreenLyricsOccluding:(BOOL)occluding {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setFullscreenLyricsOccluding:occluding]; });
        return;
    }
    if (_fullscreenLyricsOccluding == occluding) return;
    _fullscreenLyricsOccluding = occluding;
    [self reconcilePlaybackState];
}

- (void)setInlineLyricsOccluding:(BOOL)occluding {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setInlineLyricsOccluding:occluding]; });
        return;
    }
    if (_inlineLyricsOccluding == occluding) return;
    _inlineLyricsOccluding = occluding;
    [self reconcilePlaybackState];
}

- (void)setPlayerTransitioning:(BOOL)transitioning {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setPlayerTransitioning:transitioning]; });
        return;
    }
    if (_transitioning == transitioning) return;
    _transitioning = transitioning;
    NSUInteger wdGen = ++_transitionWatchdogGen;
    if (transitioning) {
        // Safety watchdog: an interrupted interactive swipe gesture can never leave _transitioning stuck YES.
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s->_transitionWatchdogGen != wdGen || !s->_transitioning) return;
            s->_transitioning = NO;
            [s reconcilePlaybackState];
        });
    }
    [self reconcilePlaybackState];
}

- (void)provideStaticCoverImage:(UIImage *)image forTrackURI:(NSString *)trackURI {
    if (!image || !trackURI.length) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self provideStaticCoverImage:image forTrackURI:trackURI]; });
        return;
    }
    _currentStaticCover = image;
    _currentStaticCoverURI = [trackURI copy];
    [self evaluateCoverMatchIfNeeded];
}

- (void)settingsDidChange {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self settingsDidChange]; });
        return;
    }
    [NSUserDefaults.standardUserDefaults synchronize];
    // Force a fresh broadcast even if the underlying playback status stayed identical (e.g. toggling
    // Lyrics Background between Moving Background and Blurred Canvas while lyrics are open).
    _hasPublishedTelemetry = NO;
    [NSNotificationCenter.defaultCenter postNotificationName:SGCanvasSettingsDidChangeNotification object:nil];
    NSArray<NSString *> *order = SGCanvasEnabledSourceOrder();
    if (!SGCanvasEnabled() || order.count == 0) {
        [self cancelPendingTrackDebounce];
        [[SGCanvasFetcher shared] cancelCurrentFetch];
        [[SGCanvasCache shared] cancelActiveTrackJobs];
        [[SGCanvasCoverMatcher shared] cancelPending];
        _currentAsset = nil;
        _lastFetchedSourceOrder = nil;
        [self teardownDecoder];
        [self publishTelemetryAndNotify];
        return;
    }
    BOOL orderChanged = !_lastFetchedSourceOrder || ![_lastFetchedSourceOrder isEqualToArray:order];
    if (orderChanged || !_currentAsset) {
        SPTPlayerState *state = SGPlayerState();
        _currentTrackURI = nil;
        if (state) {
            [self playerStateDidChange:state];
            return;
        }
    }
    [self evaluateCoverMatchIfNeeded];
    [self reconcilePlaybackState];
    [self publishTelemetryAndNotify];
}

#pragma mark - Lifecycle & Guardrails

- (void)appWillResignOrBackground {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self pausePlaybackOnly];
    });
}

- (void)appDidBackground {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self teardownDecoder];
        [self publishTelemetryAndNotify];
    });
}

- (void)appDidBecomeActive {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_screenLocked = NO;
        self->_transitioning = NO; // clear any stale transition gate left by background interruption
        self->_recoveryAttempts = 0;
        [self reconcilePlaybackState];
    });
}

- (void)screenDidLock {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_screenLocked = YES;
        [self teardownDecoder];
        [self publishTelemetryAndNotify];
    });
}

- (void)screenDidUnlock {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_screenLocked = NO;
        [self reconcilePlaybackState];
    });
}

- (void)powerThrottleChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (SGPowerIsThrottled()) {
            [self teardownDecoder];
            [self publishTelemetryAndNotify];
        } else {
            [self reconcilePlaybackState];
        }
    });
}

- (void)memoryWarning {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_isPlaying) {
            [self teardownDecoder];
            [self publishTelemetryAndNotify];
        }
    });
}

- (void)modSettingsVisibilityChanged {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self modSettingsVisibilityChanged]; });
        return;
    }
    [self reconcilePlaybackState];
}

- (void)canvasCacheDidUpdate:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self canvasCacheDidUpdate:note]; });
        return;
    }
    NSString *tier = note.userInfo[@"tier"];
    NSString *updatedURI = note.userInfo[@"trackURI"];
    NSString *updatedKey = note.userInfo[@"cacheKey"];
    NSString *curKey = _currentAsset ? [[SGCanvasCache shared] cacheKeyForAsset:_currentAsset] : nil;
    BOOL matchesTrack = (!updatedURI.length || !_currentTrackURI.length || [updatedURI isEqualToString:_currentTrackURI]);
    BOOL matchesKey = (updatedKey.length && curKey.length && [updatedKey isEqualToString:curKey]);
    if (![tier isEqualToString:@"clear"] && !matchesTrack && !matchesKey) return;
    [self reconcilePlaybackState];
    if ([tier isEqualToString:@"proxy"]) {
        // Ensure Mini Bar / Queue observers always receive a fresh sync when the 144x144 proxy arrives on disk.
        [NSNotificationCenter.defaultCenter postNotificationName:SGCanvasDidUpdateNotification object:self];
    }
}

- (void)audioRouteChanged:(NSNotification *)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_isPlaying && self->_queuePlayer && self->_queuePlayer.rate == 0.0f) {
            [self scheduleRecoveryWithReason:@"audio-route-change" rebuild:NO];
        } else {
            [self reconcilePlaybackState];
        }
    });
}

- (void)itemPlaybackStalled:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_isPlaying || note.object != self->_activeItem) return;
        [self scheduleRecoveryWithReason:@"stalled" rebuild:(self->_recoveryAttempts >= 1)];
    });
}

- (void)itemFailedToPlayToEnd:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_isPlaying || note.object != self->_activeItem) return;
        [self scheduleRecoveryWithReason:@"failed-to-end" rebuild:YES];
    });
}

- (void)scheduleRecoveryWithReason:(NSString *)reason rebuild:(BOOL)rebuild {
    if (!_isPlaying || !_currentAsset || SGAppIsBackgrounded() || _screenLocked || SGPowerIsThrottled()) return;
    if (_recoveryAttempts >= 3) return;
    _recoveryAttempts++;
    NSTimeInterval delay = (_recoveryAttempts == 1) ? 0.55 : ((_recoveryAttempts == 2) ? 1.4 : 2.8);
    NSUInteger gen = ++_recoveryGen;
    SGLog(@"canvas: scheduling recovery #%lu (%@, rebuild=%d) in %.2fs", (unsigned long)_recoveryAttempts, reason, rebuild, delay);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_recoveryGen != gen || !s->_isPlaying || SGAppIsBackgrounded()) return;
        if (rebuild || !s->_queuePlayer || s->_activeItem.status == AVPlayerItemStatusFailed) {
            [s teardownDecoder];
            [s reconcilePlaybackState];
            return;
        }
        [s->_queuePlayer seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (s->_isPlaying && s->_queuePlayer) {
                    [s->_queuePlayer play];
                }
            });
        }];
    });
}

#pragma mark - Player State Tracking

- (void)cancelPendingTrackDebounce {
    _trackDebounceGen++;
    if (_trackDebounceBlock) {
        dispatch_block_cancel(_trackDebounceBlock);
        _trackDebounceBlock = nil;
    }
}

- (void)scheduleDebouncedFetchForTrack:(SPTPlayerTrack *)track
                                   uri:(NSString *)uri
                           sourceOrder:(NSArray<NSString *> *)order
                             delaySec:(NSTimeInterval)delaySec {
    [self cancelPendingTrackDebounce];
    if (!track || !uri.length || !order.count) return;
    NSUInteger debounceGen = ++_trackDebounceGen;
    uint64_t trackGen = SGTrackGeneration();
    NSString *wantedURI = [uri copy];
    NSArray<NSString *> *orderCopy = [order copy];
    __weak typeof(self) weakSelf = self;
    dispatch_block_t work = dispatch_block_create(0, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_trackDebounceGen != debounceGen) return;
        s->_trackDebounceBlock = nil;
        if (SGTrackGeneration() != trackGen) return;
        if (![wantedURI isEqualToString:s->_currentTrackURI]) return;
        if (SGAppIsBackgrounded() || s->_screenLocked || SGPowerIsThrottled()) return;
        [[SGCanvasFetcher shared] fetchForTrack:track sourceOrder:orderCopy completion:^(SGCanvasAsset *asset) {
            if (SGTrackGeneration() != trackGen) return;
            if (![wantedURI isEqualToString:s->_currentTrackURI]) return;
            s->_currentAsset = asset;
            if (asset && (SGCanvasCacheEnabled() || SGCanvasLockScreenEnabled())) {
                [[SGCanvasCache shared] cacheFullAndProxyForAsset:asset forcePin:NO completion:nil];
            }
            [s evaluateCoverMatchIfNeeded];
            [s reconcilePlaybackState];
        }];
    });
    _trackDebounceBlock = work;
    if (delaySec <= 0.0) {
        dispatch_async(dispatch_get_main_queue(), work);
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)), dispatch_get_main_queue(), work);
    }
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self playerStateDidChange:state]; });
        return;
    }
    NSArray<NSString *> *order = SGCanvasEnabledSourceOrder();
    if (!SGCanvasEnabled() || order.count == 0) {
        [self cancelPendingTrackDebounce];
        if (_queuePlayer || _currentAsset) {
            _currentAsset = nil;
            [self teardownDecoder];
            [self publishTelemetryAndNotify];
        }
        return;
    }

    SPTPlayerTrack *track = state.track;
    NSString *uri = SGURIString(track.URI);
    BOOL trackChanged = (uri.length && ![uri isEqualToString:_currentTrackURI]);

    if (trackChanged) {
        SGTrackGenerationNoteURI(uri);
        _currentTrackURI = [uri copy];
        _currentAsset = nil;
        _recoveryAttempts = 0;
        _recoveryGen++;
        _lastFetchedSourceOrder = [order copy];
        // Immediately abort any abandoned fetch, transcode, download, or cover-match from the skipped track.
        [self cancelPendingTrackDebounce];
        [[SGCanvasFetcher shared] cancelCurrentFetch];
        [[SGCanvasCache shared] cancelActiveTrackJobs];
        [[SGCanvasCoverMatcher shared] cancelPending];
        [self teardownDecoder];
        [self publishTelemetryAndNotify];

        if (!SGAppIsBackgrounded() && !_screenLocked && !SGPowerIsThrottled()) {
            // Strict 350ms debounce before launching Canvas fetch / download / proxy / 3:4 Lock Screen export.
            [self scheduleDebouncedFetchForTrack:track uri:uri sourceOrder:order delaySec:0.35];
        }
        return;
    }

    // Track stayed same, but playback may have paused/resumed or metadata arrived after cold start.
    if (uri.length && !_currentAsset && !_trackDebounceBlock && !state.isPaused && !SGAppIsBackgrounded() && !_screenLocked && !SGPowerIsThrottled()) {
        static NSString *retriedURI;
        if (![retriedURI isEqualToString:uri]) {
            retriedURI = [uri copy];
            _lastFetchedSourceOrder = [order copy];
            [self scheduleDebouncedFetchForTrack:track uri:uri sourceOrder:order delaySec:0.35];
        }
    }

    [self reconcilePlaybackState];
}

- (void)evaluateCoverMatchIfNeeded {
    SGCanvasAsset *asset = _currentAsset;
    if (!asset) return;
    if (asset.sourceKind == SGCanvasSourceAppleMusic) {
        asset.coverMatched = YES;
        asset.coverMatchEvaluated = YES;
        asset.coverMatchPercent = 100;
        return;
    }
    if (SGCanvasCurrentThumbnailMode() == SGCanvasThumbnailAlways) return;
    if (asset.coverMatchEvaluated) return;
    if (!SGCanvasMiniBarEnabled() && !SGCanvasQueueEnabled()) return;
    if (!_currentStaticCover || ![_currentStaticCoverURI isEqualToString:asset.trackURI]) return;

    NSString *expectedURI = [asset.trackURI copy];
    [[SGCanvasCoverMatcher shared] evaluateAsset:asset staticCover:_currentStaticCover completion:^(__unused BOOL matched, __unused NSInteger pct) {
        if (![expectedURI isEqualToString:self->_currentTrackURI]) return;
        [self reconcilePlaybackState];
    }];
}

#pragma mark - Single Shared AVQueuePlayer + AVPlayerLooper Reconciliation

- (void)stopObservingReadyLayer {
    if (_observedReadyLayer) {
        @try { [_observedReadyLayer removeObserver:self forKeyPath:@"readyForDisplay" context:kLayerReadyCtx]; } @catch (__unused NSException *e) {}
        _observedReadyLayer = nil;
    }
}

- (void)observeReadyLayer:(AVPlayerLayer *)layer {
    if (_observedReadyLayer == layer) {
        _layerReadyForDisplay = layer ? layer.isReadyForDisplay : NO;
        return;
    }
    [self stopObservingReadyLayer];
    if (!layer) return;
    _observedReadyLayer = layer;
    _layerReadyForDisplay = layer.isReadyForDisplay;
    [layer addObserver:self forKeyPath:@"readyForDisplay" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:kLayerReadyCtx];
}

- (void)stopObservingCurrentItem {
    AVPlayerItem *item = _observedCurrentItem;
    if (!item) return;
    @try { [item removeObserver:self forKeyPath:@"status" context:kItemStatusCtx]; } @catch (__unused NSException *e) {}
    @try { [item removeObserver:self forKeyPath:@"presentationSize" context:kItemSizeCtx]; } @catch (__unused NSException *e) {}
    @try { [item removeObserver:self forKeyPath:@"tracks" context:kItemTracksCtx]; } @catch (__unused NSException *e) {}
    _observedCurrentItem = nil;
}

- (void)observeCurrentItem:(AVPlayerItem *)item {
    if (_observedCurrentItem == item) return;
    [self stopObservingCurrentItem];
    if (!item) return;
    _observedCurrentItem = item;
    [item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:kItemStatusCtx];
    [item addObserver:self forKeyPath:@"presentationSize" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:kItemSizeCtx];
    [item addObserver:self forKeyPath:@"tracks" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:kItemTracksCtx];
    [self disableAudioTracksOnItem:item];
}

- (void)disableAudioTracksOnItem:(AVPlayerItem *)item {
    if (!item) return;
    for (AVPlayerItemTrack *track in item.tracks) {
        if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeAudio]) {
            track.enabled = NO;
        }
    }
}

- (void)detachAllSurfaces {
    [self stopObservingReadyLayer];
    for (int i = 0; i < kCanvasSurfaceCount; i++) {
        AVPlayerLayer *layer = _surfaceLayers[i];
        if (layer && layer.player != nil) layer.player = nil;
        AVPlayerLayer *comp = _companionLayers[i];
        if (comp && comp.player != nil) comp.player = nil;
        _surfaceAttached[i] = NO;
    }
    _layerReadyForDisplay = NO;
}

- (void)cancelIdleTeardownTimer {
    if (_idleTeardownTimer) {
        dispatch_source_cancel(_idleTeardownTimer);
        _idleTeardownTimer = nil;
    }
}

- (void)scheduleIdleTeardownTimer {
    if (!_queuePlayer || _idleTeardownTimer) return;
    __weak typeof(self) weakSelf = self;
    _idleTeardownTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_idleTeardownTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(0.5 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(_idleTeardownTimer, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s cancelIdleTeardownTimer];
        if (!s->_isPlaying && s->_queuePlayer) {
            [s teardownDecoder];
            [s publishTelemetryAndNotify];
        }
    });
    dispatch_resume(_idleTeardownTimer);
}

- (void)itemDidPlayToEnd:(NSNotification *)note {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self itemDidPlayToEnd:note]; });
        return;
    }
    AVPlayerItem *finished = note.object;
    if (!finished || finished != _activeItem || !_queuePlayer || !_isPlaying) return;
    __weak typeof(self) weakSelf = self;
    [_queuePlayer seekToTime:kCMTimeZero toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(__unused BOOL completed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || !s->_isPlaying || !s->_queuePlayer) return;
            // Always resume even if a transient seek interruption returned completed=NO so loops never freeze.
            if (s->_queuePlayer.rate == 0.0f) {
                [s->_queuePlayer play];
            }
        });
    }];
}

- (void)pausePlaybackOnly {
    if (_queuePlayer && _isPlaying) {
        [_queuePlayer pause];
    }
    _isPlaying = NO;
    // Release VideoToolbox / CoreMedia decoder threads automatically if idle for > 4s
    // (short enough to save battery & thermals after leaving Now Playing, long enough for
    // instant zero-rebuffer reopen).
    [self scheduleIdleTeardownTimer];
    [self publishTelemetryAndNotify];
}

- (void)teardownDecoder {
    [self cancelIdleTeardownTimer];
    [self detachAllSurfaces];
    [self stopObservingCurrentItem];
    if (_queuePlayer) {
        @try { [_queuePlayer removeObserver:self forKeyPath:@"currentItem" context:kPlayerCurrentItemCtx]; } @catch (__unused NSException *e) {}
        @try { [_queuePlayer removeObserver:self forKeyPath:@"timeControlStatus" context:kPlayerTimeControlCtx]; } @catch (__unused NSException *e) {}
    }
    if (_queuePlayer) {
        [_queuePlayer pause];
        [_queuePlayer removeAllItems];
        _queuePlayer = nil;
    }
    _activeItem = nil;
    _loadedURL = nil;
    _loadedFullScreenCap = NO;
    _playerItemReady = NO;
    _layerReadyForDisplay = NO;
    _isPlaying = NO;
    _videoSize = CGSizeZero;
}

- (void)ensureDecoderLoadedForURL:(NSURL *)url fullScreen:(BOOL)fullScreen {
    [self cancelIdleTeardownTimer];
    if (!url) {
        [self teardownDecoder];
        return;
    }
    CGSize maxRes = fullScreen ? CGSizeMake(540.0, 960.0) : CGSizeMake(180.0, 180.0);
    double peakBitrate = fullScreen ? 1200000.0 : 200000.0;
    if (_queuePlayer && _activeItem && _loadedURL && [_loadedURL isEqual:url]) {
        if (_loadedFullScreenCap != fullScreen) {
            _loadedFullScreenCap = fullScreen;
            _activeItem.preferredMaximumResolution = maxRes;
            _activeItem.preferredPeakBitRate = peakBitrate;
        }
        return;
    }

    [self teardownDecoder];

    AVURLAsset *avAsset = [AVURLAsset URLAssetWithURL:url options:@{
        AVURLAssetPreferPreciseDurationAndTimingKey: @NO,
    }];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:avAsset];
    item.preferredMaximumResolution = maxRes;
    item.preferredPeakBitRate = peakBitrate;
    item.preferredForwardBufferDuration = 1.5;
    item.canUseNetworkResourcesForLiveStreamingWhilePaused = NO;

    AVQueuePlayer *qp = [AVQueuePlayer queuePlayerWithItems:@[item]];
    qp.muted = YES;
    qp.volume = 0.0f;
    qp.allowsExternalPlayback = NO;
    qp.preventsDisplaySleepDuringVideoPlayback = NO;
    qp.automaticallyWaitsToMinimizeStalling = YES;
    qp.actionAtItemEnd = AVPlayerActionAtItemEndNone;

    _queuePlayer = qp;
    _activeItem = item;
    _loadedURL = url;
    _loadedFullScreenCap = fullScreen;
    _playerItemReady = NO;
    _videoSize = CGSizeZero;

    [qp addObserver:self forKeyPath:@"currentItem" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:kPlayerCurrentItemCtx];
    [qp addObserver:self forKeyPath:@"timeControlStatus" options:NSKeyValueObservingOptionNew context:kPlayerTimeControlCtx];
    [self observeCurrentItem:item];
}

static UIWindow *canvasActiveKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow && w.windowLevel == UIWindowLevelNormal) return w;
        }
        for (UIWindow *w in ws.windows) {
            if (!w.hidden && w.windowLevel == UIWindowLevelNormal) return w;
        }
    }
    return nil;
}

static BOOL isSettingsScreenTopmost(void) {
    if (SGModSettingsPageIsVisible()) return YES;
    UIWindow *win = canvasActiveKeyWindow();
    UIViewController *vc = win.rootViewController;
    for (int depth = 0; depth < 12 && vc; depth++) {
        if (vc.presentedViewController) {
            vc = vc.presentedViewController;
            continue;
        }
        if ([vc isKindOfClass:UINavigationController.class]) {
            vc = ((UINavigationController *)vc).topViewController;
            continue;
        }
        if ([vc isKindOfClass:UITabBarController.class]) {
            vc = ((UITabBarController *)vc).selectedViewController;
            continue;
        }
        break;
    }
    if (!vc) return NO;
    NSString *cls = NSStringFromClass(vc.class);
    return [cls containsString:@"Settings"] || [cls containsString:@"SGResourceMonitor"] || [cls containsString:@"SGPage"] || [cls containsString:@"SGModPage"];
}

- (void)reconcilePlaybackState {
    SPTPlayerState *state = SGPlayerState();
    BOOL front = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive && !_screenLocked;
    BOOL audioPlaying = (state != nil && !state.isPaused && state.isPlaying);
    BOOL featureOK = SGCanvasEnabled() && SGCanvasEnabledSourceOrder().count > 0
                  && !SGPowerIsThrottled() && !UIAccessibilityIsReduceMotionEnabled();

    if (!featureOK || !front) {
        [self teardownDecoder];
        [self publishTelemetryAndNotify];
        return;
    }

    BOOL wantsBlurredLyrics = (SGCanvasCurrentLyricsBackgroundMode() == SGCanvasLyricsBackgroundBlurredCanvas) && _currentAsset != nil;
    BOOL occludedByLyrics = !wantsBlurredLyrics && (_fullscreenLyricsOccluding || _inlineLyricsOccluding);

    if (!audioPlaying || occludedByLyrics || !_currentAsset) {
        [self detachAllSurfaces];
        [self pausePlaybackOnly];
        return;
    }

    // Determine the SINGLE active visible surface role by priority (never decode multiple streams).
    // Allow Now Playing to attach immediately during its open transition when this track already
    // has a verified Canvas so reopening Now Playing shows Canvas on frame 0 with zero static flash.
    BOOL allowNPNow = !_transitioning || [self hasCachedReadyCanvasForCurrentTrack];
    BOOL inSettings = isSettingsScreenTopmost();
    NSInteger chosenRole = -1;
    if (_fullscreenLyricsOccluding && wantsBlurredLyrics &&
        _surfaceVisible[SGCanvasSurfaceFullscreenLyrics] && _surfaceLayers[SGCanvasSurfaceFullscreenLyrics]) {
        chosenRole = SGCanvasSurfaceFullscreenLyrics;
    } else if (!_fullscreenLyricsOccluding &&
               _surfaceVisible[SGCanvasSurfaceNowPlaying] && _surfaceLayers[SGCanvasSurfaceNowPlaying] && allowNPNow) {
        chosenRole = SGCanvasSurfaceNowPlaying;
    } else if (!_fullscreenLyricsOccluding && !inSettings &&
               _surfaceVisible[SGCanvasSurfaceQueue] && _surfaceLayers[SGCanvasSurfaceQueue] &&
               SGCanvasQueueEnabled() && [self assetEligibleForThumbnail:_currentAsset]) {
        chosenRole = SGCanvasSurfaceQueue;
    } else if (!_fullscreenLyricsOccluding && !inSettings &&
               _surfaceVisible[SGCanvasSurfaceMiniBar] && _surfaceLayers[SGCanvasSurfaceMiniBar] &&
               SGCanvasMiniBarEnabled() && [self assetEligibleForThumbnail:_currentAsset]) {
        chosenRole = SGCanvasSurfaceMiniBar;
    }

    if (chosenRole < 0) {
        [self detachAllSurfaces];
        [self pausePlaybackOnly];
        return;
    }

    BOOL fullScreen = (chosenRole == SGCanvasSurfaceNowPlaying || chosenRole == SGCanvasSurfaceFullscreenLyrics);
    SGCanvasCache *cache = [SGCanvasCache shared];
    NSURL *targetURL = nil;
    if (fullScreen) {
        // Always play local cached full-res .mp4 FIRST (instant, zero re-buffering); stream remote while caching.
        NSURL *localFull = [cache localFullTallURLForAsset:_currentAsset] ?: [cache localFullSquareURLForAsset:_currentAsset];
        targetURL = localFull ?: (_currentAsset.tallURL ?: _currentAsset.squareURL);
    } else {
        // Strictly play ONLY the tiny 144x144 local square proxy .mp4 for Mini Bar & Queue thumbnails
        // (never spin up a full-res 1080p/720p decoder for tiny ~44pt thumbnails).
        targetURL = [cache localProxy144URLForAsset:_currentAsset];
        if (!targetURL) {
            if (SGCanvasCacheEnabled()) {
                [cache cacheFullAndProxyForAsset:_currentAsset forcePin:NO completion:nil];
            } else {
                [cache cacheProxy144OnlyForAsset:_currentAsset completion:nil];
            }
            [self detachAllSurfaces];
            [self pausePlaybackOnly];
            return;
        }
    }

    if (!targetURL) {
        [self detachAllSurfaces];
        [self pausePlaybackOnly];
        return;
    }

    [self ensureDecoderLoadedForURL:targetURL fullScreen:fullScreen];

    // Attach shared player ONLY to `chosenRole` (and its optional lightweight mirror companion) and detach all others.
    for (int i = 0; i < kCanvasSurfaceCount; i++) {
        AVPlayerLayer *layer = _surfaceLayers[i];
        AVPlayerLayer *comp = _companionLayers[i];
        if (i == chosenRole && layer) {
            if (layer.player != _queuePlayer) layer.player = _queuePlayer;
            if (comp && comp.player != _queuePlayer) comp.player = _queuePlayer;
            _surfaceAttached[i] = YES;
            [self observeReadyLayer:layer];
        } else {
            if (layer && layer.player != nil) layer.player = nil;
            if (comp && comp.player != nil) comp.player = nil;
            _surfaceAttached[i] = NO;
        }
    }

    [self disableAudioTracksOnItem:_queuePlayer.currentItem];
    if (_queuePlayer.rate == 0.0f) {
        [_queuePlayer play];
    }
    _isPlaying = YES;
    [self publishTelemetryAndNotify];
}

#pragma mark - KVO & Telemetry

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == kPlayerCurrentItemCtx) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (object != self->_queuePlayer) return;
            AVPlayerItem *cur = self->_queuePlayer.currentItem;
            if (cur) {
                cur.preferredMaximumResolution = self->_loadedFullScreenCap ? CGSizeMake(540.0, 960.0) : CGSizeMake(180.0, 180.0);
                cur.preferredPeakBitRate = self->_loadedFullScreenCap ? 1200000.0 : 200000.0;
                cur.preferredForwardBufferDuration = 1.5;
                [self observeCurrentItem:cur];
            } else {
                [self stopObservingCurrentItem];
            }
        });
        return;
    }
    if (context == kPlayerTimeControlCtx) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (object != self->_queuePlayer || !self->_isPlaying) return;
            AVPlayerTimeControlStatus st = self->_queuePlayer.timeControlStatus;
            if (st == AVPlayerTimeControlStatusPlaying) {
                self->_recoveryAttempts = 0;
            } else if (st == AVPlayerTimeControlStatusPaused && self->_playerItemReady) {
                // Unexpected pause while visible & playing (e.g. interruption/route quirk): recover cleanly.
                [self scheduleRecoveryWithReason:@"unexpected-pause" rebuild:NO];
            }
        });
        return;
    }
    if (context == kItemStatusCtx) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (object != self->_observedCurrentItem) return;
            AVPlayerItem *item = (AVPlayerItem *)object;
            if (item.status == AVPlayerItemStatusReadyToPlay) {
                self->_playerItemReady = YES;
                [self disableAudioTracksOnItem:item];
                [self publishTelemetryAndNotify];
            } else if (item.status == AVPlayerItemStatusFailed) {
                SGLog(@"canvas: AVPlayerItem failed: %@", item.error.localizedDescription);
                [self scheduleRecoveryWithReason:@"item-failed" rebuild:YES];
            }
        });
        return;
    }
    if (context == kItemSizeCtx) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (object != self->_observedCurrentItem) return;
            CGSize sz = ((AVPlayerItem *)object).presentationSize;
            if (sz.width > 0 && sz.height > 0) {
                self->_videoSize = sz;
                if (self->_surfaceAttached[SGCanvasSurfaceMiniBar] && !self->_currentAsset.squareURL && MIN(sz.width, sz.height) >= 900.0) {
                    [self reconcilePlaybackState];
                    return;
                }
                [self publishTelemetryAndNotify];
            }
        });
        return;
    }
    if (context == kItemTracksCtx) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (object != self->_observedCurrentItem) return;
            [self disableAudioTracksOnItem:(AVPlayerItem *)object];
        });
        return;
    }
    if (context == kLayerReadyCtx) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (object != self->_observedReadyLayer) return;
            self->_layerReadyForDisplay = ((AVPlayerLayer *)object).isReadyForDisplay;
            if (self->_layerReadyForDisplay) {
                self->_playerItemReady = YES;
                [self markCurrentTrackVerifiedReady];
            }
            [self publishTelemetryAndNotify];
        });
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)publishTelemetryAndNotify {
    int32_t surfaces = 0;
    for (int i = 0; i < kCanvasSurfaceCount; i++) {
        if (_surfaceAttached[i]) surfaces++;
    }
    BOOL active = _isPlaying && surfaces > 0;
    BOOL fsActive = [self isFullScreenNowPlayingActive];
    BOOL ready = [self isReadyToDisplay];
    int32_t src = (int32_t)(_currentAsset ? _currentAsset.sourceKind : SGCanvasSourceNone);
    int32_t vw = (int32_t)llround(_videoSize.width);
    int32_t vh = (int32_t)llround(_videoSize.height);
    if (active && vw == 0 && _queuePlayer.currentItem) {
        CGSize sz = _queuePlayer.currentItem.presentationSize;
        vw = (int32_t)llround(sz.width);
        vh = (int32_t)llround(sz.height);
    }
    int32_t matchPct = _currentAsset ? (int32_t)_currentAsset.coverMatchPercent : -1;
    NSString *curURI = _currentAsset.trackURI ?: @"";

    SGTelemetryCanvasSetState(active, fsActive, src, vw, vh, surfaces, matchPct);

    BOOL unchanged = _hasPublishedTelemetry
        && _lastPubActive == active
        && _lastPubFS == fsActive
        && _lastPubReady == ready
        && _lastPubSrc == src
        && _lastPubW == vw
        && _lastPubH == vh
        && _lastPubSurfaces == surfaces
        && _lastPubMatch == matchPct
        && [_lastPubURI isEqualToString:curURI];
    if (unchanged) return;

    _hasPublishedTelemetry = YES;
    _lastPubActive = active;
    _lastPubFS = fsActive;
    _lastPubReady = ready;
    _lastPubSrc = src;
    _lastPubW = vw;
    _lastPubH = vh;
    _lastPubSurfaces = surfaces;
    _lastPubMatch = matchPct;
    _lastPubURI = [curURI copy];
    [NSNotificationCenter.defaultCenter postNotificationName:SGCanvasDidUpdateNotification object:self];
}

@end

// Initialize manager lazily on first playback state event so cold launch cost is near zero.
__attribute__((constructor)) static void sg_canvasInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (SGCanvasEnabled()) {
            [SGCanvasManager shared];
        }
    });
}

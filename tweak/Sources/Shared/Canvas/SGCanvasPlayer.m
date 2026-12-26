// Single shared AVQueuePlayer + AVPlayerLooper Canvas playback engine.
//
// Strict thermal & memory guardrails:
//   - Strictly ONE AVQueuePlayer + AVPlayerLooper process-wide; lightweight AVPlayerLayers are
//     attached only to the single currently visible eligible surface (Now Playing OR Queue OR Mini Bar).
//   - Caps HLS/MP4 resolution (max 720p Now Playing, 360p thumbnail) and peak bitrate (2 Mbps / 600 kbps).
//   - Audio tracks explicitly disabled + player muted + preventsDisplaySleepDuringVideoPlayback = NO.
//   - Immediately pauses / tears down on audio pause, background, screen lock, Lyrics occlusion,
//     or SGPowerIsThrottled().
//   - Publishes SGTelemetryCanvasSetState(..., fullScreenActive, ...) so SGRFluidArtworkView
//     immediately pauses its Metal shader whenever full-bleed Canvas video is actively rendering.
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Canvas.h"
#import "SGCanvasFetcher.h"
#import "SGCanvasCoverMatcher.h"

NSNotificationName const SGCanvasDidUpdateNotification = @"spotifyglass.canvas.didUpdate";
NSNotificationName const SGCanvasSettingsDidChangeNotification = @"spotifyglass.canvas.settingsDidChange";

static void *kPlayerCurrentItemCtx = &kPlayerCurrentItemCtx;
static void *kItemStatusCtx = &kItemStatusCtx;
static void *kItemSizeCtx = &kItemSizeCtx;
static void *kItemTracksCtx = &kItemTracksCtx;
static void *kLayerReadyCtx = &kLayerReadyCtx;

BOOL SGCanvasEnabled(void) {
    return SGFlag(SGKeyCanvasEnabled, YES);
}

SGCanvasSourcePriority SGCanvasCurrentPriority(void) {
    NSInteger v = SGInt(SGKeyCanvasSourcePriority, SGCanvasPriorityAppleFirst);
    if (v < SGCanvasPriorityAppleFirst || v > SGCanvasPrioritySpotifyOnly) return SGCanvasPriorityAppleFirst;
    return (SGCanvasSourcePriority)v;
}

BOOL SGCanvasMiniBarEnabled(void) {
    return SGCanvasEnabled() && SGFlag(SGKeyCanvasMiniBar, YES);
}

BOOL SGCanvasQueueEnabled(void) {
    return SGCanvasEnabled() && SGFlag(SGKeyCanvasQueue, YES);
}

NSString *SGCanvasSummary(void) {
    if (!SGCanvasEnabled()) return @"Off";
    switch (SGCanvasCurrentPriority()) {
        case SGCanvasPriorityAppleFirst:   return @"Apple first";
        case SGCanvasPrioritySpotifyFirst: return @"Spotify first";
        case SGCanvasPriorityAppleOnly:    return @"Apple only";
        case SGCanvasPrioritySpotifyOnly:  return @"Spotify only";
    }
    return @"On";
}

@interface SGCanvasManager () <SGPlayerStateObserver>
@end

@implementation SGCanvasManager {
    // Strictly ONE shared decoder process-wide.
    AVQueuePlayer *_queuePlayer;
    AVPlayerLooper *_looper;
    AVPlayerItem *_templateItem;
    __weak AVPlayerItem *_observedCurrentItem;
    NSURL *_loadedURL;
    BOOL _loadedFullScreenCap;

    // Registered surface layers (weak) + visibility flags indexed by SGCanvasSurfaceRole (0..2).
    __weak AVPlayerLayer *_surfaceLayers[3];
    BOOL _surfaceVisible[3];
    BOOL _surfaceAttached[3];
    __weak AVPlayerLayer *_observedReadyLayer;

    SGCanvasAsset *_currentAsset;
    NSString *_currentTrackURI;
    UIImage *_currentStaticCover;
    NSString *_currentStaticCoverURI;

    BOOL _fullscreenLyricsOccluding;
    BOOL _inlineLyricsOccluding;
    BOOL _transitioning;
    BOOL _screenLocked;
    BOOL _playerItemReady;
    BOOL _layerReadyForDisplay;
    BOOL _isPlaying;
    CGSize _videoSize;
}

+ (instancetype)shared {
    static SGCanvasManager *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SGCanvasManager new]; });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(appWillResignOrBackground) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(screenDidLock) name:UIApplicationProtectedDataWillBecomeUnavailable object:nil];
    [nc addObserver:self selector:@selector(screenDidUnlock) name:UIApplicationProtectedDataDidBecomeAvailable object:nil];
    [nc addObserver:self selector:@selector(powerThrottleChanged) name:SGPowerThrottleDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(memoryWarning) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    SGAddPlayerStateObserver(self);
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self teardownDecoder];
}

#pragma mark - Properties

- (SGCanvasAsset *)currentAsset { return _currentAsset; }
- (BOOL)isPlaying { return _isPlaying; }
- (BOOL)isReadyToDisplay { return _playerItemReady && (_layerReadyForDisplay || _videoSize.width > 0); }

- (BOOL)isFullScreenNowPlayingActive {
    return _isPlaying && _surfaceAttached[SGCanvasSurfaceNowPlaying] && [self isReadyToDisplay];
}

- (BOOL)isRoleActiveAndReady:(SGCanvasSurfaceRole)role {
    if (role < 0 || role > 2) return NO;
    return _isPlaying && _surfaceAttached[role] && [self isReadyToDisplay];
}

#pragma mark - Surface Registration & Occlusion State

- (void)registerSurface:(AVPlayerLayer *)layer role:(SGCanvasSurfaceRole)role {
    if (role < 0 || role > 2) return;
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
    if (role < 0 || role > 2) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self unregisterSurfaceForRole:role]; });
        return;
    }
    AVPlayerLayer *old = _surfaceLayers[role];
    if (old) {
        if (old == _observedReadyLayer) [self stopObservingReadyLayer];
        old.player = nil;
    }
    _surfaceLayers[role] = nil;
    _surfaceVisible[role] = NO;
    _surfaceAttached[role] = NO;
    [self reconcilePlaybackState];
}

- (void)setSurfaceVisible:(BOOL)visible role:(SGCanvasSurfaceRole)role {
    if (role < 0 || role > 2) return;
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
    [NSNotificationCenter.defaultCenter postNotificationName:SGCanvasSettingsDidChangeNotification object:nil];
    if (!SGCanvasEnabled()) {
        [[SGCanvasFetcher shared] cancelCurrentFetch];
        [[SGCanvasCoverMatcher shared] cancelPending];
        _currentAsset = nil;
        [self teardownDecoder];
        [self publishTelemetryAndNotify];
        return;
    }
    // Re-fetch current track under updated source priority if needed.
    SPTPlayerState *state = SGPlayerState();
    _currentTrackURI = nil;
    if (state) [self playerStateDidChange:state];
    else [self reconcilePlaybackState];
}

#pragma mark - Lifecycle & Guardrails

- (void)appWillResignOrBackground {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self pausePlaybackOnly];
    });
}

- (void)appDidBackground {
    dispatch_async(dispatch_get_main_queue(), ^{
        // Full decoder teardown on background so iOS reclaims VideoToolbox memory immediately.
        [self teardownDecoder];
        [self publishTelemetryAndNotify];
    });
}

- (void)appDidBecomeActive {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_screenLocked = NO;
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

#pragma mark - Player State Tracking

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self playerStateDidChange:state]; });
        return;
    }
    if (!SGCanvasEnabled()) {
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
        _currentTrackURI = [uri copy];
        _currentAsset = nil;
        [[SGCanvasCoverMatcher shared] cancelPending];
        [self teardownDecoder];
        [self publishTelemetryAndNotify];

        if (!SGAppIsBackgrounded() && !_screenLocked && !SGPowerIsThrottled()) {
            NSString *wantedURI = [uri copy];
            [[SGCanvasFetcher shared] fetchForTrack:track priority:SGCanvasCurrentPriority() completion:^(SGCanvasAsset *asset) {
                if (![wantedURI isEqualToString:self->_currentTrackURI]) return;
                self->_currentAsset = asset;
                [self evaluateCoverMatchIfNeeded];
                [self reconcilePlaybackState];
            }];
        }
        return;
    }

    // Track stayed same, but playback may have paused/resumed or metadata arrived after cold start.
    if (uri.length && !_currentAsset && !state.isPaused && !SGAppIsBackgrounded() && !_screenLocked && !SGPowerIsThrottled()) {
        // Retry once if spclient headers arrived after the first track event.
        static NSString *retriedURI;
        if (![retriedURI isEqualToString:uri]) {
            retriedURI = [uri copy];
            NSString *wantedURI = [uri copy];
            [[SGCanvasFetcher shared] fetchForTrack:track priority:SGCanvasCurrentPriority() completion:^(SGCanvasAsset *asset) {
                if (![wantedURI isEqualToString:self->_currentTrackURI]) return;
                if (asset) {
                    self->_currentAsset = asset;
                    [self evaluateCoverMatchIfNeeded];
                    [self reconcilePlaybackState];
                }
            }];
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
    if (_observedReadyLayer == layer) return;
    [self stopObservingReadyLayer];
    if (!layer) return;
    _observedReadyLayer = layer;
    _layerReadyForDisplay = layer.isReadyForDisplay;
    [layer addObserver:self forKeyPath:@"readyForDisplay" options:NSKeyValueObservingOptionNew context:kLayerReadyCtx];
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
    for (int i = 0; i < 3; i++) {
        AVPlayerLayer *layer = _surfaceLayers[i];
        if (layer && layer.player != nil) layer.player = nil;
        _surfaceAttached[i] = NO;
    }
    _layerReadyForDisplay = NO;
}

- (void)pausePlaybackOnly {
    if (_queuePlayer && _isPlaying) {
        [_queuePlayer pause];
    }
    _isPlaying = NO;
    [self publishTelemetryAndNotify];
}

- (void)teardownDecoder {
    [self detachAllSurfaces];
    [self stopObservingCurrentItem];
    if (_queuePlayer) {
        @try { [_queuePlayer removeObserver:self forKeyPath:@"currentItem" context:kPlayerCurrentItemCtx]; } @catch (__unused NSException *e) {}
    }
    if (_looper) {
        [_looper disableLooping];
        _looper = nil;
    }
    if (_queuePlayer) {
        [_queuePlayer pause];
        [_queuePlayer removeAllItems];
        _queuePlayer = nil;
    }
    _templateItem = nil;
    _loadedURL = nil;
    _loadedFullScreenCap = NO;
    _playerItemReady = NO;
    _layerReadyForDisplay = NO;
    _isPlaying = NO;
    _videoSize = CGSizeZero;
}

- (void)ensureDecoderLoadedForURL:(NSURL *)url fullScreen:(BOOL)fullScreen {
    if (!url) {
        [self teardownDecoder];
        return;
    }
    if (_queuePlayer && _loadedURL && [_loadedURL isEqual:url]) {
        // Update resolution/bitrate caps live if switching between Now Playing and Thumbnail mode.
        if (_loadedFullScreenCap != fullScreen && _templateItem) {
            _loadedFullScreenCap = fullScreen;
            CGSize maxRes = fullScreen ? CGSizeMake(720.0, 1280.0) : CGSizeMake(360.0, 360.0);
            double peakBitrate = fullScreen ? 2000000.0 : 600000.0;
            _templateItem.preferredMaximumResolution = maxRes;
            _templateItem.preferredPeakBitRate = peakBitrate;
            AVPlayerItem *cur = _queuePlayer.currentItem;
            if (cur) {
                cur.preferredMaximumResolution = maxRes;
                cur.preferredPeakBitRate = peakBitrate;
            }
        }
        return;
    }

    // Tear down any previous looper/item cleanly before creating the new single-decoder stream.
    [self teardownDecoder];

    AVURLAsset *avAsset = [AVURLAsset URLAssetWithURL:url options:@{
        AVURLAssetPreferPreciseDurationAndTimingKey: @NO,
    }];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:avAsset];
    item.preferredMaximumResolution = fullScreen ? CGSizeMake(720.0, 1280.0) : CGSizeMake(360.0, 360.0);
    item.preferredPeakBitRate = fullScreen ? 2000000.0 : 600000.0;
    item.preferredForwardBufferDuration = 3.0;
    item.canUseNetworkResourcesForLiveStreamingWhilePaused = NO;

    AVQueuePlayer *qp = [AVQueuePlayer queuePlayerWithItems:@[]];
    qp.muted = YES;
    qp.volume = 0.0f;
    qp.allowsExternalPlayback = NO;
    qp.preventsDisplaySleepDuringVideoPlayback = NO;
    qp.automaticallyWaitsToMinimizeStalling = NO;
    qp.actionAtItemEnd = AVPlayerActionAtItemEndNone;

    _queuePlayer = qp;
    _templateItem = item;
    _loadedURL = url;
    _loadedFullScreenCap = fullScreen;
    _playerItemReady = NO;
    _videoSize = CGSizeZero;

    [qp addObserver:self forKeyPath:@"currentItem" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:kPlayerCurrentItemCtx];
    _looper = [AVPlayerLooper playerLooperWithPlayer:qp templateItem:item];
    if (qp.currentItem) {
        [self observeCurrentItem:qp.currentItem];
    }
}

- (void)reconcilePlaybackState {
    SPTPlayerState *state = SGPlayerState();
    BOOL front = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive && !_screenLocked;
    BOOL audioPlaying = (state != nil && !state.isPaused && state.isPlaying);
    BOOL featureOK = SGCanvasEnabled() && !SGPowerIsThrottled() && !UIAccessibilityIsReduceMotionEnabled();
    BOOL occludedByLyrics = _fullscreenLyricsOccluding || _inlineLyricsOccluding;

    // Hard stop & teardown when feature is off, backgrounded, locked, or thermally throttled.
    if (!featureOK || !front) {
        [self teardownDecoder];
        [self publishTelemetryAndNotify];
        return;
    }

    // Immediate pause when audio pauses, Lyrics occlude player, or no asset is available.
    if (!audioPlaying || occludedByLyrics || !_currentAsset) {
        [self detachAllSurfaces];
        [self pausePlaybackOnly];
        return;
    }

    // Determine the SINGLE active visible surface by priority (never decode multiple streams).
    NSInteger chosenRole = -1;
    if (_surfaceVisible[SGCanvasSurfaceNowPlaying] && _surfaceLayers[SGCanvasSurfaceNowPlaying] && !_transitioning) {
        chosenRole = SGCanvasSurfaceNowPlaying;
    } else if (_surfaceVisible[SGCanvasSurfaceQueue] && _surfaceLayers[SGCanvasSurfaceQueue] &&
               SGCanvasQueueEnabled() && _currentAsset.coverMatched) {
        chosenRole = SGCanvasSurfaceQueue;
    } else if (_surfaceVisible[SGCanvasSurfaceMiniBar] && _surfaceLayers[SGCanvasSurfaceMiniBar] &&
               SGCanvasMiniBarEnabled() && _currentAsset.coverMatched) {
        chosenRole = SGCanvasSurfaceMiniBar;
    }

    if (chosenRole < 0) {
        [self detachAllSurfaces];
        [self pausePlaybackOnly];
        return;
    }

    BOOL fullScreen = (chosenRole == SGCanvasSurfaceNowPlaying);
    // Use 3:4 motionDetailTall for Now Playing when available; use 1:1 motionDetailSquare for thumbnails
    // (preserving an already-loaded stream across NP <-> MiniBar switches to avoid rebuffer flashes).
    NSURL *targetURL = nil;
    if (fullScreen) {
        targetURL = _currentAsset.tallURL ?: _currentAsset.squareURL;
    } else {
        if (_loadedURL && ([_loadedURL isEqual:_currentAsset.squareURL] || [_loadedURL isEqual:_currentAsset.tallURL])) {
            targetURL = _loadedURL;
        } else {
            targetURL = _currentAsset.squareURL ?: _currentAsset.tallURL;
        }
    }

    if (!targetURL) {
        [self detachAllSurfaces];
        [self pausePlaybackOnly];
        return;
    }

    [self ensureDecoderLoadedForURL:targetURL fullScreen:fullScreen];

    // Attach shared player ONLY to `chosenRole` and detach all others.
    for (int i = 0; i < 3; i++) {
        AVPlayerLayer *layer = _surfaceLayers[i];
        if (i == chosenRole && layer) {
            if (layer.player != _queuePlayer) layer.player = _queuePlayer;
            _surfaceAttached[i] = YES;
            [self observeReadyLayer:layer];
        } else {
            if (layer && layer.player != nil) layer.player = nil;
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
                cur.preferredMaximumResolution = self->_loadedFullScreenCap ? CGSizeMake(720.0, 1280.0) : CGSizeMake(360.0, 360.0);
                cur.preferredPeakBitRate = self->_loadedFullScreenCap ? 2000000.0 : 600000.0;
                cur.preferredForwardBufferDuration = 3.0;
                [self observeCurrentItem:cur];
            } else {
                [self stopObservingCurrentItem];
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
                [self teardownDecoder];
                [self publishTelemetryAndNotify];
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
            if (self->_layerReadyForDisplay) self->_playerItemReady = YES;
            [self publishTelemetryAndNotify];
        });
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)publishTelemetryAndNotify {
    int32_t surfaces = 0;
    for (int i = 0; i < 3; i++) {
        if (_surfaceAttached[i]) surfaces++;
    }
    BOOL active = _isPlaying && surfaces > 0;
    BOOL fsActive = [self isFullScreenNowPlayingActive];
    int32_t src = (int32_t)(_currentAsset ? _currentAsset.sourceKind : SGCanvasSourceNone);
    int32_t vw = (int32_t)llround(_videoSize.width);
    int32_t vh = (int32_t)llround(_videoSize.height);
    if (active && vw == 0 && _queuePlayer.currentItem) {
        CGSize sz = _queuePlayer.currentItem.presentationSize;
        vw = (int32_t)llround(sz.width);
        vh = (int32_t)llround(sz.height);
    }
    int32_t matchPct = _currentAsset ? (int32_t)_currentAsset.coverMatchPercent : -1;

    SGTelemetryCanvasSetState(active, fsActive, src, vw, vh, surfaces, matchPct);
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

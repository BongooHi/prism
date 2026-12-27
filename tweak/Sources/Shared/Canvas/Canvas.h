// Animated Artwork / Canvas (Apple Music HLS motionDetailSquare & motionDetailTall + Direct Spotify Canvas).
//
// Thermal, Cache & Lock Screen architecture:
//   - Dual-tier persistent disk cache (SGCanvasCache):
//       1) Full-res local .mp4 (Now Playing & iOS 26+ Lock Screen MPMediaItemAnimatedArtwork ONLY).
//       2) Tiny 144x144, 15 fps, ~100 KB muted square proxy .mp4 (Mini Bar & Queue ONLY).
//   - Single shared AVQueuePlayer for Now Playing / Mini Bar / Active Queue / Blurred Lyrics,
//     always playing local cached files first with automatic stall/route/error recovery.
//   - Optional bounded 144x144 proxy animations for unplayed upcoming Queue rows.
//   - Pauses SGRFluidArtwork Metal shader automatically while full-bleed Canvas renders.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

@class SGModRow;

#define SGKeyCanvasEnabled          @"spotifyglass.canvas.enabled"
#define SGKeyCanvasSourcePriority   @"spotifyglass.canvas.sourcePriority"   // legacy int; migrated to SGKeyCanvasSourceOrder
#define SGKeyCanvasSourceOrder      @"spotifyglass.canvas.sourceOrder"      // NSArray<NSString *> of enabled keys
#define SGKeyCanvasMiniBar          @"spotifyglass.canvas.miniBar"
#define SGKeyCanvasQueue            @"spotifyglass.canvas.queue"
#define SGKeyCanvasQueueUpcoming    @"spotifyglass.canvas.queueUpcoming"
#define SGKeyCanvasThumbnailMode    @"spotifyglass.canvas.thumbnailMode"
#define SGKeyCanvasLyricsBackground @"spotifyglass.canvas.lyricsBackground"
#define SGKeyCanvasLockScreen       @"spotifyglass.canvas.lockScreen"
#define SGKeyCanvasCacheEnabled     @"spotifyglass.canvas.cacheEnabled"
#define SGKeyCanvasCacheLimitMB     @"spotifyglass.canvas.cacheLimitMB"

extern NSString *const SGCanvasSourceKeyAppleMusic;
extern NSString *const SGCanvasSourceKeySpotify;

typedef NS_ENUM(NSInteger, SGCanvasSourcePriority) {
    SGCanvasPriorityAppleFirst   = 0,
    SGCanvasPrioritySpotifyFirst = 1,
    SGCanvasPriorityAppleOnly    = 2,
    SGCanvasPrioritySpotifyOnly  = 3,
};

typedef NS_ENUM(NSInteger, SGCanvasSourceKind) {
    SGCanvasSourceNone       = 0,
    SGCanvasSourceAppleMusic = 1,
    SGCanvasSourceSpotify    = 2,
};

typedef NS_ENUM(NSInteger, SGCanvasSurfaceRole) {
    SGCanvasSurfaceNowPlaying       = 0,
    SGCanvasSurfaceMiniBar          = 1,
    SGCanvasSurfaceQueue            = 2,
    SGCanvasSurfaceFullscreenLyrics = 3,
};

typedef NS_ENUM(NSInteger, SGCanvasThumbnailMode) {
    SGCanvasThumbnailStrict = 0, // Cover-matched only (Apple 1:1 auto; Spotify must pass visual check)
    SGCanvasThumbnailAlways = 1, // Always animate any available Canvas/animated artwork
};

typedef NS_ENUM(NSInteger, SGCanvasLyricsBackgroundMode) {
    SGCanvasLyricsBackgroundMoving        = 0, // SGRFluidArtwork Metal shader behind lyrics
    SGCanvasLyricsBackgroundBlurredCanvas = 1, // Active Canvas video with full-screen blur + dark scrim
};

extern NSNotificationName const SGCanvasDidUpdateNotification;
extern NSNotificationName const SGCanvasSettingsDidChangeNotification;
extern NSNotificationName const SGCanvasCacheDidUpdateNotification;

@interface SGCanvasAsset : NSObject
@property (nonatomic, copy) NSString *trackURI;
@property (nonatomic, copy) NSString *trackID;
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic) SGCanvasSourceKind sourceKind;
@property (nonatomic, strong) NSURL *tallURL;          // 3:4 motionDetailTall HLS or Spotify vertical MP4
@property (nonatomic, strong) NSURL *squareURL;        // 1:1 motionDetailSquare HLS (Apple Music)
@property (nonatomic, strong) NSURL *previewImageURL;
@property (nonatomic, strong) UIColor *bgColor;
@property (nonatomic) BOOL coverMatched;
@property (nonatomic) BOOL coverMatchEvaluated;
@property (nonatomic) NSInteger coverMatchPercent;     // -1 pending, 0..100 evaluated
@end

BOOL SGCanvasEnabled(void);
NSArray<NSString *> *SGCanvasEnabledSourceOrder(void);
void SGCanvasSetSourceOrder(NSArray<NSString *> *enabledOrder);
BOOL SGCanvasMiniBarEnabled(void);
BOOL SGCanvasQueueEnabled(void);
BOOL SGCanvasQueueUpcomingEnabled(void);
BOOL SGCanvasLockScreenEnabled(void);
BOOL SGCanvasCacheEnabled(void);
NSInteger SGCanvasCacheLimitMB(void); // 0 = Unlimited
SGCanvasThumbnailMode SGCanvasCurrentThumbnailMode(void);
SGCanvasLyricsBackgroundMode SGCanvasCurrentLyricsBackgroundMode(void);
NSString *SGCanvasSummary(void);
NSString *SGCanvasSourceOrderSummary(void);
UIViewController *SGCanvasSettingsPage(void);
UIViewController *SGCanvasSourcesPage(void);
SGModRow *SGCanvasLyricsBackgroundRow(void);

// Applies centered aspect-fill square framing (identity transform, 0.5/0.5 anchor, exact bounds & center)
// so compact thumbnails (Mini Bar, Queue) never appear offset, stretched, or letterboxed.
void SGCanvasLayoutSquareLayer(AVPlayerLayer *layer, UIView *hostView, CGFloat cornerRadius);

@interface SGCanvasManager : NSObject
+ (instancetype)shared;

@property (nonatomic, readonly) SGCanvasAsset *currentAsset;
@property (nonatomic, readonly) UIImage *currentStaticCover;
@property (nonatomic, readonly) BOOL isReadyToDisplay;
@property (nonatomic, readonly) BOOL isPlaying;
@property (nonatomic, readonly) BOOL isFullScreenNowPlayingActive;
@property (nonatomic, readonly) BOOL hasActiveCanvasForCurrentTrack;
@property (nonatomic, readonly) BOOL hasCachedReadyCanvasForCurrentTrack;

- (void)registerSurface:(AVPlayerLayer *)layer role:(SGCanvasSurfaceRole)role;
- (void)unregisterSurfaceForRole:(SGCanvasSurfaceRole)role;
// Optional companion layer (e.g. Now Playing stretched bottom edge mirror) bound to the exact same
// single AVQueuePlayer whenever `role` is attached. Never spawns a second decoder.
- (void)registerCompanionLayer:(AVPlayerLayer *)layer forRole:(SGCanvasSurfaceRole)role;
- (void)unregisterCompanionLayerForRole:(SGCanvasSurfaceRole)role;
- (void)setSurfaceVisible:(BOOL)visible role:(SGCanvasSurfaceRole)role;
// Synchronously attaches & primes the Now Playing surface before the first presentation frame so
// reopening Now Playing transitions straight into Canvas with zero static-cover flash.
- (void)prepareNowPlayingSurfaceForPresentation;

- (void)setFullscreenLyricsOccluding:(BOOL)occluding;
- (void)setInlineLyricsOccluding:(BOOL)occluding;
- (void)setPlayerTransitioning:(BOOL)transitioning;

// Supplies the static cover art for the current track so Spotify Canvas can be verified off-main
// for Mini Bar / Queue thumbnail eligibility in Strict mode and Lock Screen preview images.
- (void)provideStaticCoverImage:(UIImage *)image forTrackURI:(NSString *)trackURI;

- (BOOL)isRoleActiveAndReady:(SGCanvasSurfaceRole)role;
- (BOOL)isCurrentAssetPinned;
- (void)togglePinCurrentAssetWithCompletion:(void (^)(BOOL pinned))completion;
- (void)settingsDidChange;
@end

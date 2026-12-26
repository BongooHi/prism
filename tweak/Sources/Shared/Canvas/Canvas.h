// Animated Artwork / Canvas (Apple Music HLS motionDetailSquare & motionDetailTall + Direct Spotify Canvas).
//
// Thermal & memory architecture:
//   - Single shared AVQueuePlayer + AVPlayerLooper process-wide (zero duplicate decoders).
//   - Lightweight AVPlayerLayers attached only to the currently visible eligible surface.
//   - 720p / 2 Mbps cap for Now Playing, 360p / 600 kbps cap for thumbnail-only playback; audio disabled.
//   - Pauses SGRFluidArtwork Metal shader automatically while full-bleed Now Playing Canvas renders.
//   - Off-main cover similarity check gates Spotify Canvas in Mini Bar & Queue thumbnails.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

#define SGKeyCanvasEnabled        @"spotifyglass.canvas.enabled"
#define SGKeyCanvasSourcePriority @"spotifyglass.canvas.sourcePriority"
#define SGKeyCanvasMiniBar        @"spotifyglass.canvas.miniBar"
#define SGKeyCanvasQueue          @"spotifyglass.canvas.queue"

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
    SGCanvasSurfaceNowPlaying = 0,
    SGCanvasSurfaceMiniBar    = 1,
    SGCanvasSurfaceQueue      = 2,
};

extern NSNotificationName const SGCanvasDidUpdateNotification;
extern NSNotificationName const SGCanvasSettingsDidChangeNotification;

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
SGCanvasSourcePriority SGCanvasCurrentPriority(void);
BOOL SGCanvasMiniBarEnabled(void);
BOOL SGCanvasQueueEnabled(void);
NSString *SGCanvasSummary(void);
UIViewController *SGCanvasSettingsPage(void);

@interface SGCanvasManager : NSObject
+ (instancetype)shared;

@property (nonatomic, readonly) SGCanvasAsset *currentAsset;
@property (nonatomic, readonly) BOOL isReadyToDisplay;
@property (nonatomic, readonly) BOOL isPlaying;
@property (nonatomic, readonly) BOOL isFullScreenNowPlayingActive;

- (void)registerSurface:(AVPlayerLayer *)layer role:(SGCanvasSurfaceRole)role;
- (void)unregisterSurfaceForRole:(SGCanvasSurfaceRole)role;
- (void)setSurfaceVisible:(BOOL)visible role:(SGCanvasSurfaceRole)role;

- (void)setFullscreenLyricsOccluding:(BOOL)occluding;
- (void)setInlineLyricsOccluding:(BOOL)occluding;
- (void)setPlayerTransitioning:(BOOL)transitioning;

// Supplies the static cover art for the current track so Spotify Canvas can be verified off-main
// for Mini Bar / Queue thumbnail eligibility.
- (void)provideStaticCoverImage:(UIImage *)image forTrackURI:(NSString *)trackURI;

- (BOOL)isRoleActiveAndReady:(SGCanvasSurfaceRole)role;
- (void)settingsDidChange;
@end

// Lock-free atomic subsystem telemetry registry shared across all layers (Core <- Shared / Redesigned).
// Hot paths (Metal draw, CoreAudio render, Spicy display link, AVPlayer, Lyrics I/O) only perform
// relaxed atomic stores/increments so overhead is effectively zero even when Resource Monitor is OFF.
#import <Foundation/Foundation.h>
#import <stdint.h>

typedef NS_ENUM(NSInteger, SGTelemetryHapticsMode) {
    SGTelemetryHapticsOff = 0,
    SGTelemetryHapticsIdle = 1,
    SGTelemetryHapticsCustom5Band = 2,
    SGTelemetryHapticsAppleNative = 3,
};

typedef NS_ENUM(NSInteger, SGTelemetryCanvasSource) {
    SGTelemetryCanvasSourceNone = 0,
    SGTelemetryCanvasSourceAppleMusic = 1,
    SGTelemetryCanvasSourceSpotify = 2,
};

typedef NS_ENUM(NSInteger, SGTelemetryLockScreenStatus) {
    SGTelemetryLockScreenIdle = 0,
    SGTelemetryLockScreenWaiting = 1,
    SGTelemetryLockScreenOK = 2,
    SGTelemetryLockScreenNil = 3,
    SGTelemetryLockScreenError = 4,
};

typedef NS_ENUM(NSInteger, SGTelemetryLockScreenCodec) {
    SGTelemetryLockScreenCodecUnknown = 0,
    SGTelemetryLockScreenCodecH264 = 1,
    SGTelemetryLockScreenCodecHEVC = 2,
    SGTelemetryLockScreenCodecOther = 3,
};

typedef struct {
    // SGRFluidArtwork (Metal shader)
    int32_t fluidActiveViews;
    int32_t fluidTargetFPS;
    BOOL fluidPausedForCanvas;
    uint64_t fluidFrameCount;

    // Canvas (shared AVQueuePlayer)
    BOOL canvasActive;
    BOOL canvasFullScreenActive;
    int32_t canvasSource;
    int32_t canvasVideoWidth;
    int32_t canvasVideoHeight;
    int32_t canvasAttachedSurfaces;
    int32_t canvasCoverMatchPercent; // -1 = N/A, 0..100 = similarity %

    // SGRSpicyLyricsView (CADisplayLink)
    BOOL spicyDisplayLinkActive;
    int32_t spicyActiveViews;
    uint64_t spicyFrameCount;

    // MusicHaptics + Audio tap
    int32_t hapticsMode;
    uint64_t audioRenderCallbacks;
    uint64_t hapticsParamSends;

    // Lyrics network + SQLite
    int32_t lyricsNetInFlight;
    uint64_t lyricsNetRequestsTotal;
    uint64_t lyricsSQLiteOpsTotal;

    // iOS 26+ Lock Screen MPMediaItemAnimatedArtwork
    BOOL lockScreenAPIPresent;
    BOOL lockScreenSupported1x1;
    BOOL lockScreenSupported3x4;
    BOOL lockScreenInjected1x1;
    BOOL lockScreenInjected3x4;
    uint32_t lockScreenPreviewCalls;
    uint32_t lockScreenVideoCalls;
    uint32_t lockScreenResultKB;
    int32_t lockScreenCodec;
    int32_t lockScreenStatus;
    int32_t lockScreenWidth;
    int32_t lockScreenHeight;
} SGSubsystemTelemetry;

// Posted on the main queue whenever full-bleed Now Playing Canvas rendering starts or stops,
// so SGRFluidArtworkView & SGRArtworkField pause GPU shaders immediately while video decodes.
extern NSNotificationName const SGCanvasFullScreenStateDidChangeNotification;

#ifdef __cplusplus
extern "C" {
#endif

// SGRFluidArtwork probes
void SGTelemetryFluidSetState(int32_t activeViews, int32_t targetFPS, BOOL pausedForCanvas);
void SGTelemetryFluidFrameRendered(void);

// Canvas AVPlayer probes + fast cross-layer check
void SGTelemetryCanvasSetState(BOOL active,
                               BOOL fullScreenActive,
                               int32_t sourceKind,
                               int32_t width,
                               int32_t height,
                               int32_t attachedSurfaces,
                               int32_t coverMatchPercent);
BOOL SGTelemetryCanvasIsFullScreenActive(void);

// SGRSpicyLyricsView probes
void SGTelemetrySpicySetDisplayLink(BOOL active, int32_t activeViews);
void SGTelemetrySpicyFrameTicked(void);

// MusicHaptics & CoreAudio probes
void SGTelemetryHapticsSetMode(int32_t mode);
void SGTelemetryHapticsNoteAudioBuffer(void);
void SGTelemetryHapticsNoteParamSend(void);

// Lyrics network & SQLite probes
void SGTelemetryLyricsNetBegan(void);
void SGTelemetryLyricsNetEnded(void);
void SGTelemetryLyricsSQLiteOp(void);

// Lock Screen MPMediaItemAnimatedArtwork probes
void SGTelemetryLockScreenSetSupported(BOOL apiPresent, BOOL sup1x1, BOOL sup3x4);
void SGTelemetryLockScreenSetInjected(BOOL inj1x1, BOOL inj3x4);
void SGTelemetryLockScreenNotePreviewCall(void);
void SGTelemetryLockScreenNoteVideoCall(int32_t status, uint32_t fileKB, int32_t codecKind);
void SGTelemetryLockScreenNoteVideoCallEx(int32_t status, uint32_t fileKB, int32_t codecKind, int32_t width, int32_t height, NSString *detail);
NSString *SGTelemetryLockScreenSummary(SGSubsystemTelemetry snap);

// Atomic snapshot read by Resource Monitor (~1 Hz, only when enabled).
SGSubsystemTelemetry SGTelemetrySnapshot(void);

#ifdef __cplusplus
}
#endif

#import <stdatomic.h>
#import "SGTelemetry.h"

NSNotificationName const SGCanvasFullScreenStateDidChangeNotification = @"spotifyglass.canvas.fullScreenStateDidChange";

static atomic_int_fast32_t sg_fluidActiveViews;
static atomic_int_fast32_t sg_fluidTargetFPS;
static atomic_bool sg_fluidPausedForCanvas;
static atomic_uint_fast64_t sg_fluidFrameCount;

static atomic_bool sg_canvasActive;
static atomic_bool sg_canvasFullScreenActive;
static atomic_int_fast32_t sg_canvasSource;
static atomic_int_fast32_t sg_canvasWidth;
static atomic_int_fast32_t sg_canvasHeight;
static atomic_int_fast32_t sg_canvasSurfaces;
static atomic_int_fast32_t sg_canvasMatchPct = -1;

static atomic_bool sg_spicyDLActive;
static atomic_int_fast32_t sg_spicyViews;
static atomic_uint_fast64_t sg_spicyFrameCount;

static atomic_int_fast32_t sg_hapticsMode;
static atomic_uint_fast64_t sg_audioCallbacks;
static atomic_uint_fast64_t sg_hapticsSends;

static atomic_int_fast32_t sg_lyricsNetInFlight;
static atomic_uint_fast64_t sg_lyricsNetTotal;
static atomic_uint_fast64_t sg_lyricsSQLiteOps;

void SGTelemetryFluidSetState(int32_t activeViews, int32_t targetFPS, BOOL pausedForCanvas) {
    atomic_store_explicit(&sg_fluidActiveViews, activeViews, memory_order_relaxed);
    atomic_store_explicit(&sg_fluidTargetFPS, targetFPS, memory_order_relaxed);
    atomic_store_explicit(&sg_fluidPausedForCanvas, (bool)pausedForCanvas, memory_order_relaxed);
}

void SGTelemetryFluidFrameRendered(void) {
    atomic_fetch_add_explicit(&sg_fluidFrameCount, 1, memory_order_relaxed);
}

void SGTelemetryCanvasSetState(BOOL active,
                               BOOL fullScreenActive,
                               int32_t sourceKind,
                               int32_t width,
                               int32_t height,
                               int32_t attachedSurfaces,
                               int32_t coverMatchPercent) {
    atomic_store_explicit(&sg_canvasActive, (bool)active, memory_order_relaxed);
    atomic_store_explicit(&sg_canvasSource, sourceKind, memory_order_relaxed);
    atomic_store_explicit(&sg_canvasWidth, width, memory_order_relaxed);
    atomic_store_explicit(&sg_canvasHeight, height, memory_order_relaxed);
    atomic_store_explicit(&sg_canvasSurfaces, attachedSurfaces, memory_order_relaxed);
    atomic_store_explicit(&sg_canvasMatchPct, coverMatchPercent, memory_order_relaxed);

    bool prevFS = atomic_exchange_explicit(&sg_canvasFullScreenActive, (bool)fullScreenActive, memory_order_acq_rel);
    if (prevFS != (bool)fullScreenActive) {
        if (NSThread.isMainThread) {
            [NSNotificationCenter.defaultCenter postNotificationName:SGCanvasFullScreenStateDidChangeNotification object:nil];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSNotificationCenter.defaultCenter postNotificationName:SGCanvasFullScreenStateDidChangeNotification object:nil];
            });
        }
    }
}

BOOL SGTelemetryCanvasIsFullScreenActive(void) {
    return (BOOL)atomic_load_explicit(&sg_canvasFullScreenActive, memory_order_acquire);
}

void SGTelemetrySpicySetDisplayLink(BOOL active, int32_t activeViews) {
    atomic_store_explicit(&sg_spicyDLActive, (bool)active, memory_order_relaxed);
    atomic_store_explicit(&sg_spicyViews, activeViews, memory_order_relaxed);
}

void SGTelemetrySpicyFrameTicked(void) {
    atomic_fetch_add_explicit(&sg_spicyFrameCount, 1, memory_order_relaxed);
}

void SGTelemetryHapticsSetMode(int32_t mode) {
    atomic_store_explicit(&sg_hapticsMode, mode, memory_order_relaxed);
}

void SGTelemetryHapticsNoteAudioBuffer(void) {
    atomic_fetch_add_explicit(&sg_audioCallbacks, 1, memory_order_relaxed);
}

void SGTelemetryHapticsNoteParamSend(void) {
    atomic_fetch_add_explicit(&sg_hapticsSends, 1, memory_order_relaxed);
}

void SGTelemetryLyricsNetBegan(void) {
    atomic_fetch_add_explicit(&sg_lyricsNetInFlight, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&sg_lyricsNetTotal, 1, memory_order_relaxed);
}

void SGTelemetryLyricsNetEnded(void) {
    int32_t prev = atomic_fetch_sub_explicit(&sg_lyricsNetInFlight, 1, memory_order_relaxed);
    if (prev <= 0) {
        atomic_store_explicit(&sg_lyricsNetInFlight, 0, memory_order_relaxed);
    }
}

void SGTelemetryLyricsSQLiteOp(void) {
    atomic_fetch_add_explicit(&sg_lyricsSQLiteOps, 1, memory_order_relaxed);
}

SGSubsystemTelemetry SGTelemetrySnapshot(void) {
    SGSubsystemTelemetry snap;
    snap.fluidActiveViews = atomic_load_explicit(&sg_fluidActiveViews, memory_order_relaxed);
    snap.fluidTargetFPS = atomic_load_explicit(&sg_fluidTargetFPS, memory_order_relaxed);
    snap.fluidPausedForCanvas = (BOOL)atomic_load_explicit(&sg_fluidPausedForCanvas, memory_order_relaxed);
    snap.fluidFrameCount = atomic_load_explicit(&sg_fluidFrameCount, memory_order_relaxed);

    snap.canvasActive = (BOOL)atomic_load_explicit(&sg_canvasActive, memory_order_relaxed);
    snap.canvasFullScreenActive = (BOOL)atomic_load_explicit(&sg_canvasFullScreenActive, memory_order_acquire);
    snap.canvasSource = atomic_load_explicit(&sg_canvasSource, memory_order_relaxed);
    snap.canvasVideoWidth = atomic_load_explicit(&sg_canvasWidth, memory_order_relaxed);
    snap.canvasVideoHeight = atomic_load_explicit(&sg_canvasHeight, memory_order_relaxed);
    snap.canvasAttachedSurfaces = atomic_load_explicit(&sg_canvasSurfaces, memory_order_relaxed);
    snap.canvasCoverMatchPercent = atomic_load_explicit(&sg_canvasMatchPct, memory_order_relaxed);

    snap.spicyDisplayLinkActive = (BOOL)atomic_load_explicit(&sg_spicyDLActive, memory_order_relaxed);
    snap.spicyActiveViews = atomic_load_explicit(&sg_spicyViews, memory_order_relaxed);
    snap.spicyFrameCount = atomic_load_explicit(&sg_spicyFrameCount, memory_order_relaxed);

    snap.hapticsMode = atomic_load_explicit(&sg_hapticsMode, memory_order_relaxed);
    snap.audioRenderCallbacks = atomic_load_explicit(&sg_audioCallbacks, memory_order_relaxed);
    snap.hapticsParamSends = atomic_load_explicit(&sg_hapticsSends, memory_order_relaxed);

    snap.lyricsNetInFlight = atomic_load_explicit(&sg_lyricsNetInFlight, memory_order_relaxed);
    snap.lyricsNetRequestsTotal = atomic_load_explicit(&sg_lyricsNetTotal, memory_order_relaxed);
    snap.lyricsSQLiteOpsTotal = atomic_load_explicit(&sg_lyricsSQLiteOps, memory_order_relaxed);
    return snap;
}

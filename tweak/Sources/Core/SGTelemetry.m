#import <os/lock.h>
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

static atomic_bool sg_lsAPIPresent;
static atomic_bool sg_lsSup1x1;
static atomic_bool sg_lsSup3x4;
static atomic_bool sg_lsInj1x1;
static atomic_bool sg_lsInj3x4;
static atomic_uint_fast32_t sg_lsPreviewCalls;
static atomic_uint_fast32_t sg_lsVideoCalls;
static atomic_uint_fast32_t sg_lsResultKB;
static atomic_int_fast32_t sg_lsCodec;
static atomic_int_fast32_t sg_lsStatus;
static atomic_int_fast32_t sg_lsWidth;
static atomic_int_fast32_t sg_lsHeight;
static os_unfair_lock sg_lsDetailLock = OS_UNFAIR_LOCK_INIT;
static NSString *sg_lsDetail;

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

void SGTelemetryLockScreenSetSupported(BOOL apiPresent, BOOL sup1x1, BOOL sup3x4) {
    atomic_store_explicit(&sg_lsAPIPresent, (bool)apiPresent, memory_order_relaxed);
    atomic_store_explicit(&sg_lsSup1x1, (bool)sup1x1, memory_order_relaxed);
    atomic_store_explicit(&sg_lsSup3x4, (bool)sup3x4, memory_order_relaxed);
}

void SGTelemetryLockScreenSetInjected(BOOL inj1x1, BOOL inj3x4) {
    atomic_store_explicit(&sg_lsInj1x1, (bool)inj1x1, memory_order_relaxed);
    atomic_store_explicit(&sg_lsInj3x4, (bool)inj3x4, memory_order_relaxed);
}

void SGTelemetryLockScreenNotePreviewCall(void) {
    atomic_fetch_add_explicit(&sg_lsPreviewCalls, 1, memory_order_relaxed);
}

void SGTelemetryLockScreenNoteVideoCallEx(int32_t status, uint32_t fileKB, int32_t codecKind, int32_t width, int32_t height, NSString *detail) {
    if (status == SGTelemetryLockScreenWaiting) {
        atomic_fetch_add_explicit(&sg_lsVideoCalls, 1, memory_order_relaxed);
    } else if (status == SGTelemetryLockScreenOK) {
        atomic_store_explicit(&sg_lsResultKB, fileKB, memory_order_relaxed);
        atomic_store_explicit(&sg_lsCodec, codecKind, memory_order_relaxed);
        atomic_store_explicit(&sg_lsWidth, width, memory_order_relaxed);
        atomic_store_explicit(&sg_lsHeight, height, memory_order_relaxed);
    } else {
        atomic_store_explicit(&sg_lsResultKB, 0, memory_order_relaxed);
        atomic_store_explicit(&sg_lsCodec, SGTelemetryLockScreenCodecUnknown, memory_order_relaxed);
        atomic_store_explicit(&sg_lsWidth, 0, memory_order_relaxed);
        atomic_store_explicit(&sg_lsHeight, 0, memory_order_relaxed);
    }
    atomic_store_explicit(&sg_lsStatus, status, memory_order_relaxed);
    if (detail != nil || status != SGTelemetryLockScreenWaiting) {
        os_unfair_lock_lock(&sg_lsDetailLock);
        sg_lsDetail = detail.length ? [detail copy] : nil;
        os_unfair_lock_unlock(&sg_lsDetailLock);
    }
}

void SGTelemetryLockScreenNoteVideoCall(int32_t status, uint32_t fileKB, int32_t codecKind) {
    SGTelemetryLockScreenNoteVideoCallEx(status, fileKB, codecKind, 0, 0, nil);
}

NSString *SGTelemetryLockScreenSummary(SGSubsystemTelemetry snap) {
    if (!snap.lockScreenAPIPresent) return @"Unavailable (pre-iOS 26)";
    NSString *keys = @"none";
    if (snap.lockScreenSupported1x1 && snap.lockScreenSupported3x4) keys = @"1x1,3x4";
    else if (snap.lockScreenSupported1x1) keys = @"1x1";
    else if (snap.lockScreenSupported3x4) keys = @"3x4";

    NSString *inj = (snap.lockScreenInjected1x1 || snap.lockScreenInjected3x4) ? @"Y" : @"N";

    os_unfair_lock_lock(&sg_lsDetailLock);
    NSString *detail = [sg_lsDetail copy];
    os_unfair_lock_unlock(&sg_lsDetailLock);

    NSString *res = @"idle";
    switch (snap.lockScreenStatus) {
        case SGTelemetryLockScreenWaiting:
            res = @"wait";
            break;
        case SGTelemetryLockScreenOK: {
            NSString *sz = snap.lockScreenResultKB >= 1024
                ? [NSString stringWithFormat:@"%.1fMB", (double)snap.lockScreenResultKB / 1024.0]
                : [NSString stringWithFormat:@"%uKB", (unsigned)snap.lockScreenResultKB];
            NSString *codec = @"MP4";
            if (snap.lockScreenCodec == SGTelemetryLockScreenCodecH264) codec = @"H264";
            else if (snap.lockScreenCodec == SGTelemetryLockScreenCodecHEVC) codec = @"HEVC";
            if (snap.lockScreenWidth > 0 && snap.lockScreenHeight > 0) {
                res = [NSString stringWithFormat:@"ok %@ %dx%d %@", sz, (int)snap.lockScreenWidth, (int)snap.lockScreenHeight, codec];
            } else {
                res = [NSString stringWithFormat:@"ok %@ %@", sz, codec];
            }
            break;
        }
        case SGTelemetryLockScreenNil:
            res = detail.length ? [NSString stringWithFormat:@"nil (%@)", detail] : @"nil";
            break;
        case SGTelemetryLockScreenError:
            res = detail.length ? [NSString stringWithFormat:@"err (%@)", detail] : @"err";
            break;
        default:
            break;
    }

    NSMutableString *out = [NSMutableString stringWithFormat:@"keys=%@ · inj=%@ · prev=%u · vid=%u · res=%@",
                            keys, inj, (unsigned)snap.lockScreenPreviewCalls, (unsigned)snap.lockScreenVideoCalls, res];
    if (snap.lockScreenStatus == SGTelemetryLockScreenOK && detail.length) {
        [out appendFormat:@"\npath=%@", detail];
    }
    return out;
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

    snap.lockScreenAPIPresent = (BOOL)atomic_load_explicit(&sg_lsAPIPresent, memory_order_relaxed);
    snap.lockScreenSupported1x1 = (BOOL)atomic_load_explicit(&sg_lsSup1x1, memory_order_relaxed);
    snap.lockScreenSupported3x4 = (BOOL)atomic_load_explicit(&sg_lsSup3x4, memory_order_relaxed);
    snap.lockScreenInjected1x1 = (BOOL)atomic_load_explicit(&sg_lsInj1x1, memory_order_relaxed);
    snap.lockScreenInjected3x4 = (BOOL)atomic_load_explicit(&sg_lsInj3x4, memory_order_relaxed);
    snap.lockScreenPreviewCalls = atomic_load_explicit(&sg_lsPreviewCalls, memory_order_relaxed);
    snap.lockScreenVideoCalls = atomic_load_explicit(&sg_lsVideoCalls, memory_order_relaxed);
    snap.lockScreenResultKB = atomic_load_explicit(&sg_lsResultKB, memory_order_relaxed);
    snap.lockScreenCodec = atomic_load_explicit(&sg_lsCodec, memory_order_relaxed);
    snap.lockScreenStatus = atomic_load_explicit(&sg_lsStatus, memory_order_relaxed);
    snap.lockScreenWidth = atomic_load_explicit(&sg_lsWidth, memory_order_relaxed);
    snap.lockScreenHeight = atomic_load_explicit(&sg_lsHeight, memory_order_relaxed);
    return snap;
}

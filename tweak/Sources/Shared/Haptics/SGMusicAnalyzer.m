// Real-time 5-band Accelerate vDSP music analyzer ported from ytkace's YTKACEMultiBandDSP.
// Zero allocations, zero Obj-C messaging, zero locks; skips disabled bands via `bandMask`
// and emits continuous updates at ~24 Hz (immediate on transient onsets) to reduce CPU/XPC thermals.
#import <Accelerate/Accelerate.h>
#import <math.h>
#import <string.h>
#import "SGMusicAnalyzer.h"

static const double kButterworthQ = 0.70710678118654752440;
static const double kKickCooldownSec = 0.145;   // ~6.9 Hz max kick transient rate (no machine-gunning)
static const double kDrumCooldownSec = 0.120;   // ~8.3 Hz max snare/percussion rate (no buzzing)
static const double kEmitIntervalSec = 0.042;   // ~24 Hz continuous update cadence (cuts XPC overhead >50%)

typedef enum {
    SGBiquadLowPass = 0,
    SGBiquadBandPass = 1,
    SGBiquadHighPass = 2,
} SGBiquadType;

static inline float clampf(float value, float lo, float hi) {
    if (!isfinite(value)) return lo;
    if (value < lo) return lo;
    if (value > hi) return hi;
    return value;
}

static inline double flushDenormal(double value) {
    if (!isfinite(value) || fabs(value) < 1e-24) return 0.0;
    return value;
}

static void biquadReset(SGMusicBiquad *f) {
    f->x1 = 0.0;
    f->x2 = 0.0;
    f->y1 = 0.0;
    f->y2 = 0.0;
}

static void biquadConfigure(SGMusicBiquad *f, SGBiquadType type, double sr, double fc, double q) {
    if (sr < 8000.0 || sr > 192000.0) sr = 48000.0;
    double nyquist = sr * 0.45;
    if (fc < 30.0) fc = 30.0;
    if (fc > nyquist) fc = nyquist;

    double omega = 2.0 * M_PI * fc / sr;
    double sinW = sin(omega);
    double cosW = cos(omega);
    double alpha = sinW / (2.0 * q);
    double a0 = 1.0 + alpha;

    switch (type) {
        case SGBiquadLowPass:
            f->coeffs[0] = ((1.0 - cosW) * 0.5) / a0;
            f->coeffs[1] = (1.0 - cosW) / a0;
            f->coeffs[2] = ((1.0 - cosW) * 0.5) / a0;
            break;
        case SGBiquadBandPass:
            f->coeffs[0] = alpha / a0;
            f->coeffs[1] = 0.0;
            f->coeffs[2] = -alpha / a0;
            break;
        case SGBiquadHighPass:
            f->coeffs[0] = ((1.0 + cosW) * 0.5) / a0;
            f->coeffs[1] = -(1.0 + cosW) / a0;
            f->coeffs[2] = ((1.0 + cosW) * 0.5) / a0;
            break;
    }
    f->coeffs[3] = (-2.0 * cosW) / a0;
    f->coeffs[4] = (1.0 - alpha) / a0;
    biquadReset(f);
}

static double biquadProcessSumSq(SGMusicBiquad *f, const double *samples, uint32_t n,
                                 double *inScratch, double *outScratch) {
    inScratch[0] = f->x2;
    inScratch[1] = f->x1;
    memcpy(inScratch + 2, samples, n * sizeof(double));

    outScratch[0] = f->y2;
    outScratch[1] = f->y1;

    vDSP_deq22D(inScratch, 1, f->coeffs, outScratch, 1, n);

    f->x2 = flushDenormal(inScratch[n]);
    f->x1 = flushDenormal(inScratch[n + 1]);
    f->y2 = flushDenormal(outScratch[n]);
    f->y1 = flushDenormal(outScratch[n + 1]);

    double sumSq = 0.0;
    vDSP_svesqD(outScratch + 2, 1, &sumSq, n);
    return sumSq;
}

void SGMusicAnalyzerReset(SGMusicAnalyzer *a, double sampleRate, double bassCutoffHz, double ticksPerSecond) {
    if (!a) return;
    memset(a, 0, sizeof(*a));
    if (sampleRate < 8000.0 || sampleRate > 192000.0) sampleRate = 48000.0;
    if (bassCutoffHz < 40.0 || bassCutoffHz > 400.0) bassCutoffHz = 120.0;
    a->sampleRate = sampleRate;
    a->bassCutoffHz = bassCutoffHz;
    a->ticksPerSecond = ticksPerSecond > 0.0 ? ticksPerSecond : 1e9;

    biquadConfigure(&a->bassLPF, SGBiquadLowPass, sampleRate, bassCutoffHz, kButterworthQ);
    biquadConfigure(&a->vocalBPF, SGBiquadBandPass, sampleRate, 1150.0, 0.85);
    biquadConfigure(&a->melodyLowBPF, SGBiquadBandPass, sampleRate, 360.0, 0.90);
    biquadConfigure(&a->melodyHighBPF, SGBiquadBandPass, sampleRate, 3200.0, 0.90);
    biquadConfigure(&a->drumHPF, SGBiquadHighPass, sampleRate, 2200.0, kButterworthQ);
}

void SGMusicAnalyzerSetBassCutoff(SGMusicAnalyzer *a, double bassCutoffHz) {
    if (!a || a->sampleRate <= 0.0) return;
    if (bassCutoffHz < 40.0 || bassCutoffHz > 400.0) bassCutoffHz = 120.0;
    if (fabs(bassCutoffHz - a->bassCutoffHz) < 0.5) return;
    a->bassCutoffHz = bassCutoffHz;
    biquadConfigure(&a->bassLPF, SGBiquadLowPass, a->sampleRate, bassCutoffHz, kButterworthQ);
}

void SGMusicAnalyzerProcess(SGMusicAnalyzer *a, const float *mono, uint32_t frames, uint64_t hostTime,
                            uint32_t bandMask, SGMusicEmitFrame emit, void *context) {
    if (!a || !mono || frames == 0 || a->sampleRate <= 0.0 || bandMask == 0) return;

    BOOL needBass   = (bandMask & (SGMusicBandBass | SGMusicBandKicks)) != 0;
    BOOL needKicks  = (bandMask & SGMusicBandKicks) != 0;
    BOOL needVocals = (bandMask & SGMusicBandVocals) != 0;
    BOOL needMelody = (bandMask & SGMusicBandMelody) != 0;
    BOOL needDrums  = (bandMask & SGMusicBandDrums) != 0;

    float cleanChunk[SGMusicDSPChunkFrames];
    double monoDouble[SGMusicDSPChunkFrames];
    double inScratch[SGMusicDSPChunkFrames + 2];
    double outScratch[SGMusicDSPChunkFrames + 2];

    double bassSumSq = 0.0;
    double vocalSumSq = 0.0;
    double melodyLowSumSq = 0.0;
    double melodyHighSumSq = 0.0;
    double drumSumSq = 0.0;
    uint32_t processed = 0;

    while (processed < frames) {
        uint32_t remaining = frames - processed;
        uint32_t n = remaining < SGMusicDSPChunkFrames ? remaining : SGMusicDSPChunkFrames;

        for (uint32_t i = 0; i < n; i++) {
            float s = mono[processed + i];
            cleanChunk[i] = isfinite(s) ? s : 0.0f;
        }
        vDSP_vspdp(cleanChunk, 1, monoDouble, 1, n);

        if (needBass)   bassSumSq += biquadProcessSumSq(&a->bassLPF, monoDouble, n, inScratch, outScratch);
        if (needVocals) vocalSumSq += biquadProcessSumSq(&a->vocalBPF, monoDouble, n, inScratch, outScratch);
        if (needMelody) {
            melodyLowSumSq += biquadProcessSumSq(&a->melodyLowBPF, monoDouble, n, inScratch, outScratch);
            melodyHighSumSq += biquadProcessSumSq(&a->melodyHighBPF, monoDouble, n, inScratch, outScratch);
        }
        if (needDrums)  drumSumSq += biquadProcessSumSq(&a->drumHPF, monoDouble, n, inScratch, outScratch);

        processed += n;
    }

    double invFrames = 1.0 / (double)processed;
    float dt = (float)((double)processed / a->sampleRate);

    // 1. Bass & 2. Kicks
    if (needBass) {
        float bassRMS = sqrtf((float)(bassSumSq * invFrames));
        if (bandMask & SGMusicBandBass) {
            float bassTarget = 0.0f;
            if (bassRMS > 0.008f) {
                float norm = clampf((bassRMS - 0.008f) / 0.25f, 0.0f, 1.0f);
                bassTarget = powf(norm, 0.80f);
            }
            // Smooth asymmetric envelope: fast musical attack, silky decay so continuous rumble never steps/clicks.
            float bassAlpha = 1.0f - expf(-dt / (bassTarget > a->bassEnv ? 0.024f : 0.155f));
            a->bassEnv += bassAlpha * (bassTarget - a->bassEnv);
            if (a->bassEnv < 0.003f) a->bassEnv = 0.0f;
        } else {
            a->bassEnv = 0.0f;
        }

        if (needKicks) {
            float prevBassBase = a->slowBassBaseline;
            float prevRMS = a->prevBassRMS;
            a->slowBassBaseline += (1.0f - expf(-dt / 0.200f)) * (bassRMS - a->slowBassBaseline);
            a->prevBassRMS = bassRMS;
            float bassDelta = bassRMS - prevBassBase;
            float bassRatio = bassRMS / (prevBassBase + 0.014f);
            BOOL risingEdge = (bassRMS > prevRMS * 1.08f) && (bassRMS - prevRMS > 0.006f);
            uint64_t kickCooldownTicks = (uint64_t)(kKickCooldownSec * a->ticksPerSecond);
            BOOL kickReady = (a->lastKickTicks == 0) ||
                             (hostTime >= a->lastKickTicks && (hostTime - a->lastKickTicks) >= kickCooldownTicks);
            if (risingEdge && bassRMS > 0.036f && bassDelta > 0.028f && bassRatio > 1.50f && kickReady) {
                a->lastKickTicks = hostTime;
                float kickHit = clampf(0.20f + bassDelta * 3.6f, 0.15f, 1.0f);
                if (kickHit > a->pendingKick) a->pendingKick = kickHit;
            }
        }
    } else {
        a->bassEnv = 0.0f;
    }

    // 3. Vocals
    if (needVocals) {
        float vocalRMS = sqrtf((float)(vocalSumSq * invFrames));
        float vocalTarget = 0.0f;
        if (vocalRMS > 0.006f) {
            float norm = clampf((vocalRMS - 0.006f) / 0.15f, 0.0f, 1.0f);
            vocalTarget = powf(norm, 0.78f);
        }
        float vocalAlpha = 1.0f - expf(-dt / (vocalTarget > a->vocalEnv ? 0.032f : 0.165f));
        a->vocalEnv += vocalAlpha * (vocalTarget - a->vocalEnv);
        if (a->vocalEnv < 0.003f) a->vocalEnv = 0.0f;
    } else {
        a->vocalEnv = 0.0f;
    }

    // 4. Melody
    if (needMelody) {
        float melodyRMS = sqrtf((float)((melodyLowSumSq * 0.55 + melodyHighSumSq * 1.45) * invFrames));
        float melodyTarget = 0.0f;
        if (melodyRMS > 0.0055f) {
            float norm = clampf((melodyRMS - 0.0055f) / 0.14f, 0.0f, 1.0f);
            melodyTarget = powf(norm, 0.78f);
        }
        float melodyAlpha = 1.0f - expf(-dt / (melodyTarget > a->melodyEnv ? 0.022f : 0.150f));
        a->melodyEnv += melodyAlpha * (melodyTarget - a->melodyEnv);
        if (a->melodyEnv < 0.003f) a->melodyEnv = 0.0f;
    } else {
        a->melodyEnv = 0.0f;
    }

    // 5. Drums & Percussion
    if (needDrums) {
        float drumRMS = sqrtf((float)(drumSumSq * invFrames));
        float prevDrumBase = a->slowDrumBaseline;
        float prevRMS = a->prevDrumRMS;
        a->slowDrumBaseline += (1.0f - expf(-dt / 0.160f)) * (drumRMS - a->slowDrumBaseline);
        a->prevDrumRMS = drumRMS;
        float drumDelta = drumRMS - prevDrumBase;
        float drumRatio = drumRMS / (prevDrumBase + 0.008f);

        float drumBodyTarget = 0.0f;
        if (drumDelta > 0.005f) {
            float norm = clampf((drumDelta - 0.005f) / 0.068f, 0.0f, 1.0f);
            drumBodyTarget = powf(norm, 0.80f);
        }
        float drumBodyAlpha = 1.0f - expf(-dt / (drumBodyTarget > a->drumBodyEnv ? 0.018f : 0.095f));
        a->drumBodyEnv += drumBodyAlpha * (drumBodyTarget - a->drumBodyEnv);
        if (a->drumBodyEnv < 0.003f) a->drumBodyEnv = 0.0f;

        BOOL risingEdge = (drumRMS > prevRMS * 1.08f) && (drumRMS - prevRMS > 0.004f);
        uint64_t drumCooldownTicks = (uint64_t)(kDrumCooldownSec * a->ticksPerSecond);
        BOOL drumReady = (a->lastDrumTicks == 0) ||
                         (hostTime >= a->lastDrumTicks && (hostTime - a->lastDrumTicks) >= drumCooldownTicks);
        if (risingEdge && drumRMS > 0.018f && drumDelta > 0.013f && drumRatio > 1.55f && drumReady) {
            a->lastDrumTicks = hostTime;
            float drumHit = clampf(0.18f + drumDelta * 6.2f, 0.14f, 1.0f);
            if (drumHit > a->pendingDrum) a->pendingDrum = drumHit;
        }
    } else {
        a->drumBodyEnv = 0.0f;
    }

    uint64_t emitIntervalTicks = (uint64_t)(kEmitIntervalSec * a->ticksPerSecond);
    BOOL hasTransient = (a->pendingKick > 0.0f || a->pendingDrum > 0.0f);
    BOOL intervalDue = (a->lastEmitTicks == 0) ||
                       (hostTime >= a->lastEmitTicks && (hostTime - a->lastEmitTicks) >= emitIntervalTicks);
    if (emit && (hasTransient || intervalDue)) {
        a->lastEmitTicks = hostTime;
        SGMusicBandFrame frame = {
            .hostTime = hostTime,
            .bass = a->bassEnv,
            .vocals = a->vocalEnv,
            .melody = a->melodyEnv,
            .drumBody = a->drumBodyEnv,
            .kickTransient = a->pendingKick,
            .drumTransient = a->pendingDrum,
        };
        a->pendingKick = 0.0f;
        a->pendingDrum = 0.0f;
        emit(&frame, context);
    }
}

// Real-time 5-band Accelerate vDSP music analyzer ported from ytkace's YTKACEMultiBandDSP.
// Zero allocations, zero Obj-C messaging, zero locks; safe on Core Audio's render thread.
#import <Accelerate/Accelerate.h>
#import <math.h>
#import <string.h>
#import "SGMusicAnalyzer.h"

static const double kButterworthQ = 0.70710678118654752440;
static const double kKickCooldownSec = 0.105;   // ~9.5 Hz max kick transient rate
static const double kDrumCooldownSec = 0.085;   // ~11.7 Hz max snare/percussion rate
static const double kEmitIntervalSec = 0.020;   // ~50 Hz continuous update cadence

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
            // Constant 0 dB peak gain at center frequency fc.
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
    // Vocals: primary human & Vocaloid formant region (~550 Hz - 2.2 kHz).
    biquadConfigure(&a->vocalBPF, SGBiquadBandPass, sampleRate, 1150.0, 0.85);
    // Melody: warm chord body (~200-560 Hz) + bright synth/piano/bell leads (~1.8-5.0 kHz).
    biquadConfigure(&a->melodyLowBPF, SGBiquadBandPass, sampleRate, 360.0, 0.90);
    biquadConfigure(&a->melodyHighBPF, SGBiquadBandPass, sampleRate, 3200.0, 0.90);
    // Drums & percussion: snares, claps, rimshots, hi-hats (> 2.2 kHz).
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
                            SGMusicEmitFrame emit, void *context) {
    if (!a || !mono || frames == 0 || a->sampleRate <= 0.0) return;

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

        bassSumSq += biquadProcessSumSq(&a->bassLPF, monoDouble, n, inScratch, outScratch);
        vocalSumSq += biquadProcessSumSq(&a->vocalBPF, monoDouble, n, inScratch, outScratch);
        melodyLowSumSq += biquadProcessSumSq(&a->melodyLowBPF, monoDouble, n, inScratch, outScratch);
        melodyHighSumSq += biquadProcessSumSq(&a->melodyHighBPF, monoDouble, n, inScratch, outScratch);
        drumSumSq += biquadProcessSumSq(&a->drumHPF, monoDouble, n, inScratch, outScratch);

        processed += n;
    }

    double invFrames = 1.0 / (double)processed;
    float dt = (float)((double)processed / a->sampleRate);

    float bassRMS = sqrtf((float)(bassSumSq * invFrames));
    float vocalRMS = sqrtf((float)(vocalSumSq * invFrames));
    float melodyRMS = sqrtf((float)((melodyLowSumSq * 0.55 + melodyHighSumSq * 1.45) * invFrames));
    float drumRMS = sqrtf((float)(drumSumSq * invFrames));

    // 1. Bass continuous envelope (14 ms attack / 110 ms release).
    float bassTarget = 0.0f;
    if (bassRMS > 0.006f) {
        float norm = clampf((bassRMS - 0.006f) / 0.22f, 0.0f, 1.0f);
        bassTarget = powf(norm, 0.68f);
    }
    float bassAlpha = 1.0f - expf(-dt / (bassTarget > a->bassEnv ? 0.014f : 0.110f));
    a->bassEnv += bassAlpha * (bassTarget - a->bassEnv);
    if (a->bassEnv < 0.002f) a->bassEnv = 0.0f;

    // 2. Kicks transient onset detector on bass band.
    float prevBassBase = a->slowBassBaseline;
    a->slowBassBaseline += (1.0f - expf(-dt / 0.180f)) * (bassRMS - a->slowBassBaseline);
    float bassDelta = bassRMS - prevBassBase;
    float bassRatio = bassRMS / (prevBassBase + 0.010f);
    uint64_t kickCooldownTicks = (uint64_t)(kKickCooldownSec * a->ticksPerSecond);
    BOOL kickReady = (a->lastKickTicks == 0) ||
                     (hostTime >= a->lastKickTicks && (hostTime - a->lastKickTicks) >= kickCooldownTicks);
    float kickHit = 0.0f;
    if (bassRMS > 0.028f && bassDelta > 0.022f && bassRatio > 1.42f && kickReady) {
        a->lastKickTicks = hostTime;
        kickHit = clampf(0.30f + bassDelta * 4.5f, 0.25f, 1.0f);
        if (kickHit > a->pendingKick) a->pendingKick = kickHit;
    }

    // 3. Vocals expressive envelope (24 ms attack / 140 ms release).
    float vocalTarget = 0.0f;
    if (vocalRMS > 0.0045f) {
        float norm = clampf((vocalRMS - 0.0045f) / 0.13f, 0.0f, 1.0f);
        vocalTarget = powf(norm, 0.65f);
    }
    float vocalAlpha = 1.0f - expf(-dt / (vocalTarget > a->vocalEnv ? 0.024f : 0.140f));
    a->vocalEnv += vocalAlpha * (vocalTarget - a->vocalEnv);
    if (a->vocalEnv < 0.002f) a->vocalEnv = 0.0f;

    // 4. Melody note-tracking envelope (12 ms attack / 125 ms release).
    float melodyTarget = 0.0f;
    if (melodyRMS > 0.004f) {
        float norm = clampf((melodyRMS - 0.004f) / 0.12f, 0.0f, 1.0f);
        melodyTarget = powf(norm, 0.65f);
    }
    float melodyAlpha = 1.0f - expf(-dt / (melodyTarget > a->melodyEnv ? 0.012f : 0.125f));
    a->melodyEnv += melodyAlpha * (melodyTarget - a->melodyEnv);
    if (a->melodyEnv < 0.002f) a->melodyEnv = 0.0f;

    // 5. Drums & Percussion (snare/clap/hi-hat percussive onset + short groove body).
    float prevDrumBase = a->slowDrumBaseline;
    a->slowDrumBaseline += (1.0f - expf(-dt / 0.140f)) * (drumRMS - a->slowDrumBaseline);
    float drumDelta = drumRMS - prevDrumBase;
    float drumRatio = drumRMS / (prevDrumBase + 0.006f);

    float drumBodyTarget = 0.0f;
    if (drumDelta > 0.003f) {
        float norm = clampf((drumDelta - 0.003f) / 0.055f, 0.0f, 1.0f);
        drumBodyTarget = powf(norm, 0.72f);
    }
    float drumBodyAlpha = 1.0f - expf(-dt / (drumBodyTarget > a->drumBodyEnv ? 0.008f : 0.055f));
    a->drumBodyEnv += drumBodyAlpha * (drumBodyTarget - a->drumBodyEnv);
    if (a->drumBodyEnv < 0.002f) a->drumBodyEnv = 0.0f;

    uint64_t drumCooldownTicks = (uint64_t)(kDrumCooldownSec * a->ticksPerSecond);
    BOOL drumReady = (a->lastDrumTicks == 0) ||
                     (hostTime >= a->lastDrumTicks && (hostTime - a->lastDrumTicks) >= drumCooldownTicks);
    float drumHit = 0.0f;
    if (drumRMS > 0.012f && drumDelta > 0.008f && drumRatio > 1.45f && drumReady) {
        a->lastDrumTicks = hostTime;
        drumHit = clampf(0.24f + drumDelta * 8.5f, 0.22f, 1.0f);
        if (drumHit > a->pendingDrum) a->pendingDrum = drumHit;
    }

    // Emit at ~50 Hz or immediately on any transient onset so kicks/drums never lag.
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

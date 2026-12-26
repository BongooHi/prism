// Real-time 5-band Accelerate vDSP music analyzer ported from ytkace (Bass, Kicks, Drums, Melody, Vocals).
// Uses double-precision biquad filters (vDSP_deq22D) with denormal flushing and skips disabled bands
// completely via `bandMask` to minimize CPU/thermal overhead on Core Audio's render thread.
#import <Foundation/Foundation.h>
#import <stdint.h>

enum {
    SGMusicDSPChunkFrames = 256,
};

enum {
    SGMusicBandBass   = 1u << 0,
    SGMusicBandKicks  = 1u << 1,
    SGMusicBandDrums  = 1u << 2,
    SGMusicBandMelody = 1u << 3,
    SGMusicBandVocals = 1u << 4,
    SGMusicBandAll    = 0x1Fu,
};

typedef struct {
    double coeffs[5]; // {b0, b1, b2, a1, a2}
    double x1, x2;
    double y1, y2;
} SGMusicBiquad;

typedef struct {
    uint64_t hostTime;
    float bass;          // 0..1 continuous low-end envelope
    float vocals;        // 0..1 continuous vocal formant envelope (550 Hz - 2.2 kHz)
    float melody;        // 0..1 continuous harmonic lead envelope (360 Hz + 3.2 kHz)
    float drumBody;      // 0..1 continuous percussive groove body (> 2.2 kHz)
    float kickTransient; // 0..1 impulsive bass-drum onset
    float drumTransient; // 0..1 impulsive snare/clap/hi-hat onset
} SGMusicBandFrame;

typedef struct {
    double sampleRate;
    double bassCutoffHz;
    double ticksPerSecond;

    SGMusicBiquad bassLPF;
    SGMusicBiquad vocalBPF;
    SGMusicBiquad melodyLowBPF;
    SGMusicBiquad melodyHighBPF;
    SGMusicBiquad drumHPF;

    float bassEnv;
    float vocalEnv;
    float melodyEnv;
    float drumBodyEnv;

    float slowBassBaseline;
    float slowDrumBaseline;
    float prevBassRMS;
    float prevDrumRMS;

    uint64_t lastKickTicks;
    uint64_t lastDrumTicks;
    uint64_t lastEmitTicks;

    float pendingKick;
    float pendingDrum;
} SGMusicAnalyzer;

typedef void (*SGMusicEmitFrame)(const SGMusicBandFrame *frame, void *context);

void SGMusicAnalyzerReset(SGMusicAnalyzer *analyzer, double sampleRate, double bassCutoffHz, double ticksPerSecond);
void SGMusicAnalyzerSetBassCutoff(SGMusicAnalyzer *analyzer, double bassCutoffHz);
void SGMusicAnalyzerProcess(SGMusicAnalyzer *analyzer, const float *mono, uint32_t frames, uint64_t hostTime,
                            uint32_t bandMask, SGMusicEmitFrame emit, void *context);

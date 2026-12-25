// Music Haptics 5-band real-time DSP analyzer (ported from ytkace's YTKACEMultiBandDSP):
//   - Bass (LowPass at configurable 80/120/250 Hz): warm continuous low-end rumble envelope
//   - Kicks (transient onset detector on bass band, 105 ms cooldown): deep kick punch transient
//   - Drums & Percussion (HighPass > 2.2 kHz, 85 ms cooldown): short percussive groove + snare/clap transient
//   - Melody (Dual BandPass: 360 Hz chord body + 3.2 kHz synth/lead): bright crystalline envelope
//   - Vocals (BandPass 1.15 kHz, 550 Hz-2.2 kHz formant band): smooth mid continuous envelope
//
// Plain C + Accelerate vDSP over a caller-owned struct: runs on Core Audio's real-time render thread
// with zero heap allocations, zero locks, zero Obj-C messaging, and denormal flushing on every chunk.
#import <Foundation/Foundation.h>
#import <stdint.h>

typedef struct {
    uint64_t hostTime;     // mach_absolute_time of the analyzed slice
    float bass;            // Low-end continuous energy [0..1]
    float vocals;          // Vocal presence continuous energy [0..1]
    float melody;          // Harmonic / synth / piano continuous energy [0..1]
    float drumBody;        // Short percussive groove energy [0..1]
    float kickTransient;   // Bass kick onset strength [0..1]
    float drumTransient;   // Snare / clap / hi-hat onset strength [0..1]
} SGMusicBandFrame;

typedef void (*SGMusicEmitFrame)(const SGMusicBandFrame *frame, void *context);

typedef struct {
    double coeffs[5];   // {b0, b1, b2, a1, a2} for vDSP_deq22D
    double x1, x2;
    double y1, y2;
} SGMusicBiquad;

enum { SGMusicDSPChunkFrames = 256 };

typedef struct {
    double sampleRate;
    double ticksPerSecond;
    double bassCutoffHz;

    SGMusicBiquad bassLPF;
    SGMusicBiquad vocalBPF;
    SGMusicBiquad melodyLowBPF;
    SGMusicBiquad melodyHighBPF;
    SGMusicBiquad drumHPF;

    float bassEnv;
    float slowBassBaseline;
    float vocalEnv;
    float melodyEnv;
    float drumBodyEnv;
    float slowDrumBaseline;

    uint64_t lastKickTicks;
    uint64_t lastDrumTicks;
    uint64_t lastEmitTicks;
    float pendingKick;
    float pendingDrum;
} SGMusicAnalyzer;

// Resets filter state and envelopes for a new sample rate, bass cutoff, or track/route reset.
void SGMusicAnalyzerReset(SGMusicAnalyzer *analyzer, double sampleRate, double bassCutoffHz, double ticksPerSecond);
// Updates bass cutoff frequency in place when changed by user settings.
void SGMusicAnalyzerSetBassCutoff(SGMusicAnalyzer *analyzer, double bassCutoffHz);
// Analyzes `frames` mono Float32 samples in -1..1 starting at `hostTime`, emitting ~50 Hz frames
// (or immediately when a transient fires).
void SGMusicAnalyzerProcess(SGMusicAnalyzer *analyzer, const float *mono, uint32_t frames, uint64_t hostTime,
                            SGMusicEmitFrame emit, void *context);

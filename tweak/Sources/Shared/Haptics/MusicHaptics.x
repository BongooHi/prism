// Vibrations > Music Haptics: real-time 5-band Taptic Engine feedback (Bass, Kicks, Drums, Melody, Vocals)
// ported from ytkace's multi-band DSP + CoreHaptics lifecycle and wired into Spotify's Core Audio output
// through a lock-free SPSC ring buffer with ARM64 acquire/release barriers and a detached player thread.
//
// Coexists cleanly with SpeedPitch.x and AudioEffects.x:
//   - Chains onto AudioOutputUnitStart, AudioUnitSetProperty, and AudioComponentInstanceDispose via SGRebindImport.
//   - Attaches a strictly read-only PostRender notify on Spotify's output AudioUnit (never mutates ioData).
//   - Tracks both Output and Input stream formats per unit in a seqlock table and adapts to sample-rate/route changes.
//   - Zero CPU/haptic burn when toggled OFF, paused, backgrounded, interrupted, or power-throttled.
#import <Accelerate/Accelerate.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <UIKit/UIKit.h>
#import <mach/mach_time.h>
#import <os/lock.h>
#import <pthread.h>
#import <stdatomic.h>
#import <math.h>
#import <string.h>
#import "Core/SGCore.h"
#import "Core/SGRebind.h"
#import "Haptics.h"
#import "SGMusicAnalyzer.h"

// Core Haptics takes about this long from a scheduled time to the Taptic Engine's peak.
static const double kHapticLead = 0.015;
// Max future latency scheduling window (caps Bluetooth delay so timestamps stay sane).
static const double kMaxScheduleLead = 0.45;
// Apple CoreHaptics enforces a strict 30-second maximum per CHHapticEventTypeHapticContinuous.
// Keeping duration at 20s and looping at 18s stays safely under the cap with zero gap.
static const NSTimeInterval kContinuousDuration = 20.0;
static const NSTimeInterval kContinuousLoopEnd = 18.0;
// Force-refresh dynamic params at >=10 Hz so CoreHaptics never drifts.
static const double kParamRefreshInterval = 0.10;
// Silence gate (mutes continuous rumble) and idle shutdown (stops CHHapticEngine completely).
static const double kSilenceGateAfter = 0.22;
static const double kEngineStopAfter = 3.0;
// Retry backoff after a CHHapticEngine start failure.
static const double kStartRetryAfter = 0.5;

enum {
    kRingSize = 256,
    kMonoStackFrames = 2048,
    kMaxTrackedUnits = 8,
    kTransientPoolSize = 8,
};

#pragma mark - shared state & atomics

static atomic_bool sg_enabled;
static atomic_bool sg_active;
static atomic_bool sg_interrupted;
static atomic_bool sg_listening;
static atomic_uint sg_generation;
static atomic_uint_fast64_t sg_latencyBits;
static atomic_uint_fast64_t sg_fallbackRateBits;
static atomic_uint sg_lastFrames;
static atomic_uint_fast64_t sg_skipped;

// Live user mixing controls (written on main thread, read lock-free on player/render threads).
static atomic_uint_fast64_t sg_masterBits;
static atomic_uint_fast64_t sg_bassGainBits;
static atomic_uint_fast64_t sg_kicksGainBits;
static atomic_uint_fast64_t sg_drumsGainBits;
static atomic_uint_fast64_t sg_melodyGainBits;
static atomic_uint_fast64_t sg_vocalsGainBits;
static atomic_uint_fast64_t sg_cutoffHzBits;

// Lock-free SPSC ring buffer (render thread -> player thread) with explicit ARM64 acquire/release barriers.
static SGMusicBandFrame sg_ring[kRingSize];
static atomic_uint sg_head;
static atomic_uint sg_tail;
static dispatch_semaphore_t sg_wake;

// Non-blocking guard ensuring only one render callback updates DSP state at a time.
static atomic_flag sg_dspBusy = ATOMIC_FLAG_INIT;

static double sg_secondsPerTick;

static inline float clampFloat(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline void storeDouble(atomic_uint_fast64_t *slot, double value) {
    uint64_t bits = 0;
    memcpy(&bits, &value, sizeof bits);
    atomic_store_explicit(slot, bits, memory_order_release);
}

static inline double loadDouble(atomic_uint_fast64_t *slot) {
    uint64_t bits = atomic_load_explicit(slot, memory_order_acquire);
    double value = 0;
    memcpy(&value, &bits, sizeof value);
    return value;
}

static inline double hostSeconds(uint64_t ticks) {
    return ticks * sg_secondsPerTick;
}

#pragma mark - seqlock-tracked output audio units

typedef struct {
    atomic_uint seq;   // even = consistent, odd = writer active
    AudioUnit unit;
    AudioStreamBasicDescription outASBD;
    AudioStreamBasicDescription inASBD;
    BOOL hasOutFormat;
    BOOL hasInFormat;
    BOOL notifyAttached;
    uint64_t lastUsed;
} SGUnitSlot;

static os_unfair_lock sg_unitLock = OS_UNFAIR_LOCK_INIT;
static SGUnitSlot sg_units[kMaxTrackedUnits];
static uint64_t sg_unitCounter;

static BOOL isOutputAudioUnit(AudioUnit unit) {
    if (!unit) return NO;
    AudioComponentDescription desc = {0};
    if (AudioComponentGetDescription(AudioComponentInstanceGetComponent(unit), &desc) != noErr) return NO;
    return desc.componentType == kAudioUnitType_Output;
}

static BOOL isReadablePCM(const AudioStreamBasicDescription *asbd) {
    if (!asbd) return NO;
    if (asbd->mFormatID != kAudioFormatLinearPCM || asbd->mSampleRate < 8000.0 || asbd->mSampleRate > 192000.0) return NO;
    if (asbd->mChannelsPerFrame < 1) return NO;
    UInt32 bits = asbd->mBitsPerChannel;
    if (bits != 16 && bits != 32) return NO;
    return (asbd->mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger)) != 0;
}

static BOOL queryScopeFormat(AudioUnit unit, AudioUnitScope scope, AudioStreamBasicDescription *outASBD) {
    if (!unit || !outASBD) return NO;
    AudioStreamBasicDescription fmt = {0};
    UInt32 size = sizeof(fmt);
    OSStatus st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0, &fmt, &size);
    if (st == noErr && isReadablePCM(&fmt)) {
        *outASBD = fmt;
        return YES;
    }
    return NO;
}

static BOOL readSlotSnapshot(size_t idx, AudioStreamBasicDescription *outASBD, BOOL *hasOut,
                             AudioStreamBasicDescription *inASBD, BOOL *hasIn) {
    if (idx >= kMaxTrackedUnits) return NO;
    SGUnitSlot *slot = &sg_units[idx];
    for (int attempt = 0; attempt < 2; attempt++) {
        uint32_t s1 = atomic_load_explicit(&slot->seq, memory_order_acquire);
        if (s1 & 1u) return NO;
        AudioStreamBasicDescription o = slot->outASBD;
        AudioStreamBasicDescription i = slot->inASBD;
        BOOL ho = slot->hasOutFormat;
        BOOL hi = slot->hasInFormat;
        atomic_thread_fence(memory_order_acquire);
        uint32_t s2 = atomic_load_explicit(&slot->seq, memory_order_relaxed);
        if (s1 == s2) {
            if (outASBD) *outASBD = o;
            if (hasOut) *hasOut = ho;
            if (inASBD) *inASBD = i;
            if (hasIn) *hasIn = hi;
            return YES;
        }
    }
    return NO;
}

#pragma mark - real-time PCM extraction & 5-band DSP (render thread)

static SGMusicAnalyzer sg_analyzer;

static BOOL extractMonoPCM(const AudioBufferList *abl, UInt32 startFrame, UInt32 count,
                           const AudioStreamBasicDescription *asbd, float *outMono) {
    if (!abl || abl->mNumberBuffers == 0 || count == 0 || !asbd || !outMono) return NO;
    BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL isSignedInt = (asbd->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
    BOOL nonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 bits = asbd->mBitsPerChannel ? asbd->mBitsPerChannel : (isFloat ? 32 : 16);

    if (isFloat && bits == 32) {
        if (nonInterleaved || abl->mNumberBuffers > 1) {
            const AudioBuffer *b0 = &abl->mBuffers[0];
            if (!b0->mData || b0->mDataByteSize < (startFrame + count) * sizeof(float)) return NO;
            const float *c0 = (const float *)b0->mData + startFrame;
            if (abl->mNumberBuffers >= 2) {
                const AudioBuffer *b1 = &abl->mBuffers[1];
                if (b1->mData && b1->mDataByteSize >= (startFrame + count) * sizeof(float)) {
                    const float *c1 = (const float *)b1->mData + startFrame;
                    vDSP_vadd(c0, 1, c1, 1, outMono, 1, count);
                    float half = 0.5f;
                    vDSP_vsmul(outMono, 1, &half, outMono, 1, count);
                    return YES;
                }
            }
            memcpy(outMono, c0, count * sizeof(float));
            return YES;
        }
        const AudioBuffer *b = &abl->mBuffers[0];
        UInt32 ch = asbd->mChannelsPerFrame > 0 ? asbd->mChannelsPerFrame : (b->mNumberChannels > 0 ? b->mNumberChannels : 1);
        if (!b->mData || b->mDataByteSize < (startFrame + count) * ch * sizeof(float)) return NO;
        const float *src = (const float *)b->mData + (startFrame * ch);
        if (ch == 1) {
            memcpy(outMono, src, count * sizeof(float));
        } else {
            float invCh = 1.0f / (float)ch;
            for (UInt32 i = 0; i < count; i++) {
                float sum = 0.0f;
                UInt32 base = i * ch;
                for (UInt32 c = 0; c < ch; c++) sum += src[base + c];
                outMono[i] = sum * invCh;
            }
        }
        return YES;
    }

    if (isSignedInt && bits == 16) {
        const float scale16 = 1.0f / 32768.0f;
        if (nonInterleaved || abl->mNumberBuffers > 1) {
            const AudioBuffer *b0 = &abl->mBuffers[0];
            if (!b0->mData || b0->mDataByteSize < (startFrame + count) * sizeof(int16_t)) return NO;
            const int16_t *c0 = (const int16_t *)b0->mData + startFrame;
            if (abl->mNumberBuffers >= 2 && abl->mBuffers[1].mData &&
                abl->mBuffers[1].mDataByteSize >= (startFrame + count) * sizeof(int16_t)) {
                const int16_t *c1 = (const int16_t *)abl->mBuffers[1].mData + startFrame;
                for (UInt32 i = 0; i < count; i++) outMono[i] = ((float)c0[i] + (float)c1[i]) * (0.5f * scale16);
            } else {
                for (UInt32 i = 0; i < count; i++) outMono[i] = (float)c0[i] * scale16;
            }
            return YES;
        }
        const AudioBuffer *b = &abl->mBuffers[0];
        UInt32 ch = asbd->mChannelsPerFrame > 0 ? asbd->mChannelsPerFrame : (b->mNumberChannels > 0 ? b->mNumberChannels : 1);
        if (!b->mData || b->mDataByteSize < (startFrame + count) * ch * sizeof(int16_t)) return NO;
        const int16_t *src = (const int16_t *)b->mData + (startFrame * ch);
        float scale = scale16 / (float)ch;
        for (UInt32 i = 0; i < count; i++) {
            float sum = 0.0f;
            UInt32 base = i * ch;
            for (UInt32 c = 0; c < ch; c++) sum += (float)src[base + c];
            outMono[i] = sum * scale;
        }
        return YES;
    }

    if (isSignedInt && bits == 32) {
        UInt32 fracBits = (asbd->mFormatFlags & kLinearPCMFormatFlagsSampleFractionMask) >> kLinearPCMFormatFlagsSampleFractionShift;
        float scale32 = (fracBits > 0 && fracBits < 31) ? (1.0f / (float)(1u << fracBits)) : (1.0f / 2147483648.0f);
        if (nonInterleaved || abl->mNumberBuffers > 1) {
            const AudioBuffer *b0 = &abl->mBuffers[0];
            if (!b0->mData || b0->mDataByteSize < (startFrame + count) * sizeof(int32_t)) return NO;
            const int32_t *c0 = (const int32_t *)b0->mData + startFrame;
            if (abl->mNumberBuffers >= 2 && abl->mBuffers[1].mData &&
                abl->mBuffers[1].mDataByteSize >= (startFrame + count) * sizeof(int32_t)) {
                const int32_t *c1 = (const int32_t *)abl->mBuffers[1].mData + startFrame;
                for (UInt32 i = 0; i < count; i++) outMono[i] = ((float)c0[i] + (float)c1[i]) * (0.5f * scale32);
            } else {
                for (UInt32 i = 0; i < count; i++) outMono[i] = (float)c0[i] * scale32;
            }
            return YES;
        }
        const AudioBuffer *b = &abl->mBuffers[0];
        UInt32 ch = asbd->mChannelsPerFrame > 0 ? asbd->mChannelsPerFrame : (b->mNumberChannels > 0 ? b->mNumberChannels : 1);
        if (!b->mData || b->mDataByteSize < (startFrame + count) * ch * sizeof(int32_t)) return NO;
        const int32_t *src = (const int32_t *)b->mData + (startFrame * ch);
        float scale = scale32 / (float)ch;
        for (UInt32 i = 0; i < count; i++) {
            float sum = 0.0f;
            UInt32 base = i * ch;
            for (UInt32 c = 0; c < ch; c++) sum += (float)src[base + c];
            outMono[i] = sum * scale;
        }
        return YES;
    }

    return NO;
}

static AudioStreamBasicDescription inferFormatFromBuffer(const AudioBufferList *abl, UInt32 frames, double fallbackRate) {
    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = (fallbackRate >= 8000.0 && fallbackRate <= 192000.0) ? fallbackRate : 48000.0;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFramesPerPacket = 1;
    if (abl->mNumberBuffers > 1) {
        UInt32 bpf = frames > 0 ? abl->mBuffers[0].mDataByteSize / frames : 4;
        fmt.mChannelsPerFrame = abl->mNumberBuffers;
        if (bpf == 2) {
            fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
            fmt.mBitsPerChannel = 16;
            fmt.mBytesPerFrame = fmt.mBytesPerPacket = 2;
        } else {
            fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
            fmt.mBitsPerChannel = 32;
            fmt.mBytesPerFrame = fmt.mBytesPerPacket = 4;
        }
    } else {
        UInt32 ch = abl->mBuffers[0].mNumberChannels > 0 ? abl->mBuffers[0].mNumberChannels : 1;
        UInt32 bpf = frames > 0 ? abl->mBuffers[0].mDataByteSize / frames : (4 * ch);
        UInt32 bps = ch > 0 ? bpf / ch : 4;
        fmt.mChannelsPerFrame = ch;
        if (bps == 2) {
            fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
            fmt.mBitsPerChannel = 16;
            fmt.mBytesPerFrame = fmt.mBytesPerPacket = 2 * ch;
        } else {
            fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
            fmt.mBitsPerChannel = 32;
            fmt.mBytesPerFrame = fmt.mBytesPerPacket = 4 * ch;
        }
    }
    return fmt;
}

static void pushBandFrame(const SGMusicBandFrame *frame, void *context) {
    (void)context;
    unsigned head = atomic_load_explicit(&sg_head, memory_order_relaxed);
    unsigned tail = atomic_load_explicit(&sg_tail, memory_order_acquire);
    if (head - tail >= kRingSize) return;
    sg_ring[head & (kRingSize - 1)] = *frame;
    atomic_store_explicit(&sg_head, head + 1, memory_order_release);
}

static OSStatus rendered(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp,
                         UInt32 bus, UInt32 frames, AudioBufferList *data) {
    if (!flags || (*flags & kAudioUnitRenderAction_PostRender) == 0 || bus != 0 || !data || !data->mNumberBuffers || frames == 0) {
        return noErr;
    }
    if (!atomic_load_explicit(&sg_listening, memory_order_acquire)) return noErr;
    if ((*flags & kAudioUnitRenderAction_OutputIsSilence) != 0) return noErr;

    if (atomic_flag_test_and_set_explicit(&sg_dspBusy, memory_order_acquire)) return noErr;

    size_t slotIndex = (size_t)(uintptr_t)refCon;
    AudioStreamBasicDescription outASBD = {0}, inASBD = {0};
    BOOL hasOut = NO, hasIn = NO;
    readSlotSnapshot(slotIndex, &outASBD, &hasOut, &inASBD, &hasIn);

    double fallbackRate = loadDouble(&sg_fallbackRateBits);
    if (fallbackRate < 8000.0 || fallbackRate > 192000.0) fallbackRate = 48000.0;

    UInt32 cappedFrames = frames < kMonoStackFrames ? frames : kMonoStackFrames;
    float mono[kMonoStackFrames];
    double sampleRate = fallbackRate;
    BOOL extracted = NO;

    // Try Output scope format first (hardware format), then Input scope (client format), then infer from buffer layout.
    if (hasOut && extractMonoPCM(data, 0, cappedFrames, &outASBD, mono)) {
        sampleRate = outASBD.mSampleRate;
        extracted = YES;
    } else if (hasIn && extractMonoPCM(data, 0, cappedFrames, &inASBD, mono)) {
        sampleRate = inASBD.mSampleRate;
        extracted = YES;
    } else {
        AudioStreamBasicDescription inferred = inferFormatFromBuffer(data, frames, hasOut ? outASBD.mSampleRate : (hasIn ? inASBD.mSampleRate : fallbackRate));
        if (extractMonoPCM(data, 0, cappedFrames, &inferred, mono)) {
            sampleRate = inferred.mSampleRate;
            extracted = YES;
        }
    }

    if (!extracted) {
        atomic_fetch_add_explicit(&sg_skipped, 1, memory_order_relaxed);
        atomic_flag_clear_explicit(&sg_dspBusy, memory_order_release);
        return noErr;
    }

    static double analyzedRate = 0.0;
    static unsigned analyzedGen = 0;
    unsigned gen = atomic_load_explicit(&sg_generation, memory_order_acquire);
    double cutoffHz = loadDouble(&sg_cutoffHzBits);
    if (cutoffHz < 40.0 || cutoffHz > 400.0) cutoffHz = 120.0;

    if (fabs(sampleRate - analyzedRate) >= 1.0 || gen != analyzedGen) {
        SGMusicAnalyzerReset(&sg_analyzer, sampleRate, cutoffHz, 1.0 / sg_secondsPerTick);
        analyzedRate = sampleRate;
        analyzedGen = gen;
    } else {
        SGMusicAnalyzerSetBassCutoff(&sg_analyzer, cutoffHz);
    }

    atomic_store_explicit(&sg_lastFrames, cappedFrames, memory_order_relaxed);
    uint64_t hostTime = (timestamp && (timestamp->mFlags & kAudioTimeStampHostTimeValid)) ? timestamp->mHostTime : mach_absolute_time();

    unsigned headBefore = atomic_load_explicit(&sg_head, memory_order_relaxed);
    SGMusicAnalyzerProcess(&sg_analyzer, mono, cappedFrames, hostTime, pushBandFrame, NULL);
    unsigned headAfter = atomic_load_explicit(&sg_head, memory_order_relaxed);

    atomic_flag_clear_explicit(&sg_dspBusy, memory_order_release);

    if (headAfter != headBefore && sg_wake) {
        dispatch_semaphore_signal(sg_wake);
    }
    return noErr;
}

#pragma mark - output unit tracking & AudioToolbox rebindings

static OSStatus (*sg_startOutput)(AudioUnit unit);
static OSStatus (*sg_setProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
static OSStatus (*sg_disposeUnit)(AudioComponentInstance);

static void formatChanged(void *refCon, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element);

static size_t findOrAllocSlotLocked(AudioUnit unit, AudioUnit *evictedUnit, size_t *evictedSlot) {
    if (evictedUnit) *evictedUnit = NULL;
    if (evictedSlot) *evictedSlot = 0;
    size_t freeIdx = kMaxTrackedUnits, oldestIdx = 0;
    uint64_t oldestUse = UINT64_MAX;
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit == unit) {
            sg_units[i].lastUsed = ++sg_unitCounter;
            return i;
        }
        if (sg_units[i].unit == NULL && freeIdx == kMaxTrackedUnits) freeIdx = i;
        if (sg_units[i].lastUsed < oldestUse) {
            oldestUse = sg_units[i].lastUsed;
            oldestIdx = i;
        }
    }
    size_t target = freeIdx < kMaxTrackedUnits ? freeIdx : oldestIdx;
    SGUnitSlot *slot = &sg_units[target];
    if (slot->unit && slot->notifyAttached) {
        if (evictedUnit) *evictedUnit = slot->unit;
        if (evictedSlot) *evictedSlot = target;
    }
    uint32_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
    atomic_store_explicit(&slot->seq, s + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    slot->unit = unit;
    memset(&slot->outASBD, 0, sizeof(slot->outASBD));
    memset(&slot->inASBD, 0, sizeof(slot->inASBD));
    slot->hasOutFormat = NO;
    slot->hasInFormat = NO;
    slot->notifyAttached = NO;
    slot->lastUsed = ++sg_unitCounter;
    atomic_store_explicit(&slot->seq, s + 2u, memory_order_release);
    return target;
}

static void refreshUnitFormats(AudioUnit unit) {
    if (!unit) return;
    AudioStreamBasicDescription outFmt = {0}, inFmt = {0};
    BOOL hasOut = queryScopeFormat(unit, kAudioUnitScope_Output, &outFmt);
    BOOL hasIn = queryScopeFormat(unit, kAudioUnitScope_Input, &inFmt);
    if (!hasOut && !hasIn) return;

    os_unfair_lock_lock(&sg_unitLock);
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit == unit) {
            SGUnitSlot *slot = &sg_units[i];
            uint32_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
            atomic_store_explicit(&slot->seq, s + 1u, memory_order_relaxed);
            atomic_thread_fence(memory_order_release);
            if (hasOut) { slot->outASBD = outFmt; slot->hasOutFormat = YES; }
            if (hasIn) { slot->inASBD = inFmt; slot->hasInFormat = YES; }
            atomic_store_explicit(&slot->seq, s + 2u, memory_order_release);
            break;
        }
    }
    os_unfair_lock_unlock(&sg_unitLock);
}

static void refreshAllTrackedUnitFormats(void) {
    AudioUnit snapshot[kMaxTrackedUnits] = {0};
    size_t count = 0;
    os_unfair_lock_lock(&sg_unitLock);
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit) snapshot[count++] = sg_units[i].unit;
    }
    os_unfair_lock_unlock(&sg_unitLock);
    for (size_t i = 0; i < count; i++) refreshUnitFormats(snapshot[i]);
}

static void formatChanged(void *refCon, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element) {
    (void)refCon;
    if (property == kAudioUnitProperty_StreamFormat && element == 0 &&
        (scope == kAudioUnitScope_Output || scope == kAudioUnitScope_Input)) {
        refreshUnitFormats(unit);
    }
}

static void attachOutputUnit(AudioUnit unit) {
    if (!isOutputAudioUnit(unit)) return;

    AudioStreamBasicDescription outFmt = {0}, inFmt = {0};
    BOOL hasOut = queryScopeFormat(unit, kAudioUnitScope_Output, &outFmt);
    BOOL hasIn = queryScopeFormat(unit, kAudioUnitScope_Input, &inFmt);

    AudioUnit evicted = NULL;
    size_t evictedSlot = 0;
    BOOL needAttach = NO;

    os_unfair_lock_lock(&sg_unitLock);
    size_t slotIdx = findOrAllocSlotLocked(unit, &evicted, &evictedSlot);
    SGUnitSlot *slot = &sg_units[slotIdx];
    uint32_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
    atomic_store_explicit(&slot->seq, s + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    if (hasOut) { slot->outASBD = outFmt; slot->hasOutFormat = YES; }
    if (hasIn) { slot->inASBD = inFmt; slot->hasInFormat = YES; }
    needAttach = !slot->notifyAttached;
    if (needAttach) slot->notifyAttached = YES;
    atomic_store_explicit(&slot->seq, s + 2u, memory_order_release);
    os_unfair_lock_unlock(&sg_unitLock);

    if (evicted) {
        AudioUnitRemoveRenderNotify(evicted, rendered, (void *)(uintptr_t)evictedSlot);
        AudioUnitRemovePropertyListenerWithUserData(evicted, kAudioUnitProperty_StreamFormat, formatChanged, NULL);
    }

    if (needAttach) {
        AudioUnitRemovePropertyListenerWithUserData(unit, kAudioUnitProperty_StreamFormat, formatChanged, NULL);
        AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, formatChanged, NULL);
        OSStatus st = AudioUnitAddRenderNotify(unit, rendered, (void *)(uintptr_t)slotIdx);
        if (st != noErr) {
            SGLog(@"music haptics: render notify attach failed (%d)", (int)st);
            os_unfair_lock_lock(&sg_unitLock);
            if (sg_units[slotIdx].unit == unit) sg_units[slotIdx].notifyAttached = NO;
            os_unfair_lock_unlock(&sg_unitLock);
        } else {
            SGLog(@"music haptics: attached output unit (out=%.0f Hz/%uch, in=%.0f Hz/%uch)",
                  hasOut ? outFmt.mSampleRate : 0.0, hasOut ? (unsigned)outFmt.mChannelsPerFrame : 0u,
                  hasIn ? inFmt.mSampleRate : 0.0, hasIn ? (unsigned)inFmt.mChannelsPerFrame : 0u);
        }
    }
}

static void untrackUnit(AudioUnit unit) {
    if (!unit) return;
    BOOL removeNotify = NO;
    size_t idx = 0;
    os_unfair_lock_lock(&sg_unitLock);
    for (size_t i = 0; i < kMaxTrackedUnits; i++) {
        if (sg_units[i].unit == unit) {
            SGUnitSlot *slot = &sg_units[i];
            removeNotify = slot->notifyAttached;
            idx = i;
            uint32_t s = atomic_load_explicit(&slot->seq, memory_order_relaxed);
            atomic_store_explicit(&slot->seq, s + 1u, memory_order_relaxed);
            atomic_thread_fence(memory_order_release);
            slot->unit = NULL;
            slot->hasOutFormat = NO;
            slot->hasInFormat = NO;
            slot->notifyAttached = NO;
            memset(&slot->outASBD, 0, sizeof(slot->outASBD));
            memset(&slot->inASBD, 0, sizeof(slot->inASBD));
            atomic_store_explicit(&slot->seq, s + 2u, memory_order_release);
            break;
        }
    }
    os_unfair_lock_unlock(&sg_unitLock);
    if (removeNotify) {
        AudioUnitRemoveRenderNotify(unit, rendered, (void *)(uintptr_t)idx);
        AudioUnitRemovePropertyListenerWithUserData(unit, kAudioUnitProperty_StreamFormat, formatChanged, NULL);
    }
}

static OSStatus startOutput(AudioUnit unit) {
    if (unit) attachOutputUnit(unit);
    return sg_startOutput(unit);
}

static OSStatus hookedSetProperty(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                                  AudioUnitElement element, const void *data, UInt32 size) {
    OSStatus status = sg_setProperty(unit, property, scope, element, data, size);
    if (status == noErr && unit && element == 0) {
        if (property == kAudioUnitProperty_StreamFormat && data && size >= sizeof(AudioStreamBasicDescription) &&
            (scope == kAudioUnitScope_Output || scope == kAudioUnitScope_Input) && isOutputAudioUnit(unit)) {
            refreshUnitFormats(unit);
        } else if ((property == kAudioUnitProperty_SetRenderCallback || property == kAudioUnitProperty_MakeConnection) &&
                   scope == kAudioUnitScope_Input && isOutputAudioUnit(unit)) {
            attachOutputUnit(unit);
        }
    }
    return status;
}

static OSStatus hookedDisposeUnit(AudioComponentInstance instance) {
    if (instance) untrackUnit(instance);
    return sg_disposeUnit(instance);
}

#pragma mark - 5-band tactile mixer & CoreHaptics player thread

typedef struct {
    float intensity;
    float sharpness;
    float transientIntensity;
    float transientSharpness;
} SGMixedHaptic;

static SGMixedHaptic mixBandsLive(const SGMusicBandFrame *b) {
    float master = (float)loadDouble(&sg_masterBits);
    float bassGain = (float)loadDouble(&sg_bassGainBits);
    float kicksGain = (float)loadDouble(&sg_kicksGainBits);
    float drumsGain = (float)loadDouble(&sg_drumsGainBits);
    float melodyGain = (float)loadDouble(&sg_melodyGainBits);
    float vocalsGain = (float)loadDouble(&sg_vocalsGainBits);

    float cBass = b->bass * bassGain;
    float cVocal = b->vocals * vocalsGain;
    float cMelody = b->melody * melodyGain;
    float cDrum = b->drumBody * drumsGain;

    // Peak-preserving harmonic blend: strongest band leads while secondary bands add fullness
    // without flattening dynamics into constant 1.0 saturation.
    float maxBand = fmaxf(fmaxf(cBass, cVocal), fmaxf(cMelody, cDrum));
    float sumOthers = (cBass + cVocal + cMelody + cDrum) - maxBand;
    float blended = maxBand + sumOthers * 0.35f;
    float driven = blended * master;
    float intensity = driven > 0.0f
        ? clampFloat((driven / (1.0f + 0.25f * driven)) * 1.25f, 0.0f, 1.0f)
        : 0.0f;

    // Energy-weighted tactile sharpness so each musical element has a distinct texture:
    // Bass = deep warm rumble (0.15), Vocals = silky mid (0.48),
    // Melody = bright crystalline (0.72), Drums = crisp percussive (0.90).
    float totalWeight = cBass + cVocal + cMelody + cDrum;
    float sharpness = 0.30f;
    if (totalWeight > 0.001f) {
        sharpness = (cBass * 0.15f + cVocal * 0.48f + cMelody * 0.72f + cDrum * 0.90f) / totalWeight;
    }
    sharpness = clampFloat(sharpness, 0.08f, 0.96f);

    float kickInt = (kicksGain > 0.0f && b->kickTransient > 0.0f)
        ? clampFloat(b->kickTransient * kicksGain * master, 0.22f, 1.0f)
        : 0.0f;
    float drumInt = (drumsGain > 0.0f && b->drumTransient > 0.0f)
        ? clampFloat(b->drumTransient * drumsGain * master, 0.18f, 0.95f)
        : 0.0f;

    float tInt = 0.0f;
    float tSharp = 0.60f;
    if (kickInt > 0.0f && drumInt > 0.0f) {
        tInt = fmaxf(kickInt, drumInt);
        tSharp = (kickInt * 0.55f + drumInt * 0.92f) / (kickInt + drumInt);
    } else if (kickInt > 0.0f) {
        tInt = kickInt;
        tSharp = 0.55f;
    } else if (drumInt > 0.0f) {
        tInt = drumInt;
        tSharp = 0.92f;
    }

    return (SGMixedHaptic){intensity, sharpness, tInt, tSharp};
}

static CHHapticEngine *sg_engine;
static BOOL sg_engineRunning;
static atomic_bool sg_engineStopped;
static atomic_bool sg_engineResetNeeded;
static id<CHHapticAdvancedPatternPlayer> sg_continuousPlayer;
static BOOL sg_continuousPlaying;
static float sg_lastSentIntensity = -1.0f;
static float sg_lastSentSharpness = -1.0f;
static double sg_lastParamSentAt;
static double sg_retryAt;
// Retain recently started transient players so ARC never cancels in-flight scheduled hits.
static id<CHHapticPatternPlayer> sg_transientPool[kTransientPoolSize];
static NSUInteger sg_transientSlot;

static void clearTransientPool(void) {
    for (NSUInteger i = 0; i < kTransientPoolSize; i++) sg_transientPool[i] = nil;
    sg_transientSlot = 0;
}

static void stopEngine(BOOL tearDownEngine) {
    if (sg_continuousPlayer && sg_continuousPlaying) {
        [sg_continuousPlayer stopAtTime:CHHapticTimeImmediate error:nil];
    }
    sg_continuousPlaying = NO;
    sg_lastSentIntensity = -1.0f;
    sg_lastSentSharpness = -1.0f;
    clearTransientPool();
    if (sg_engine && sg_engineRunning) {
        [sg_engine stopWithCompletionHandler:^(__unused NSError *error) {}];
    }
    sg_engineRunning = NO;
    if (tearDownEngine) {
        sg_continuousPlayer = nil;
        sg_engine = nil;
    }
}

static BOOL ensureEngineAndContinuousPlayer(void) {
    static BOOL supported, checked;
    if (!checked) {
        checked = YES;
        supported = (NSClassFromString(@"CHHapticEngine") != Nil) &&
                    CHHapticEngine.capabilitiesForHardware.supportsHaptics;
        if (!supported) SGLog(@"music haptics: device hardware does not support Core Haptics");
    }
    if (!supported) return NO;

    if (atomic_exchange_explicit(&sg_engineResetNeeded, false, memory_order_acq_rel)) {
        stopEngine(YES);
    } else if (atomic_exchange_explicit(&sg_engineStopped, false, memory_order_acq_rel)) {
        sg_engineRunning = NO;
        sg_continuousPlaying = NO;
        sg_continuousPlayer = nil;
        sg_lastSentIntensity = -1.0f;
        clearTransientPool();
    }

    double now = hostSeconds(mach_absolute_time());
    if (!sg_engineRunning && now < sg_retryAt) return NO;

    NSError *error = nil;
    if (!sg_engine) {
        CHHapticEngine *engine = [[CHHapticEngine alloc] initWithAudioSession:AVAudioSession.sharedInstance error:&error];
        if (!engine) {
            error = nil;
            engine = [[CHHapticEngine alloc] initAndReturnError:&error];
        }
        if (!engine || error) {
            sg_retryAt = now + kStartRetryAfter;
            static int logged;
            if (logged++ < 3) SGLog(@"music haptics: CHHapticEngine init failed: %@", error);
            return NO;
        }
        engine.playsHapticsOnly = YES;
        engine.autoShutdownEnabled = NO;
        engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
            atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
            SGLog(@"music haptics: engine stopped (reason %ld)", (long)reason);
        };
        engine.resetHandler = ^{
            atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
            SGLog(@"music haptics: engine reset");
        };
        sg_engine = engine;
    }

    if (!sg_engineRunning) {
        error = nil;
        if (![sg_engine startAndReturnError:&error]) {
            sg_retryAt = now + kStartRetryAfter;
            static int logged;
            if (logged++ < 3) SGLog(@"music haptics: engine start failed: %@", error);
            return NO;
        }
        sg_engineRunning = YES;
        sg_retryAt = 0;
    }

    if (!sg_continuousPlayer) {
        CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
        CHHapticEventParameter *pSharp = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.0f];
        CHHapticEvent *hum = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                           parameters:@[pInt, pSharp]
                                                         relativeTime:0.0
                                                             duration:kContinuousDuration];
        error = nil;
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[hum] parameters:@[] error:&error];
        if (!pattern || error) {
            sg_retryAt = now + kStartRetryAfter;
            return NO;
        }
        error = nil;
        id<CHHapticAdvancedPatternPlayer> player = [sg_engine createAdvancedPlayerWithPattern:pattern error:&error];
        if (!player || error) {
            sg_retryAt = now + kStartRetryAfter;
            return NO;
        }
        player.loopEnabled = YES;
        player.loopEnd = kContinuousLoopEnd;
        sg_continuousPlayer = player;
        sg_continuousPlaying = NO;
    }

    if (!sg_continuousPlaying) {
        error = nil;
        if (![sg_continuousPlayer startAtTime:CHHapticTimeImmediate error:&error]) {
            sg_continuousPlaying = NO;
            sg_engineRunning = NO;
            sg_retryAt = now + kStartRetryAfter;
            static int logged;
            if (logged++ < 3) SGLog(@"music haptics: continuous start failed: %@", error);
            return NO;
        }
        sg_continuousPlaying = YES;
        sg_lastSentIntensity = -1.0f;
        sg_lastSentSharpness = -1.0f;
    }
    return YES;
}

static NSTimeInterval scheduledTimeFor(uint64_t hostTime) {
    double now = hostSeconds(mach_absolute_time());
    double latency = loadDouble(&sg_latencyBits);
    double heard = hostSeconds(hostTime) + latency - kHapticLead;
    double lead = heard - now;
    if (lead <= 0.002) return CHHapticTimeImmediate;
    if (lead > kMaxScheduleLead) lead = kMaxScheduleLead;
    return sg_engine.currentTime + lead;
}

static void sendContinuous(float intensity, float sharpness, NSTimeInterval atTime) {
    if (!sg_continuousPlayer || !sg_continuousPlaying) return;
    intensity = clampFloat(intensity, 0.0f, 1.0f);
    sharpness = clampFloat(sharpness, 0.0f, 1.0f);

    double now = hostSeconds(mach_absolute_time());
    BOOL refreshDue = (now - sg_lastParamSentAt) >= kParamRefreshInterval;
    if (!refreshDue &&
        fabsf(intensity - sg_lastSentIntensity) < 0.008f &&
        fabsf(sharpness - sg_lastSentSharpness) < 0.015f &&
        !(intensity == 0.0f && sg_lastSentIntensity > 0.0f)) {
        return;
    }

    CHHapticDynamicParameter *pInt = [[CHHapticDynamicParameter alloc]
        initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:intensity relativeTime:0.0];
    CHHapticDynamicParameter *pSharp = [[CHHapticDynamicParameter alloc]
        initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl value:sharpness relativeTime:0.0];
    NSError *error = nil;
    if ([sg_continuousPlayer sendParameters:@[pInt, pSharp] atTime:atTime error:&error]) {
        sg_lastSentIntensity = intensity;
        sg_lastSentSharpness = sharpness;
        sg_lastParamSentAt = now;
    } else {
        sg_continuousPlaying = NO;
        sg_engineRunning = NO;
        sg_retryAt = now + kStartRetryAfter;
    }
}

static void playTransient(float intensity, float sharpness, NSTimeInterval atTime) {
    if (!sg_engine || !sg_engineRunning) return;
    intensity = clampFloat(intensity, 0.05f, 1.0f);
    sharpness = clampFloat(sharpness, 0.10f, 1.0f);

    CHHapticEventParameter *pInt = [[CHHapticEventParameter alloc]
        initWithParameterID:CHHapticEventParameterIDHapticIntensity value:intensity];
    CHHapticEventParameter *pSharp = [[CHHapticEventParameter alloc]
        initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness];
    CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
                                                      parameters:@[pInt, pSharp]
                                                    relativeTime:0.0];
    NSError *error = nil;
    CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&error];
    if (!pattern || error) return;
    id<CHHapticPatternPlayer> player = [sg_engine createPlayerWithPattern:pattern error:&error];
    if (!player || error) return;
    if ([player startAtTime:atTime error:&error]) {
        sg_transientPool[sg_transientSlot] = player;
        sg_transientSlot = (sg_transientSlot + 1) % kTransientPoolSize;
    } else if (error && (error.code == CHHapticErrorCodeEngineNotRunning || error.code == CHHapticErrorCodeServerInterrupted)) {
        atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
    }
}

static void *playerLoop(void *unused) {
    (void)unused;
    pthread_setname_np("spotifyglass.music-haptics");
    double lastAudioAt = 0.0;
    BOOL idle = YES;

    for (;;) {
        dispatch_time_t wait = idle
            ? DISPATCH_TIME_FOREVER
            : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC));
        dispatch_semaphore_wait(sg_wake, wait);

        @autoreleasepool {
            double now = hostSeconds(mach_absolute_time());
            if (!atomic_load_explicit(&sg_listening, memory_order_acquire)) {
                unsigned h = atomic_load_explicit(&sg_head, memory_order_acquire);
                atomic_store_explicit(&sg_tail, h, memory_order_release);
                stopEngine(NO);
                idle = YES;
                continue;
            }

            unsigned head = atomic_load_explicit(&sg_head, memory_order_acquire);
            unsigned tail = atomic_load_explicit(&sg_tail, memory_order_relaxed);

            if (tail != head) {
                // Coalesce queued frames to the latest continuous energies while preserving max transients.
                SGMusicBandFrame merged = {0};
                for (; tail != head; tail++) {
                    SGMusicBandFrame f = sg_ring[tail & (kRingSize - 1)];
                    merged.hostTime = f.hostTime;
                    merged.bass = f.bass;
                    merged.vocals = f.vocals;
                    merged.melody = f.melody;
                    merged.drumBody = f.drumBody;
                    if (f.kickTransient > merged.kickTransient) merged.kickTransient = f.kickTransient;
                    if (f.drumTransient > merged.drumTransient) merged.drumTransient = f.drumTransient;
                }
                atomic_store_explicit(&sg_tail, head, memory_order_release);

                SGMixedHaptic mixed = mixBandsLive(&merged);
                lastAudioAt = now;
                idle = NO;

                if (mixed.intensity <= 0.005f && mixed.transientIntensity <= 0.0f) {
                    if (sg_continuousPlaying && sg_lastSentIntensity > 0.0f) {
                        sendContinuous(0.0f, 0.0f, CHHapticTimeImmediate);
                    }
                } else if (ensureEngineAndContinuousPlayer()) {
                    NSTimeInterval at = scheduledTimeFor(merged.hostTime);
                    sendContinuous(mixed.intensity, mixed.sharpness, CHHapticTimeImmediate);
                    if (mixed.transientIntensity > 0.0f) {
                        playTransient(mixed.transientIntensity, mixed.transientSharpness, at);
                    }
                }
                continue;
            }

            double elapsed = now - lastAudioAt;
            if (elapsed >= kSilenceGateAfter && sg_continuousPlaying && sg_lastSentIntensity > 0.0f) {
                sendContinuous(0.0f, 0.0f, CHHapticTimeImmediate);
                atomic_fetch_add_explicit(&sg_generation, 1, memory_order_release);
            }
            if (elapsed >= kEngineStopAfter) {
                stopEngine(NO);
                idle = YES;
            }
        }
    }
    return NULL;
}

#pragma mark - lifecycle & live settings

static void readAudioSessionInfo(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    storeDouble(&sg_latencyBits, session.outputLatency);
    double sr = session.sampleRate;
    if (sr >= 8000.0 && sr <= 192000.0) {
        storeDouble(&sg_fallbackRateBits, sr);
    }
}

static void readSettings(void) {
    storeDouble(&sg_masterBits, SGHapticsStrength(SGKeyMusicStrength));
    storeDouble(&sg_bassGainBits, SGFlag(SGKeyMusicBassEnabled, YES) ? SGMusicElementStrength(SGKeyMusicBassStrength, 100) : 0.0);
    storeDouble(&sg_kicksGainBits, SGFlag(SGKeyMusicKicksEnabled, YES) ? SGMusicElementStrength(SGKeyMusicKicksStrength, 100) : 0.0);
    storeDouble(&sg_drumsGainBits, SGFlag(SGKeyMusicDrumsEnabled, YES) ? SGMusicElementStrength(SGKeyMusicDrumsStrength, 80) : 0.0);
    storeDouble(&sg_melodyGainBits, SGFlag(SGKeyMusicMelodyEnabled, YES) ? SGMusicElementStrength(SGKeyMusicMelodyStrength, 80) : 0.0);
    storeDouble(&sg_vocalsGainBits, SGFlag(SGKeyMusicVocalsEnabled, YES) ? SGMusicElementStrength(SGKeyMusicVocalsStrength, 80) : 0.0);
    storeDouble(&sg_cutoffHzBits, SGMusicBassCutoffHz());
}

static void updateListening(void) {
    BOOL listening = atomic_load_explicit(&sg_enabled, memory_order_acquire)
                  && atomic_load_explicit(&sg_active, memory_order_acquire)
                  && !atomic_load_explicit(&sg_interrupted, memory_order_acquire)
                  && !SGAppIsBackgrounded()
                  && !SGPowerIsThrottled();

    if (atomic_exchange_explicit(&sg_listening, listening, memory_order_acq_rel) == listening) return;

    if (listening) {
        atomic_fetch_add_explicit(&sg_generation, 1, memory_order_release);
        readAudioSessionInfo();
        refreshAllTrackedUnitFormats();
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            pthread_attr_t attributes;
            pthread_attr_init(&attributes);
            pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INTERACTIVE, 0);
            pthread_t thread;
            if (pthread_create(&thread, &attributes, playerLoop, NULL) == 0) pthread_detach(thread);
            pthread_attr_destroy(&attributes);
        });
    }
    if (sg_wake) dispatch_semaphore_signal(sg_wake);
}

void SGSetMusicHapticsEnabled(BOOL on) {
    if (!sg_wake) return;
    atomic_store_explicit(&sg_enabled, on, memory_order_release);
    if (on) {
        readSettings();
        if (NSThread.isMainThread) {
            BOOL activeNow = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
            atomic_store_explicit(&sg_active, activeNow, memory_order_release);
        }
    }
    updateListening();
}

void SGMusicHapticsSettingsChanged(void) {
    if (!sg_wake) return;
    readSettings();
    dispatch_semaphore_signal(sg_wake);
}

%ctor {
    SGMigrateKey(SGKeyMusicHapticsWas, SGKeyMusicHaptics);
    SGMigrateKey(SGKeyMusicStrengthWas, SGKeyMusicStrength);
    SGMigrateKey(SGKeyMusicFollowsWas, SGKeyMusicFollows);

    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    sg_secondsPerTick = (double)timebase.numer / (double)timebase.denom / 1e9;
    storeDouble(&sg_fallbackRateBits, 48000.0);

    if (!SGRebindImport("AudioOutputUnitStart", startOutput, (void **)&sg_startOutput) || !sg_startOutput) {
        SGLog(@"music haptics: Spotify does not import AudioOutputUnitStart, Music Haptics is inactive");
        return;
    }
    if (!SGRebindImport("AudioUnitSetProperty", hookedSetProperty, (void **)&sg_setProperty)) {
        sg_setProperty = NULL;
    }
    if (!SGRebindImport("AudioComponentInstanceDispose", hookedDisposeUnit, (void **)&sg_disposeUnit)) {
        sg_disposeUnit = NULL;
    }

    sg_wake = dispatch_semaphore_create(0);
    readSettings();
    readAudioSessionInfo();
    atomic_store_explicit(&sg_enabled, SGFlag(SGKeyMusicHaptics, NO), memory_order_release);

    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL isActive = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
        atomic_store_explicit(&sg_active, isActive, memory_order_release);
        updateListening();
    });

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_active, true, memory_order_release);
        atomic_store_explicit(&sg_interrupted, false, memory_order_release);
        updateListening();
    }];
    [center addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_active, true, memory_order_release);
        atomic_store_explicit(&sg_interrupted, false, memory_order_release);
        updateListening();
    }];
    [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_active, false, memory_order_release);
        updateListening();
    }];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_active, false, memory_order_release);
        updateListening();
    }];
    [center addObserverForName:SGPowerThrottleDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        updateListening();
    }];
    [center addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
        if (![typeNum isKindOfClass:NSNumber.class]) return;
        AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)typeNum.unsignedIntegerValue;
        if (type == AVAudioSessionInterruptionTypeBegan) {
            atomic_store_explicit(&sg_interrupted, true, memory_order_release);
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            atomic_store_explicit(&sg_interrupted, false, memory_order_release);
            atomic_store_explicit(&sg_engineStopped, true, memory_order_release);
        }
        updateListening();
    }];
    [center addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        atomic_store_explicit(&sg_engineResetNeeded, true, memory_order_release);
        atomic_fetch_add_explicit(&sg_generation, 1, memory_order_release);
        readAudioSessionInfo();
        refreshAllTrackedUnitFormats();
        if (sg_wake) dispatch_semaphore_signal(sg_wake);
    }];
    [center addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        readAudioSessionInfo();
        refreshAllTrackedUnitFormats();
        atomic_fetch_add_explicit(&sg_generation, 1, memory_order_release);
    }];
}

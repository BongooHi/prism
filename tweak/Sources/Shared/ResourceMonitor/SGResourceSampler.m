#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <mach/task_info.h>
#import <mach/thread_info.h>
#import <pthread.h>
#import <string.h>
#import "Core/SGCore.h"
#import "ResourceMonitor.h"
#import "SGResourceSampler.h"

NSNotificationName const SGResourceSnapshotDidUpdateNotification = @"spotifyglass.diagnostics.resourceMonitor.snapshotDidUpdate";

@implementation SGThreadSample
@end

@implementation SGResourceSnapshot

- (NSString *)thermalStateLabel {
    switch (self.thermalState) {
        case NSProcessInfoThermalStateNominal:  return @"Nominal";
        case NSProcessInfoThermalStateFair:     return @"Fair";
        case NSProcessInfoThermalStateSerious:  return @"Serious";
        case NSProcessInfoThermalStateCritical: return @"Critical";
    }
    return @"Nominal";
}

- (NSString *)formattedReport {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"=== Prism Live Resource Monitor ===\n"];
    [s appendFormat:@"CPU: %.1f%% (%lu threads)\n", self.totalCPUPercent, (unsigned long)self.threadCount];
    [s appendFormat:@"RAM (phys_footprint): %.1f MB\n", self.physFootprintMB];
    [s appendFormat:@"SGCache RAM: %.1f MB (Lyrics %.1f MB · Media %.1f MB)\n",
        self.cacheRAMMB + self.mediaCacheRAMMB, self.cacheRAMMB, self.mediaCacheRAMMB];
    [s appendFormat:@"Thermal: %@ (Throttle: %@)\n", self.thermalStateLabel, self.powerThrottled ? @"ACTIVE" : @"Off"];
    if (self.fps >= 0) [s appendFormat:@"FPS: %.0f fps\n", self.fps];

    [s appendString:@"\n--- Subsystems ---\n"];
    [s appendFormat:@"Main Thread:      %.1f%% CPU\n", self.mainThreadCPUPercent];
    [s appendFormat:@"Audio/CoreAudio:  %.1f%% CPU (%.0f buf/s)\n", self.audioCPUPercent, self.audioBuffersPerSec];

    NSString *hapticsStr = @"Off";
    switch (self.subsystem.hapticsMode) {
        case SGTelemetryHapticsIdle:        hapticsStr = @"Idle"; break;
        case SGTelemetryHapticsCustom5Band: hapticsStr = @"Custom 5-Band"; break;
        case SGTelemetryHapticsAppleNative: hapticsStr = @"Apple Native Yield"; break;
        default: break;
    }
    [s appendFormat:@"MusicHaptics:     %@ (%.1f%% CPU, %.0f sends/s)\n", hapticsStr, self.hapticsCPUPercent, self.hapticsSendsPerSec];

    NSString *fluidStr = self.subsystem.fluidPausedForCanvas
        ? @"Paused (Canvas active)"
        : (self.subsystem.fluidActiveViews > 0
            ? [NSString stringWithFormat:@"Active (%d view, %.0f/%d fps)", self.subsystem.fluidActiveViews, self.fluidMeasuredFPS, self.subsystem.fluidTargetFPS]
            : @"Idle");
    [s appendFormat:@"SGRFluidArtwork:  %@\n", fluidStr];

    NSString *canvasSrc = @"None";
    if (self.subsystem.canvasSource == SGTelemetryCanvasSourceAppleMusic) canvasSrc = @"Apple Music HLS";
    else if (self.subsystem.canvasSource == SGTelemetryCanvasSourceSpotify) canvasSrc = @"Spotify Canvas";
    NSString *matchNote = self.subsystem.canvasCoverMatchPercent >= 0
        ? [NSString stringWithFormat:@", match %d%%", self.subsystem.canvasCoverMatchPercent]
        : @"";
    NSString *canvasStr = self.subsystem.canvasActive
        ? [NSString stringWithFormat:@"Active (%@, %dx%d, %d surf%@)",
           canvasSrc, self.subsystem.canvasVideoWidth, self.subsystem.canvasVideoHeight,
           self.subsystem.canvasAttachedSurfaces, matchNote]
        : @"Idle";
    [s appendFormat:@"Canvas AVPlayer:  %@\n", canvasStr];

    NSString *spicyStr = self.subsystem.spicyDisplayLinkActive
        ? [NSString stringWithFormat:@"Active (%.0f fps, %d view)", self.spicyMeasuredFPS, self.subsystem.spicyActiveViews]
        : @"Idle";
    [s appendFormat:@"SpicyLyrics DL:   %@\n", spicyStr];
    [s appendFormat:@"Lyrics Net/SQL:   %d in-flight (%llu reqs) · %llu SQLite ops\n",
        self.subsystem.lyricsNetInFlight,
        (unsigned long long)self.subsystem.lyricsNetRequestsTotal,
        (unsigned long long)self.subsystem.lyricsSQLiteOpsTotal];

    [s appendString:@"\n--- Top Active Threads ---\n"];
    for (SGThreadSample *t in self.topThreads) {
        [s appendFormat:@"%5.1f%%  %@ [%@]\n", t.cpuPercent, t.name, t.category];
    }
    return s;
}

@end

@interface SGResourceSampler ()
- (void)handleFPSTick:(CADisplayLink *)link;
@end

@interface SGFPSDisplayLinkProxy : NSObject
@property (nonatomic, weak) SGResourceSampler *target;
@end

@implementation SGFPSDisplayLinkProxy
- (void)onTick:(CADisplayLink *)link {
    [self.target handleFPSTick:link];
}
@end

static pthread_t sg_mainPthread;

static NSString *classifyThreadName(NSString *name, BOOL isMain) {
    if (isMain) return @"Main";
    NSString *lo = name.lowercaseString;
    if ([lo containsString:@"music-haptics"] || [lo containsString:@"haptic"]) return @"MusicHaptics";
    if ([lo containsString:@"audio"] || [lo containsString:@"aurio"] || [lo containsString:@"auremoteio"] || [lo containsString:@"coreaudio"]) return @"Audio";
    if ([lo containsString:@"canvas"] || [lo containsString:@"coremedia"] || [lo containsString:@"videotoolbox"] || [lo containsString:@"mediatoolbox"] || [lo containsString:@"avplayer"] || [lo containsString:@"fig"]) return @"Video/Canvas";
    if ([lo containsString:@"metal"] || [lo containsString:@"fluid"] || [lo containsString:@"ca::render"] || [lo containsString:@"gputools"]) return @"Metal/GPU";
    if ([lo containsString:@"lyrics"] || [lo containsString:@"spicy"] || [lo containsString:@"prism.cache"] || [lo containsString:@"sqlite"]) return @"Lyrics/Cache";
    if ([lo containsString:@"network"] || [lo containsString:@"urlsession"] || [lo containsString:@"cfnetwork"] || [lo containsString:@"nsurl"]) return @"Network";
    if ([lo containsString:@"com.apple.uikit"] || [lo containsString:@"com.apple.coreanimation"]) return @"UI/Render";
    return @"App";
}

@implementation SGResourceSampler {
    dispatch_queue_t _sampleQueue;
    dispatch_source_t _timer;
    CADisplayLink *_fpsLink;
    NSUInteger _fpsFrameCount;
    CFTimeInterval _fpsWindowStart;
    double _measuredFPS;

    BOOL _pageVisible;
    BOOL _pipVisible;
    BOOL _sampling;
    BOOL _hasPrevTelemetry;
    CFTimeInterval _prevSampleTime;
    SGSubsystemTelemetry _prevTelemetry;
    SGResourceSnapshot *_latestSnapshot;
}

+ (instancetype)shared {
    static SGResourceSampler *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (NSThread.isMainThread) {
            sg_mainPthread = pthread_self();
        } else {
            dispatch_sync(dispatch_get_main_queue(), ^{ sg_mainPthread = pthread_self(); });
        }
        inst = [SGResourceSampler new];
    });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _measuredFPS = -1.0;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(lifecycleChanged) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(lifecycleChanged) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(lifecycleChanged) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(lifecycleChanged) name:UIApplicationWillEnterForegroundNotification object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self stopAll];
}

- (SGResourceSnapshot *)latestSnapshot {
    return _latestSnapshot;
}

- (BOOL)isSampling {
    return _sampling;
}

- (void)lifecycleChanged {
    if (NSThread.isMainThread) [self refreshActivationState];
    else dispatch_async(dispatch_get_main_queue(), ^{ [self refreshActivationState]; });
}

- (void)setDiagnosticsPageVisible:(BOOL)visible {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setDiagnosticsPageVisible:visible]; });
        return;
    }
    if (_pageVisible == visible) return;
    _pageVisible = visible;
    [self refreshActivationState];
}

- (void)setPiPVisible:(BOOL)visible {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setPiPVisible:visible]; });
        return;
    }
    if (_pipVisible == visible) return;
    _pipVisible = visible;
    [self refreshActivationState];
}

- (void)refreshActivationState {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshActivationState]; });
        return;
    }
    BOOL masterOn = SGResourceMonitorEnabled();
    BOOL foreground = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    BOOL anyVisible = (_pageVisible || _pipVisible);
    BOOL shouldRun = masterOn && foreground && anyVisible;

    if (shouldRun) {
        [self startAll];
    } else {
        [self stopAll];
    }
}

- (void)startAll {
    if (_sampling) return;
    _sampling = YES;
    _hasPrevTelemetry = NO;
    _fpsFrameCount = 0;
    _fpsWindowStart = 0;
    _measuredFPS = -1.0;

    if (!_sampleQueue) {
        _sampleQueue = dispatch_queue_create("com.prism.resourceMonitor.sampler",
                                             dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    }

    // Live FPS sampled strictly while Resource Monitor page or PiP is visible.
    if (!_fpsLink) {
        SGFPSDisplayLinkProxy *proxy = [SGFPSDisplayLinkProxy new];
        proxy.target = self;
        _fpsLink = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(onTick:)];
        [_fpsLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }

    // 1 Hz Mach/telemetry sampling timer off the main thread.
    if (!_timer) {
        __weak typeof(self) weakSelf = self;
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _sampleQueue);
        dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, (uint64_t)(1.0 * NSEC_PER_SEC), (uint64_t)(0.15 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(_timer, ^{
            [weakSelf takeSampleOffMain];
        });
        dispatch_resume(_timer);
    }
}

- (void)stopAll {
    if (!_sampling && !_timer && !_fpsLink) return;
    _sampling = NO;
    if (_fpsLink) {
        [_fpsLink invalidate];
        _fpsLink = nil;
    }
    _fpsFrameCount = 0;
    _fpsWindowStart = 0;
    _measuredFPS = -1.0;

    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
    _hasPrevTelemetry = NO;
}

- (void)handleFPSTick:(CADisplayLink *)link {
    if (!_sampling) return;
    CFTimeInterval ts = link.timestamp;
    if (_fpsWindowStart <= 0) {
        _fpsWindowStart = ts;
        _fpsFrameCount = 0;
        return;
    }
    _fpsFrameCount++;
    CFTimeInterval dt = ts - _fpsWindowStart;
    if (dt >= 0.5) {
        _measuredFPS = (double)_fpsFrameCount / dt;
        _fpsWindowStart = ts;
        _fpsFrameCount = 0;
    }
}

- (void)takeSampleOffMain {
    if (!SGResourceMonitorEnabled() || SGAppIsBackgrounded()) return;

    SGResourceSnapshot *snap = [SGResourceSnapshot new];
    CFTimeInterval now = CACurrentMediaTime();
    snap.timestamp = now;

    // 1. Real physical memory (TASK_VM_INFO phys_footprint).
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount) == KERN_SUCCESS) {
        snap.physFootprintMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
    }

    // 2. SGCache RAM usage.
    snap.cacheRAMMB = (double)SGCacheRAMUsageBytes() / (1024.0 * 1024.0);
    snap.mediaCacheRAMMB = (double)SGMediaCacheRAMUsageBytes() / (1024.0 * 1024.0);

    // 3. Thermal state & throttle guardrail.
    snap.thermalState = NSProcessInfo.processInfo.thermalState;
    snap.powerThrottled = SGPowerIsThrottled();

    // 4. Per-thread Mach CPU & name breakdown.
    thread_array_t threads = NULL;
    mach_msg_type_number_t threadCount = 0;
    double totalCPU = 0.0;
    double mainCPU = 0.0, audioCPU = 0.0, hapticsCPU = 0.0, videoCPU = 0.0, metalCPU = 0.0, lyricsCPU = 0.0;
    NSMutableArray<SGThreadSample *> *samples = [NSMutableArray array];

    if (task_threads(mach_task_self(), &threads, &threadCount) == KERN_SUCCESS && threads != NULL) {
        snap.threadCount = (NSUInteger)threadCount;
        for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
            thread_t th = threads[i];
            thread_basic_info_data_t basic;
            mach_msg_type_number_t basicCount = THREAD_BASIC_INFO_COUNT;
            kern_return_t kr = thread_info(th, THREAD_BASIC_INFO, (thread_info_t)&basic, &basicCount);
            if (kr == KERN_SUCCESS && !(basic.flags & TH_FLAGS_IDLE)) {
                double pct = ((double)basic.cpu_usage / (double)TH_USAGE_SCALE) * 100.0;
                totalCPU += pct;

                pthread_t pt = pthread_from_mach_thread_np(th);
                BOOL isMain = (pt != NULL && sg_mainPthread != NULL && pthread_equal(pt, sg_mainPthread) != 0);

                char nameBuf[128] = {0};
                if (isMain) {
                    strlcpy(nameBuf, "Main Thread", sizeof(nameBuf));
                } else {
                    if (pt != NULL) {
                        pthread_getname_np(pt, nameBuf, sizeof(nameBuf));
                    }
                    if (nameBuf[0] == '\0') {
                        thread_extended_info_data_t ext;
                        mach_msg_type_number_t extCount = THREAD_EXTENDED_INFO_COUNT;
                        if (thread_info(th, THREAD_EXTENDED_INFO, (thread_info_t)&ext, &extCount) == KERN_SUCCESS && ext.pth_name[0] != '\0') {
                            strlcpy(nameBuf, ext.pth_name, sizeof(nameBuf));
                        }
                    }
                }

                uint64_t tid = 0;
                thread_identifier_info_data_t idInfo;
                mach_msg_type_number_t idCount = THREAD_IDENTIFIER_INFO_COUNT;
                if (thread_info(th, THREAD_IDENTIFIER_INFO, (thread_info_t)&idInfo, &idCount) == KERN_SUCCESS) {
                    tid = idInfo.thread_id;
                }

                NSString *tName = nameBuf[0] != '\0'
                    ? [NSString stringWithUTF8String:nameBuf]
                    : [NSString stringWithFormat:@"Thread #%llu", (unsigned long long)tid];
                if (!tName.length) tName = [NSString stringWithFormat:@"Thread #%llu", (unsigned long long)tid];

                NSString *cat = classifyThreadName(tName, isMain);
                if (isMain) mainCPU += pct;
                else if ([cat isEqualToString:@"Audio"]) audioCPU += pct;
                else if ([cat isEqualToString:@"MusicHaptics"]) hapticsCPU += pct;
                else if ([cat isEqualToString:@"Video/Canvas"]) videoCPU += pct;
                else if ([cat isEqualToString:@"Metal/GPU"]) metalCPU += pct;
                else if ([cat isEqualToString:@"Lyrics/Cache"]) lyricsCPU += pct;

                if (pct >= 0.05 || isMain || [cat isEqualToString:@"MusicHaptics"]) {
                    SGThreadSample *ts = [SGThreadSample new];
                    ts.threadID = tid;
                    ts.name = tName;
                    ts.category = cat;
                    ts.cpuPercent = pct;
                    ts.isMainThread = isMain;
                    [samples addObject:ts];
                }
            }
            // Always release Mach port reference so sampling never leaks send rights.
            mach_port_deallocate(mach_task_self(), th);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threads, (vm_size_t)(threadCount * sizeof(thread_t)));
    }

    [samples sortUsingComparator:^NSComparisonResult(SGThreadSample *a, SGThreadSample *b) {
        if (a.cpuPercent > b.cpuPercent) return NSOrderedAscending;
        if (a.cpuPercent < b.cpuPercent) return NSOrderedDescending;
        if (a.isMainThread != b.isMainThread) return a.isMainThread ? NSOrderedAscending : NSOrderedDescending;
        return [a.name compare:b.name];
    }];
    if (samples.count > 10) [samples removeObjectsInRange:NSMakeRange(10, samples.count - 10)];

    snap.totalCPUPercent = totalCPU;
    snap.mainThreadCPUPercent = mainCPU;
    snap.audioCPUPercent = audioCPU;
    snap.hapticsCPUPercent = hapticsCPU;
    snap.videoCPUPercent = videoCPU;
    snap.metalCPUPercent = metalCPU;
    snap.lyricsCPUPercent = lyricsCPU;
    snap.topThreads = samples;

    // 5. Subsystem atomic telemetry & delta rates.
    SGSubsystemTelemetry cur = SGTelemetrySnapshot();
    snap.subsystem = cur;
    if (_hasPrevTelemetry && now > _prevSampleTime) {
        double dt = now - _prevSampleTime;
        if (cur.fluidFrameCount >= _prevTelemetry.fluidFrameCount) {
            snap.fluidMeasuredFPS = (double)(cur.fluidFrameCount - _prevTelemetry.fluidFrameCount) / dt;
        }
        if (cur.spicyFrameCount >= _prevTelemetry.spicyFrameCount) {
            snap.spicyMeasuredFPS = (double)(cur.spicyFrameCount - _prevTelemetry.spicyFrameCount) / dt;
        }
        if (cur.audioRenderCallbacks >= _prevTelemetry.audioRenderCallbacks) {
            snap.audioBuffersPerSec = (double)(cur.audioRenderCallbacks - _prevTelemetry.audioRenderCallbacks) / dt;
        }
        if (cur.hapticsParamSends >= _prevTelemetry.hapticsParamSends) {
            snap.hapticsSendsPerSec = (double)(cur.hapticsParamSends - _prevTelemetry.hapticsParamSends) / dt;
        }
    }
    _prevTelemetry = cur;
    _prevSampleTime = now;
    _hasPrevTelemetry = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_sampling) return;
        snap.fps = self->_measuredFPS;
        self->_latestSnapshot = snap;
        [NSNotificationCenter.defaultCenter postNotificationName:SGResourceSnapshotDidUpdateNotification object:snap];
    });
}

@end

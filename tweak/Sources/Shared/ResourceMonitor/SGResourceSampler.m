#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <mach/task_info.h>
#import <mach/thread_info.h>
#import <mach/vm_map.h>
#import <dlfcn.h>
#import <notify.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <string.h>
#import "Core/SGCore.h"
#import "ResourceMonitor.h"
#import "SGResourceSampler.h"

NSNotificationName const SGResourceSnapshotDidUpdateNotification = @"spotifyglass.diagnostics.resourceMonitor.snapshotDidUpdate";

@implementation SGThreadSample
@end

@implementation SGSubsystemCPUSample
@end

static NSString *formatBytesCompact(unsigned long long bytes) {
    if (bytes == 0) return @"0 KB";
    if (bytes < 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%llu KB", MAX(1ULL, bytes / 1024ULL)];
    }
    return [NSString stringWithFormat:@"%.2f MB", (double)bytes / (1024.0 * 1024.0)];
}

static NSString *pressureLevelName(NSInteger level) {
    switch (level) {
        case 0: return @"P0 Nominal";
        case 1: return @"P1 Moderate";
        case 2: return @"P2 Heavy";
        case 3: return @"P3 Trapping";
        case 4: return @"P4 Sleeping";
        default: return nil;
    }
}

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

- (NSString *)thermalSummary {
    NSString *state = [self thermalStateLabel];
    if (self.temperatureCelsius > 0.0) {
        if (self.thermalPressureLevel >= 0) {
            return [NSString stringWithFormat:@"%.1f°C · %@ (P%ld)",
                    self.temperatureCelsius, state, (long)self.thermalPressureLevel];
        }
        return [NSString stringWithFormat:@"%.1f°C · %@", self.temperatureCelsius, state];
    }
    if (self.thermalPressureLevel >= 0) {
        return [NSString stringWithFormat:@"%@ · P%ld/4", state, (long)self.thermalPressureLevel];
    }
    return state;
}

- (NSString *)thermalShortBadge {
    if (self.temperatureCelsius > 0.0) {
        return [NSString stringWithFormat:@"%.0f°C", self.temperatureCelsius];
    }
    if (self.thermalPressureLevel >= 0) {
        return [NSString stringWithFormat:@"P%ld", (long)self.thermalPressureLevel];
    }
    switch (self.thermalState) {
        case NSProcessInfoThermalStateNominal:  return @"OK";
        case NSProcessInfoThermalStateFair:     return @"FAIR";
        case NSProcessInfoThermalStateSerious:  return @"HOT";
        case NSProcessInfoThermalStateCritical: return @"CRIT";
    }
    return @"OK";
}

- (NSString *)formattedReport {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"=== Prism Live Resource Monitor ===\n"];
    [s appendFormat:@"CPU: %.1f%% (%lu threads)\n", self.totalCPUPercent, (unsigned long)self.threadCount];
    [s appendFormat:@"RAM (phys_footprint): %.1f MB\n", self.physFootprintMB];
    [s appendFormat:@"SGCache RAM: %@ (Core %@ · Media %@)\n",
        formatBytesCompact(self.cacheRAMBytes + self.mediaCacheRAMBytes),
        formatBytesCompact(self.cacheRAMBytes),
        formatBytesCompact(self.mediaCacheRAMBytes)];
    NSString *pName = pressureLevelName(self.thermalPressureLevel);
    [s appendFormat:@"Thermal: %@%@ (Throttle: %@)\n",
        [self thermalSummary],
        pName ? [NSString stringWithFormat:@" [%@]", pName] : @"",
        self.powerThrottled ? @"ACTIVE" : @"Off"];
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

    [s appendString:@"\n--- Top CPU Consumers (Smoothed) ---\n"];
    for (SGSubsystemCPUSample *g in self.topSubsystems) {
        NSString *detail = g.topDetail.length ? [NSString stringWithFormat:@" (%@)", g.topDetail] : @"";
        [s appendFormat:@"%5.1f%%  %@ [%lu th]%@\n",
            g.smoothedCPUPercent, g.subsystem, (unsigned long)g.threadCount, detail];
    }
    return s;
}

@end

#pragma mark - Dynamic Thermal Sensor & Darwin Pressure Probe

typedef mach_port_t (*SGIOServiceGetMatchingServiceFn)(mach_port_t, CFDictionaryRef);
typedef CFMutableDictionaryRef (*SGIOServiceMatchingFn)(const char *);
typedef CFTypeRef (*SGIORegistryEntryCreateCFPropertyFn)(mach_port_t, CFStringRef, CFAllocatorRef, uint32_t);
typedef kern_return_t (*SGIOObjectReleaseFn)(mach_port_t);

static double probeIOKitBatteryTemperatureC(void) {
    static BOOL initialized = NO;
    static BOOL sensorBlocked = NO;
    static SGIOServiceMatchingFn fnMatching = NULL;
    static SGIOServiceGetMatchingServiceFn fnGetService = NULL;
    static SGIORegistryEntryCreateCFPropertyFn fnCreateProp = NULL;
    static SGIOObjectReleaseFn fnRelease = NULL;

    if (!initialized) {
        initialized = YES;
        void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
        if (handle) {
            fnMatching = (SGIOServiceMatchingFn)dlsym(handle, "IOServiceMatching");
            fnGetService = (SGIOServiceGetMatchingServiceFn)dlsym(handle, "IOServiceGetMatchingService");
            fnCreateProp = (SGIORegistryEntryCreateCFPropertyFn)dlsym(handle, "IORegistryEntryCreateCFProperty");
            fnRelease = (SGIOObjectReleaseFn)dlsym(handle, "IOObjectRelease");
        }
        if (!fnMatching || !fnGetService || !fnCreateProp || !fnRelease) {
            sensorBlocked = YES;
        }
    }
    if (sensorBlocked) return -1.0;

    CFMutableDictionaryRef matching = fnMatching("AppleSmartBattery");
    if (!matching) {
        sensorBlocked = YES;
        return -1.0;
    }
    mach_port_t svc = fnGetService(0, matching);
    if (!svc) {
        // Expected on sandboxed stock/LiveContainer iOS: cache blocked state so we never spam IOKit.
        sensorBlocked = YES;
        return -1.0;
    }
    CFTypeRef prop = fnCreateProp(svc, CFSTR("Temperature"), kCFAllocatorDefault, 0);
    fnRelease(svc);
    if (!prop) {
        sensorBlocked = YES;
        return -1.0;
    }
    double tempC = -1.0;
    if (CFGetTypeID(prop) == CFNumberGetTypeID()) {
        int64_t raw = 0;
        if (CFNumberGetValue((CFNumberRef)prop, kCFNumberSInt64Type, &raw) && raw > 0) {
            // AppleSmartBattery reports temperature in centi-degrees Celsius (e.g. 3420 -> 34.20°C).
            double c = (raw > 200) ? ((double)raw / 100.0) : (double)raw;
            if (c >= 10.0 && c <= 85.0) tempC = c;
        }
    }
    CFRelease(prop);
    if (tempC < 0.0) sensorBlocked = YES;
    return tempC;
}

static NSInteger readDarwinThermalPressureLevel(void) {
    static int token = NOTIFY_TOKEN_INVALID;
    static BOOL registered = NO;
    if (!registered) {
        registered = YES;
        if (notify_register_check("com.apple.system.thermalpressurelevel", &token) != NOTIFY_STATUS_OK) {
            token = NOTIFY_TOKEN_INVALID;
        }
    }
    if (token == NOTIFY_TOKEN_INVALID) return -1;
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return -1;
    // Darwin pressure constants: 0=Nominal, 10=Moderate, 20=Heavy, 30=Trapping, 40=Sleeping (or 0..4).
    if (state == 0) return 0;
    if (state <= 4) return (NSInteger)state;
    if (state <= 10) return 1;
    if (state <= 20) return 2;
    if (state <= 30) return 3;
    return 4;
}

#pragma mark - Safe GCD Queue Label & ARM64 PC/LR dladdr Attribution

static Class sg_dispatchQueueBaseClass(void) {
    static Class baseCls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        baseCls = NSClassFromString(@"OS_dispatch_queue");
        if (!baseCls) {
            Class mainCls = object_getClass(dispatch_get_main_queue());
            while (mainCls) {
                const char *cname = class_getName(mainCls);
                if (cname && strstr(cname, "dispatch_queue") != NULL) {
                    baseCls = mainCls;
                }
                mainCls = class_getSuperclass(mainCls);
            }
        }
    });
    return baseCls;
}

static NSString *safeGCDQueueLabel(uint64_t dispatchQAddr) {
    if (dispatchQAddr < 0x10000ULL) return nil;
    uintptr_t qPtr = 0;
    vm_size_t readSize = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)dispatchQAddr,
                                         sizeof(qPtr), (vm_address_t)&qPtr, &readSize);
    if (kr != KERN_SUCCESS || readSize != sizeof(qPtr) || qPtr < 0x10000ULL || (qPtr & 0x7ULL) != 0 || (qPtr & (1ULL << 63)) != 0) return nil;

    // Verify the pointed object's isa header is readable and inherits from OS_dispatch_queue.
    uintptr_t rawIsa = 0;
    readSize = 0;
    kr = vm_read_overwrite(mach_task_self(), (vm_address_t)qPtr,
                           sizeof(rawIsa), (vm_address_t)&rawIsa, &readSize);
    if (kr != KERN_SUCCESS || readSize != sizeof(rawIsa) || rawIsa == 0) return nil;

    Class baseCls = sg_dispatchQueueBaseClass();
    if (!baseCls) return nil;
    // On ARM64, isa may contain pointer-auth/non-pointer bits; mask to canonical class pointer via object_getClass
    // only after confirming the object header memory is readable.
    Class objCls = object_getClass((__bridge id)(void *)qPtr);
    if (!objCls) return nil;
    BOOL isQueue = NO;
    for (Class c = objCls; c != Nil; c = class_getSuperclass(c)) {
        if (c == baseCls) { isQueue = YES; break; }
    }
    if (!isQueue) return nil;

    const char *lbl = dispatch_queue_get_label((__bridge dispatch_queue_t)(void *)qPtr);
    if (!lbl || lbl[0] == '\0') return nil;
    return [NSString stringWithUTF8String:lbl];
}

static BOOL isGenericSystemImage(const char *base) {
    if (!base || base[0] == '\0') return YES;
    return strncmp(base, "libsystem_", 10) == 0
        || strcmp(base, "libdispatch.dylib") == 0
        || strcmp(base, "dyld") == 0
        || strcmp(base, "libobjc.A.dylib") == 0;
}

static NSString *cleanSymbolName(const char *raw) {
    if (!raw || raw[0] == '\0' || strcmp(raw, "<redacted>") == 0) return nil;
    NSString *s = [NSString stringWithUTF8String:raw];
    if (!s.length) return nil;
    if ([s hasPrefix:@"_"]) s = [s substringFromIndex:1];
    return s;
}

static void sampleThreadImageAndSymbol(thread_t th, thread_t selfMachThread,
                                       NSString * __autoreleasing *imageOut,
                                       NSString * __autoreleasing *symbolOut) {
    if (imageOut) *imageOut = nil;
    if (symbolOut) *symbolOut = nil;
#if defined(__arm64__) || defined(__aarch64__)
    if (th == selfMachThread) return;
    arm_thread_state64_t st;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(th, ARM_THREAD_STATE64, (thread_state_t)&st, &count) != KERN_SUCCESS) return;

    static const uintptr_t kAddrMask = 0x0000007FFFFFFFFFull;
#ifdef arm_thread_state64_get_pc
    uintptr_t pc = (uintptr_t)arm_thread_state64_get_pc(st) & kAddrMask;
    uintptr_t lr = (uintptr_t)arm_thread_state64_get_lr(st) & kAddrMask;
#else
    uintptr_t pc = (uintptr_t)st.__pc & kAddrMask;
    uintptr_t lr = (uintptr_t)st.__lr & kAddrMask;
#endif

    Dl_info bestInfo;
    memset(&bestInfo, 0, sizeof(bestInfo));
    BOOL hasBest = NO;

    Dl_info pcInfo;
    if (pc > 0x10000ULL && dladdr((void *)pc, &pcInfo) && pcInfo.dli_fname) {
        bestInfo = pcInfo;
        hasBest = YES;
        const char *slash = strrchr(pcInfo.dli_fname, '/');
        const char *base = slash ? slash + 1 : pcInfo.dli_fname;
        if (isGenericSystemImage(base) && lr > 0x10000ULL) {
            Dl_info lrInfo;
            if (dladdr((void *)lr, &lrInfo) && lrInfo.dli_fname) {
                const char *lSlash = strrchr(lrInfo.dli_fname, '/');
                const char *lBase = lSlash ? lSlash + 1 : lrInfo.dli_fname;
                if (!isGenericSystemImage(lBase)) {
                    bestInfo = lrInfo;
                }
            }
        }
    } else if (lr > 0x10000ULL && dladdr((void *)lr, &bestInfo) && bestInfo.dli_fname) {
        hasBest = YES;
    }

    if (!hasBest || !bestInfo.dli_fname) return;
    const char *slash = strrchr(bestInfo.dli_fname, '/');
    const char *base = slash ? slash + 1 : bestInfo.dli_fname;
    if (imageOut) *imageOut = [NSString stringWithUTF8String:base];
    if (symbolOut) *symbolOut = cleanSymbolName(bestInfo.dli_sname);
#else
    (void)th;
    (void)selfMachThread;
#endif
}

static NSString *resolveSubsystem(BOOL isMain, NSString *threadName, NSString *queueLabel, NSString *imageName) {
    if (isMain) return @"Main Thread";

    NSString *imgLo = imageName.lowercaseString ?: @"";
    NSString *qLo = queueLabel.lowercaseString ?: @"";
    NSString *tLo = threadName.lowercaseString ?: @"";

    // 1. Prism tweak code / queues first so Prism overhead is always unmistakably attributed.
    if ([imgLo containsString:@"spotifyglass"] || [imgLo containsString:@"prism"] ||
        [qLo containsString:@"prism"] || [qLo containsString:@"spotifyglass"] ||
        [tLo containsString:@"spotifyglass"]) {
        if ([tLo containsString:@"haptic"] || [qLo containsString:@"haptic"]) return @"MusicHaptics";
        return @"Prism (spotifyglass)";
    }

    // 2. VideoToolbox / AVFoundation / CoreMedia / Canvas
    if ([imgLo containsString:@"videotoolbox"] || [imgLo containsString:@"avf"] ||
        [imgLo containsString:@"mediatoolbox"] || [imgLo containsString:@"coremedia"] ||
        [imgLo containsString:@"applegva"] || [imgLo containsString:@"mediaexperience"] ||
        [qLo containsString:@"coremedia"] || [qLo containsString:@"videotoolbox"] ||
        [qLo containsString:@"fig"] || [tLo containsString:@"fig"] || [tLo containsString:@"coremedia"]) {
        return @"VideoToolbox/AVF";
    }

    // 3. CoreImage / Metal / QuartzCore / GPU
    if ([imgLo containsString:@"coreimage"] || [imgLo containsString:@"metal"] ||
        [imgLo containsString:@"agx"] || [imgLo containsString:@"quartzcore"] ||
        [imgLo containsString:@"iosurface"] || [imgLo containsString:@"coregraphics"] ||
        [qLo containsString:@"metal"] || [qLo containsString:@"ca::render"] ||
        [tLo containsString:@"metal"] || [tLo containsString:@"ca::render"]) {
        return @"CoreImage/Metal";
    }

    // 4. CoreAudio / AudioToolbox / Haptics
    if ([imgLo containsString:@"coreaudio"] || [imgLo containsString:@"audiotoolbox"] ||
        [imgLo containsString:@"corehaptics"] || [imgLo containsString:@"audio"] ||
        [qLo containsString:@"audio"] || [tLo containsString:@"aurio"] ||
        [tLo containsString:@"auremoteio"] || [tLo containsString:@"audio"]) {
        return @"CoreAudio/Haptics";
    }

    // 5. UIKit / SwiftUI
    if ([imgLo containsString:@"swiftui"] || [imgLo containsString:@"attributegraph"] ||
        [imgLo containsString:@"uikit"] || [qLo containsString:@"swiftui"] ||
        [qLo containsString:@"uikit"] || [tLo containsString:@"swiftui"]) {
        return @"UIKit/SwiftUI";
    }

    // 6. SQLite / CoreData
    if ([imgLo containsString:@"sqlite"] || [qLo containsString:@"sqlite"] || [tLo containsString:@"sqlite"]) {
        return @"SQLite";
    }

    // 7. Network / TLS
    if ([imgLo containsString:@"cfnetwork"] || [imgLo containsString:@"network"] ||
        [imgLo containsString:@"boringssl"] || [qLo containsString:@"nsurl"] ||
        [qLo containsString:@"cfnetwork"] || [tLo containsString:@"nsurl"]) {
        return @"Network";
    }

    // 8. Spotify binary / orbit / player core
    if ([imgLo isEqualToString:@"spotify"] || [imgLo containsString:@"spotify"] ||
        [qLo containsString:@"spotify"] || [tLo containsString:@"spotify"] ||
        [tLo containsString:@"orbit"] || [tLo containsString:@"core"]) {
        return @"Spotify";
    }

    if (imageName.length && !isGenericSystemImage(imageName.UTF8String)) {
        return imageName;
    }
    if (queueLabel.length) {
        if ([qLo hasPrefix:@"com.apple."]) return @"System/GCD";
        return @"Spotify/App";
    }
    return @"Spotify/Background";
}

#pragma mark - SGResourceSampler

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
    NSMutableDictionary<NSString *, NSNumber *> *_emaBySubsystem;
    NSMutableDictionary<NSString *, NSString *> *_detailBySubsystem;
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
    _emaBySubsystem = [NSMutableDictionary dictionary];
    _detailBySubsystem = [NSMutableDictionary dictionary];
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

- (SGResourceSnapshot *)latestSnapshot { return _latestSnapshot; }
- (BOOL)isSampling { return _sampling; }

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

    if (shouldRun) [self startAll];
    else [self stopAll];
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

    if (!_fpsLink) {
        SGFPSDisplayLinkProxy *proxy = [SGFPSDisplayLinkProxy new];
        proxy.target = self;
        _fpsLink = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(onTick:)];
        [_fpsLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }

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

    // 2. SGCache RAM usage (including registered external caches: artwork, AMLL index, etc.).
    unsigned long long coreCacheBytes = SGCacheRAMUsageBytes();
    unsigned long long mediaCacheBytes = SGMediaCacheRAMUsageBytes();
    snap.cacheRAMBytes = coreCacheBytes;
    snap.mediaCacheRAMBytes = mediaCacheBytes;
    snap.cacheRAMMB = (double)coreCacheBytes / (1024.0 * 1024.0);
    snap.mediaCacheRAMMB = (double)mediaCacheBytes / (1024.0 * 1024.0);

    // 3. Thermal state, real IOKit °C (if unblocked by sandbox), and Darwin pressure level (0..4).
    snap.thermalState = NSProcessInfo.processInfo.thermalState;
    snap.temperatureCelsius = probeIOKitBatteryTemperatureC();
    snap.thermalPressureLevel = readDarwinThermalPressureLevel();
    snap.powerThrottled = SGPowerIsThrottled();

    // 4. Per-thread Mach CPU + GCD queue label + ARM64 PC/LR dladdr subsystem & symbol attribution.
    thread_array_t threads = NULL;
    mach_msg_type_number_t threadCount = 0;
    thread_t selfMachThread = mach_thread_self();
    double totalCPU = 0.0;
    double mainCPU = 0.0, audioCPU = 0.0, hapticsCPU = 0.0, videoCPU = 0.0, metalCPU = 0.0, lyricsCPU = 0.0;

    NSMutableArray<SGThreadSample *> *samples = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *rawBySub = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *countBySub = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *topCPUBySub = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *hotDetailBySub = [NSMutableDictionary dictionary];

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
                    if (pt != NULL) pthread_getname_np(pt, nameBuf, sizeof(nameBuf));
                    if (nameBuf[0] == '\0') {
                        thread_extended_info_data_t ext;
                        mach_msg_type_number_t extCount = THREAD_EXTENDED_INFO_COUNT;
                        if (thread_info(th, THREAD_EXTENDED_INFO, (thread_info_t)&ext, &extCount) == KERN_SUCCESS && ext.pth_name[0] != '\0') {
                            strlcpy(nameBuf, ext.pth_name, sizeof(nameBuf));
                        }
                    }
                }

                uint64_t tid = 0;
                uint64_t qaddr = 0;
                thread_identifier_info_data_t idInfo;
                mach_msg_type_number_t idCount = THREAD_IDENTIFIER_INFO_COUNT;
                if (thread_info(th, THREAD_IDENTIFIER_INFO, (thread_info_t)&idInfo, &idCount) == KERN_SUCCESS) {
                    tid = idInfo.thread_id;
                    qaddr = idInfo.dispatch_qaddr;
                }

                NSString *tName = nameBuf[0] != '\0' ? [NSString stringWithUTF8String:nameBuf] : nil;
                NSString *queueLabel = (!isMain && (pct >= 0.1 || !tName.length)) ? safeGCDQueueLabel(qaddr) : nil;
                NSString *imageName = nil;
                NSString *symName = nil;
                if (!isMain && pct >= 0.2) {
                    sampleThreadImageAndSymbol(th, selfMachThread, &imageName, &symName);
                }

                NSString *subsystem = resolveSubsystem(isMain, tName, queueLabel, imageName);
                NSString *detail = symName.length ? symName
                                 : (queueLabel.length ? queueLabel
                                 : (tName.length ? tName : imageName));

                if (isMain) mainCPU += pct;
                else if ([subsystem isEqualToString:@"CoreAudio/Haptics"]) audioCPU += pct;
                else if ([subsystem isEqualToString:@"MusicHaptics"]) hapticsCPU += pct;
                else if ([subsystem isEqualToString:@"VideoToolbox/AVF"]) videoCPU += pct;
                else if ([subsystem isEqualToString:@"CoreImage/Metal"]) metalCPU += pct;
                else if ([subsystem isEqualToString:@"SQLite"]) lyricsCPU += pct;

                if (pct >= 0.05 || isMain) {
                    rawBySub[subsystem] = @([rawBySub[subsystem] doubleValue] + pct);
                    countBySub[subsystem] = @([countBySub[subsystem] unsignedIntegerValue] + 1);
                    if (detail.length && pct >= [topCPUBySub[subsystem] doubleValue]) {
                        topCPUBySub[subsystem] = @(pct);
                        hotDetailBySub[subsystem] = detail;
                    }

                    SGThreadSample *ts = [SGThreadSample new];
                    ts.threadID = tid;
                    ts.name = tName.length ? tName : (queueLabel.length ? queueLabel : subsystem);
                    ts.subsystem = subsystem;
                    ts.detail = detail ?: @"";
                    ts.cpuPercent = pct;
                    ts.isMainThread = isMain;
                    [samples addObject:ts];
                }
            }
            mach_port_deallocate(mach_task_self(), th);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threads, (vm_size_t)(threadCount * sizeof(thread_t)));
    }
    mach_port_deallocate(mach_task_self(), selfMachThread);

    // 5. Group & EMA-smooth subsystems over 2-3 samples (alpha = 0.42) for rock-steady, readable ordering.
    NSMutableSet<NSString *> *allSubs = [NSMutableSet setWithArray:_emaBySubsystem.allKeys];
    [allSubs addObjectsFromArray:rawBySub.allKeys];

    NSMutableArray<SGSubsystemCPUSample *> *groups = [NSMutableArray array];
    for (NSString *subKey in allSubs) {
        double raw = [rawBySub[subKey] doubleValue];
        NSNumber *prevNum = _emaBySubsystem[subKey];
        double smoothed = prevNum
            ? (raw > 0.0 ? (0.42 * raw + 0.58 * prevNum.doubleValue) : (prevNum.doubleValue * 0.45))
            : raw;
        if (smoothed < 0.15 && raw < 0.05) {
            [_emaBySubsystem removeObjectForKey:subKey];
            [_detailBySubsystem removeObjectForKey:subKey];
            continue;
        }
        _emaBySubsystem[subKey] = @(smoothed);
        if (hotDetailBySub[subKey].length) {
            _detailBySubsystem[subKey] = hotDetailBySub[subKey];
        }
        SGSubsystemCPUSample *g = [SGSubsystemCPUSample new];
        g.subsystem = subKey;
        g.topDetail = _detailBySubsystem[subKey] ?: @"";
        g.rawCPUPercent = raw;
        g.smoothedCPUPercent = smoothed;
        g.threadCount = [countBySub[subKey] unsignedIntegerValue];
        [groups addObject:g];
    }

    // Quantize smoothed CPU into 0.5% bins for a strict weak ordering without sub-0.5% row jitter.
    [groups sortUsingComparator:^NSComparisonResult(SGSubsystemCPUSample *a, SGSubsystemCPUSample *b) {
        long binA = lround(a.smoothedCPUPercent * 2.0);
        long binB = lround(b.smoothedCPUPercent * 2.0);
        if (binA != binB) return (binA > binB) ? NSOrderedAscending : NSOrderedDescending;
        return [a.subsystem compare:b.subsystem];
    }];
    if (groups.count > 8) [groups removeObjectsInRange:NSMakeRange(8, groups.count - 8)];

    [samples sortUsingComparator:^NSComparisonResult(SGThreadSample *a, SGThreadSample *b) {
        if (a.cpuPercent > b.cpuPercent) return NSOrderedAscending;
        if (a.cpuPercent < b.cpuPercent) return NSOrderedDescending;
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
    snap.topSubsystems = groups;
    snap.topThreads = samples;

    // 6. Subsystem atomic telemetry & delta rates.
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

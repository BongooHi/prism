#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <mach/task_info.h>
#import <mach/thread_info.h>
#import <mach/vm_map.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <dlfcn.h>
#import <notify.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>
#import <unistd.h>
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

- (NSString *)thermalLevelLabel {
    switch (self.thermalLevel) {
        case SGThermalLevelNormal:       return @"Normal";
        case SGThermalLevelSlightlyWarm: return @"Slightly Warm";
        case SGThermalLevelHot:          return @"Hot";
        case SGThermalLevelCritical:     return @"Critical";
    }
    return @"Normal";
}

- (NSString *)thermalDetailNote {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (self.thermalPressureLevel >= 0) {
        [parts addObject:[NSString stringWithFormat:@"P%ld/4", (long)self.thermalPressureLevel]];
    }
    if (self.temperatureSource != SGTemperatureSourceNone &&
        self.batteryTempCelsius >= 20.0 && self.batteryTempCelsius <= 50.0) {
        [parts addObject:[NSString stringWithFormat:@"Battery %.1f°C", self.batteryTempCelsius]];
    }
    return parts.count ? [parts componentsJoinedByString:@" · "] : [self thermalStateLabel];
}

- (NSString *)thermalSummary {
    return [self thermalLevelLabel];
}

- (NSString *)thermalShortBadge {
    return [self thermalLevelLabel];
}

- (NSString *)formattedReport {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"=== Prism Live Resource Monitor ===\n"];
    [s appendFormat:@"CPU: %.1f%% chip (%.1f%% / %lu cores · sampler %.2f%% · %lu threads)\n",
        self.normalizedCPUPercent, self.totalCPUPercent,
        (unsigned long)MAX((NSUInteger)1, self.activeCoreCount),
        self.samplerSelfCPUPercent, (unsigned long)self.threadCount];
    [s appendFormat:@"RAM (phys_footprint): %.1f MB\n", self.physFootprintMB];
    [s appendFormat:@"SGCache RAM: %@ (Core %@ · Media %@)\n",
        formatBytesCompact(self.cacheRAMBytes + self.mediaCacheRAMBytes),
        formatBytesCompact(self.cacheRAMBytes),
        formatBytesCompact(self.mediaCacheRAMBytes)];
    NSString *pName = pressureLevelName(self.thermalPressureLevel);
    [s appendFormat:@"Thermal: %@ (%@%@) · Throttle: %@\n",
        [self thermalLevelLabel],
        [self thermalDetailNote],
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
    [s appendFormat:@"LockScreen Art:   %@\n", SGTelemetryLockScreenSummary(self.subsystem)];

    NSString *spicyStr = self.subsystem.spicyDisplayLinkActive
        ? [NSString stringWithFormat:@"Active (%.0f fps, %d view)", self.spicyMeasuredFPS, self.subsystem.spicyActiveViews]
        : @"Idle";
    [s appendFormat:@"SpicyLyrics DL:   %@\n", spicyStr];
    [s appendFormat:@"Lyrics Net/SQL:   %d in-flight (%llu reqs) · %llu SQLite ops\n",
        self.subsystem.lyricsNetInFlight,
        (unsigned long long)self.subsystem.lyricsNetRequestsTotal,
        (unsigned long long)self.subsystem.lyricsSQLiteOpsTotal];

    [s appendString:@"\n--- Top CPU Consumers (Real Delta EMA) ---\n"];
    for (SGSubsystemCPUSample *g in self.topSubsystems) {
        NSString *detail = g.topDetail.length ? [NSString stringWithFormat:@" (%@)", g.topDetail] : @"";
        [s appendFormat:@"%5.1f%%  %@ [%lu th]%@\n",
            g.smoothedCPUPercent, g.subsystem, (unsigned long)g.threadCount, detail];
    }
    return s;
}

@end

#pragma mark - Cached dyld Image Address Table (O(log N), Zero dladdr() Per Tick)

typedef struct {
    uintptr_t start;
    uintptr_t end;
    const char *baseName;
    BOOL isGenericSystem;
} SGImageRange;

static os_unfair_lock sg_imgTableLock = OS_UNFAIR_LOCK_INIT;
static SGImageRange *sg_imgRanges = NULL;
static uint32_t sg_imgRangeCount = 0;
static uint32_t sg_lastDyldCount = 0;

static BOOL isGenericSystemImage(const char *base) {
    if (!base || base[0] == '\0') return YES;
    return strncmp(base, "libsystem_", 10) == 0
        || strcmp(base, "libdispatch.dylib") == 0
        || strcmp(base, "libswift_Concurrency.dylib") == 0
        || strcmp(base, "dyld") == 0
        || strcmp(base, "libobjc.A.dylib") == 0;
}

static BOOL isAppOrPrismImage(const char *base) {
    if (!base || base[0] == '\0') return NO;
    return strcasecmp(base, "Spotify") == 0
        || strstr(base, "spotifyglass") != NULL
        || strstr(base, "Spotify") != NULL
        || strstr(base, "Prism") != NULL;
}

static int compareImageRanges(const void *a, const void *b) {
    const SGImageRange *ra = (const SGImageRange *)a;
    const SGImageRange *rb = (const SGImageRange *)b;
    if (ra->start < rb->start) return -1;
    if (ra->start > rb->start) return 1;
    return 0;
}

static void ensureDyldImageTableLocked(void) {
    uint32_t curCount = _dyld_image_count();
    if (sg_imgRanges != NULL && curCount == sg_lastDyldCount) return;

    // Index BOTH __TEXT and __TEXT_EXEC (and any VM_PROT_EXECUTE segment) because iOS ARM64e
    // dyld shared cache images place executable instructions inside __TEXT_EXEC separately from __TEXT.
    uint32_t cap = MAX(64U, curCount * 2U + 32U);
    SGImageRange *buf = (SGImageRange *)calloc(cap, sizeof(SGImageRange));
    if (!buf) return;

    uint32_t out = 0;
    for (uint32_t i = 0; i < curCount; i++) {
        const struct mach_header *hdr = _dyld_get_image_header(i);
        const char *path = _dyld_get_image_name(i);
        if (!hdr || !path || hdr->magic != MH_MAGIC_64) continue;

        const struct mach_header_64 *hdr64 = (const struct mach_header_64 *)hdr;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const char *slash = strrchr(path, '/');
        const char *base = slash ? slash + 1 : path;
        BOOL generic = isGenericSystemImage(base);

        const uint8_t *cmdPtr = (const uint8_t *)(hdr64 + 1);
        for (uint32_t c = 0; c < hdr64->ncmds; c++) {
            const struct load_command *lc = (const struct load_command *)cmdPtr;
            if (lc->cmdsize < sizeof(struct load_command)) break;
            if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                BOOL isExecText = (strcmp(seg->segname, "__TEXT") == 0
                                || strcmp(seg->segname, "__TEXT_EXEC") == 0
                                || (seg->initprot & VM_PROT_EXECUTE) != 0);
                if (isExecText && seg->vmsize > 0) {
                    if (out >= cap) {
                        uint32_t nextCap = cap * 2U;
                        SGImageRange *grown = (SGImageRange *)realloc(buf, (size_t)nextCap * sizeof(SGImageRange));
                        if (!grown) break;
                        buf = grown;
                        cap = nextCap;
                    }
                    uintptr_t start = (uintptr_t)((intptr_t)seg->vmaddr + slide);
                    buf[out].start = start;
                    buf[out].end = start + (uintptr_t)seg->vmsize;
                    buf[out].baseName = base;
                    buf[out].isGenericSystem = generic;
                    out++;
                }
            }
            cmdPtr += lc->cmdsize;
        }
    }

    if (out > 1) qsort(buf, out, sizeof(SGImageRange), compareImageRanges);
    free(sg_imgRanges);
    sg_imgRanges = buf;
    sg_imgRangeCount = out;
    sg_lastDyldCount = curCount;
}

static BOOL lookupCachedImage(uintptr_t addr, const char **nameOut, uintptr_t *baseOut, BOOL *genericOut) {
    if (addr < 0x10000ULL) return NO;
    os_unfair_lock_lock(&sg_imgTableLock);
    ensureDyldImageTableLocked();
    uint32_t lo = 0, hi = sg_imgRangeCount;
    BOOL found = NO;
    while (lo < hi) {
        uint32_t mid = lo + ((hi - lo) >> 1);
        const SGImageRange *r = &sg_imgRanges[mid];
        if (addr < r->start) {
            hi = mid;
        } else if (addr >= r->end) {
            lo = mid + 1;
        } else {
            if (nameOut) *nameOut = r->baseName;
            if (baseOut) *baseOut = r->start;
            if (genericOut) *genericOut = r->isGenericSystem;
            found = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&sg_imgTableLock);
    return found;
}

#pragma mark - Hardware °C Temperature Probe (IOHID + IOKit) & Sandbox Estimator

typedef CFTypeRef (*SGIOHIDClientCreateFn)(CFAllocatorRef);
typedef void (*SGIOHIDClientSetMatchingFn)(CFTypeRef, CFDictionaryRef);
typedef CFArrayRef (*SGIOHIDClientCopyServicesFn)(CFTypeRef);
typedef CFTypeRef (*SGIOHIDServiceCopyEventFn)(CFTypeRef, int64_t, int32_t, int64_t);
typedef double (*SGIOHIDEventGetFloatValueFn)(CFTypeRef, uint32_t);
typedef CFTypeRef (*SGIOHIDServiceCopyPropertyFn)(CFTypeRef, CFStringRef);

typedef CFMutableDictionaryRef (*SGIOServiceMatchingFn)(const char *);
typedef mach_port_t (*SGIOServiceGetMatchingServiceFn)(mach_port_t, CFDictionaryRef);
typedef CFTypeRef (*SGIORegistryEntryCreateCFPropertyFn)(mach_port_t, CFStringRef, CFAllocatorRef, uint32_t);
typedef kern_return_t (*SGIOObjectReleaseFn)(mach_port_t);

typedef struct {
    BOOL probed;
    SGTemperatureSource source;

    // Tier 1: IOHIDEventSystemClient (cache the single matched battery service to avoid 50x IPC/sec)
    CFTypeRef hidClient;
    CFTypeRef hidBatteryService;
    SGIOHIDClientCopyServicesFn hidCopyServices;
    SGIOHIDServiceCopyEventFn hidCopyEvent;
    SGIOHIDEventGetFloatValueFn hidEventGetFloat;
    SGIOHIDServiceCopyPropertyFn hidCopyProperty;

    // Tier 2: IOKit power source
    SGIOServiceMatchingFn ioMatching;
    SGIOServiceGetMatchingServiceFn ioGetService;
    SGIORegistryEntryCreateCFPropertyFn ioCreateProp;
    SGIOObjectReleaseFn ioRelease;
    const char *ioServiceName;
    CFStringRef ioPropKey;
} SGThermalSensorState;

static SGThermalSensorState sg_sensor;

// Strict battery/chassis filter: target ONLY "gas gauge battery" / battery pack sensors
// in [20, 50] °C and explicitly reject raw silicon die hotspots (PMU tdie*, PMU tcal, SoC/GPU/CPU die).
static BOOL isAllowedBatterySensorName(NSString *product) {
    if (!product.length) return NO;
    NSString *lo = product.lowercaseString;
    if ([lo containsString:@"tdie"] || [lo containsString:@"tcal"] || [lo containsString:@"pmu"] ||
        [lo containsString:@"soc"]  || [lo containsString:@"die"]  || [lo containsString:@"cpu"] ||
        [lo containsString:@"gpu"]  || [lo containsString:@"ane"]  || [lo containsString:@"nand"] ||
        [lo containsString:@"hotspot"] || [lo containsString:@"charger"]) {
        return NO;
    }
    return [lo containsString:@"gas gauge"] || [lo containsString:@"battery"];
}

static double readIOHIDBatteryTemperatureC(void) {
    if (!sg_sensor.hidClient || !sg_sensor.hidCopyEvent || !sg_sensor.hidEventGetFloat) {
        return -1.0;
    }
    // Fast path: read directly from the single cached "gas gauge battery" service (1 IPC call, not 50).
    if (sg_sensor.hidBatteryService) {
        CFTypeRef ev = sg_sensor.hidCopyEvent(sg_sensor.hidBatteryService, 15, 0, 0);
        if (ev) {
            double c = sg_sensor.hidEventGetFloat(ev, (15U << 16));
            CFRelease(ev);
            if (c >= 20.0 && c <= 50.0) return c;
        }
        return -1.0;
    }
    if (!sg_sensor.hidCopyServices || !sg_sensor.hidCopyProperty) return -1.0;
    CFArrayRef services = sg_sensor.hidCopyServices(sg_sensor.hidClient);
    if (!services) return -1.0;

    double batteryTemp = -1.0;
    CFIndex n = CFArrayGetCount(services);
    for (CFIndex i = 0; i < n; i++) {
        CFTypeRef svc = CFArrayGetValueAtIndex(services, i);
        if (!svc) continue;
        CFTypeRef prod = sg_sensor.hidCopyProperty(svc, CFSTR("Product"));
        if (!prod) continue;
        BOOL matched = NO;
        if (CFGetTypeID(prod) == CFStringGetTypeID()) {
            matched = isAllowedBatterySensorName((__bridge NSString *)prod);
        }
        CFRelease(prod);
        if (!matched) continue;

        // kIOHIDEventTypeTemperature = 15, field base = (15 << 16).
        CFTypeRef ev = sg_sensor.hidCopyEvent(svc, 15, 0, 0);
        if (!ev) continue;
        double c = sg_sensor.hidEventGetFloat(ev, (15U << 16));
        CFRelease(ev);
        if (c >= 20.0 && c <= 50.0) {
            sg_sensor.hidBatteryService = CFRetain(svc);
            batteryTemp = c;
            break;
        }
    }
    CFRelease(services);
    return batteryTemp;
}

static double readIOKitPowerSourceTempC(const char *svcName, CFStringRef propKey) {
    if (!sg_sensor.ioMatching || !sg_sensor.ioGetService || !sg_sensor.ioCreateProp || !sg_sensor.ioRelease) {
        return -1.0;
    }
    CFMutableDictionaryRef matching = sg_sensor.ioMatching(svcName);
    if (!matching) return -1.0;
    mach_port_t svc = sg_sensor.ioGetService(0, matching);
    if (!svc) return -1.0;
    CFTypeRef prop = sg_sensor.ioCreateProp(svc, propKey, kCFAllocatorDefault, 0);
    sg_sensor.ioRelease(svc);
    if (!prop) return -1.0;
    double tempC = -1.0;
    if (CFGetTypeID(prop) == CFNumberGetTypeID()) {
        int64_t raw = 0;
        if (CFNumberGetValue((CFNumberRef)prop, kCFNumberSInt64Type, &raw) && raw > 0) {
            double c = (raw > 200) ? ((double)raw / 100.0) : (double)raw;
            // Strictly clamp to realistic chassis/battery range [20, 50] °C.
            if (c >= 20.0 && c <= 50.0) tempC = c;
        }
    }
    CFRelease(prop);
    return tempC;
}

static void probeThermalSensorsOnce(void) {
    if (sg_sensor.probed) return;
    sg_sensor.probed = YES;
    sg_sensor.source = SGTemperatureSourceNone;

    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
    if (!handle) return;

    // 1. Probe IOHIDEventSystemClient specifically for "gas gauge battery" (ignoring PMU tdie/tcal).
    SGIOHIDClientCreateFn fnCreate = (SGIOHIDClientCreateFn)dlsym(handle, "IOHIDEventSystemClientCreate");
    SGIOHIDClientSetMatchingFn fnMatch = (SGIOHIDClientSetMatchingFn)dlsym(handle, "IOHIDEventSystemClientSetMatching");
    sg_sensor.hidCopyServices = (SGIOHIDClientCopyServicesFn)dlsym(handle, "IOHIDEventSystemClientCopyServices");
    sg_sensor.hidCopyEvent = (SGIOHIDServiceCopyEventFn)dlsym(handle, "IOHIDServiceClientCopyEvent");
    sg_sensor.hidEventGetFloat = (SGIOHIDEventGetFloatValueFn)dlsym(handle, "IOHIDEventGetFloatValue");
    sg_sensor.hidCopyProperty = (SGIOHIDServiceCopyPropertyFn)dlsym(handle, "IOHIDServiceClientCopyProperty");

    if (fnCreate && fnMatch && sg_sensor.hidCopyServices && sg_sensor.hidCopyEvent &&
        sg_sensor.hidEventGetFloat && sg_sensor.hidCopyProperty) {
        CFTypeRef client = fnCreate(kCFAllocatorDefault);
        if (client) {
            NSDictionary *match = @{
                @"PrimaryUsagePage": @(0xff00),
                @"PrimaryUsage": @(0x05),
            };
            fnMatch(client, (__bridge CFDictionaryRef)match);
            sg_sensor.hidClient = client;
            if (readIOHIDBatteryTemperatureC() > 0.0) {
                sg_sensor.source = SGTemperatureSourceHardwareIOHID;
                return;
            }
            CFRelease(client);
            sg_sensor.hidClient = NULL;
        }
    }

    // 2. Fallback probe IOKit IOPMPowerSource / AppleSmartBattery Temperature / VirtualTemperature.
    sg_sensor.ioMatching = (SGIOServiceMatchingFn)dlsym(handle, "IOServiceMatching");
    sg_sensor.ioGetService = (SGIOServiceGetMatchingServiceFn)dlsym(handle, "IOServiceGetMatchingService");
    sg_sensor.ioCreateProp = (SGIORegistryEntryCreateCFPropertyFn)dlsym(handle, "IORegistryEntryCreateCFProperty");
    sg_sensor.ioRelease = (SGIOObjectReleaseFn)dlsym(handle, "IOObjectRelease");

    const char *svcNames[2] = {"IOPMPowerSource", "AppleSmartBattery"};
    CFStringRef propKeys[2] = {CFSTR("Temperature"), CFSTR("VirtualTemperature")};
    for (int si = 0; si < 2; si++) {
        for (int pi = 0; pi < 2; pi++) {
            if (readIOKitPowerSourceTempC(svcNames[si], propKeys[pi]) > 0.0) {
                sg_sensor.ioServiceName = svcNames[si];
                sg_sensor.ioPropKey = propKeys[pi];
                sg_sensor.source = SGTemperatureSourceHardwareIOKit;
                return;
            }
        }
    }
}

static double sampleBatteryTemperatureC(SGTemperatureSource *sourceOut) {
    probeThermalSensorsOnce();
    if (sg_sensor.source == SGTemperatureSourceHardwareIOHID) {
        double c = readIOHIDBatteryTemperatureC();
        if (c >= 20.0 && c <= 50.0) {
            if (sourceOut) *sourceOut = SGTemperatureSourceHardwareIOHID;
            return c;
        }
    } else if (sg_sensor.source == SGTemperatureSourceHardwareIOKit) {
        double c = readIOKitPowerSourceTempC(sg_sensor.ioServiceName, sg_sensor.ioPropKey);
        if (c >= 20.0 && c <= 50.0) {
            if (sourceOut) *sourceOut = SGTemperatureSourceHardwareIOKit;
            return c;
        }
    }
    if (sourceOut) *sourceOut = SGTemperatureSourceNone;
    return -1.0;
}

static SGThermalLevel classifyThermalLevel(NSInteger pressureLevel, NSProcessInfoThermalState state, double batteryTempC) {
    BOOL hasBat = (batteryTempC >= 20.0 && batteryTempC <= 50.0);
    if (state == NSProcessInfoThermalStateCritical || pressureLevel >= 3 || (hasBat && batteryTempC >= 44.0)) {
        return SGThermalLevelCritical;
    }
    if (state == NSProcessInfoThermalStateSerious || pressureLevel == 2 || (hasBat && batteryTempC >= 39.5)) {
        return SGThermalLevelHot;
    }
    if (state == NSProcessInfoThermalStateFair || pressureLevel == 1 || (hasBat && batteryTempC >= 35.5)) {
        return SGThermalLevelSlightlyWarm;
    }
    return SGThermalLevelNormal;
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
    if (state == 0) return 0;
    if (state <= 4) return (NSInteger)state;
    if (state <= 10) return 1;
    if (state <= 20) return 2;
    if (state <= 30) return 3;
    return 4;
}

#pragma mark - Safe GCD Queue Label & Cached-Image PC/LR Attribution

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

    uintptr_t rawIsa = 0;
    readSize = 0;
    kr = vm_read_overwrite(mach_task_self(), (vm_address_t)qPtr,
                           sizeof(rawIsa), (vm_address_t)&rawIsa, &readSize);
    if (kr != KERN_SUCCESS || readSize != sizeof(rawIsa) || rawIsa == 0) return nil;

    Class baseCls = sg_dispatchQueueBaseClass();
    if (!baseCls) return nil;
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

// Continuous sampler does ZERO thread_get_state() and ZERO dladdr() calls.
// Register/stack walks and dyld/dladdr symbolication are strictly reserved for the manual Hot Stacks burst.

static NSString *resolveSubsystem(BOOL isMain, NSString *threadName, NSString *queueLabel, NSString *imageName) {
    if (isMain) return @"Main Thread";

    NSString *imgLo = imageName.lowercaseString ?: @"";
    NSString *qLo = queueLabel.lowercaseString ?: @"";
    NSString *tLo = threadName.lowercaseString ?: @"";

    if ([imgLo containsString:@"spotifyglass"] || [imgLo containsString:@"prism"] ||
        [qLo containsString:@"prism"] || [qLo containsString:@"spotifyglass"] ||
        [tLo containsString:@"spotifyglass"]) {
        if ([tLo containsString:@"haptic"] || [qLo containsString:@"haptic"]) return @"MusicHaptics";
        return @"Prism (spotifyglass)";
    }

    if ([imgLo containsString:@"libswift_concurrency"] || [imgLo containsString:@"swiftcore"] ||
        [qLo containsString:@"swift.task"] || [qLo containsString:@"cooperative"]) {
        return @"Swift Concurrency";
    }

    if ([imgLo containsString:@"videotoolbox"] || [imgLo containsString:@"avf"] ||
        [imgLo containsString:@"mediatoolbox"] || [imgLo containsString:@"coremedia"] ||
        [imgLo containsString:@"applegva"] || [imgLo containsString:@"mediaexperience"] ||
        [qLo containsString:@"coremedia"] || [qLo containsString:@"videotoolbox"] ||
        [qLo containsString:@"fig"] || [tLo containsString:@"fig"] || [tLo containsString:@"coremedia"]) {
        return @"VideoToolbox/AVF";
    }

    if ([imgLo containsString:@"coreimage"] || [imgLo containsString:@"metal"] ||
        [imgLo containsString:@"agx"] || [imgLo containsString:@"quartzcore"] ||
        [imgLo containsString:@"iosurface"] || [imgLo containsString:@"coregraphics"] ||
        [qLo containsString:@"metal"] || [qLo containsString:@"ca::render"] ||
        [tLo containsString:@"metal"] || [tLo containsString:@"ca::render"]) {
        return @"CoreImage/Metal";
    }

    if ([imgLo containsString:@"coreaudio"] || [imgLo containsString:@"audiotoolbox"] ||
        [imgLo containsString:@"corehaptics"] || [imgLo containsString:@"audio"] ||
        [qLo containsString:@"audio"] || [tLo containsString:@"aurio"] ||
        [tLo containsString:@"auremoteio"] || [tLo containsString:@"audio"]) {
        return @"CoreAudio/Haptics";
    }

    if ([imgLo containsString:@"swiftui"] || [imgLo containsString:@"attributegraph"] ||
        [imgLo containsString:@"uikit"] || [qLo containsString:@"swiftui"] ||
        [qLo containsString:@"uikit"] || [tLo containsString:@"swiftui"]) {
        return @"UIKit/SwiftUI";
    }

    if ([imgLo containsString:@"sqlite"] || [qLo containsString:@"sqlite"] || [tLo containsString:@"sqlite"]) {
        return @"SQLite";
    }

    if ([imgLo containsString:@"cfnetwork"] || [imgLo containsString:@"network"] ||
        [imgLo containsString:@"boringssl"] || [qLo containsString:@"nsurl"] ||
        [qLo containsString:@"cfnetwork"] || [tLo containsString:@"nsurl"]) {
        return @"Network";
    }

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

#pragma mark - One-Shot Safe ARM64 Hot-Stack Capture

static NSDictionary *symbolicateFrameAddress(uintptr_t addr) {
    const char *cachedImg = NULL;
    uintptr_t imgBase = 0;
    lookupCachedImage(addr, &cachedImg, &imgBase, NULL);

    Dl_info info;
    memset(&info, 0, sizeof(info));
    BOOL hasDl = (addr > 0x10000ULL && dladdr((const void *)addr, &info) != 0);

    const char *img = NULL;
    if (hasDl && info.dli_fname && info.dli_fname[0] != '\0') {
        const char *slash = strrchr(info.dli_fname, '/');
        img = slash ? slash + 1 : info.dli_fname;
    }
    if (!img) img = cachedImg;
    if (!img) img = "???";

    NSString *imgStr = [NSString stringWithUTF8String:img] ?: @"???";
    BOOL isApp = isAppOrPrismImage(img);
    BOOL isSys = isGenericSystemImage(img);

    NSString *label = nil;
    if (hasDl && info.dli_sname && info.dli_sname[0] != '\0' && strcmp(info.dli_sname, "<redacted>") != 0) {
        uintptr_t symOff = (addr >= (uintptr_t)info.dli_saddr) ? (addr - (uintptr_t)info.dli_saddr) : 0;
        label = [NSString stringWithFormat:@"%@  %s + %lu", imgStr, info.dli_sname, (unsigned long)symOff];
    } else {
        uintptr_t base = (hasDl && info.dli_fbase) ? (uintptr_t)info.dli_fbase : imgBase;
        uintptr_t off = (base && addr >= base) ? (addr - base) : addr;
        label = [NSString stringWithFormat:@"%@  +0x%lx", imgStr, (unsigned long)off];
    }
    return @{
        @"label": label,
        @"img": imgStr,
        @"isApp": @(isApp),
        @"isSys": @(isSys),
    };
}

static NSUInteger captureThreadFramesSafe(thread_t th, uintptr_t *framesOut, NSUInteger maxFrames) {
#if defined(__arm64__) || defined(__aarch64__)
    if (maxFrames == 0) return 0;
    if (thread_suspend(th) != KERN_SUCCESS) return 0;

    NSUInteger countOut = 0;
    arm_thread_state64_t st;
    mach_msg_type_number_t stateCount = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(th, ARM_THREAD_STATE64, (thread_state_t)&st, &stateCount) == KERN_SUCCESS) {
        static const uintptr_t kAddrMask = 0x0000007FFFFFFFFFULL;
#ifdef arm_thread_state64_get_pc
        uintptr_t pc = (uintptr_t)arm_thread_state64_get_pc(st) & kAddrMask;
        uintptr_t lr = (uintptr_t)arm_thread_state64_get_lr(st) & kAddrMask;
        uintptr_t fp = (uintptr_t)arm_thread_state64_get_fp(st) & kAddrMask;
#else
        uintptr_t pc = (uintptr_t)st.__pc & kAddrMask;
        uintptr_t lr = (uintptr_t)st.__lr & kAddrMask;
        uintptr_t fp = (uintptr_t)st.__fp & kAddrMask;
#endif
        if (pc > 0x10000ULL && countOut < maxFrames) framesOut[countOut++] = pc;
        if (lr > 0x10000ULL && lr != pc && countOut < maxFrames) framesOut[countOut++] = lr;

        // Safely walk ARM64 frame pointer chain while thread is suspended (< 15 microseconds).
        while (countOut < maxFrames && fp > 0x10000ULL && (fp & 0x7ULL) == 0) {
            uintptr_t pair[2] = {0, 0};
            vm_size_t readSz = 0;
            kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)fp,
                                                 sizeof(pair), (vm_address_t)pair, &readSz);
            if (kr != KERN_SUCCESS || readSz != sizeof(pair)) break;
            uintptr_t nextFP = pair[0] & kAddrMask;
            uintptr_t retLR  = pair[1] & kAddrMask;
            if (retLR > 0x10000ULL) {
                framesOut[countOut++] = retLR;
            }
            // Enforce strict upward stack growth within a 1 MB window to prevent cycles/corrupt FPs.
            if (nextFP <= fp || (nextFP - fp) > 0x100000ULL || (nextFP & 0x7ULL) != 0) break;
            fp = nextFP;
        }
    }

    thread_resume(th);
    return countOut;
#else
    (void)th;
    (void)framesOut;
    (void)maxFrames;
    return 0;
#endif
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

static thread_t sg_mainMachThread = MACH_PORT_NULL;

typedef struct {
    thread_t th;
    uint64_t timeUs;
} SGThreadTimeSlot;

typedef struct {
    thread_t th;
    double pct;
    BOOL isMain;
    BOOL isSelf;
    BOOL portReused;
} SGRawThreadEntry;

@implementation SGResourceSampler {
    dispatch_queue_t _sampleQueue;
    dispatch_queue_t _hotStacksQueue;
    dispatch_source_t _timer;
    NSTimeInterval _timerInterval;
    CADisplayLink *_fpsLink;
    NSUInteger _fpsFrameCount;
    CFTimeInterval _fpsWindowStart;
    double _measuredFPS;

    BOOL _pageVisible;
    BOOL _pipVisible;
    BOOL _pipExpanded;
    BOOL _sampling;
    BOOL _prevBatteryMonEnabled;
    BOOL _isChargingCached;

    BOOL _hasPrevSample;
    CFTimeInterval _prevSampleTime;
    uint64_t _prevTaskTotalUs;
    SGThreadTimeSlot *_prevTimes;
    NSUInteger _prevTimesCount;
    NSUInteger _prevTimesCap;
    double _sustainedNormCPU;

    // Lightweight per-thread_t metadata cache (zero thread_get_state, zero dladdr in continuous ticks).
    SGThermalLevel _lastThermalLevel;
    CFTimeInterval _lastTempSampleTime;
    double _cachedBatTemp;
    SGTemperatureSource _cachedTempSrc;
    NSMutableDictionary<NSNumber *, NSString *> *_cachedQueueByThread;
    NSMutableDictionary<NSNumber *, NSString *> *_cachedNameByThread;
    NSMutableDictionary<NSNumber *, NSNumber *> *_cachedTIDByThread;
    NSMutableDictionary<NSNumber *, NSString *> *_cachedLabelByQAddr;

    SGSubsystemTelemetry _prevTelemetry;
    NSMutableDictionary<NSString *, NSNumber *> *_emaBySubsystem;
    NSMutableDictionary<NSString *, NSString *> *_detailBySubsystem;
    SGResourceSnapshot *_latestSnapshot;
}

+ (instancetype)shared {
    static SGResourceSampler *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void (^captureMain)(void) = ^{
            sg_mainMachThread = mach_thread_self();
        };
        if (NSThread.isMainThread) {
            captureMain();
        } else {
            dispatch_sync(dispatch_get_main_queue(), captureMain);
        }
        inst = [SGResourceSampler new];
    });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _measuredFPS = -1.0;
    _cachedBatTemp = -1.0;
    _cachedTempSrc = SGTemperatureSourceNone;
    _emaBySubsystem = [NSMutableDictionary dictionary];
    _detailBySubsystem = [NSMutableDictionary dictionary];
    _cachedQueueByThread = [NSMutableDictionary dictionaryWithCapacity:32];
    _cachedNameByThread = [NSMutableDictionary dictionaryWithCapacity:32];
    _cachedTIDByThread = [NSMutableDictionary dictionaryWithCapacity:32];
    _cachedLabelByQAddr = [NSMutableDictionary dictionaryWithCapacity:32];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(lifecycleChanged) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(lifecycleChanged) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(lifecycleChanged) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(lifecycleChanged) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(batteryStateChanged) name:UIDeviceBatteryStateDidChangeNotification object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self stopAll];
    free(_prevTimes);
    _prevTimes = NULL;
    _prevTimesCount = 0;
    _prevTimesCap = 0;
}

- (SGResourceSnapshot *)latestSnapshot { return _latestSnapshot; }
- (BOOL)isSampling { return _sampling; }

- (void)lifecycleChanged {
    if (NSThread.isMainThread) [self refreshActivationState];
    else dispatch_async(dispatch_get_main_queue(), ^{ [self refreshActivationState]; });
}

- (void)batteryStateChanged {
    UIDeviceBatteryState st = UIDevice.currentDevice.batteryState;
    _isChargingCached = (st == UIDeviceBatteryStateCharging || st == UIDeviceBatteryStateFull);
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

- (void)setPiPExpanded:(BOOL)expanded {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setPiPExpanded:expanded]; });
        return;
    }
    if (_pipExpanded == expanded) return;
    _pipExpanded = expanded;
    [self refreshActivationState];
}

- (void)updateFPSDisplayLink {
    BOOL wantFPS = _sampling && (_pageVisible || (_pipVisible && _pipExpanded));
    if (wantFPS) {
        if (!_fpsLink) {
            SGFPSDisplayLinkProxy *proxy = [SGFPSDisplayLinkProxy new];
            proxy.target = self;
            _fpsLink = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(onTick:)];
            [_fpsLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        }
    } else if (_fpsLink) {
        [_fpsLink invalidate];
        _fpsLink = nil;
        _fpsFrameCount = 0;
        _fpsWindowStart = 0;
        _measuredFPS = -1.0;
    }
}

- (void)updateTimerCadence {
    if (!_timer) return;
    // Drop polling to 2.0s whenever thermal >= Slightly Warm (or iOS ThermalState >= Fair).
    // Otherwise 1.0s while Diagnostics page is onscreen, 1.75s when only floating PiP is visible.
    BOOL warm = (_lastThermalLevel >= SGThermalLevelSlightlyWarm)
             || (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateFair);
    NSTimeInterval desired = warm ? 2.0 : (_pageVisible ? 1.0 : 1.75);
    if (fabs(_timerInterval - desired) < 0.05) return;
    _timerInterval = desired;
    uint64_t intervalNs = (uint64_t)(desired * NSEC_PER_SEC);
    uint64_t leewayNs = (uint64_t)((warm ? 0.30 : (_pageVisible ? 0.15 : 0.25)) * NSEC_PER_SEC);
    dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, intervalNs, leewayNs);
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
        [self updateFPSDisplayLink];
        [self updateTimerCadence];
    } else {
        [self stopAll];
    }
}

- (void)startAll {
    if (_sampling) return;
    _sampling = YES;
    _hasPrevSample = NO;
    _fpsFrameCount = 0;
    _fpsWindowStart = 0;
    _measuredFPS = -1.0;

    UIDevice *dev = UIDevice.currentDevice;
    _prevBatteryMonEnabled = dev.isBatteryMonitoringEnabled;
    if (!_prevBatteryMonEnabled) dev.batteryMonitoringEnabled = YES;
    [self batteryStateChanged];

    if (!_sampleQueue) {
        _sampleQueue = dispatch_queue_create("com.prism.resourceMonitor.sampler",
                                             dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    }

    [self updateFPSDisplayLink];

    if (!_timer) {
        __weak typeof(self) weakSelf = self;
        _timerInterval = 0.0;
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _sampleQueue);
        [self updateTimerCadence];
        dispatch_source_set_event_handler(_timer, ^{
            [weakSelf takeSampleOffMain];
        });
        dispatch_resume(_timer);
    }
}

- (void)stopAll {
    if (!_sampling && !_timer && !_fpsLink) return;
    _sampling = NO;
    [self updateFPSDisplayLink];

    if (!_prevBatteryMonEnabled) {
        UIDevice.currentDevice.batteryMonitoringEnabled = NO;
    }

    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
        _timerInterval = 0.0;
    }
    _hasPrevSample = NO;
    if (_sampleQueue) {
        dispatch_async(_sampleQueue, ^{
            self->_prevTimesCount = 0;
            [self->_cachedQueueByThread removeAllObjects];
            [self->_cachedNameByThread removeAllObjects];
            [self->_cachedTIDByThread removeAllObjects];
            [self->_cachedLabelByQAddr removeAllObjects];
        });
    }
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
    NSUInteger activeCores = MAX((NSUInteger)1, NSProcessInfo.processInfo.activeProcessorCount);
    snap.activeCoreCount = activeCores;

    // 1. Real physical memory (TASK_VM_INFO phys_footprint).
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount) == KERN_SUCCESS) {
        snap.physFootprintMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
    }

    // 2. SGCache RAM usage (including registered external caches).
    unsigned long long coreCacheBytes = SGCacheRAMUsageBytes();
    unsigned long long mediaCacheBytes = SGMediaCacheRAMUsageBytes();
    snap.cacheRAMBytes = coreCacheBytes;
    snap.mediaCacheRAMBytes = mediaCacheBytes;
    snap.cacheRAMMB = (double)coreCacheBytes / (1024.0 * 1024.0);
    snap.mediaCacheRAMMB = (double)mediaCacheBytes / (1024.0 * 1024.0);

    // 3. Task-level total thread CPU time (live + terminated) for accurate cross-check.
    uint64_t taskTotalUs = 0;
    BOOL hasTaskTimes = NO;
    task_thread_times_info_data_t liveTimes;
    mach_msg_type_number_t liveCount = TASK_THREAD_TIMES_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_THREAD_TIMES_INFO, (task_info_t)&liveTimes, &liveCount) == KERN_SUCCESS) {
        taskTotalUs += (uint64_t)liveTimes.user_time.seconds * 1000000ULL + (uint64_t)liveTimes.user_time.microseconds;
        taskTotalUs += (uint64_t)liveTimes.system_time.seconds * 1000000ULL + (uint64_t)liveTimes.system_time.microseconds;
        hasTaskTimes = YES;
    }
    mach_task_basic_info_data_t taskBasic;
    mach_msg_type_number_t taskBasicCount = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&taskBasic, &taskBasicCount) == KERN_SUCCESS) {
        taskTotalUs += (uint64_t)taskBasic.user_time.seconds * 1000000ULL + (uint64_t)taskBasic.user_time.microseconds;
        taskTotalUs += (uint64_t)taskBasic.system_time.seconds * 1000000ULL + (uint64_t)taskBasic.system_time.microseconds;
        hasTaskTimes = YES;
    }

    double dtSec = (_hasPrevSample && now > _prevSampleTime) ? (now - _prevSampleTime) : 0.0;
    double dtUs = dtSec * 1000000.0;
    BOOL validDelta = (dtUs > 50000.0); // >= 50ms elapsed

    double taskDeltaPct = 0.0;
    if (validDelta && hasTaskTimes && taskTotalUs >= _prevTaskTotalUs) {
        taskDeltaPct = ((double)(taskTotalUs - _prevTaskTotalUs) / dtUs) * 100.0;
    }
    if (hasTaskTimes) _prevTaskTotalUs = taskTotalUs;

    // 4. True per-thread CPU % strictly from lightweight THREAD_BASIC_INFO deltas.
    //    ZERO thread_get_state(), ZERO dladdr(), ZERO per-thread ObjC boxing in Pass 1.
    //    Dispatch queue names and thread names are cached per thread_t to keep Sampler < 1.5% CPU
    //    even during heavy multi-core background storms.
    thread_array_t threads = NULL;
    mach_msg_type_number_t threadCount = 0;
    thread_t selfMachThread = mach_thread_self();

    double sumThreadPct = 0.0;
    double samplerSelfPct = 0.0;
    double mainCPU = 0.0, audioCPU = 0.0, hapticsCPU = 0.0, videoCPU = 0.0, metalCPU = 0.0, lyricsCPU = 0.0;

    NSMutableArray<SGThreadSample *> *samples = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *rawBySub = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *countBySub = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *topCPUBySub = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *hotDetailBySub = [NSMutableDictionary dictionary];

    if (task_threads(mach_task_self(), &threads, &threadCount) == KERN_SUCCESS && threads != NULL) {
        snap.threadCount = (NSUInteger)threadCount;
        if (threadCount > _prevTimesCap) {
            NSUInteger nextCap = MAX((NSUInteger)64, (NSUInteger)threadCount + 32);
            SGThreadTimeSlot *grown = (SGThreadTimeSlot *)realloc(_prevTimes, nextCap * sizeof(SGThreadTimeSlot));
            if (grown) {
                _prevTimes = grown;
                _prevTimesCap = nextCap;
            }
        }
        SGThreadTimeSlot *nextTimes = (SGThreadTimeSlot *)calloc(MAX(1U, threadCount), sizeof(SGThreadTimeSlot));
        NSUInteger nextTimesCount = 0;
        SGRawThreadEntry *entries = (SGRawThreadEntry *)calloc(MAX(1U, threadCount), sizeof(SGRawThreadEntry));
        NSUInteger entryCount = 0;

        // Pass 1: Pure C loop reading ONLY THREAD_BASIC_INFO deltas (no THREAD_IDENTIFIER_INFO,
        // no thread_get_state, no dladdr, no vm_read, no ObjC allocations).
        for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
            thread_t th = threads[i];
            thread_basic_info_data_t basic;
            mach_msg_type_number_t basicCount = THREAD_BASIC_INFO_COUNT;
            if (thread_info(th, THREAD_BASIC_INFO, (thread_info_t)&basic, &basicCount) != KERN_SUCCESS) {
                mach_port_deallocate(mach_task_self(), th);
                continue;
            }

            uint64_t curUs = (uint64_t)basic.user_time.seconds * 1000000ULL + (uint64_t)basic.user_time.microseconds
                           + (uint64_t)basic.system_time.seconds * 1000000ULL + (uint64_t)basic.system_time.microseconds;

            BOOL foundPrev = NO;
            uint64_t prevUs = 0;
            for (NSUInteger p = 0; p < _prevTimesCount; p++) {
                if (_prevTimes[p].th == th) {
                    foundPrev = YES;
                    prevUs = _prevTimes[p].timeUs;
                    break;
                }
            }
            if (nextTimes) {
                nextTimes[nextTimesCount].th = th;
                nextTimes[nextTimesCount].timeUs = curUs;
                nextTimesCount++;
            }

            BOOL portReused = (foundPrev && curUs < prevUs);
            double pct = 0.0;
            if (validDelta && foundPrev && !portReused) {
                pct = ((double)(curUs - prevUs) / dtUs) * 100.0;
                if (pct > 100.0) pct = 100.0;
            }

            BOOL isMain = (sg_mainMachThread != MACH_PORT_NULL && th == sg_mainMachThread);
            BOOL isSelf = (th == selfMachThread);

            if (isSelf) samplerSelfPct = pct;
            sumThreadPct += pct;

            if (entries && (pct >= 0.5 || isMain)) {
                SGRawThreadEntry *e = &entries[entryCount++];
                e->th = th;
                e->pct = pct;
                e->isMain = isMain;
                e->isSelf = isSelf;
                e->portReused = portReused;
            } else {
                mach_port_deallocate(mach_task_self(), th);
            }
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threads, (vm_size_t)(threadCount * sizeof(thread_t)));

        if (nextTimes && _prevTimes && nextTimesCount <= _prevTimesCap) {
            memcpy(_prevTimes, nextTimes, nextTimesCount * sizeof(SGThreadTimeSlot));
            _prevTimesCount = nextTimesCount;
        }
        free(nextTimes);

        // Keep per-thread_t caches bounded without thrashing active threads.
        if (_cachedNameByThread.count > 128 || _cachedQueueByThread.count > 128) {
            NSMutableSet<NSNumber *> *livePorts = [NSMutableSet setWithCapacity:_prevTimesCount];
            for (NSUInteger p = 0; p < _prevTimesCount; p++) {
                [livePorts addObject:@(_prevTimes[p].th)];
            }
            for (NSNumber *k in _cachedNameByThread.allKeys) {
                if (![livePorts containsObject:k]) {
                    [_cachedNameByThread removeObjectForKey:k];
                    [_cachedQueueByThread removeObjectForKey:k];
                    [_cachedTIDByThread removeObjectForKey:k];
                }
            }
            if (_cachedLabelByQAddr.count > 128) {
                [_cachedLabelByQAddr removeAllObjects];
            }
        }

        // Pass 2: Attribute active threads using cached dispatch queue names per thread_t.
        // Strictly ZERO thread_get_state() and ZERO dladdr() calls.
        for (NSUInteger i = 0; i < entryCount; i++) {
            const SGRawThreadEntry *e = &entries[i];
            NSNumber *thKey = @(e->th);

            if (e->portReused) {
                [_cachedNameByThread removeObjectForKey:thKey];
                [_cachedQueueByThread removeObjectForKey:thKey];
                [_cachedTIDByThread removeObjectForKey:thKey];
            }

            NSString *tName = nil;
            NSString *queueLabel = nil;
            uint64_t tid = (uint64_t)e->th;

            if (e->isMain) {
                tName = @"Main Thread";
            } else if (e->isSelf) {
                tName = @"com.prism.resourceMonitor.sampler";
                queueLabel = @"com.prism.resourceMonitor.sampler";
            } else {
                NSString *cachedName = _cachedNameByThread[thKey];
                NSString *cachedQueue = _cachedQueueByThread[thKey];
                NSNumber *cachedTID = _cachedTIDByThread[thKey];

                if (cachedTID != nil) {
                    tid = cachedTID.unsignedLongLongValue;
                    tName = cachedName.length ? cachedName : nil;
                    queueLabel = cachedQueue.length ? cachedQueue : nil;
                } else {
                    // Cold thread_t miss: resolve thread name + dispatch queue label ONCE and cache per thread_t.
                    char nameBuf[128] = {0};
                    pthread_t pt = pthread_from_mach_thread_np(e->th);
                    if (pt != NULL) pthread_getname_np(pt, nameBuf, sizeof(nameBuf));
                    tName = nameBuf[0] != '\0' ? [NSString stringWithUTF8String:nameBuf] : nil;

                    uint64_t qaddr = 0;
                    thread_identifier_info_data_t idInfo;
                    mach_msg_type_number_t idCount = THREAD_IDENTIFIER_INFO_COUNT;
                    if (thread_info(e->th, THREAD_IDENTIFIER_INFO, (thread_info_t)&idInfo, &idCount) == KERN_SUCCESS) {
                        tid = idInfo.thread_id;
                        qaddr = idInfo.dispatch_qaddr;
                    }
                    if (qaddr >= 0x10000ULL) {
                        NSNumber *qKey = @(qaddr);
                        NSString *memoQ = _cachedLabelByQAddr[qKey];
                        if (memoQ != nil) {
                            queueLabel = memoQ.length ? memoQ : nil;
                        } else {
                            queueLabel = safeGCDQueueLabel(qaddr);
                            _cachedLabelByQAddr[qKey] = queueLabel ?: @"";
                        }
                    }

                    _cachedTIDByThread[thKey] = @(tid);
                    _cachedNameByThread[thKey] = tName ?: @"";
                    _cachedQueueByThread[thKey] = queueLabel ?: @"";
                }
            }

            NSString *subsystem = resolveSubsystem(e->isMain, tName, queueLabel, nil);
            NSString *detail = queueLabel.length ? queueLabel : tName;

            if (e->isMain) mainCPU += e->pct;
            else if ([subsystem isEqualToString:@"CoreAudio/Haptics"]) audioCPU += e->pct;
            else if ([subsystem isEqualToString:@"MusicHaptics"]) hapticsCPU += e->pct;
            else if ([subsystem isEqualToString:@"VideoToolbox/AVF"]) videoCPU += e->pct;
            else if ([subsystem isEqualToString:@"CoreImage/Metal"]) metalCPU += e->pct;
            else if ([subsystem isEqualToString:@"SQLite"]) lyricsCPU += e->pct;

            rawBySub[subsystem] = @([rawBySub[subsystem] doubleValue] + e->pct);
            countBySub[subsystem] = @([countBySub[subsystem] unsignedIntegerValue] + 1);
            if (detail.length && e->pct >= [topCPUBySub[subsystem] doubleValue]) {
                topCPUBySub[subsystem] = @(e->pct);
                hotDetailBySub[subsystem] = detail;
            }

            SGThreadSample *ts = [SGThreadSample new];
            ts.threadID = tid;
            ts.name = tName.length ? tName : (queueLabel.length ? queueLabel : subsystem);
            ts.subsystem = subsystem;
            ts.detail = detail ?: @"";
            ts.cpuPercent = e->pct;
            ts.isMainThread = e->isMain;
            [samples addObject:ts];

            mach_port_deallocate(mach_task_self(), e->th);
        }
        free(entries);
    }
    mach_port_deallocate(mach_task_self(), selfMachThread);

    double maxChipPct = (double)activeCores * 100.0;
    double totalCPU = validDelta ? fmin(maxChipPct, fmax(sumThreadPct, taskDeltaPct)) : 0.0;
    double normCPU = fmin(100.0, totalCPU / (double)activeCores);
    _sustainedNormCPU = _hasPrevSample ? (0.35 * normCPU + 0.65 * _sustainedNormCPU) : normCPU;

    // 5. Thermal state, Darwin pressure level, throttled battery temp (10s cache), and thermal level.
    snap.thermalState = NSProcessInfo.processInfo.thermalState;
    snap.thermalPressureLevel = readDarwinThermalPressureLevel();
    if (_lastTempSampleTime <= 0 || (now - _lastTempSampleTime) >= 10.0) {
        SGTemperatureSource tempSrc = SGTemperatureSourceNone;
        _cachedBatTemp = sampleBatteryTemperatureC(&tempSrc);
        _cachedTempSrc = tempSrc;
        _lastTempSampleTime = now;
    }
    snap.batteryTempCelsius = _cachedBatTemp;
    snap.temperatureSource = _cachedTempSrc;
    snap.thermalLevel = classifyThermalLevel(snap.thermalPressureLevel, snap.thermalState, _cachedBatTemp);
    snap.powerThrottled = SGPowerIsThrottled();

    // 6. Group & EMA-smooth subsystems (alpha = 0.42) with strict-weak-order 0.5% bin sorting.
    NSMutableSet<NSString *> *allSubs = [NSMutableSet setWithArray:_emaBySubsystem.allKeys];
    [allSubs addObjectsFromArray:rawBySub.allKeys];

    NSMutableArray<SGSubsystemCPUSample *> *groups = [NSMutableArray array];
    for (NSString *subKey in allSubs) {
        double raw = [rawBySub[subKey] doubleValue];
        NSNumber *prevNum = _emaBySubsystem[subKey];
        double smoothed = prevNum
            ? (raw > 0.0 ? (0.42 * raw + 0.58 * prevNum.doubleValue) : (prevNum.doubleValue * 0.45))
            : raw;
        if (smoothed < 0.2 && raw < 0.25) {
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
    if (samples.count > 8) [samples removeObjectsInRange:NSMakeRange(8, samples.count - 8)];

    snap.totalCPUPercent = totalCPU;
    snap.normalizedCPUPercent = normCPU;
    snap.samplerSelfCPUPercent = samplerSelfPct;
    snap.mainThreadCPUPercent = mainCPU;
    snap.audioCPUPercent = audioCPU;
    snap.hapticsCPUPercent = hapticsCPU;
    snap.videoCPUPercent = videoCPU;
    snap.metalCPUPercent = metalCPU;
    snap.lyricsCPUPercent = lyricsCPU;
    snap.topSubsystems = groups;
    snap.topThreads = samples;

    // 7. Subsystem atomic telemetry & delta rates.
    SGSubsystemTelemetry cur = SGTelemetrySnapshot();
    snap.subsystem = cur;
    if (_hasPrevSample && dtSec > 0.05) {
        if (cur.fluidFrameCount >= _prevTelemetry.fluidFrameCount) {
            snap.fluidMeasuredFPS = (double)(cur.fluidFrameCount - _prevTelemetry.fluidFrameCount) / dtSec;
        }
        if (cur.spicyFrameCount >= _prevTelemetry.spicyFrameCount) {
            snap.spicyMeasuredFPS = (double)(cur.spicyFrameCount - _prevTelemetry.spicyFrameCount) / dtSec;
        }
        if (cur.audioRenderCallbacks >= _prevTelemetry.audioRenderCallbacks) {
            snap.audioBuffersPerSec = (double)(cur.audioRenderCallbacks - _prevTelemetry.audioRenderCallbacks) / dtSec;
        }
        if (cur.hapticsParamSends >= _prevTelemetry.hapticsParamSends) {
            snap.hapticsSendsPerSec = (double)(cur.hapticsParamSends - _prevTelemetry.hapticsParamSends) / dtSec;
        }
    }
    _prevTelemetry = cur;
    _prevSampleTime = now;
    _hasPrevSample = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_sampling) return;
        if (self->_lastThermalLevel != snap.thermalLevel) {
            self->_lastThermalLevel = snap.thermalLevel;
            [self updateTimerCadence];
        }
        snap.fps = self->_measuredFPS;
        self->_latestSnapshot = snap;
        [NSNotificationCenter.defaultCenter postNotificationName:SGResourceSnapshotDidUpdateNotification object:snap];
    });
}

#pragma mark - One-Shot Manual 40-Sample Burst Hot Stacks Profiler

- (void)captureHotStacksWithCompletion:(void (^)(NSString *report))completion {
    if (!completion) return;
    if (!_hotStacksQueue) {
        _hotStacksQueue = dispatch_queue_create("com.prism.resourceMonitor.hotStacks",
                                                dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    }
    dispatch_async(_hotStacksQueue, ^{
        enum {
            kBurstSamples = 40,
            kBurstStepUs  = 10000, // 40 * 10ms = 400ms burst
            kMaxHotThreads = 6,
            kMaxFramesPerSample = 16,
        };

        // Phase 1: 120ms gate to identify threads currently burning > 8% real CPU delta.
        NSMutableDictionary<NSNumber *, NSNumber *> *t0 = [NSMutableDictionary dictionaryWithCapacity:64];
        thread_array_t th0 = NULL;
        mach_msg_type_number_t cnt0 = 0;
        CFTimeInterval wall0 = CACurrentMediaTime();
        if (task_threads(mach_task_self(), &th0, &cnt0) == KERN_SUCCESS && th0) {
            for (mach_msg_type_number_t i = 0; i < cnt0; i++) {
                thread_basic_info_data_t b;
                mach_msg_type_number_t bc = THREAD_BASIC_INFO_COUNT;
                thread_identifier_info_data_t idi;
                mach_msg_type_number_t ic = THREAD_IDENTIFIER_INFO_COUNT;
                if (thread_info(th0[i], THREAD_BASIC_INFO, (thread_info_t)&b, &bc) == KERN_SUCCESS &&
                    thread_info(th0[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&idi, &ic) == KERN_SUCCESS) {
                    uint64_t us = (uint64_t)b.user_time.seconds * 1000000ULL + (uint64_t)b.user_time.microseconds
                                + (uint64_t)b.system_time.seconds * 1000000ULL + (uint64_t)b.system_time.microseconds;
                    t0[@(idi.thread_id)] = @(us);
                }
                mach_port_deallocate(mach_task_self(), th0[i]);
            }
            vm_deallocate(mach_task_self(), (vm_address_t)th0, (vm_size_t)(cnt0 * sizeof(thread_t)));
        }

        usleep(120000);
        CFTimeInterval wall1 = CACurrentMediaTime();
        double gateDtUs = MAX(1000.0, (wall1 - wall0) * 1000000.0);

        typedef struct {
            thread_t port;
            uint64_t tid;
            uint64_t usAtBurstStart;
            double gatePct;
            double burstPct;
            char name[128];
            char queue[128];
            uintptr_t frames[kBurstSamples][kMaxFramesPerSample];
            uint8_t frameCounts[kBurstSamples];
        } SGBurstThread;

        SGBurstThread *hot = (SGBurstThread *)calloc(kMaxHotThreads, sizeof(SGBurstThread));
        NSUInteger hotCount = 0;
        thread_t selfTh = mach_thread_self();
        thread_array_t th1 = NULL;
        mach_msg_type_number_t cnt1 = 0;

        if (hot && task_threads(mach_task_self(), &th1, &cnt1) == KERN_SUCCESS && th1) {
            for (mach_msg_type_number_t i = 0; i < cnt1; i++) {
                thread_t th = th1[i];
                if (th == selfTh) {
                    mach_port_deallocate(mach_task_self(), th);
                    continue;
                }
                thread_basic_info_data_t b;
                mach_msg_type_number_t bc = THREAD_BASIC_INFO_COUNT;
                thread_identifier_info_data_t idi;
                mach_msg_type_number_t ic = THREAD_IDENTIFIER_INFO_COUNT;
                BOOL keepPort = NO;
                if (thread_info(th, THREAD_BASIC_INFO, (thread_info_t)&b, &bc) == KERN_SUCCESS &&
                    thread_info(th, THREAD_IDENTIFIER_INFO, (thread_info_t)&idi, &ic) == KERN_SUCCESS) {
                    uint64_t us1 = (uint64_t)b.user_time.seconds * 1000000ULL + (uint64_t)b.user_time.microseconds
                                 + (uint64_t)b.system_time.seconds * 1000000ULL + (uint64_t)b.system_time.microseconds;
                    NSNumber *prev = t0[@(idi.thread_id)];
                    double pct = (prev && us1 >= prev.unsignedLongLongValue)
                        ? fmin(100.0, ((double)(us1 - prev.unsignedLongLongValue) / gateDtUs) * 100.0)
                        : 0.0;
                    if (pct > 8.0) {
                        NSUInteger slot = hotCount;
                        if (hotCount >= kMaxHotThreads) {
                            NSUInteger minIdx = 0;
                            for (NSUInteger k = 1; k < kMaxHotThreads; k++) {
                                if (hot[k].gatePct < hot[minIdx].gatePct) minIdx = k;
                            }
                            if (pct > hot[minIdx].gatePct) {
                                mach_port_deallocate(mach_task_self(), hot[minIdx].port);
                                slot = minIdx;
                            } else {
                                slot = NSNotFound;
                            }
                        } else {
                            hotCount++;
                        }
                        if (slot != NSNotFound) {
                            memset(&hot[slot], 0, sizeof(SGBurstThread));
                            hot[slot].port = th;
                            hot[slot].tid = idi.thread_id;
                            hot[slot].usAtBurstStart = us1;
                            hot[slot].gatePct = pct;
                            pthread_t pt = pthread_from_mach_thread_np(th);
                            if (pt) pthread_getname_np(pt, hot[slot].name, sizeof(hot[slot].name));
                            NSString *qLbl = safeGCDQueueLabel(idi.dispatch_qaddr);
                            if (qLbl.length) strlcpy(hot[slot].queue, qLbl.UTF8String, sizeof(hot[slot].queue));
                            keepPort = YES;
                        }
                    }
                }
                if (!keepPort) mach_port_deallocate(mach_task_self(), th);
            }
            vm_deallocate(mach_task_self(), (vm_address_t)th1, (vm_size_t)(cnt1 * sizeof(thread_t)));
        }
        mach_port_deallocate(mach_task_self(), selfTh);

        // Phase 2: 40 samples over 400ms (10ms interval), zero dladdr() during capture.
        CFTimeInterval burstStart = CACurrentMediaTime();
        if (hot && hotCount > 0) {
            for (NSUInteger s = 0; s < kBurstSamples; s++) {
                for (NSUInteger hi = 0; hi < hotCount; hi++) {
                    NSUInteger nf = captureThreadFramesSafe(hot[hi].port, hot[hi].frames[s], kMaxFramesPerSample);
                    hot[hi].frameCounts[s] = (uint8_t)MIN(nf, (NSUInteger)kMaxFramesPerSample);
                }
                if (s + 1 < kBurstSamples) usleep(kBurstStepUs);
            }
            CFTimeInterval burstEnd = CACurrentMediaTime();
            double burstDtUs = MAX(1000.0, (burstEnd - burstStart) * 1000000.0);
            for (NSUInteger hi = 0; hi < hotCount; hi++) {
                thread_basic_info_data_t b;
                mach_msg_type_number_t bc = THREAD_BASIC_INFO_COUNT;
                if (thread_info(hot[hi].port, THREAD_BASIC_INFO, (thread_info_t)&b, &bc) == KERN_SUCCESS) {
                    uint64_t us2 = (uint64_t)b.user_time.seconds * 1000000ULL + (uint64_t)b.user_time.microseconds
                                 + (uint64_t)b.system_time.seconds * 1000000ULL + (uint64_t)b.system_time.microseconds;
                    if (us2 >= hot[hi].usAtBurstStart) {
                        hot[hi].burstPct = fmin(100.0, ((double)(us2 - hot[hi].usAtBurstStart) / burstDtUs) * 100.0);
                    } else {
                        hot[hi].burstPct = hot[hi].gatePct;
                    }
                } else {
                    hot[hi].burstPct = hot[hi].gatePct;
                }
                mach_port_deallocate(mach_task_self(), hot[hi].port);
            }
        }

        // Phase 3: Post-burst memoized dladdr() + __TEXT_EXEC symbolication & hit-count aggregation.
        NSMutableString *out = [NSMutableString stringWithFormat:
            @"=== Prism 40-Sample Hot Stack Burst (%d×10ms = 400ms, >8%% delta) ===\n", kBurstSamples];

        if (!hot || hotCount == 0) {
            [out appendString:@"No threads exceeded 8% real CPU delta during the burst window.\n"];
        } else {
            // Sort hot threads by burstPct descending.
            for (NSUInteger a = 0; a < hotCount; a++) {
                for (NSUInteger b = a + 1; b < hotCount; b++) {
                    if (hot[b].burstPct > hot[a].burstPct) {
                        SGBurstThread tmp = hot[a];
                        hot[a] = hot[b];
                        hot[b] = tmp;
                    }
                }
            }

            NSMutableDictionary<NSNumber *, NSDictionary *> *symCache = [NSMutableDictionary dictionaryWithCapacity:128];
            NSDictionary * (^resolveSym)(uintptr_t) = ^NSDictionary *(uintptr_t pc) {
                NSNumber *k = @(pc);
                NSDictionary *hit = symCache[k];
                if (!hit) {
                    hit = symbolicateFrameAddress(pc);
                    symCache[k] = hit;
                }
                return hit;
            };

            NSMutableDictionary<NSString *, NSNumber *> *globalAppHits = [NSMutableDictionary dictionary];
            NSMutableDictionary<NSString *, NSNumber *> *globalNonSysHits = [NSMutableDictionary dictionary];
            NSUInteger totalSamplesAll = hotCount * kBurstSamples;

            NSMutableString *threadDetails = [NSMutableString string];
            for (NSUInteger hi = 0; hi < hotCount; hi++) {
                const SGBurstThread *ht = &hot[hi];
                NSMutableDictionary<NSString *, NSNumber *> *leafHits = [NSMutableDictionary dictionary];
                NSMutableDictionary<NSString *, NSNumber *> *appHits = [NSMutableDictionary dictionary];
                NSUInteger deepestSample = 0;
                NSUInteger deepestCount = 0;

                for (NSUInteger s = 0; s < kBurstSamples; s++) {
                    NSUInteger fc = ht->frameCounts[s];
                    if (fc > deepestCount) {
                        deepestCount = fc;
                        deepestSample = s;
                    }
                    if (fc == 0) continue;

                    NSDictionary *leafInfo = resolveSym(ht->frames[s][0]);
                    NSString *leafLbl = leafInfo[@"label"];
                    leafHits[leafLbl] = @([leafHits[leafLbl] unsignedIntegerValue] + 1);

                    NSMutableSet<NSString *> *seenApp = [NSMutableSet set];
                    NSMutableSet<NSString *> *seenNonSys = [NSMutableSet set];
                    for (NSUInteger fi = 0; fi < fc; fi++) {
                        NSDictionary *fiInfo = resolveSym(ht->frames[s][fi]);
                        NSString *lbl = fiInfo[@"label"];
                        if ([fiInfo[@"isApp"] boolValue] && ![seenApp containsObject:lbl]) {
                            [seenApp addObject:lbl];
                            appHits[lbl] = @([appHits[lbl] unsignedIntegerValue] + 1);
                            globalAppHits[lbl] = @([globalAppHits[lbl] unsignedIntegerValue] + 1);
                        }
                        if (![fiInfo[@"isSys"] boolValue] && ![seenNonSys containsObject:lbl]) {
                            [seenNonSys addObject:lbl];
                            globalNonSysHits[lbl] = @([globalNonSysHits[lbl] unsignedIntegerValue] + 1);
                        }
                    }
                }

                NSString *nm = ht->name[0] ? [NSString stringWithUTF8String:ht->name] : @"unnamed";
                NSString *ql = ht->queue[0] ? [NSString stringWithFormat:@" · q=%s", ht->queue] : @"";
                [threadDetails appendFormat:@"\nThread #%llu · %.1f%% CPU · %@%@\n",
                    (unsigned long long)ht->tid, ht->burstPct, nm, ql];

                NSArray<NSString *> *topLeaves = [leafHits keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
                    return [b compare:a];
                }];
                [threadDetails appendString:@"  Top Leaf Frames:\n"];
                for (NSUInteger k = 0; k < MIN((NSUInteger)4, topLeaves.count); k++) {
                    NSString *lbl = topLeaves[k];
                    NSUInteger c = [leafHits[lbl] unsignedIntegerValue];
                    [threadDetails appendFormat:@"    %2lu/%d (%2lu%%)  %@\n",
                        (unsigned long)c, kBurstSamples, (unsigned long)((c * 100) / kBurstSamples), lbl];
                }

                if (appHits.count > 0) {
                    NSArray<NSString *> *topApp = [appHits keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
                        return [b compare:a];
                    }];
                    [threadDetails appendString:@"  Spotify/Prism Callers:\n"];
                    for (NSUInteger k = 0; k < MIN((NSUInteger)5, topApp.count); k++) {
                        NSString *lbl = topApp[k];
                        NSUInteger c = [appHits[lbl] unsignedIntegerValue];
                        [threadDetails appendFormat:@"    %2lu/%d (%2lu%%)  %@\n",
                            (unsigned long)c, kBurstSamples, (unsigned long)((c * 100) / kBurstSamples), lbl];
                    }
                } else if (deepestCount > 0) {
                    [threadDetails appendString:@"  Deepest Stack Sample:\n"];
                    for (NSUInteger fi = 0; fi < MIN((NSUInteger)8, deepestCount); fi++) {
                        NSDictionary *fiInfo = resolveSym(ht->frames[deepestSample][fi]);
                        [threadDetails appendFormat:@"    %02lu  %@\n", (unsigned long)fi, fiInfo[@"label"]];
                    }
                }
            }

            if (globalAppHits.count > 0) {
                [out appendFormat:@"\n--- Top Spotify / Prism Symbols (%lu hot threads, %lu samples) ---\n",
                    (unsigned long)hotCount, (unsigned long)totalSamplesAll];
                NSArray<NSString *> *sortedApp = [globalAppHits keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
                    return [b compare:a];
                }];
                for (NSUInteger k = 0; k < MIN((NSUInteger)8, sortedApp.count); k++) {
                    NSString *lbl = sortedApp[k];
                    NSUInteger c = [globalAppHits[lbl] unsignedIntegerValue];
                    [out appendFormat:@"  %3lu hits (%2lu%%)  %@\n",
                        (unsigned long)c, (unsigned long)((c * 100) / MAX((NSUInteger)1, totalSamplesAll)), lbl];
                }
            } else if (globalNonSysHits.count > 0) {
                [out appendFormat:@"\n--- Top Non-System Symbols (%lu hot threads, %lu samples) ---\n",
                    (unsigned long)hotCount, (unsigned long)totalSamplesAll];
                NSArray<NSString *> *sortedNonSys = [globalNonSysHits keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
                    return [b compare:a];
                }];
                for (NSUInteger k = 0; k < MIN((NSUInteger)8, sortedNonSys.count); k++) {
                    NSString *lbl = sortedNonSys[k];
                    NSUInteger c = [globalNonSysHits[lbl] unsignedIntegerValue];
                    [out appendFormat:@"  %3lu hits (%2lu%%)  %@\n",
                        (unsigned long)c, (unsigned long)((c * 100) / MAX((NSUInteger)1, totalSamplesAll)), lbl];
                }
            }
            [out appendString:threadDetails];
        }
        free(hot);

        dispatch_async(dispatch_get_main_queue(), ^{
            completion(out);
        });
    });
}

@end

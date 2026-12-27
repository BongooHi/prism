#import <Foundation/Foundation.h>
#import "Core/SGTelemetry.h"

extern NSNotificationName const SGResourceSnapshotDidUpdateNotification;

typedef NS_ENUM(NSInteger, SGTemperatureSource) {
    SGTemperatureSourceNone             = 0,
    SGTemperatureSourceHardwareIOHID    = 1,
    SGTemperatureSourceHardwareIOKit    = 2,
};

typedef NS_ENUM(NSInteger, SGThermalLevel) {
    SGThermalLevelNormal       = 0,
    SGThermalLevelSlightlyWarm = 1,
    SGThermalLevelHot          = 2,
    SGThermalLevelCritical     = 3,
};

@interface SGThreadSample : NSObject
@property (nonatomic) uint64_t threadID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *subsystem;
@property (nonatomic, copy) NSString *detail; // cached image name or GCD queue label
@property (nonatomic) double cpuPercent;      // true delta CPU % (per-core scale)
@property (nonatomic) BOOL isMainThread;
@end

@interface SGSubsystemCPUSample : NSObject
@property (nonatomic, copy) NSString *subsystem;
@property (nonatomic, copy) NSString *topDetail;
@property (nonatomic) double rawCPUPercent;
@property (nonatomic) double smoothedCPUPercent;
@property (nonatomic) NSUInteger threadCount;
@end

@interface SGResourceSnapshot : NSObject
@property (nonatomic) CFTimeInterval timestamp;
@property (nonatomic) NSUInteger activeCoreCount;
@property (nonatomic) double totalCPUPercent;       // per-core sum (0 .. cores*100%)
@property (nonatomic) double normalizedCPUPercent;  // 0 .. 100% of total chip capacity
@property (nonatomic) double samplerSelfCPUPercent; // com.prism.resourceMonitor.sampler delta CPU %
@property (nonatomic) double mainThreadCPUPercent;
@property (nonatomic) double audioCPUPercent;
@property (nonatomic) double hapticsCPUPercent;
@property (nonatomic) double videoCPUPercent;
@property (nonatomic) double metalCPUPercent;
@property (nonatomic) double lyricsCPUPercent;

@property (nonatomic) double physFootprintMB;
@property (nonatomic) unsigned long long cacheRAMBytes;
@property (nonatomic) unsigned long long mediaCacheRAMBytes;
@property (nonatomic) double cacheRAMMB;
@property (nonatomic) double mediaCacheRAMMB;

@property (nonatomic) NSProcessInfoThermalState thermalState;
@property (nonatomic) NSInteger thermalPressureLevel;  // Darwin com.apple.system.thermalpressurelevel (0..4, or -1)
@property (nonatomic) SGThermalLevel thermalLevel;     // Human-readable Normal / Slightly Warm / Hot / Critical
@property (nonatomic) double batteryTempCelsius;       // Validated 20-50°C gas-gauge battery temp, or < 0 if unavailable
@property (nonatomic) SGTemperatureSource temperatureSource;
@property (nonatomic) BOOL powerThrottled;
@property (nonatomic) double fps; // < 0 when FPS sampling is inactive

@property (nonatomic) double fluidMeasuredFPS;
@property (nonatomic) double spicyMeasuredFPS;
@property (nonatomic) double audioBuffersPerSec;
@property (nonatomic) double hapticsSendsPerSec;
@property (nonatomic) SGSubsystemTelemetry subsystem;

@property (nonatomic) NSUInteger threadCount;
@property (nonatomic, copy) NSArray<SGSubsystemCPUSample *> *topSubsystems;
@property (nonatomic, copy) NSArray<SGThreadSample *> *topThreads;

- (NSString *)thermalStateLabel;
- (NSString *)thermalLevelLabel;
- (NSString *)thermalDetailNote;
- (NSString *)thermalSummary;
- (NSString *)thermalShortBadge;
- (NSString *)formattedReport;
@end

@interface SGResourceSampler : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly) SGResourceSnapshot *latestSnapshot;
@property (nonatomic, readonly) BOOL isSampling;

- (void)setDiagnosticsPageVisible:(BOOL)visible;
- (void)setPiPVisible:(BOOL)visible;
- (void)setPiPExpanded:(BOOL)expanded;
- (void)refreshActivationState;

// One-shot manual ARM64 frame-pointer backtrace capture for threads currently above >8% real CPU delta.
// Zero continuous overhead; calls completion on the main queue.
- (void)captureHotStacksWithCompletion:(void (^)(NSString *report))completion;
@end

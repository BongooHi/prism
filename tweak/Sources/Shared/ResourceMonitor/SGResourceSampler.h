#import <Foundation/Foundation.h>
#import "Core/SGTelemetry.h"

extern NSNotificationName const SGResourceSnapshotDidUpdateNotification;

@interface SGThreadSample : NSObject
@property (nonatomic) uint64_t threadID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *subsystem;
@property (nonatomic, copy) NSString *detail; // nearest symbol or GCD queue label
@property (nonatomic) double cpuPercent;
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
@property (nonatomic) double totalCPUPercent;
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
@property (nonatomic) NSInteger thermalPressureLevel; // Darwin com.apple.system.thermalpressurelevel (0..4, or -1 if unavailable)
@property (nonatomic) double temperatureCelsius;      // Real IOKit sensor °C if accessible, < 0 when sandbox-blocked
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
- (void)refreshActivationState;
@end

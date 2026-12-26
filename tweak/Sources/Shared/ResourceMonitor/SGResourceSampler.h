#import <Foundation/Foundation.h>
#import "Core/SGTelemetry.h"

extern NSNotificationName const SGResourceSnapshotDidUpdateNotification;

@interface SGThreadSample : NSObject
@property (nonatomic) uint64_t threadID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *category;
@property (nonatomic) double cpuPercent;
@property (nonatomic) BOOL isMainThread;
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
@property (nonatomic) double cacheRAMMB;
@property (nonatomic) double mediaCacheRAMMB;
@property (nonatomic) NSProcessInfoThermalState thermalState;
@property (nonatomic) BOOL powerThrottled;
@property (nonatomic) double fps; // < 0 when FPS sampling is inactive

@property (nonatomic) double fluidMeasuredFPS;
@property (nonatomic) double spicyMeasuredFPS;
@property (nonatomic) double audioBuffersPerSec;
@property (nonatomic) double hapticsSendsPerSec;
@property (nonatomic) SGSubsystemTelemetry subsystem;

@property (nonatomic) NSUInteger threadCount;
@property (nonatomic, copy) NSArray<SGThreadSample *> *topThreads;

- (NSString *)thermalStateLabel;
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

#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import "SGPower.h"
#import "SGPrefs.h"
#import "SGLog.h"

NSNotificationName const SGPowerThrottleDidChangeNotification = @"spotifyglass.power.throttleDidChange";

static const NSInteger kMinThreshold = 5;
static const NSInteger kMaxThreshold = 50;
static const NSInteger kDefaultThreshold = 20;

static _Atomic bool sg_backgrounded = false;
static _Atomic bool sg_throttled = false;
static _Atomic int sg_batteryPercent = -1;
static _Atomic bool sg_charging = false;

BOOL SGPowerAutoThrottleEnabled(void) {
    return SGEnabled(SGKeyPowerThrottle);
}

NSInteger SGPowerBatteryThreshold(void) {
    NSInteger value = SGInt(SGKeyPowerThreshold, kDefaultThreshold);
    if (value < kMinThreshold) return kMinThreshold;
    if (value > kMaxThreshold) return kMaxThreshold;
    return value;
}

BOOL SGPowerDiskCacheEnabled(void) {
    return SGEnabled(SGKeyPowerDiskCache);
}

static void refreshBatterySnapshotOnMain(void) {
    UIDevice *device = UIDevice.currentDevice;
    if (!device.batteryMonitoringEnabled) device.batteryMonitoringEnabled = YES;
    float level = device.batteryLevel;
    int pct = (level >= 0.0f && level <= 1.0f) ? (int)lroundf(level * 100.0f) : -1;
    UIDeviceBatteryState state = device.batteryState;
    bool charging = (state == UIDeviceBatteryStateCharging || state == UIDeviceBatteryStateFull);
    atomic_store(&sg_batteryPercent, pct);
    atomic_store(&sg_charging, charging);
}

static BOOL computeThrottled(void) {
    if (!SGPowerAutoThrottleEnabled()) return NO;
    NSProcessInfo *info = NSProcessInfo.processInfo;
    if (info.isLowPowerModeEnabled) return YES;
    if (info.thermalState >= NSProcessInfoThermalStateCritical) return YES;
    int pct = atomic_load(&sg_batteryPercent);
    bool charging = atomic_load(&sg_charging);
    if (pct >= 0 && !charging && pct <= (int)SGPowerBatteryThreshold()) return YES;
    return NO;
}

static void evaluateAndBroadcast(BOOL forcePost) {
    BOOL now = computeThrottled();
    bool was = atomic_exchange(&sg_throttled, (bool)now);
    if (forcePost || (BOOL)was != now) {
        SGLog(@"power: throttle %@", now ? @"active" : @"inactive");
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:SGPowerThrottleDidChangeNotification object:nil];
        });
    }
}

void SGPowerNotifyChanged(void) {
    if (NSThread.isMainThread) {
        refreshBatterySnapshotOnMain();
        evaluateAndBroadcast(YES);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            refreshBatterySnapshotOnMain();
            evaluateAndBroadcast(YES);
        });
    }
}

BOOL SGPowerIsThrottled(void) {
    if (!SGPowerAutoThrottleEnabled()) return NO;
    return atomic_load(&sg_throttled) || NSProcessInfo.processInfo.isLowPowerModeEnabled
        || NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateCritical;
}

BOOL SGAppIsBackgrounded(void) {
    return atomic_load(&sg_backgrounded);
}

NSString *SGPowerStatusSummary(void) {
    if (!SGPowerAutoThrottleEnabled()) return @"Off";
    if (SGPowerIsThrottled()) return @"Throttled";
    return [NSString stringWithFormat:@"Auto (%ld%%)", (long)SGPowerBatteryThreshold()];
}

__attribute__((constructor)) static void sg_powerInit(void) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        atomic_store(&sg_backgrounded, true);
    }];
    [center addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        atomic_store(&sg_backgrounded, false);
        dispatch_async(dispatch_get_main_queue(), ^{
            refreshBatterySnapshotOnMain();
            evaluateAndBroadcast(NO);
        });
    }];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        atomic_store(&sg_backgrounded, false);
        refreshBatterySnapshotOnMain();
        evaluateAndBroadcast(NO);
    }];
    [center addObserverForName:NSProcessInfoPowerStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        evaluateAndBroadcast(NO);
    }];
    [center addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        evaluateAndBroadcast(NO);
    }];
    [center addObserverForName:UIDeviceBatteryLevelDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        refreshBatterySnapshotOnMain();
        evaluateAndBroadcast(NO);
    }];
    [center addObserverForName:UIDeviceBatteryStateDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        refreshBatterySnapshotOnMain();
        evaluateAndBroadcast(NO);
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
        refreshBatterySnapshotOnMain();
        evaluateAndBroadcast(NO);
    });
}

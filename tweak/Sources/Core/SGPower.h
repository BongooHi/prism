// Battery, thermal, and background lifecycle guardrails shared across every layer.
// Every continuous animation, display link, timer, and haptic engine queries SGPowerIsThrottled()
// and SGAppIsBackgrounded() so Prism pauses work cleanly when backgrounded, hot, or low on battery.
#import <Foundation/Foundation.h>

// Auto Low-Power Throttle: on until switched off. Disables heavy animations and haptics when iOS
// Low Power Mode is active, thermal state is serious/critical, or unplugged battery drops to/below
// SGKeyPowerThreshold.
#define SGKeyPowerThrottle @"spotifyglass.power.autoThrottle"
// Battery percentage threshold (5..50, default 20) for Auto Low-Power Throttle.
#define SGKeyPowerThreshold @"spotifyglass.power.batteryThreshold"
// Two-tier disk + memory cache (NSCache + Library/Caches) for fetched external lyrics & artwork.
#define SGKeyPowerDiskCache @"spotifyglass.power.diskCache"

// Posted on the main queue whenever the effective throttled state or battery threshold changes.
extern NSNotificationName const SGPowerThrottleDidChangeNotification;

BOOL SGPowerAutoThrottleEnabled(void);
NSInteger SGPowerBatteryThreshold(void);   // clamped 5..50, default 20
BOOL SGPowerDiskCacheEnabled(void);
void SGPowerNotifyChanged(void);

// YES when Auto Low-Power Throttle is on and either iOS Low Power Mode is enabled, device thermal
// state is serious/critical, or unplugged battery level is at or below the configured threshold.
// Safe from any thread.
BOOL SGPowerIsThrottled(void);

// Thread-safe indicator set on UIApplicationDidEnterBackgroundNotification and cleared on
// UIApplicationWillEnterForegroundNotification / UIApplicationDidBecomeActiveNotification.
BOOL SGAppIsBackgrounded(void);

// Human-readable status for Mod Settings ("Throttled", "Auto (20%)", "Off").
NSString *SGPowerStatusSummary(void);

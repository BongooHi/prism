#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Power.h"

static NSString *sg_cachedDiskUsageText;
static BOOL sg_measuringDiskUsage;

static void refreshDiskUsageAsync(void) {
    if (sg_measuringDiskUsage) return;
    sg_measuringDiskUsage = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *formatted = SGCacheFormattedDiskUsage();
        dispatch_async(dispatch_get_main_queue(), ^{
            sg_cachedDiskUsageText = formatted;
            sg_measuringDiskUsage = NO;
        });
    });
}

static void confirmClearCache(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear cached data?"
                                                                  message:@"Removes cached external lyrics, line meanings, and artwork palettes from memory and Library/Caches. They will be re-fetched on demand."
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Clear cache" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        SGCacheClearAll();
        sg_cachedDiskUsageText = @"Empty";
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

UIViewController *SGPowerSettingsPage(void) {
    refreshDiskUsageAsync();
    SGModRow *throttle = SGWithSymbol(
        SGSwitchRow(@"Auto Low-Power Throttle",
                    @"Disables heavy animations and haptics in Low Power Mode, under thermal load, or below the battery threshold",
                    SGKeyPowerThrottle),
        @"bolt.batteryblock"
    );
    throttle.changed = ^(BOOL on) {
        SGPowerNotifyChanged();
    };

    SGModRow *threshold = SGSliderRow(
        @"Battery threshold",
        @"Throttle when unplugged at or below this level",
        5, 50, 5,
        ^double { return (double)SGPowerBatteryThreshold(); },
        ^(double value) {
            SGSetInt(SGKeyPowerThreshold, (NSInteger)llround(value));
            SGPowerNotifyChanged();
        },
        ^NSString *(double value) {
            return [NSString stringWithFormat:@"%ld%%", (long)llround(value)];
        }
    );
    threshold.visible = ^BOOL { return SGPowerAutoThrottleEnabled(); };

    SGModRow *status = SGStatRow(@"Throttle state", ^NSString *{ return SGPowerStatusSummary(); });

    SGModRow *diskCache = SGWithSymbol(
        SGSwitchRow(@"Disk & memory caching",
                    @"Caches fetched external lyrics, meanings, and artwork in NSCache and Library/Caches",
                    SGKeyPowerDiskCache),
        @"internaldrive"
    );

    SGModRow *clearCache = SGWithSymbol(
        SGStatActionRow(@"Cached data", @"Tap to clear memory and disk cache", ^NSString *{ return sg_cachedDiskUsageText ?: @"Calculating…"; }, ^{
            confirmClearCache();
        }),
        @"trash"
    );

    return [[SGModPage alloc] initWithTitle:@"Battery & Performance"
                                      intro:@"Guardrails apply straight away. Display links, background timers, and fluid animations pause automatically whenever Spotify enters the background or sheets are dismissed."
                                   sections:@[
                                       SGNotedSection(@"Thermal & Battery", @[throttle, threshold, status],
                                                      @"Automatically pauses fluid artwork motion, switch glow loops, and haptics when iOS Low Power Mode is on, thermal state rises, or battery drops below your threshold."),
                                       SGNotedSection(@"Caching", @[diskCache, clearCache],
                                                      @"Repeat views of lyrics, line meanings, and artwork palettes are served directly from memory or Library/Caches with zero redundant network calls."),
                                   ]
                                     footer:nil];
}

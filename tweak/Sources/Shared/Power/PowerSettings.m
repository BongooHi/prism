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
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Cached Data?"
                                                                  message:@"Removes saved lyrics, line meanings, and artwork palettes from this device. They will be downloaded again when needed."
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Clear Cache" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        SGCacheClearAll();
        sg_cachedDiskUsageText = @"Empty";
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

UIViewController *SGPowerSettingsPage(void) {
    refreshDiskUsageAsync();
    SGModRow *throttle = SGWithSymbol(
        SGSwitchRow(@"Automatic Power Saving",
                    @"Pause heavy motion and haptics in Low Power Mode or under load",
                    SGKeyPowerThrottle),
        @"bolt.batteryblock"
    );
    throttle.changed = ^(__unused BOOL on) {
        SGPowerNotifyChanged();
    };

    SGModRow *threshold = SGSliderRow(
        @"Battery Threshold",
        @"Activate when unplugged at or below this level",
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

    SGModRow *status = SGStatRow(@"Current State", ^NSString *{ return SGPowerStatusSummary(); });

    SGModRow *diskCache = SGWithSymbol(
        SGSwitchRow(@"Local Caching",
                    @"Store lyrics, meanings, and artwork palettes for instant loading",
                    SGKeyPowerDiskCache),
        @"internaldrive"
    );

    SGModRow *clearCache = SGWithSymbol(
        SGStatActionRow(@"Cached Data", @"Tap to clear local cache", ^NSString *{ return sg_cachedDiskUsageText ?: @"Calculating…"; }, ^{
            confirmClearCache();
        }),
        @"trash"
    );

    return [[SGModPage alloc] initWithTitle:@"Battery & Performance"
                                      intro:@"Power-saving changes apply immediately. Background animations pause automatically when Spotify is inactive."
                                   sections:@[
                                       SGNotedSection(@"Thermal & Battery", @[throttle, threshold, status],
                                                      @"Reduces visual motion and pauses haptics during iOS Low Power Mode, elevated device temperature, or low battery."),
                                       SGNotedSection(@"Caching", @[diskCache, clearCache],
                                                      @"Previously loaded lyrics, meanings, and palettes open instantly without extra network requests."),
                                   ]
                                     footer:nil];
}

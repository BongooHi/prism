// The Live Activity page (App/ModSettings.x links it from the root, under either look).
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "LiveActivity.h"

static NSArray<NSString *> *viewNames(void) {
    return @[@"Lyrics", @"Queue", @"Controls"];
}

UIViewController *SGLiveActivitySettingsPage(void) {
    SGModRow *on = SGWithSymbol(SGOptionRow(@"Live Activity", @"Display live playback details in Dynamic Island and Lock Screen", SGKeyLiveActivity), @"platter.filled.top.iphone");
    on.changed = ^(BOOL value) { SGSetLiveActivityEnabled(value); };
    SGModRow *view = SGWithSymbol(SGChoiceRow(@"Display Mode", nil, SGKeyLiveActivityView, viewNames(), SGLiveActivityLyrics), @"rectangle.3.group");
    return [[SGModPage alloc] initWithTitle:@"Live Activity" intro:nil sections:@[
        SGSection(nil, @[on, view]),
    ] footer:nil];
}

NSString *SGLiveActivitySummary(void) {
    if (!SGFlag(SGKeyLiveActivity, NO)) return @"Off";
    NSInteger index = SGInt(SGKeyLiveActivityView, SGLiveActivityLyrics);
    NSArray<NSString *> *names = viewNames();
    return index >= 0 && index < (NSInteger)names.count ? names[index] : names.firstObject;
}

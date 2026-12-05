// Mod Settings -> Home (Redesigned look): greeting header, quick-resume card, and shelf decluttering.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Home.h"

UIViewController *SGRHomeSettingsPage(void) {
    return [[SGModPage alloc] initWithTitle:@"Home" intro:SGRestartNote sections:@[
        SGSection(@"Header", @[
            SGWithSymbol(SGSwitchRow(@"Time-of-day greeting",
                                     @"Shows Good morning, afternoon, or evening at the top of Home",
                                     SGRKeyHomeGreeting), @"sun.max.fill"),
            SGWithSymbol(SGSwitchRow(@"Quick-resume card",
                                     @"Liquid Glass continue-listening card at the top of Home",
                                     SGRKeyHomeQuickResume), @"play.circle.fill"),
        ]),
        SGSection(@"Shelf Decluttering", @[
            SGWithSymbol(SGSwitchRow(@"Hide promo banners",
                                     @"Removes promo cards, upsells, and muted preview banners",
                                     SGRKeyHomeHidePromo), @"megaphone.fill"),
            SGWithSymbol(SGSwitchRow(@"Hide merch & live events",
                                     @"Hides artist merch, tour dates, and concert shelves",
                                     SGRKeyHomeHideMerch), @"bag.fill"),
            SGWithSymbol(SGSwitchRow(@"Hide podcasts & audiobooks",
                                     @"Keeps Home focused strictly on music shelves",
                                     SGRKeyHomeHidePodcasts), @"antenna.radiowaves.left.and.right"),
        ]),
    ] footer:nil];
}

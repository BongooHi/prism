#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "About.h"
#import "App/Onboarding/Onboarding.h"

#ifndef PRISM_BUILD_NUMBER
#define PRISM_BUILD_NUMBER "local"
#endif
#ifndef PRISM_GIT_SHA
#define PRISM_GIT_SHA "unknown"
#endif

static NSString *prismBuildLabel(void) {
    NSString *num = @(PRISM_BUILD_NUMBER);
    NSString *sha = @(PRISM_GIT_SHA);
    BOOL isNumeric = num.length > 0 && [num rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound;
    if (isNumeric) {
        return [NSString stringWithFormat:@"#%@ · %@", num, sha];
    }
    return [NSString stringWithFormat:@"%@ · %@", num.length ? num : @"local", sha];
}

// Every key of the mod's is under one prefix, so a reset is a sweep of the defaults with the stock
// marker of SGPrefs.h left behind; the hooks read them at launch, so it ends in a restart.
static void resetAll(void) {
    NSUserDefaults *store = NSUserDefaults.standardUserDefaults;
    NSUInteger removed = 0;
    for (NSString *key in [store persistentDomainForName:NSBundle.mainBundle.bundleIdentifier].allKeys) {
        if (![key hasPrefix:@"spotifyglass."]) continue;
        [store removeObjectForKey:key];
        removed++;
    }
    [store setBool:YES forKey:SGKeyStock];
    SGLog(@"reset: removed %lu keys", (unsigned long)removed);
    SGRestartSpotify();
}

static void confirmReset(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Reset All Settings?"
                                                                  message:@"Resets all Prism preferences, feature overrides, and custom tab bar layouts, then restarts Spotify. Your Spotify account and settings remain untouched."
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset & Restart" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) { resetAll(); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

static SGModRow *withSymbol(SGModRow *row, NSString *symbol) {
    row.symbol = symbol;
    return row;
}

UIViewController *SGAboutPage(void) {
    SGModRow *reset = withSymbol(SGActionRow(@"Reset All Settings", nil, ^{ confirmReset(); }), @"trash");
    reset.color = SGRed();
    NSString *spotify = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"Unknown";
    SGModRow *updates = withSymbol(SGPageRow(@"Software Updates", ^UIViewController *{ return SGUpdatePage(); }), @"arrow.down.circle.fill");
    updates.value = ^NSString *{ return SGUpdateStatus(); };
    return [[SGModPage alloc] initWithTitle:@"About Prism" intro:nil sections:@[
        SGSection(@"Build Information", @[
            updates,
            SGStatRow(@"Prism Version", ^NSString *{ return @(SG_VERSION); }),
            SGStatRow(@"Build", ^NSString *{ return prismBuildLabel(); }),
            SGStatRow(@"Spotify Version", ^NSString *{ return spotify; }),
        ]),
        SGSection(@"Resources", @[
            withSymbol(SGLinkRow(@"Source Repository", @"github.com/BongooHi/prism", SGRepoURL), @"chevron.left.forwardslash.chevron.right"),
            withSymbol(SGPageRow(@"Licenses & Credits", ^UIViewController *{ return SGLicensesPage(); }), @"doc.text"),
            withSymbol(SGActionRow(@"Show Welcome Screen", nil, ^{ SGShowWelcomeScreen(); }), @"sparkles"),
        ]),
        SGBackupSection(),
        SGSection(nil, @[reset]),
    ] footer:nil];
}

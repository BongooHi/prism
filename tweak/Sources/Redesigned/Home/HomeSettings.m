// Mod Settings -> Home (Redesigned look): greeting header and shelf decluttering.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Home.h"

static void promptGreetingName(void) {
    UIViewController *top = SGTopController();
    if (!top) return;
    NSString *current = [NSUserDefaults.standardUserDefaults stringForKey:SGRKeyHomeGreetingName] ?: @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Greeting Name"
                                                                   message:@"Optional name shown after the greeting (e.g. \"Good morning, <Name>\") at the top of Home. Leave blank for automatic."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Your name (optional)";
        tf.text = current;
        tf.autocapitalizationType = UITextAutocapitalizationTypeWords;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *entered = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (entered.length) {
            [NSUserDefaults.standardUserDefaults setObject:entered forKey:SGRKeyHomeGreetingName];
        } else {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:SGRKeyHomeGreetingName];
        }
        SGRHomeRefreshGreeting();
    }]];
    [top presentViewController:alert animated:YES completion:nil];
}

UIViewController *SGRHomeSettingsPage(void) {
    SGModRow *nameRow = SGWithSymbol(SGStatActionRow(@"Greeting Name", nil, ^NSString *{
        NSString *custom = [NSUserDefaults.standardUserDefaults stringForKey:SGRKeyHomeGreetingName];
        return custom.length ? custom : @"Automatic";
    }, ^{
        promptGreetingName();
    }), @"person.crop.circle");

    return [[SGModPage alloc] initWithTitle:@"Home" intro:SGRestartNote sections:@[
        SGSection(@"Header", @[
            SGWithSymbol(SGSwitchRow(@"Personalized Greeting",
                                     @"Show a time-of-day greeting at the top of Home",
                                     SGRKeyHomeGreeting), @"hand.wave.fill"),
            nameRow,
        ]),
        SGSection(@"Content Filtering", @[
            SGWithSymbol(SGSwitchRow(@"Hide Promotional Banners",
                                     @"Remove upsells, promo cards, and preview banners",
                                     SGRKeyHomeHidePromo), @"megaphone.fill"),
            SGWithSymbol(SGSwitchRow(@"Hide Merch & Live Events",
                                     @"Hide artist merchandise, tours, and concert shelves",
                                     SGRKeyHomeHideMerch), @"bag.fill"),
            SGWithSymbol(SGSwitchRow(@"Hide Podcasts & Audiobooks",
                                     @"Keep Home focused exclusively on music",
                                     SGRKeyHomeHidePodcasts), @"antenna.radiowaves.left.and.right"),
        ]),
    ] footer:nil];
}

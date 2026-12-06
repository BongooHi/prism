// Mod Settings -> Home (Redesigned look): greeting header, quick-resume card, and shelf decluttering.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Home.h"

static void promptGreetingName(void) {
    UIViewController *top = SGTopController();
    if (!top) return;
    NSString *current = [NSUserDefaults.standardUserDefaults stringForKey:SGRKeyHomeGreetingName] ?: @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Greeting Name"
                                                                   message:@"Optional name shown as \"Hello, <Name>\" at the top of Home. Leave blank for automatic or \"Hello\"."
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
    SGModRow *nameRow = SGWithSymbol(SGStatActionRow(@"Greeting name", nil, ^NSString *{
        NSString *custom = [NSUserDefaults.standardUserDefaults stringForKey:SGRKeyHomeGreetingName];
        return custom.length ? custom : @"Auto";
    }, ^{
        promptGreetingName();
    }), @"person.crop.circle");

    return [[SGModPage alloc] initWithTitle:@"Home" intro:SGRestartNote sections:@[
        SGSection(@"Header", @[
            SGWithSymbol(SGSwitchRow(@"Personalized greeting",
                                     @"Shows Hello, <Name> at the top of Home",
                                     SGRKeyHomeGreeting), @"hand.wave.fill"),
            nameRow,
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

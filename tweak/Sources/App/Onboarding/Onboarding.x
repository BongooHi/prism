// Presents Prism's Welcome screen once on first launch after updating when Home appears
// (never over Spotify's login screen). Once seen, the hook is not installed at launch.
#import "Core/SGCore.h"
#import "Onboarding.h"
#import "App/Donate/Donate.h"

%hook _TtC19Home_FunkisPageImpl20FunkisViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (SGFlag(SGKeyWelcomeSeenV1, NO)) SGOfferDonate();
            else SGShowWelcomeScreen();
        });
    });
}
%end

%ctor {
    if (SGFlag(SGKeyWelcomeSeenV1, NO) && !SGDonateAfterTourPending()) return;
    %init;
    SGRequireClasses(@[@"_TtC19Home_FunkisPageImpl20FunkisViewController"]);
}

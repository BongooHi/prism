// Onboarding / Welcome screen: presented once over Home after updating (gated by a versioned pref
// key), and replayable anytime from Prism Settings > Diagnostics & About > Show Welcome Screen.
#import <UIKit/UIKit.h>

#define SGKeyOnboardingSeen @"spotifyglass.onboarding.seen"
#define SGKeyWelcomeSeenV1  @"spotifyglass.welcome.seen.v1"

// Presents Prism's Welcome screen over the top of the app; does nothing while already showing.
void SGShowWelcomeScreen(void);
void SGShowOnboarding(void);
BOOL SGOnboardingShowing(void);

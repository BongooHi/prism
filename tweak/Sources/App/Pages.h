// The pages and root sections of Prism Settings that bring the layers together.
// Which rows appear is decided from the stored Redesigned UI switch so pages reflect the selected look.
#import <UIKit/UIKit.h>

@class SGModSection;

void SGSetRedesignedUI(BOOL on);
extern NSString *const SGRedesignedUIInfo;

// Root sections (App/ModSettings.x)
SGModSection *SGAppearanceSection(void);
SGModSection *SGNowPlayingSection(void);
SGModSection *SGLyricsSection(void);
SGModSection *SGAudioHapticsSection(void);
SGModSection *SGGeneralSection(void);

// Composed pages
UIViewController *SGPlayerSettingsPage(void);
UIViewController *SGNavbarPage(void);

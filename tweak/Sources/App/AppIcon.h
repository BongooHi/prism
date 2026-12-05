// Live App Icon Picker for Mod Settings -> Appearance.
// Uses iOS alternate app icons (CFBundleAlternateIcons) injected by scripts/inject-icons.py.
#import <UIKit/UIKit.h>

@class SGModRow;

#define SGKeyAppIcon @"spotifyglass.appIcon"

SGModRow *SGAppIconRow(void);
UIViewController *SGAppIconPickerPage(void);

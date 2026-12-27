// Global App Font Picker & Custom .ttf / .otf Font Import for Prism & Spotify.
//
// Safeguards:
//   - Zero overhead when set to Default (Spotify).
//   - Strictly preserves Spotify icon fonts (Spoticon/GlueIcon/EncoreIcon), SF Symbols,
//     AppleColorEmoji, and color-glyph/symbol fonts so icons never turn into missing-glyph boxes.
//   - Preserves original point sizes, weights, italic traits, and tabular/monospaced digits on
//     playback timestamps so scrubbers never jitter.
#import <UIKit/UIKit.h>

#define SGKeyAppFontChoice @"spotifyglass.typography.fontChoice"

extern NSNotificationName const SGAppFontDidChangeNotification;

@interface SGImportedFont : NSObject
@property (nonatomic, copy) NSString *filename;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *postScriptName;
@property (nonatomic, copy) NSString *familyName;
@property (nonatomic, strong) NSURL *fileURL;
@end

// Fast O(1) check used at the top of UIFont / UILabel hooks; NO when Default (Spotify).
BOOL SGAppFontOverrideActive(void);

// Re-entrancy guard shared between SGFontManager and FontHook.x.
BOOL SGAppFontInHook(void);
void SGAppFontSetInHook(BOOL inHook);

NSString *SGAppFontCurrentChoiceID(void);
NSString *SGAppFontCurrentDisplayName(void);
void SGAppFontSetChoiceID(NSString *choiceID);

// Curated built-in preset identifiers & display names (order matches picker UI).
NSArray<NSString *> *SGAppFontBuiltinIDs(void);
NSString *SGAppFontDisplayNameForID(NSString *choiceID);

// Persistent custom .ttf / .otf management (Application Support/Prism/Fonts).
void SGAppFontRegisterSavedFontsOnLaunch(void);
NSArray<SGImportedFont *> *SGAppFontImportedFonts(void);
SGImportedFont *SGAppFontImportFromURL(NSURL *sourceURL, NSString * __autoreleasing *errorOut);
BOOL SGAppFontDeleteImportedFilename(NSString *filename);

// Safe font transformation & icon-font protection.
BOOL SGAppFontIsProtectedName(NSString *name);
BOOL SGAppFontIsProtectedFont(UIFont *font);
UIFont *SGAppFontTransform(UIFont *originalFont);
UIFont *SGAppFontTransformWithDescriptor(UIFontDescriptor *descriptor, CGFloat size, UIFont *fallback);
NSAttributedString *SGAppFontTransformAttributedString(NSAttributedString *attributed);
UIFont *SGAppFontPreviewFontForChoice(NSString *choiceID, CGFloat size, UIFontWeight weight, BOOL tabularDigits);

// Settings page pushed from Mod Settings -> Appearance -> App Font.
UIViewController *SGTypographySettingsPage(void);

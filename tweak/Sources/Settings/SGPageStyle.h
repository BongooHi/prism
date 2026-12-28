// Spotify's own list look, for every page of the mod's: a 13pt white title over an 11pt grey
// subtitle on #121212, 38pt uppercase section headers, green switches.
#import <UIKit/UIKit.h>

UIColor *SGGrey(void);
UIColor *SGGreen(void);
UIColor *SGRed(void);
UIColor *SGPageBackground(void);
UIColor *SGCardBackground(void);
UIFont *SGTitleFont(void);
UIFont *SGSubtitleFont(void);
// Takes the 13pt and 11pt fonts off Spotify's own settings list, once, so the pages match it.
void SGAdoptFonts(UIView *list, UIView *exclude);

UIImageView *SGSymbolView(NSString *name, CGFloat size, UIImageSymbolWeight weight, CGFloat box);
// iOS Settings-style 29x29pt colored rounded-square badge (continuous ~7pt radius) with a crisp white SF Symbol.
UIImage *SGBadgeImage(NSString *symbol, UIColor *tint);
// Semantic Apple Settings-style badge fill color for a symbol/title pair.
UIColor *SGBadgeColorForSymbol(NSString *symbol, NSString *title);
// Convenience wrapper returning a colored badge for `symbol`.
UIImage *SGTileImage(NSString *symbol);
// A grey note in a wrapper view, for a table header or footer; SGFitNote sizes it to its text.
UIView *SGNote(NSString *text);
void SGFitNote(UITableView *table, UIView *wrapper, CGFloat top, CGFloat bottom);
// The now playing bar and the tab bar float over the content, so a page insets itself under them.
void SGInsetForBars(UITableView *table);
// Enables Apple's native iOS 26+ progressive soft top scroll edge blur behind floating nav controls.
void SGApplyTopScrollEdgeEffect(UIScrollView *scrollView);

extern const CGFloat SGSectionHeaderHeight;
extern const CGFloat SGSectionGap;   // above a section with no header, so its card does not touch the one before
void SGFillCell(UITableViewCell *cell, NSString *title, NSString *subtitle, UIColor *color, NSString *symbolName);
UIView *SGSectionHeader(UITableView *table, NSString *title);
UIView *SGSectionFooter(UITableView *table, NSString *text);
CGFloat SGSectionFooterHeight(UITableView *table, NSString *text);
UITableViewCell *SGDequeueCell(UITableView *table, NSString *identifier);

void SGOpenURL(NSString *url);
extern NSString *const SGSiteURL;
extern NSString *const SGRepoURL;
// The controller on top of the key window, through whatever is presented over it.
UIViewController *SGTopController(void);

// Reusable "Restart Required" sheet & inline banner for structural settings (Tab Bar, Prism Interface, Typography).
void SGPresentRestartRequiredSheet(UIViewController *presenter, NSString *title, NSString *message);
UIView *SGRestartRequiredBanner(NSString *message);
void SGFitRestartBanner(UITableView *table, UIView *wrapper);

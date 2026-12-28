// App Font / Typography settings page: curated built-in typefaces + .ttf / .otf document picker import,
// live typography preview card, custom font management, and optional restart prompt for existing Spotify views.
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Shared/Haptics/Haptics.h"
#import "Typography.h"

typedef NS_ENUM(NSInteger, SGFontSection) {
    SGFontSectionPreview = 0,
    SGFontSectionBuiltIn = 1,
    SGFontSectionCustom  = 2,
    SGFontSectionActions = 3,
    SGFontSectionCount   = 4,
};

@interface SGTypographySettingsController : SGPage <UIDocumentPickerDelegate>
@end

@implementation SGTypographySettingsController {
    NSArray<NSString *> *_builtinIDs;
    NSArray<SGImportedFont *> *_customFonts;
    UIView *_restartBanner;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Typography";
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _builtinIDs = SGAppFontBuiltinIDs();
    _customFonts = SGAppFontImportedFonts();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52.0;

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(fontsDidChange)
                                               name:SGAppFontDidChangeNotification
                                             object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)fontsDidChange {
    _customFonts = SGAppFontImportedFonts();
    [self.tableView reloadData];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (_restartBanner) SGFitRestartBanner(self.tableView, _restartBanner);
}

- (void)showRestartBannerAndPromptForChoice:(NSString *)displayName {
    if (!_restartBanner) {
        _restartBanner = SGRestartRequiredBanner(@"Restart Spotify to apply this font across all screens.");
    }
    if (self.tableView.tableHeaderView != _restartBanner) {
        self.tableView.tableHeaderView = _restartBanner;
    }
    SGFitRestartBanner(self.tableView, _restartBanner);
    SGPresentRestartRequiredSheet(self, @"Restart Required",
                                  [NSString stringWithFormat:@"\"%@\" is active for new views. Restart Spotify to update all existing screens.", displayName]);
}

- (void)promptRestartForChoice:(NSString *)displayName {
    [self showRestartBannerAndPromptForChoice:displayName];
}

- (void)presentDocumentPicker {
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    if (UTTypeFont) [types addObject:UTTypeFont];
    UTType *ttf = [UTType typeWithFilenameExtension:@"ttf"];
    UTType *otf = [UTType typeWithFilenameExtension:@"otf"];
    if (ttf && ![types containsObject:ttf]) [types addObject:ttf];
    if (otf && ![types containsObject:otf]) [types addObject:otf];
    if (!types.count) [types addObject:UTTypeData];

    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    picker.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self presentViewController:picker animated:YES completion:nil];
}

#pragma mark - UIDocumentPickerDelegate

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *picked = urls.firstObject;
    if (!picked) return;
    NSString *errMsg = nil;
    SGImportedFont *imported = SGAppFontImportFromURL(picked, &errMsg);
    if (!imported) {
        UIAlertController *err = [UIAlertController alertControllerWithTitle:@"Import Failed"
                                                                     message:errMsg ?: @"Could not import font."
                                                              preferredStyle:UIAlertControllerStyleAlert];
        [err addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:err animated:YES completion:nil];
        return;
    }
    SGPlayFeedback(SGFeedbackAdd);
    _customFonts = SGAppFontImportedFonts();
    [self.tableView reloadData];
    [self promptRestartForChoice:imported.displayName];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return SGFontSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch ((SGFontSection)section) {
        case SGFontSectionPreview: return 1;
        case SGFontSectionBuiltIn: return (NSInteger)_builtinIDs.count;
        case SGFontSectionCustom:  return (NSInteger)_customFonts.count + 1; // imported items + Import button
        case SGFontSectionActions: return SGAppFontOverrideActive() ? 2 : 1; // Restart + optional Reset
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch ((SGFontSection)section) {
        case SGFontSectionPreview: return @"Preview";
        case SGFontSectionBuiltIn: return @"Built-In Fonts";
        case SGFontSectionCustom:  return @"Imported Fonts";
        case SGFontSectionActions: return nil;
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    if (section == SGFontSectionCustom) {
        return @"Import TrueType or OpenType font files from Files. Swipe left on an imported font to remove it.";
    }
    if (section == SGFontSectionActions) {
        return @"App icons, symbols, and emoji always remain unaffected. Restart Spotify to apply across all already-loaded screens.";
    }
    return nil;
}

- (UITableViewCell *)previewCell {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.backgroundColor = [UIColor colorWithWhite:0x18 / 255.0 alpha:1.0];

    NSString *curID = SGAppFontCurrentChoiceID();

    UILabel *titleLbl = [UILabel new];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    titleLbl.textColor = UIColor.whiteColor;
    titleLbl.text = @"Blinding Lights";

    UILabel *artistLbl = [UILabel new];
    artistLbl.translatesAutoresizingMaskIntoConstraints = NO;
    artistLbl.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    artistLbl.text = [NSString stringWithFormat:@"The Weeknd · %@", SGAppFontDisplayNameForID(curID)];

    UILabel *lyricLbl = [UILabel new];
    lyricLbl.translatesAutoresizingMaskIntoConstraints = NO;
    lyricLbl.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    lyricLbl.numberOfLines = 0;
    lyricLbl.text = @"I said, ooh, I'm blinded by the lights";

    UILabel *timeLbl = [UILabel new];
    timeLbl.translatesAutoresizingMaskIntoConstraints = NO;
    timeLbl.textColor = [UIColor colorWithWhite:0.58 alpha:1.0];
    timeLbl.text = @"1:24  ━━━━━━━━━●────────  -2:01";

    SGAppFontSetInHook(YES);
    titleLbl.font = SGAppFontPreviewFontForChoice(curID, 20.0, UIFontWeightBold, NO);
    artistLbl.font = SGAppFontPreviewFontForChoice(curID, 14.5, UIFontWeightMedium, NO);
    lyricLbl.font = SGAppFontPreviewFontForChoice(curID, 15.5, UIFontWeightSemibold, NO);
    timeLbl.font = SGAppFontPreviewFontForChoice(curID, 12.5, UIFontWeightMedium, YES);
    SGAppFontSetInHook(NO);

    UIView *cv = cell.contentView;
    [cv addSubview:titleLbl];
    [cv addSubview:artistLbl];
    [cv addSubview:lyricLbl];
    [cv addSubview:timeLbl];

    [NSLayoutConstraint activateConstraints:@[
        [titleLbl.topAnchor constraintEqualToAnchor:cv.topAnchor constant:14],
        [titleLbl.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:16],
        [titleLbl.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-16],

        [artistLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:2],
        [artistLbl.leadingAnchor constraintEqualToAnchor:titleLbl.leadingAnchor],
        [artistLbl.trailingAnchor constraintEqualToAnchor:titleLbl.trailingAnchor],

        [lyricLbl.topAnchor constraintEqualToAnchor:artistLbl.bottomAnchor constant:10],
        [lyricLbl.leadingAnchor constraintEqualToAnchor:titleLbl.leadingAnchor],
        [lyricLbl.trailingAnchor constraintEqualToAnchor:titleLbl.trailingAnchor],

        [timeLbl.topAnchor constraintEqualToAnchor:lyricLbl.bottomAnchor constant:8],
        [timeLbl.leadingAnchor constraintEqualToAnchor:titleLbl.leadingAnchor],
        [timeLbl.trailingAnchor constraintEqualToAnchor:titleLbl.trailingAnchor],
        [timeLbl.bottomAnchor constraintEqualToAnchor:cv.bottomAnchor constant:-14],
    ]];
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == SGFontSectionPreview) {
        return [self previewCell];
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"sg_font_cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"sg_font_cell"];
    }
    cell.backgroundColor = [UIColor colorWithWhite:0x18 / 255.0 alpha:1.0];
    cell.textLabel.textColor = UIColor.whiteColor;
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.58 alpha:1.0];
    cell.detailTextLabel.text = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.tintColor = SGGreen();
    cell.imageView.image = nil;

    NSString *currentID = SGAppFontCurrentChoiceID();

    if (indexPath.section == SGFontSectionBuiltIn) {
        NSString *cid = _builtinIDs[(NSUInteger)indexPath.row];
        cell.textLabel.text = SGAppFontDisplayNameForID(cid);
        SGAppFontSetInHook(YES);
        cell.textLabel.font = SGAppFontPreviewFontForChoice(cid, 16.0, UIFontWeightMedium, NO);
        SGAppFontSetInHook(NO);
        if ([currentID isEqualToString:cid]) {
            cell.accessoryType = UITableViewCellAccessoryCheckmark;
        }
        return cell;
    }

    if (indexPath.section == SGFontSectionCustom) {
        if ((NSUInteger)indexPath.row < _customFonts.count) {
            SGImportedFont *f = _customFonts[(NSUInteger)indexPath.row];
            NSString *cid = [@"custom:" stringByAppendingString:f.filename];
            cell.textLabel.text = f.displayName;
            SGAppFontSetInHook(YES);
            cell.textLabel.font = SGAppFontPreviewFontForChoice(cid, 16.0, UIFontWeightMedium, NO);
            SGAppFontSetInHook(NO);
            cell.detailTextLabel.text = f.filename;
            if ([currentID isEqualToString:cid]) {
                cell.accessoryType = UITableViewCellAccessoryCheckmark;
            }
        } else {
            cell.textLabel.text = @"Import Custom Font…";
            cell.textLabel.textColor = SGGreen();
            cell.textLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
            cell.imageView.image = [UIImage systemImageNamed:@"plus.circle.fill" withConfiguration:cfg];
            cell.imageView.tintColor = SGGreen();
        }
        return cell;
    }

    if (indexPath.section == SGFontSectionActions) {
        if (SGAppFontOverrideActive() && indexPath.row == 0) {
            cell.textLabel.text = @"Reset to Default";
            cell.textLabel.textColor = [UIColor colorWithRed:1.0 green:0.36 blue:0.36 alpha:1.0];
            cell.textLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
        } else {
            cell.textLabel.text = @"Restart Spotify";
            cell.textLabel.textColor = SGGreen();
            cell.textLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
        }
        return cell;
    }

    return cell;
}

#pragma mark - UITableViewDelegate

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    return indexPath.section == SGFontSectionCustom && (NSUInteger)indexPath.row < _customFonts.count;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    if (editingStyle != UITableViewCellEditingStyleDelete) return;
    if (indexPath.section != SGFontSectionCustom || (NSUInteger)indexPath.row >= _customFonts.count) return;
    SGImportedFont *f = _customFonts[(NSUInteger)indexPath.row];
    SGAppFontDeleteImportedFilename(f.filename);
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == SGFontSectionBuiltIn) {
        NSString *cid = _builtinIDs[(NSUInteger)indexPath.row];
        if (![cid isEqualToString:SGAppFontCurrentChoiceID()]) {
            SGPlayFeedback(SGFeedbackToggle);
            SGAppFontSetChoiceID(cid);
            [self promptRestartForChoice:SGAppFontDisplayNameForID(cid)];
        }
        return;
    }
    if (indexPath.section == SGFontSectionCustom) {
        if ((NSUInteger)indexPath.row < _customFonts.count) {
            SGImportedFont *f = _customFonts[(NSUInteger)indexPath.row];
            NSString *cid = [@"custom:" stringByAppendingString:f.filename];
            if (![cid isEqualToString:SGAppFontCurrentChoiceID()]) {
                SGPlayFeedback(SGFeedbackToggle);
                SGAppFontSetChoiceID(cid);
                [self promptRestartForChoice:f.displayName];
            }
        } else {
            SGPlayFeedback(SGFeedbackToggle);
            [self presentDocumentPicker];
        }
        return;
    }
    if (indexPath.section == SGFontSectionActions) {
        if (SGAppFontOverrideActive() && indexPath.row == 0) {
            SGPlayFeedback(SGFeedbackToggle);
            SGAppFontSetChoiceID(@"default");
            [self promptRestartForChoice:@"Default (Spotify)"];
        } else {
            SGRestartSpotify();
        }
    }
}

@end

UIViewController *SGTypographySettingsPage(void) {
    return [SGTypographySettingsController new];
}

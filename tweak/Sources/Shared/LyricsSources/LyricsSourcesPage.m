// Drag sources into the order they are asked; the ones below the line are off.
// When all custom sources are toggled off, Prism falls back cleanly to native Spotify lyrics.
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "LyricsSources.h"

typedef NS_ENUM(NSInteger, SGSourcesSection) {
    SGSourcesSectionOn = 0,
    SGSourcesSectionOff,
    SGSourcesSectionOptions,
    SGSourcesSectionCount,
};

@interface SGSourcesPage : SGPage
@end

@implementation SGSourcesPage {
    NSMutableArray<NSString *> *_on;
    NSMutableArray<NSString *> *_off;
    UIView *_footer;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"Lyrics sources";
    return self;
}

- (void)read {
    _on = [SGLyricsOrder() mutableCopy];
    _off = [NSMutableArray array];
    for (SGLyricsProvider *provider in SGLyricsAllProviders()) {
        if (![_on containsObject:provider.key]) [_off addObject:provider.key];
    }
}

- (void)save {
    SGLyricsSetOrder(_on);
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self read];
    // Ensure Documents/Lyrics exists so users can find it in Files / Filza right away.
    SGLocalLyricsDirectories();
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;
    _footer = SGNote(@"Asked top to bottom until one has syllable/word timing; turn all off to use native "
                      "Spotify lyrics. Place custom .ttml files in Documents/Lyrics (named by Spotify track ID, "
                      "ISRC, or \"Artist - Title.ttml\"). Sources receive only track metadata, never your account.");
    self.tableView.tableFooterView = _footer;
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    SGFitNote(self.tableView, _footer, 16, 24);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

- (NSMutableArray<NSString *> *)keysIn:(NSInteger)section {
    return section == SGSourcesSectionOn ? _on : _off;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return SGSourcesSectionCount;
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == SGSourcesSectionOptions) return 2;
    return (NSInteger)[self keysIn:section].count;
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    if (section == SGSourcesSectionOn) {
        return SGSectionHeader(table, _on.count ? @"Priority waterfall" : @"None on (using Native Spotify)");
    }
    if (section == SGSourcesSectionOff) {
        return _off.count ? SGSectionHeader(table, @"Off") : nil;
    }
    return SGSectionHeader(table, @"Advanced");
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    if (section == SGSourcesSectionOff && !_off.count) return CGFLOAT_MIN;
    return SGSectionHeaderHeight;
}

- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section {
    return CGFLOAT_MIN;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == SGSourcesSectionOptions) {
        UITableViewCell *cell = SGDequeueCell(table, @"opt");
        if (path.row == 0) {
            NSString *key = SGSpicyDeveloperAPIKey();
            NSString *detail = key.length ? @"Configured (developers.spicylyrics.org)" : @"Optional — uses public Apple Music syllables when unset";
            SGFillCell(cell, @"Spicy Developer API Key", detail, nil, @"key.fill");
        } else {
            SGFillCell(cell, @"Reset Default Waterfall", @"Local TTML -> Unison -> AMLL -> Spicy -> Bini -> MXM -> NetEase -> LRCLIB", nil, @"arrow.counterclockwise");
        }
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    UITableViewCell *cell = SGDequeueCell(table, @"source");
    SGLyricsProvider *provider = SGLyricsProviderFor([self keysIn:path.section][(NSUInteger)path.row]);
    BOOL on = path.section == SGSourcesSectionOn;
    NSString *title = on ? [NSString stringWithFormat:@"%ld. %@", (long)path.row, provider.name] : provider.name;
    SGFillCell(cell, title, provider.detail, on ? nil : SGGrey(), on ? @"checkmark.circle.fill" : @"circle");
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return path.section == SGSourcesSectionOn;
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return path.section != SGSourcesSectionOptions;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path {
    return NO;
}

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    return to.section == SGSourcesSectionOn ? to : from;
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    NSString *key = _on[(NSUInteger)from.row];
    [_on removeObjectAtIndex:(NSUInteger)from.row];
    [_on insertObject:key atIndex:(NSUInteger)to.row];
    [self save];
    [table reloadData];
}

- (void)promptSpicyAPIKey {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Spicy Lyrics Developer API"
        message:@"Optional: enter a sanctioned API key from developers.spicylyrics.org (sl_pk_… or sl_sk_…). Leave blank to use the public Apple Music syllable endpoint."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"sl_pk_...";
        tf.text = SGSpicyDeveloperAPIKey() ?: @"";
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        SGSetSpicyDeveloperAPIKey(alert.textFields.firstObject.text);
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == SGSourcesSectionOptions) {
        if (path.row == 0) {
            [self promptSpicyAPIKey];
        } else {
            NSMutableArray<NSString *> *defaults = [NSMutableArray array];
            for (SGLyricsProvider *p in SGLyricsAllProviders()) [defaults addObject:p.key];
            _on = defaults;
            [_off removeAllObjects];
            [self save];
            [table reloadData];
        }
        return;
    }

    NSString *key = [self keysIn:path.section][(NSUInteger)path.row];
    if (path.section == SGSourcesSectionOn) {
        [_on removeObject:key];
        NSUInteger at = 0;
        for (SGLyricsProvider *provider in SGLyricsAllProviders()) {
            if ([provider.key isEqualToString:key]) break;
            if ([_off containsObject:provider.key]) at++;
        }
        [_off insertObject:key atIndex:at];
    } else {
        [_off removeObject:key];
        [_on addObject:key];
    }
    [self save];
    [table reloadData];
}

@end

UIViewController *SGLyricsSourcesPage(void) {
    return [SGSourcesPage new];
}

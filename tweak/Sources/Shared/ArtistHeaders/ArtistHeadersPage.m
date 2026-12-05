// Drag-to-reorder Artist Logo & Header Source Chain settings page.
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "ArtistHeaders.h"

typedef NS_ENUM(NSInteger, SGHeaderSec) {
    SGHeaderSecToggle = 0,
    SGHeaderSecOn,
    SGHeaderSecOff,
    SGHeaderSecCustom,
    SGHeaderSecCount,
};

@interface SGArtistHeaderSourcesController : SGPage
@end

@implementation SGArtistHeaderSourcesController {
    NSMutableArray<NSString *> *_on;
    NSMutableArray<NSString *> *_off;
    UIView *_footer;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"Artist Headers";
    return self;
}

- (void)reloadOrder {
    _on = [SGArtistHeaderOrder() mutableCopy];
    _off = [NSMutableArray array];
    for (SGArtistHeaderProvider *p in SGArtistHeaderAllProviders()) {
        if (![_on containsObject:p.key]) [_off addObject:p.key];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self reloadOrder];
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;
    _footer = SGNote(@"Drag sources to change priority. Long-press any artist header on an artist page to set a custom photo, file, or image URL.");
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

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return SGHeaderSecCount;
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == SGHeaderSecToggle) return 1;
    if (section == SGHeaderSecOn) return (NSInteger)_on.count;
    if (section == SGHeaderSecOff) return (NSInteger)_off.count;
    return 1;
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    if (section == SGHeaderSecToggle) return SGSectionHeader(table, @"External Sources");
    if (section == SGHeaderSecOn) return SGSectionHeader(table, _on.count ? @"Priority Chain (Drag to Reorder)" : @"No Sources Active");
    if (section == SGHeaderSecOff) return _off.count ? SGSectionHeader(table, @"Disabled") : nil;
    return SGSectionHeader(table, @"Manual Overrides");
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    if (section == SGHeaderSecOff && !_off.count) return CGFLOAT_MIN;
    return SGSectionHeaderHeight;
}

- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section {
    return CGFLOAT_MIN;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = SGDequeueCell(table, @"ah_row");
    if (path.section == SGHeaderSecToggle) {
        SGFillCell(cell, @"Show artist wordmark logos", @"Fetches transparent artist logos via TheAudioDB & Wikimedia (SGCache)", nil, nil);
        UISwitch *sw = [UISwitch new];
        sw.onTintColor = SGGreen();
        sw.on = SGFlag(SGKeyArtistHeaderExternal, YES);
        [sw addTarget:self action:@selector(toggleExternal:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }
    if (path.section == SGHeaderSecCustom) {
        NSUInteger count = SGCustomArtistHeaderCount();
        NSString *sub = count ? [NSString stringWithFormat:@"%lu saved override%@ in Documents/Prism/ArtistHeaders/", (unsigned long)count, count == 1 ? @"" : @"s"]
                              : @"Long-press any artist header to set a custom banner";
        SGFillCell(cell, @"Clear custom artist headers", sub, count ? SGRed() : SGGrey(), nil);
        cell.selectionStyle = count ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        return cell;
    }
    BOOL on = path.section == SGHeaderSecOn;
    NSString *key = (on ? _on : _off)[(NSUInteger)path.row];
    SGArtistHeaderProvider *p = SGArtistHeaderProviderFor(key);
    NSString *title = on ? [NSString stringWithFormat:@"%ld. %@", (long)path.row + 1, p.name] : p.name;
    SGFillCell(cell, title, p.detail, on ? nil : SGGrey(), on ? @"checkmark.circle.fill" : @"circle");
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)toggleExternal:(UISwitch *)sw {
    SGSetEnabled(SGKeyArtistHeaderExternal, sw.on);
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return path.section == SGHeaderSecOn;
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return path.section == SGHeaderSecOn;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path {
    return NO;
}

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    return to.section == SGHeaderSecOn ? to : from;
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    NSString *key = _on[(NSUInteger)from.row];
    [_on removeObjectAtIndex:(NSUInteger)from.row];
    [_on insertObject:key atIndex:(NSUInteger)to.row];
    SGArtistHeaderSetOrder(_on);
    [table reloadSections:[NSIndexSet indexSetWithIndex:SGHeaderSecOn] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == SGHeaderSecOn) {
        NSString *key = _on[(NSUInteger)path.row];
        [_on removeObjectAtIndex:(NSUInteger)path.row];
        [_off addObject:key];
        SGArtistHeaderSetOrder(_on);
        [table reloadData];
    } else if (path.section == SGHeaderSecOff) {
        NSString *key = _off[(NSUInteger)path.row];
        [_off removeObjectAtIndex:(NSUInteger)path.row];
        [_on addObject:key];
        SGArtistHeaderSetOrder(_on);
        [table reloadData];
    } else if (path.section == SGHeaderSecCustom && SGCustomArtistHeaderCount() > 0) {
        UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"Clear Custom Headers?"
                                                                         message:@"Deletes all manually saved artist header overrides."
                                                                  preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [confirm addAction:[UIAlertAction actionWithTitle:@"Clear All" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            [NSFileManager.defaultManager removeItemAtPath:SGArtistHeadersDirectory() error:nil];
            [table reloadData];
        }]];
        [self presentViewController:confirm animated:YES completion:nil];
    }
}

@end

UIViewController *SGArtistHeaderSourcesPage(void) {
    return [SGArtistHeaderSourcesController new];
}

// Grouped Lyrics Sources UI with presets, 3 collapsible tier sections, enabled-count summaries,
// minimal provider rows (name, tiny sync-tier pill, switch), tap-in detail view, and drag-to-reorder
// handles exposed when Custom preset is active or a tier section is expanded.
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "LyricsSources.h"

typedef NS_ENUM(NSInteger, SGSourcesTableSection) {
    SGSourcesTablePreset = 0,
    SGSourcesTablePrimary,
    SGSourcesTableRegional,
    SGSourcesTableFallback,
    SGSourcesTableOptions,
    SGSourcesTableCount,
};

#pragma mark - Tap-in Provider Detail View

@interface SGSourceDetailPage : SGPage
- (instancetype)initWithProvider:(SGLyricsProvider *)provider
                         enabled:(BOOL)enabled
                        priority:(NSInteger)priority
                       onChanged:(void (^)(BOOL enabled))changed;
@end

@implementation SGSourceDetailPage {
    SGLyricsProvider *_provider;
    BOOL _enabled;
    NSInteger _priority;
    void (^_onChanged)(BOOL);
}

- (instancetype)initWithProvider:(SGLyricsProvider *)provider
                         enabled:(BOOL)enabled
                        priority:(NSInteger)priority
                       onChanged:(void (^)(BOOL enabled))changed {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    _provider = provider;
    _enabled = enabled;
    _priority = priority;
    _onChanged = [changed copy];
    self.title = provider.name;
    return self;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return [_provider.key isEqualToString:@"spicy"] ? 3 : 2;
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2;
    if (section == 1) return 3;
    return 1;
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    if (section == 0) return SGSectionHeader(table, @"Status");
    if (section == 1) return SGSectionHeader(table, @"Technical Details");
    return SGSectionHeader(table, @"API Key");
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    return SGSectionHeaderHeight;
}

- (void)toggleChanged:(UISwitch *)sw {
    _enabled = sw.on;
    if (_onChanged) _onChanged(_enabled);
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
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

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = SGDequeueCell(table, @"detail");
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (path.section == 0) {
        if (path.row == 0) {
            SGFillCell(cell, @"Enabled", nil, nil, nil);
            UISwitch *sw = [UISwitch new];
            sw.on = _enabled;
            [sw addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        } else {
            NSString *rank = _enabled && _priority >= 0 ? [NSString stringWithFormat:@"#%ld in waterfall", (long)(_priority + 1)] : @"Off";
            SGFillCell(cell, @"Priority", rank, nil, nil);
        }
        return cell;
    }

    if (path.section == 1) {
        if (path.row == 0) {
            SGFillCell(cell, @"Tier", SGLyricsTierTitle(_provider.tier), nil, nil);
        } else if (path.row == 1) {
            SGFillCell(cell, @"Sync Format", _provider.tierBadge ?: @"TXT", nil, nil);
        } else {
            SGFillCell(cell, @"About", _provider.detail, nil, nil);
        }
        return cell;
    }

    NSString *key = SGSpicyDeveloperAPIKey();
    SGFillCell(cell, @"Spicy Developer API Key", key.length ? @"Configured" : @"Not set (using public Apple Music endpoint)", nil, @"key.fill");
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 2) [self promptSpicyAPIKey];
}

@end

#pragma mark - Minimal Provider Row Cell

@interface SGSourceProviderCell : UITableViewCell
@property (nonatomic, readonly) UILabel *nameLabel;
@property (nonatomic, readonly) UILabel *badgeLabel;
@property (nonatomic, readonly) UISwitch *toggleSwitch;
@property (nonatomic, copy) void (^onToggle)(BOOL on);
@end

@implementation SGSourceProviderCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) return nil;
    self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    self.selectedBackgroundView = ({
        UIView *bg = [UIView new];
        bg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
        bg;
    });

    _nameLabel = [UILabel new];
    _nameLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightRegular];
    _nameLabel.textColor = UIColor.whiteColor;
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _badgeLabel = [UILabel new];
    _badgeLabel.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightBold];
    _badgeLabel.textAlignment = NSTextAlignmentCenter;
    _badgeLabel.layer.cornerRadius = 5;
    _badgeLabel.layer.cornerCurve = kCACornerCurveContinuous;
    _badgeLabel.clipsToBounds = YES;
    _badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _toggleSwitch = [UISwitch new];
    _toggleSwitch.transform = CGAffineTransformMakeScale(0.86, 0.86);
    [_toggleSwitch addTarget:self action:@selector(switchFlipped:) forControlEvents:UIControlEventValueChanged];
    _toggleSwitch.translatesAutoresizingMaskIntoConstraints = NO;

    [self.contentView addSubview:_nameLabel];
    [self.contentView addSubview:_badgeLabel];
    [self.contentView addSubview:_toggleSwitch];

    [NSLayoutConstraint activateConstraints:@[
        [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
        [_nameLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

        [_badgeLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor constant:8],
        [_badgeLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_badgeLabel.heightAnchor constraintEqualToConstant:18],
        [_badgeLabel.widthAnchor constraintGreaterThanOrEqualToConstant:34],

        [_toggleSwitch.leadingAnchor constraintGreaterThanOrEqualToAnchor:_badgeLabel.trailingAnchor constant:8],
        [_toggleSwitch.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-10],
        [_toggleSwitch.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
    ]];
    return self;
}

- (void)switchFlipped:(UISwitch *)sender {
    if (_onToggle) _onToggle(sender.on);
}

- (void)configureWithProvider:(SGLyricsProvider *)provider enabled:(BOOL)enabled {
    _nameLabel.text = provider.name;
    _nameLabel.textColor = enabled ? UIColor.whiteColor : [UIColor colorWithWhite:1.0 alpha:0.50];

    NSString *badge = provider.tierBadge ?: @"TXT";
    _badgeLabel.text = [NSString stringWithFormat:@" %@ ", badge];
    if ([badge isEqualToString:@"SYL"] || [badge isEqualToString:@"TTML"]) {
        _badgeLabel.backgroundColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.45 alpha:enabled ? 0.22 : 0.10];
        _badgeLabel.textColor = [UIColor colorWithRed:0.35 green:0.90 blue:0.58 alpha:enabled ? 1.0 : 0.55];
    } else if ([badge isEqualToString:@"WRD"]) {
        _badgeLabel.backgroundColor = [UIColor colorWithRed:0.25 green:0.60 blue:0.98 alpha:enabled ? 0.22 : 0.10];
        _badgeLabel.textColor = [UIColor colorWithRed:0.45 green:0.74 blue:1.00 alpha:enabled ? 1.0 : 0.55];
    } else {
        _badgeLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.14 : 0.08];
        _badgeLabel.textColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.78 : 0.42];
    }
    _toggleSwitch.on = enabled;
}

@end

#pragma mark - Grouped Sources Page

@interface SGSourcesPage : SGPage
@end

@implementation SGSourcesPage {
    NSMutableArray<NSString *> *_on;
    BOOL _expanded[3];
    SGLyricsPreset _preset;
    UIView *_footer;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"Lyrics sources";
    _expanded[0] = YES;  // Primary expanded by default; Regional/Fallback start compact
    _expanded[1] = NO;
    _expanded[2] = NO;
    return self;
}

- (void)read {
    _on = [SGLyricsOrder() mutableCopy];
    _preset = SGLyricsCurrentPreset();
}

- (void)save {
    SGLyricsSetOrder(_on);
    SGLyricsSetPreset(_preset);
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self read];
    SGLocalLyricsDirectories();
    [self.tableView registerClass:SGSourceProviderCell.class forCellReuseIdentifier:@"provCell"];
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;
    _footer = SGNote(@"Sources are queried in priority order until syllable or word timing is found. "
                      "Turn all off to use native Spotify lyrics. Drag handles appear in Custom mode "
                      "or when a tier section is expanded. Sources receive only track metadata, never your account.");
    self.tableView.tableFooterView = _footer;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self read];
    [self.tableView reloadData];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    SGFitNote(self.tableView, _footer, 16, 24);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

- (SGLyricsTier)tierForSection:(NSInteger)section {
    if (section == SGSourcesTablePrimary) return SGLyricsTierPrimary;
    if (section == SGSourcesTableRegional) return SGLyricsTierRegional;
    return SGLyricsTierFallback;
}

// Ordered list of providers within `tier`: enabled ones first (in waterfall order), then off ones.
- (NSArray<SGLyricsProvider *> *)orderedProvidersInTier:(SGLyricsTier)tier {
    NSArray<SGLyricsProvider *> *allInTier = SGLyricsProvidersInTier(tier);
    NSMutableArray<SGLyricsProvider *> *enabled = [NSMutableArray array];
    NSMutableArray<SGLyricsProvider *> *disabled = [NSMutableArray array];
    for (NSString *key in _on) {
        for (SGLyricsProvider *p in allInTier) {
            if ([p.key isEqualToString:key]) {
                [enabled addObject:p];
                break;
            }
        }
    }
    for (SGLyricsProvider *p in allInTier) {
        if (![_on containsObject:p.key]) [disabled addObject:p];
    }
    [enabled addObjectsFromArray:disabled];
    return enabled;
}

- (NSUInteger)enabledCountInTier:(SGLyricsTier)tier {
    NSUInteger count = 0;
    for (SGLyricsProvider *p in SGLyricsProvidersInTier(tier)) {
        if ([_on containsObject:p.key]) count++;
    }
    return count;
}

- (void)presetSegmentChanged:(UISegmentedControl *)seg {
    SGLyricsPreset chosen = (SGLyricsPreset)seg.selectedSegmentIndex;
    _preset = chosen;
    if (chosen != SGLyricsPresetCustom) {
        _on = [SGLyricsOrderForPreset(chosen) mutableCopy];
    } else {
        // Expand tiers when entering Custom so full drag handles are immediately accessible.
        _expanded[0] = YES;
        _expanded[1] = YES;
        _expanded[2] = YES;
    }
    [self save];
    [self.tableView reloadData];
}

- (void)toggleSection:(UIButton *)sender {
    NSInteger tierIdx = sender.tag;
    if (tierIdx < 0 || tierIdx > 2) return;
    _expanded[tierIdx] = !_expanded[tierIdx];
    NSInteger tableSec = SGSourcesTablePrimary + tierIdx;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)tableSec]
                  withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (void)setProvider:(NSString *)key enabled:(BOOL)enabled {
    if (enabled) {
        if (![_on containsObject:key]) [_on addObject:key];
    } else {
        [_on removeObject:key];
    }
    _preset = SGLyricsPresetCustom;
    [self save];
    [self.tableView reloadData];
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

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return SGSourcesTableCount;
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == SGSourcesTablePreset) return 1;
    if (section == SGSourcesTableOptions) return 2;
    SGLyricsTier tier = [self tierForSection:section];
    if (!_expanded[tier]) return 0;
    return (NSInteger)SGLyricsProvidersInTier(tier).count;
}

- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == SGSourcesTablePreset) return 76;
    if (path.section == SGSourcesTableOptions) return UITableViewAutomaticDimension;
    return 48;
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    if (section == SGSourcesTablePreset) {
        return SGSectionHeader(table, @"Preset");
    }
    if (section == SGSourcesTableOptions) {
        return SGSectionHeader(table, @"Advanced");
    }
    SGLyricsTier tier = [self tierForSection:section];
    NSUInteger onCount = [self enabledCountInTier:tier];
    NSUInteger total = SGLyricsProvidersInTier(tier).count;
    BOOL isOpen = _expanded[tier];

    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, 36)];
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.tag = (NSInteger)tier;
    btn.frame = container.bounds;
    btn.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [btn addTarget:self action:@selector(toggleSection:) forControlEvents:UIControlEventTouchUpInside];

    UILabel *titleLbl = [UILabel new];
    titleLbl.text = SGLyricsTierTitle(tier).uppercaseString;
    titleLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    titleLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    titleLbl.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *countLbl = [UILabel new];
    countLbl.text = [NSString stringWithFormat:@"%lu / %lu on", (unsigned long)onCount, (unsigned long)total];
    countLbl.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    countLbl.textColor = onCount > 0
        ? [UIColor colorWithRed:0.35 green:0.90 blue:0.58 alpha:0.92]
        : [UIColor colorWithWhite:1.0 alpha:0.42];
    countLbl.translatesAutoresizingMaskIntoConstraints = NO;

    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightSemibold];
    UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:(isOpen ? @"chevron.down" : @"chevron.right") withConfiguration:symCfg]];
    chev.tintColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    chev.translatesAutoresizingMaskIntoConstraints = NO;

    [btn addSubview:titleLbl];
    [btn addSubview:countLbl];
    [btn addSubview:chev];
    [container addSubview:btn];

    [NSLayoutConstraint activateConstraints:@[
        [titleLbl.leadingAnchor constraintEqualToAnchor:btn.leadingAnchor constant:20],
        [titleLbl.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor constant:2],
        [chev.trailingAnchor constraintEqualToAnchor:btn.trailingAnchor constant:-20],
        [chev.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor constant:2],
        [countLbl.trailingAnchor constraintEqualToAnchor:chev.leadingAnchor constant:-6],
        [countLbl.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor constant:2],
    ]];
    return container;
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    if (section == SGSourcesTablePrimary || section == SGSourcesTableRegional || section == SGSourcesTableFallback) {
        return 36;
    }
    return SGSectionHeaderHeight;
}

- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section {
    return CGFLOAT_MIN;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == SGSourcesTablePreset) {
        UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"presetCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"presetCell"];
            cell.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"Balanced", @"Strict", @"Asian", @"Custom"]];
            seg.tag = 901;
            [seg addTarget:self action:@selector(presetSegmentChanged:) forControlEvents:UIControlEventValueChanged];
            seg.translatesAutoresizingMaskIntoConstraints = NO;
            UILabel *sub = [UILabel new];
            sub.tag = 902;
            sub.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
            sub.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
            sub.textAlignment = NSTextAlignmentCenter;
            sub.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:seg];
            [cell.contentView addSubview:sub];
            [NSLayoutConstraint activateConstraints:@[
                [seg.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
                [seg.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:14],
                [seg.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-14],
                [sub.topAnchor constraintEqualToAnchor:seg.bottomAnchor constant:8],
                [sub.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:14],
                [sub.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-14],
            ]];
        }
        UISegmentedControl *seg = [cell.contentView viewWithTag:901];
        UILabel *sub = [cell.contentView viewWithTag:902];
        seg.selectedSegmentIndex = (NSInteger)_preset;
        NSString *desc = (_on.count == 0)
            ? @"None active — using native Spotify lyrics"
            : [NSString stringWithFormat:@"%@ · %lu enabled", SGLyricsPresetName(_preset), (unsigned long)_on.count];
        sub.text = desc;
        return cell;
    }

    if (path.section == SGSourcesTableOptions) {
        UITableViewCell *cell = SGDequeueCell(table, @"opt");
        if (path.row == 0) {
            NSString *key = SGSpicyDeveloperAPIKey();
            NSString *detail = key.length ? @"Configured (developers.spicylyrics.org)" : @"Optional — unlocks community lyrics; uses Apple Music when unset";
            SGFillCell(cell, @"Spicy Developer API Key", detail, nil, @"key.fill");
        } else {
            SGFillCell(cell, @"Reset to Native Spotify", @"Disables all custom sources (stock Spotify lyrics)", nil, @"arrow.counterclockwise");
        }
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    SGLyricsTier tier = [self tierForSection:path.section];
    NSArray<SGLyricsProvider *> *providers = [self orderedProvidersInTier:tier];
    SGLyricsProvider *provider = providers[(NSUInteger)path.row];
    BOOL isOn = [_on containsObject:provider.key];

    SGSourceProviderCell *cell = [table dequeueReusableCellWithIdentifier:@"provCell" forIndexPath:path];
    [cell configureWithProvider:provider enabled:isOn];
    __weak SGSourcesPage *weakSelf = self;
    NSString *pKey = provider.key;
    cell.onToggle = ^(BOOL on) {
        [weakSelf setProvider:pKey enabled:on];
    };
    return cell;
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    if (path.section != SGSourcesTablePrimary && path.section != SGSourcesTableRegional && path.section != SGSourcesTableFallback) {
        return NO;
    }
    SGLyricsTier tier = [self tierForSection:path.section];
    BOOL showHandles = (_preset == SGLyricsPresetCustom) || _expanded[tier];
    if (!showHandles) return NO;
    NSArray<SGLyricsProvider *> *providers = [self orderedProvidersInTier:tier];
    SGLyricsProvider *provider = providers[(NSUInteger)path.row];
    return [_on containsObject:provider.key];
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return (path.section == SGSourcesTablePrimary || path.section == SGSourcesTableRegional || path.section == SGSourcesTableFallback);
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path {
    return NO;
}

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    if (to.section != from.section) return from;
    SGLyricsTier tier = [self tierForSection:from.section];
    NSUInteger enabledInTier = [self enabledCountInTier:tier];
    if ((NSUInteger)to.row >= enabledInTier) return from;
    return to;
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    if (from.section != to.section || from.row == to.row) return;
    SGLyricsTier tier = [self tierForSection:from.section];
    NSArray<SGLyricsProvider *> *providers = [self orderedProvidersInTier:tier];
    NSString *movingKey = providers[(NSUInteger)from.row].key;
    NSString *targetKey = providers[(NSUInteger)to.row].key;
    NSUInteger fromGlobal = [_on indexOfObject:movingKey];
    NSUInteger toGlobal = [_on indexOfObject:targetKey];
    if (fromGlobal == NSNotFound || toGlobal == NSNotFound) return;
    [_on removeObjectAtIndex:fromGlobal];
    [_on insertObject:movingKey atIndex:toGlobal];
    _preset = SGLyricsPresetCustom;
    [self save];
    [table reloadData];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == SGSourcesTablePreset) return;
    if (path.section == SGSourcesTableOptions) {
        if (path.row == 0) {
            [self promptSpicyAPIKey];
        } else {
            [_on removeAllObjects];
            _preset = SGLyricsPresetCustom;
            [self save];
            [table reloadData];
        }
        return;
    }

    SGLyricsTier tier = [self tierForSection:path.section];
    NSArray<SGLyricsProvider *> *providers = [self orderedProvidersInTier:tier];
    SGLyricsProvider *provider = providers[(NSUInteger)path.row];
    BOOL isOn = [_on containsObject:provider.key];
    NSUInteger idx = [_on indexOfObject:provider.key];
    NSInteger rank = (idx == NSNotFound) ? -1 : (NSInteger)idx;
    __weak SGSourcesPage *weakSelf = self;
    NSString *pKey = provider.key;
    SGSourceDetailPage *detail = [[SGSourceDetailPage alloc] initWithProvider:provider enabled:isOn priority:rank onChanged:^(BOOL enabled) {
        [weakSelf setProvider:pKey enabled:enabled];
    }];
    [self.navigationController pushViewController:detail animated:YES];
}

@end

UIViewController *SGLyricsSourcesPage(void) {
    return [SGSourcesPage new];
}

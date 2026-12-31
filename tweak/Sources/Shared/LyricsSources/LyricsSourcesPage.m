// Lyrics Sources UI:
//   - Presets (Balanced, Strict, Asian): strictly read-only summary of the active priority order
//     (no toggles or drag handles), with a subtle hint to switch to Custom to edit.
//   - Custom mode: one flat drag-to-reorder priority list for all enabled providers (any source can
//     be dragged straight to #1), with compact sync-type badges (TTML, SYL, WRD, LRC). Toggled-off
//     providers automatically move into a collapsed "Disabled" drawer at the bottom.
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "LyricsSources.h"

#pragma mark - Tap-in Provider Detail View

@interface SGSourceDetailPage : SGPage
- (instancetype)initWithProvider:(SGLyricsProvider *)provider
                         enabled:(BOOL)enabled
                        priority:(NSInteger)priority
                        readOnly:(BOOL)readOnly
                       onChanged:(void (^)(BOOL enabled))changed;
@end

@implementation SGSourceDetailPage {
    SGLyricsProvider *_provider;
    BOOL _enabled;
    BOOL _readOnly;
    NSInteger _priority;
    void (^_onChanged)(BOOL);
}

- (instancetype)initWithProvider:(SGLyricsProvider *)provider
                         enabled:(BOOL)enabled
                        priority:(NSInteger)priority
                        readOnly:(BOOL)readOnly
                       onChanged:(void (^)(BOOL enabled))changed {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    _provider = provider;
    _enabled = enabled;
    _readOnly = readOnly;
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
    if (_readOnly) return;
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
            if (_readOnly) {
                SGFillCell(cell, @"Status", _enabled ? @"Enabled (preset)" : @"Off (preset)", nil, nil);
            } else {
                SGFillCell(cell, @"Enabled", nil, nil, nil);
                UISwitch *sw = [UISwitch new];
                sw.on = _enabled;
                [sw addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
            }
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

#pragma mark - Compact Provider Row Cell (supports Read-Only Preset & Editable Custom modes)

static void styleSyncBadge(UILabel *badgeLabel, NSString *badge, BOOL enabled) {
    NSString *text = badge.length ? badge : @"TXT";
    badgeLabel.text = [NSString stringWithFormat:@" %@ ", text];
    if ([text isEqualToString:@"SYL"] || [text isEqualToString:@"TTML"]) {
        badgeLabel.backgroundColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.45 alpha:enabled ? 0.22 : 0.10];
        badgeLabel.textColor = [UIColor colorWithRed:0.35 green:0.90 blue:0.58 alpha:enabled ? 1.0 : 0.55];
    } else if ([text isEqualToString:@"WRD"]) {
        badgeLabel.backgroundColor = [UIColor colorWithRed:0.25 green:0.60 blue:0.98 alpha:enabled ? 0.22 : 0.10];
        badgeLabel.textColor = [UIColor colorWithRed:0.45 green:0.74 blue:1.00 alpha:enabled ? 1.0 : 0.55];
    } else {
        badgeLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.14 : 0.08];
        badgeLabel.textColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.78 : 0.42];
    }
}

@interface SGSourceProviderCell : UITableViewCell
@property (nonatomic, readonly) UILabel *rankLabel;
@property (nonatomic, readonly) UILabel *nameLabel;
@property (nonatomic, readonly) UILabel *badgeLabel;
@property (nonatomic, readonly) UISwitch *toggleSwitch;
@property (nonatomic, copy) void (^onToggle)(BOOL on);
@end

@implementation SGSourceProviderCell {
    NSLayoutConstraint *_rankWidth;
    NSLayoutConstraint *_nameLeadingToRank;
    NSLayoutConstraint *_nameLeadingDirect;
    NSLayoutConstraint *_badgeTrailingEdge;
    NSLayoutConstraint *_badgeTrailingToSwitch;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) return nil;
    self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    self.selectedBackgroundView = ({
        UIView *bg = [UIView new];
        bg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
        bg;
    });

    _rankLabel = [UILabel new];
    _rankLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    _rankLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    _rankLabel.textAlignment = NSTextAlignmentLeft;
    _rankLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _nameLabel = [UILabel new];
    _nameLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightRegular];
    _nameLabel.textColor = UIColor.whiteColor;
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _badgeLabel = [UILabel new];
    _badgeLabel.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightBold];
    _badgeLabel.textAlignment = NSTextAlignmentCenter;
    _badgeLabel.layer.cornerRadius = 5;
    _badgeLabel.layer.cornerCurve = kCACornerCurveContinuous;
    _badgeLabel.clipsToBounds = YES;
    [_badgeLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_badgeLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    _badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _toggleSwitch = [UISwitch new];
    _toggleSwitch.transform = CGAffineTransformMakeScale(0.84, 0.84);
    [_toggleSwitch addTarget:self action:@selector(switchFlipped:) forControlEvents:UIControlEventValueChanged];
    _toggleSwitch.translatesAutoresizingMaskIntoConstraints = NO;

    [self.contentView addSubview:_rankLabel];
    [self.contentView addSubview:_nameLabel];
    [self.contentView addSubview:_badgeLabel];
    [self.contentView addSubview:_toggleSwitch];

    _rankWidth = [_rankLabel.widthAnchor constraintEqualToConstant:22];
    _nameLeadingToRank = [_nameLabel.leadingAnchor constraintEqualToAnchor:_rankLabel.trailingAnchor constant:4];
    _nameLeadingDirect = [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16];
    _badgeTrailingEdge = [_badgeLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-16];
    _badgeTrailingToSwitch = [_badgeLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_toggleSwitch.leadingAnchor constant:-10];

    [NSLayoutConstraint activateConstraints:@[
        [_rankLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
        [_rankLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        _rankWidth,

        _nameLeadingToRank,
        [_nameLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],

        [_badgeLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor constant:8],
        [_badgeLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_badgeLabel.heightAnchor constraintEqualToConstant:18],
        [_badgeLabel.widthAnchor constraintGreaterThanOrEqualToConstant:36],

        [_toggleSwitch.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-10],
        [_toggleSwitch.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        _badgeTrailingToSwitch,
    ]];
    return self;
}

- (void)switchFlipped:(UISwitch *)sender {
    if (_onToggle) _onToggle(sender.on);
}

- (void)configureWithProvider:(SGLyricsProvider *)provider
                         rank:(NSInteger)rank
                      enabled:(BOOL)enabled
                   showToggle:(BOOL)showToggle {
    BOOL showRank = rank >= 0;
    _rankLabel.hidden = !showRank;
    _rankLabel.text = showRank ? [NSString stringWithFormat:@"%ld", (long)(rank + 1)] : @"";
    _nameLeadingToRank.active = showRank;
    _nameLeadingDirect.active = !showRank;

    _nameLabel.text = provider.name;
    _nameLabel.textColor = enabled ? UIColor.whiteColor : [UIColor colorWithWhite:1.0 alpha:0.50];
    styleSyncBadge(_badgeLabel, provider.tierBadge, enabled);

    _toggleSwitch.hidden = !showToggle;
    _toggleSwitch.userInteractionEnabled = showToggle;
    _toggleSwitch.on = enabled;
    _badgeTrailingToSwitch.active = showToggle;
    _badgeTrailingEdge.active = !showToggle;
}

@end

#pragma mark - Live Estimated Lookup Speed Summary Card

@interface SGLookupSpeedCardView : UIView
- (void)updateForOrderedKeys:(NSArray<NSString *> *)orderedKeys animated:(BOOL)animated;
@end

@implementation SGLookupSpeedCardView {
    UIView *_card;
    UILabel *_titleLabel;
    UIView *_pillView;
    UILabel *_pillLabel;
    UILabel *_subtitleLabel;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;

    _card = [UIView new];
    _card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    _card.layer.cornerRadius = 14.0;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.layer.borderWidth = 0.5;
    _card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
    _card.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_card];

    _titleLabel = [UILabel new];
    _titleLabel.text = @"Estimated Lookup Speed";
    _titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [_card addSubview:_titleLabel];

    _pillView = [UIView new];
    _pillView.layer.cornerRadius = 11.0;
    _pillView.layer.cornerCurve = kCACornerCurveContinuous;
    _pillView.translatesAutoresizingMaskIntoConstraints = NO;
    [_card addSubview:_pillView];

    _pillLabel = [UILabel new];
    _pillLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    _pillLabel.textAlignment = NSTextAlignmentCenter;
    _pillLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_pillLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_pillLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_pillView addSubview:_pillLabel];

    _subtitleLabel = [UILabel new];
    _subtitleLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightMedium];
    _subtitleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.58];
    _subtitleLabel.numberOfLines = 1;
    _subtitleLabel.adjustsFontSizeToFitWidth = YES;
    _subtitleLabel.minimumScaleFactor = 0.85;
    _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_card addSubview:_subtitleLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_card.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
        [_card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-4.0],
        [_card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16.0],
        [_card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16.0],

        [_titleLabel.topAnchor constraintEqualToAnchor:_card.topAnchor constant:13.0],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:_card.leadingAnchor constant:15.0],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_pillView.leadingAnchor constant:-10.0],

        [_pillView.centerYAnchor constraintEqualToAnchor:_titleLabel.centerYAnchor],
        [_pillView.trailingAnchor constraintEqualToAnchor:_card.trailingAnchor constant:-14.0],
        [_pillView.heightAnchor constraintEqualToConstant:22.0],

        [_pillLabel.leadingAnchor constraintEqualToAnchor:_pillView.leadingAnchor constant:9.0],
        [_pillLabel.trailingAnchor constraintEqualToAnchor:_pillView.trailingAnchor constant:-9.0],
        [_pillLabel.centerYAnchor constraintEqualToAnchor:_pillView.centerYAnchor],

        [_subtitleLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:6.0],
        [_subtitleLabel.leadingAnchor constraintEqualToAnchor:_card.leadingAnchor constant:15.0],
        [_subtitleLabel.trailingAnchor constraintEqualToAnchor:_card.trailingAnchor constant:-15.0],
        [_subtitleLabel.bottomAnchor constraintEqualToAnchor:_card.bottomAnchor constant:-13.0],
    ]];
    return self;
}

- (void)updateForOrderedKeys:(NSArray<NSString *> *)orderedKeys animated:(BOOL)animated {
    SGLyricsLookupSpeedEstimate est = SGLyricsEstimateLookupSpeed(orderedKeys);
    NSString *tierText = SGLyricsLookupSpeedTierLabel(est.tier);
    UIColor *tierColor = SGLyricsLookupSpeedTierColor(est.tier);
    NSString *subtitle;
    if (est.activeCount == 0) {
        subtitle = [NSString stringWithFormat:@"Native Spotify · ~%.1fs typical · ~%.1fs max fallback",
                    est.typicalSeconds, est.maxFallbackSeconds];
    } else {
        subtitle = [NSString stringWithFormat:@"%lu active %@ · ~%.1fs typical · ~%.1fs max fallback",
                    (unsigned long)est.activeCount,
                    est.activeCount == 1 ? @"source" : @"sources",
                    est.typicalSeconds,
                    est.maxFallbackSeconds];
    }

    void (^apply)(void) = ^{
        self->_pillLabel.text = tierText;
        self->_pillLabel.textColor = tierColor;
        self->_pillView.backgroundColor = [tierColor colorWithAlphaComponent:0.18];
        self->_subtitleLabel.text = subtitle;
    };

    if (animated) {
        [UIView transitionWithView:_card
                          duration:0.20
                           options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                        animations:apply
                        completion:nil];
    } else {
        apply();
    }
}

@end

#pragma mark - Sources Page (Read-Only Presets vs Flat Custom Waterfall + Collapsed Disabled Drawer)

@interface SGSourcesPage : SGPage
@end

@implementation SGSourcesPage {
    NSMutableArray<NSString *> *_on;
    NSMutableArray<NSString *> *_off;
    SGLyricsPreset _preset;
    BOOL _disabledExpanded;
    SGLookupSpeedCardView *_speedCard;
    UIView *_footer;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"Lyrics sources";
    _disabledExpanded = NO;
    return self;
}

- (BOOL)isCustomMode {
    return _preset == SGLyricsPresetCustom;
}

- (void)rebuildOffList {
    _off = [NSMutableArray array];
    for (SGLyricsProvider *p in SGLyricsAllProviders()) {
        if (![_on containsObject:p.key]) [_off addObject:p.key];
    }
}

- (void)read {
    _preset = SGLyricsCurrentPreset();
    if (_preset != SGLyricsPresetCustom) {
        _on = [SGLyricsOrderForPreset(_preset) mutableCopy];
    } else {
        _on = [SGLyricsOrder() mutableCopy];
    }
    [self rebuildOffList];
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
    self.tableView.editing = [self isCustomMode];
    self.tableView.allowsSelectionDuringEditing = YES;
    _speedCard = [[SGLookupSpeedCardView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width ?: 390.0, 84.0)];
    [_speedCard updateForOrderedKeys:_on animated:NO];
    self.tableView.tableHeaderView = _speedCard;
    _footer = SGNote(@"Prism checks your enabled sources in priority order from top to bottom. "
                      "Turn all off in Custom mode to use native Spotify lyrics.");
    self.tableView.tableFooterView = _footer;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self read];
    self.tableView.editing = [self isCustomMode];
    [_speedCard updateForOrderedKeys:_on animated:NO];
    [self.tableView reloadData];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (_speedCard) {
        CGFloat w = self.tableView.bounds.size.width;
        if (w > 0 && fabs(_speedCard.frame.size.width - w) > 0.5) {
            CGRect f = _speedCard.frame;
            f.size.width = w;
            f.size.height = 84.0;
            _speedCard.frame = f;
            self.tableView.tableHeaderView = _speedCard;
        }
    }
    SGFitNote(self.tableView, _footer, 16, 24);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

// Dynamic section indices:
//   Preset mode: 0 = Preset, 1 = Read-only Priority Order, 2 = Advanced
//   Custom mode: 0 = Preset, 1 = Active Waterfall (drag-to-reorder), 2 = Disabled drawer (if any), last = Advanced
- (NSInteger)disabledSectionIndex {
    return ([self isCustomMode] && _off.count > 0) ? 2 : -1;
}

- (NSInteger)advancedSectionIndex {
    return ([self isCustomMode] && _off.count > 0) ? 3 : 2;
}

- (void)presetSegmentChanged:(UISegmentedControl *)seg {
    SGLyricsPreset chosen = (SGLyricsPreset)seg.selectedSegmentIndex;
    _preset = chosen;
    if (chosen != SGLyricsPresetCustom) {
        _on = [SGLyricsOrderForPreset(chosen) mutableCopy];
        _disabledExpanded = NO;
    } else {
        // Keep current order as the editable starting point when switching to Custom.
        _disabledExpanded = NO;
    }
    [self rebuildOffList];
    [self save];
    [_speedCard updateForOrderedKeys:_on animated:YES];
    self.tableView.editing = [self isCustomMode];
    [self.tableView reloadData];
}

- (void)toggleDisabledDrawer:(UIButton *)sender {
    NSInteger sec = [self disabledSectionIndex];
    if (sec < 0) return;
    _disabledExpanded = !_disabledExpanded;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)sec]
                  withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (void)setProvider:(NSString *)key enabled:(BOOL)enabled {
    if (![self isCustomMode]) return;
    if (enabled) {
        [_off removeObject:key];
        if (![_on containsObject:key]) [_on addObject:key];
    } else {
        [_on removeObject:key];
        [self rebuildOffList];
    }
    [self save];
    [_speedCard updateForOrderedKeys:_on animated:YES];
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
    return [self advancedSectionIndex] + 1;
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return (NSInteger)_on.count;
    if (section == [self disabledSectionIndex]) {
        return _disabledExpanded ? (NSInteger)_off.count : 0;
    }
    return 2; // Advanced
}

- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == 0) return 78;
    if (path.section == [self advancedSectionIndex]) return UITableViewAutomaticDimension;
    return 46;
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    if (section == 0) {
        return SGSectionHeader(table, @"Preset");
    }
    if (section == 1) {
        if ([self isCustomMode]) {
            return SGSectionHeader(table, _on.count ? @"Priority waterfall" : @"No active sources (Native Spotify)");
        }
        return SGSectionHeader(table, @"Active priority order (read-only)");
    }
    if (section == [self disabledSectionIndex]) {
        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, 36)];
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.frame = container.bounds;
        btn.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [btn addTarget:self action:@selector(toggleDisabledDrawer:) forControlEvents:UIControlEventTouchUpInside];

        UILabel *titleLbl = [UILabel new];
        titleLbl.text = @"DISABLED";
        titleLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        titleLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
        titleLbl.translatesAutoresizingMaskIntoConstraints = NO;

        UILabel *countLbl = [UILabel new];
        countLbl.text = [NSString stringWithFormat:@"%lu off", (unsigned long)_off.count];
        countLbl.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        countLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
        countLbl.translatesAutoresizingMaskIntoConstraints = NO;

        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightSemibold];
        UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:(_disabledExpanded ? @"chevron.down" : @"chevron.right") withConfiguration:symCfg]];
        chev.tintColor = [UIColor colorWithWhite:1.0 alpha:0.42];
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
    return SGSectionHeader(table, @"Advanced");
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    if (section == [self disabledSectionIndex]) return 36;
    return SGSectionHeaderHeight;
}

- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section {
    return CGFLOAT_MIN;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == 0) {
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
        if ([self isCustomMode]) {
            sub.text = _on.count == 0
                ? @"None active — using native Spotify lyrics"
                : [NSString stringWithFormat:@"Custom · Drag to reorder (%lu active)", (unsigned long)_on.count];
        } else {
            sub.text = [NSString stringWithFormat:@"%@ · %lu sources — switch to Custom to edit",
                        SGLyricsPresetName(_preset), (unsigned long)_on.count];
        }
        return cell;
    }

    if (path.section == [self advancedSectionIndex]) {
        UITableViewCell *cell = SGDequeueCell(table, @"opt");
        if (path.row == 0) {
            NSString *key = SGSpicyDeveloperAPIKey();
            NSString *detail = key.length ? @"Configured (developers.spicylyrics.org)" : @"Optional — unlocks community lyrics; uses Apple Music when unset";
            SGFillCell(cell, @"Spicy Developer API Key", detail, nil, @"key.fill");
        } else {
            SGFillCell(cell, @"Reset to Native Spotify", @"Switches to Custom and disables all sources", nil, @"arrow.counterclockwise");
        }
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    BOOL isDisabledSec = (path.section == [self disabledSectionIndex]);
    NSString *key = isDisabledSec ? _off[(NSUInteger)path.row] : _on[(NSUInteger)path.row];
    SGLyricsProvider *provider = SGLyricsProviderFor(key);
    BOOL isOn = !isDisabledSec;
    BOOL showToggle = [self isCustomMode];
    NSInteger rank = isDisabledSec ? -1 : path.row;

    SGSourceProviderCell *cell = [table dequeueReusableCellWithIdentifier:@"provCell" forIndexPath:path];
    [cell configureWithProvider:provider rank:rank enabled:isOn showToggle:showToggle];
    __weak SGSourcesPage *weakSelf = self;
    cell.onToggle = ^(BOOL on) {
        [weakSelf setProvider:key enabled:on];
    };
    return cell;
}

#pragma mark - Flat Drag-to-Reorder (Custom mode active waterfall only)

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return [self isCustomMode] && path.section == 1;
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return [self isCustomMode] && path.section == 1;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path {
    return NO;
}

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    return ([self isCustomMode] && to.section == 1) ? to : from;
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    if (![self isCustomMode] || from.section != 1 || to.section != 1 || from.row == to.row) return;
    NSString *key = _on[(NSUInteger)from.row];
    [_on removeObjectAtIndex:(NSUInteger)from.row];
    [_on insertObject:key atIndex:(NSUInteger)to.row];
    [self save];
    [_speedCard updateForOrderedKeys:_on animated:YES];
    [table reloadData];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) return;
    if (path.section == [self advancedSectionIndex]) {
        if (path.row == 0) {
            [self promptSpicyAPIKey];
        } else {
            [_on removeAllObjects];
            _preset = SGLyricsPresetCustom;
            _disabledExpanded = NO;
            [self rebuildOffList];
            [self save];
            [_speedCard updateForOrderedKeys:_on animated:YES];
            self.tableView.editing = YES;
            [table reloadData];
        }
        return;
    }

    BOOL isDisabledSec = (path.section == [self disabledSectionIndex]);
    NSString *key = isDisabledSec ? _off[(NSUInteger)path.row] : _on[(NSUInteger)path.row];
    SGLyricsProvider *provider = SGLyricsProviderFor(key);
    BOOL isOn = !isDisabledSec;
    NSInteger rank = isDisabledSec ? -1 : path.row;
    __weak SGSourcesPage *weakSelf = self;
    SGSourceDetailPage *detail = [[SGSourceDetailPage alloc] initWithProvider:provider
                                                                      enabled:isOn
                                                                     priority:rank
                                                                     readOnly:![self isCustomMode]
                                                                    onChanged:^(BOOL enabled) {
        [weakSelf setProvider:key enabled:enabled];
    }];
    [self.navigationController pushViewController:detail animated:YES];
}

@end

UIViewController *SGLyricsSourcesPage(void) {
    return [SGSourcesPage new];
}

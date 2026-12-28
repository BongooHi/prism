// Animated Artwork / Canvas settings page & drag-to-reorder Source Priority waterfall
// matching Prism's Lyrics sources Priority Waterfall UI (all changes apply live without restart).
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModPage.h"
#import "Shared/Haptics/Haptics.h"
#import "Canvas.h"
#import "SGCanvasCache.h"

#pragma mark - Sortable Source Priority Cell & Page

static NSString *canvasSourceTitle(NSString *key) {
    return [key isEqualToString:SGCanvasSourceKeyAppleMusic] ? @"Apple Music" : @"Spotify Canvas";
}

static NSString *canvasSourceBadge(NSString *key) {
    return [key isEqualToString:SGCanvasSourceKeyAppleMusic] ? @"HLS" : @"MP4";
}

@interface SGCanvasSourceCell : UITableViewCell
@property (nonatomic, readonly) UILabel *rankLabel;
@property (nonatomic, readonly) UILabel *nameLabel;
@property (nonatomic, readonly) UILabel *badgeLabel;
@property (nonatomic, readonly) UISwitch *toggleSwitch;
@property (nonatomic, copy) void (^onToggle)(BOOL on);
@end

@implementation SGCanvasSourceCell {
    NSLayoutConstraint *_rankWidth;
    NSLayoutConstraint *_nameLeadingToRank;
    NSLayoutConstraint *_nameLeadingDirect;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) return nil;
    self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    self.selectionStyle = UITableViewCellSelectionStyleNone;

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
        [_badgeLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_toggleSwitch.leadingAnchor constant:-10],
    ]];
    return self;
}

- (void)switchFlipped:(UISwitch *)sender {
    if (_onToggle) _onToggle(sender.on);
}

- (void)configureWithKey:(NSString *)key rank:(NSInteger)rank enabled:(BOOL)enabled {
    BOOL showRank = rank >= 0;
    _rankLabel.hidden = !showRank;
    _rankLabel.text = showRank ? [NSString stringWithFormat:@"%ld", (long)(rank + 1)] : @"";
    _nameLeadingToRank.active = showRank;
    _nameLeadingDirect.active = !showRank;

    _nameLabel.text = canvasSourceTitle(key);
    _nameLabel.textColor = enabled ? UIColor.whiteColor : [UIColor colorWithWhite:1.0 alpha:0.50];

    NSString *badge = canvasSourceBadge(key);
    _badgeLabel.text = [NSString stringWithFormat:@" %@ ", badge];
    if ([key isEqualToString:SGCanvasSourceKeyAppleMusic]) {
        _badgeLabel.backgroundColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.45 alpha:enabled ? 0.22 : 0.10];
        _badgeLabel.textColor = [UIColor colorWithRed:0.35 green:0.90 blue:0.58 alpha:enabled ? 1.0 : 0.55];
    } else {
        _badgeLabel.backgroundColor = [UIColor colorWithRed:0.25 green:0.60 blue:0.98 alpha:enabled ? 0.22 : 0.10];
        _badgeLabel.textColor = [UIColor colorWithRed:0.45 green:0.74 blue:1.00 alpha:enabled ? 1.0 : 0.55];
    }

    _toggleSwitch.on = enabled;
}

@end

@interface SGCanvasSourcesController : SGPage
@end

@implementation SGCanvasSourcesController {
    NSMutableArray<NSString *> *_enabled;
    NSMutableArray<NSString *> *_disabled;
    UIView *_footer;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"Source priority";
    return self;
}

- (void)reloadLists {
    _enabled = [SGCanvasEnabledSourceOrder() mutableCopy];
    _disabled = [NSMutableArray array];
    for (NSString *k in @[SGCanvasSourceKeyAppleMusic, SGCanvasSourceKeySpotify]) {
        if (![_enabled containsObject:k]) [_disabled addObject:k];
    }
}

- (void)commitOrder {
    SGCanvasSetSourceOrder(_enabled);
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self reloadLists];
    [self.tableView registerClass:SGCanvasSourceCell.class forCellReuseIdentifier:@"canvasSrcCell"];
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;
    _footer = SGNote(@"Drag rows to change fetch priority from top to bottom. Turning off a source automatically uses only the remaining source. Changes apply live.");
    self.tableView.tableFooterView = _footer;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadLists];
    self.tableView.editing = YES;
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

- (void)setSourceKey:(NSString *)key enabled:(BOOL)on {
    if (on) {
        [_disabled removeObject:key];
        if (![_enabled containsObject:key]) [_enabled addObject:key];
    } else {
        [_enabled removeObject:key];
        if (![_disabled containsObject:key]) [_disabled addObject:key];
    }
    [self commitOrder];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return _disabled.count > 0 ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return (NSInteger)_enabled.count;
    return (NSInteger)_disabled.count;
}

- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    return 48;
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    if (section == 0) {
        return SGSectionHeader(table, _enabled.count ? @"Priority waterfall" : @"No active sources");
    }
    return SGSectionHeader(table, @"Disabled");
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    return SGSectionHeaderHeight;
}

- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section {
    return CGFLOAT_MIN;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    BOOL isEnabledSec = (path.section == 0);
    NSString *key = isEnabledSec ? _enabled[(NSUInteger)path.row] : _disabled[(NSUInteger)path.row];
    NSInteger rank = isEnabledSec ? path.row : -1;

    SGCanvasSourceCell *cell = [table dequeueReusableCellWithIdentifier:@"canvasSrcCell" forIndexPath:path];
    [cell configureWithKey:key rank:rank enabled:isEnabledSec];
    __weak SGCanvasSourcesController *weakSelf = self;
    cell.onToggle = ^(BOOL on) {
        [weakSelf setSourceKey:key enabled:on];
    };
    return cell;
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return path.section == 0 && _enabled.count > 1;
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return path.section == 0 && _enabled.count > 1;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path {
    return NO;
}

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    return (to.section == 0) ? to : from;
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    if (from.section != 0 || to.section != 0 || from.row == to.row) return;
    NSString *key = _enabled[(NSUInteger)from.row];
    [_enabled removeObjectAtIndex:(NSUInteger)from.row];
    [_enabled insertObject:key atIndex:(NSUInteger)to.row];
    [self commitOrder];
    [table reloadData];
}

@end

UIViewController *SGCanvasSourcesPage(void) {
    return [SGCanvasSourcesController new];
}

#pragma mark - Shared Lyrics Background Choice Row

SGModRow *SGCanvasLyricsBackgroundRow(void) {
    NSArray<NSString *> *choices = @[
        @"Moving Background",
        @"Blurred Canvas",
    ];
    SGModRow *row = SGChoiceRow(@"Lyrics Background", nil, SGKeyCanvasLyricsBackground, choices, SGCanvasLyricsBackgroundMoving);
    row.choiceNotes = @[
        @"Uses the animated color field behind lyrics while pausing video artwork.",
        @"Displays live blurred artwork behind lyrics with a contrast-balanced scrim. Falls back cleanly when a track has no animated artwork.",
    ];
    row.choiceFooter = @"Only one animated background runs at a time to conserve battery and thermals.";
    row.chosen = ^(__unused NSInteger idx) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    return SGWithSymbol(row, @"sparkles.rectangle.stack.fill");
}

#pragma mark - Main Canvas Settings Page

UIViewController *SGCanvasSettingsPage(void) {
    BOOL (^masterOn)(void) = ^BOOL { return SGCanvasEnabled(); };

    SGModRow *master = SGSwitchRow(@"Animated Artwork",
                                   @"Play live animated covers and Canvas in Now Playing",
                                   SGKeyCanvasEnabled);
    master.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };

    SGModRow *sourceRow = SGPageRow(@"Source Priority", ^UIViewController *{ return SGCanvasSourcesPage(); });
    sourceRow.value = ^NSString *{ return SGCanvasSourceOrderSummary(); };
    sourceRow.visible = masterOn;

    SGModRow *lyricsBgRow = SGCanvasLyricsBackgroundRow();
    lyricsBgRow.visible = masterOn;

    NSArray<NSString *> *thumbModes = @[@"Strict", @"Always"];
    SGModRow *thumbModeRow = SGChoiceRow(@"Thumbnail Matching", nil, SGKeyCanvasThumbnailMode, thumbModes, SGCanvasThumbnailStrict);
    thumbModeRow.choiceNotes = @[
        @"Only animates thumbnails when the artwork visually matches the album cover.",
        @"Animates any available Canvas or animated artwork in the Mini Player and Queue.",
    ];
    thumbModeRow.choiceFooter = @"Compact thumbnails always use centered square framing.";
    thumbModeRow.chosen = ^(__unused NSInteger idx) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    thumbModeRow.visible = masterOn;

    SGModRow *miniBar = SGSwitchRow(@"Mini Player Thumbnail",
                                    @"Animate cover art in the bottom mini player",
                                    SGKeyCanvasMiniBar);
    miniBar.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    miniBar.visible = masterOn;

    SGModRow *queueRow = SGSwitchRow(@"Queue Active Track",
                                     @"Animate the currently playing thumbnail in Queue",
                                     SGKeyCanvasQueue);
    queueRow.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    queueRow.visible = masterOn;

    SGModRow *queueUpcomingRow = SGSwitchRow(@"Upcoming Queue Tracks",
                                             @"Preload and animate visible upcoming Queue rows",
                                             SGKeyCanvasQueueUpcoming);
    queueUpcomingRow.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    queueUpcomingRow.visible = masterOn;

    BOOL hasLockScreenAPI = (NSClassFromString(@"MPMediaItemAnimatedArtwork") != nil);
    SGModRow *lockScreenRow = SGSwitchRow(@"Lock Screen Artwork",
                                          @"Show animated album artwork on the iOS Lock Screen",
                                          SGKeyCanvasLockScreen);
    lockScreenRow.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    lockScreenRow.visible = ^BOOL { return masterOn() && hasLockScreenAPI; };

    SGModRow *lockScreenStatusRow = SGStatActionRow(@"Lock Screen Status", nil, ^NSString *{
        return SGTelemetryLockScreenSummary(SGTelemetrySnapshot());
    }, ^{
        NSString *full = SGTelemetryLockScreenSummary(SGTelemetrySnapshot());
        UIPasteboard.generalPasteboard.string = full ?: @"";
        SGPlayFeedback(SGFeedbackAdd);
        UIAlertController *copied = [UIAlertController alertControllerWithTitle:@"Copied Lock Screen Status"
                                                                        message:full
                                                                 preferredStyle:UIAlertControllerStyleAlert];
        [copied addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [SGTopController() presentViewController:copied animated:YES completion:nil];
    });
    lockScreenStatusRow.multilineValue = YES;
    lockScreenStatusRow.visible = ^BOOL { return masterOn() && hasLockScreenAPI && SGCanvasLockScreenEnabled(); };

    // Storage & Downloads section
    SGModRow *cacheToggle = SGSwitchRow(@"Cache Animated Artwork",
                                        @"Store artwork locally for instant playback",
                                        SGKeyCanvasCacheEnabled);
    cacheToggle.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    cacheToggle.visible = masterOn;

    NSArray<NSNumber *> *limitValues = @[@100, @250, @500, @1024, @0];
    NSArray<NSString *> *limitLabels = @[@"100 MB", @"250 MB", @"500 MB", @"1 GB", @"Unlimited"];
    SGModRow *limitRow = SGStatActionRow(@"Cache Size Limit", nil, ^NSString *{
        NSInteger cur = SGCanvasCacheLimitMB();
        NSUInteger idx = [limitValues indexOfObject:@(cur)];
        return (idx != NSNotFound) ? limitLabels[idx] : @"250 MB";
    }, ^{
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Cache Size Limit"
                                                                       message:@"Pinned artworks are never removed automatically."
                                                                preferredStyle:UIAlertControllerStyleActionSheet];
        for (NSUInteger i = 0; i < limitLabels.count; i++) {
            NSInteger mb = limitValues[i].integerValue;
            [sheet addAction:[UIAlertAction actionWithTitle:limitLabels[i] style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
                SGSetInt(SGKeyCanvasCacheLimitMB, mb);
                [[SGCanvasCache shared] enforceLRULimit];
                SGPlayFeedback(SGFeedbackToggle);
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [SGTopController() presentViewController:sheet animated:YES completion:nil];
    });
    limitRow.disclosure = YES;
    limitRow.visible = ^BOOL { return masterOn() && SGCanvasCacheEnabled(); };

    SGModRow *pinCurrentRow = SGStatActionRow(@"Pin Current Artwork",
                                              @"Keep this track's artwork saved permanently",
                                              ^NSString *{
        SGCanvasManager *mgr = [SGCanvasManager shared];
        if (!mgr.currentAsset) return @"None Active";
        return [mgr isCurrentAssetPinned] ? @"Pinned" : @"Save";
    }, ^{
        SGCanvasManager *mgr = [SGCanvasManager shared];
        if (!mgr.currentAsset) return;
        SGPlayFeedback(SGFeedbackAdd);
        [mgr togglePinCurrentAssetWithCompletion:^(__unused BOOL pinned) {
            [NSNotificationCenter.defaultCenter postNotificationName:SGCanvasDidUpdateNotification object:mgr];
        }];
    });
    pinCurrentRow.visible = masterOn;

    SGModRow *usageRow = SGStatRow(@"Saved Artworks", ^NSString *{
        return [[SGCanvasCache shared] formattedUsageSummary];
    });
    usageRow.visible = masterOn;

    SGModRow *clearRow = SGActionRow(@"Clear Artwork Cache", @"Remove cached animated artwork from this device", ^{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Artwork Cache?"
                                                                       message:@"Keep your permanently pinned artworks or clear everything?"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Clear Cache (Keep Pinned)" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            [[SGCanvasCache shared] clearCacheIncludingPinned:NO];
            SGPlayFeedback(SGFeedbackToggle);
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Clear All" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            [[SGCanvasCache shared] clearCacheIncludingPinned:YES];
            SGPlayFeedback(SGFeedbackToggle);
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [SGTopController() presentViewController:alert animated:YES completion:nil];
    });
    clearRow.visible = masterOn;

    SGModRow *statusRow = SGStatRow(@"Active Source", ^NSString *{
        SGCanvasManager *mgr = [SGCanvasManager shared];
        SGCanvasAsset *a = mgr.currentAsset;
        if (!SGCanvasEnabled()) return @"Off";
        if (SGCanvasEnabledSourceOrder().count == 0) return @"No Sources";
        if (!a) return @"None for Track";
        NSString *src = a.sourceKind == SGCanvasSourceAppleMusic ? @"Apple Music" : @"Spotify Canvas";
        if (a.sourceKind == SGCanvasSourceSpotify && SGCanvasCurrentThumbnailMode() == SGCanvasThumbnailStrict && a.coverMatchEvaluated) {
            return [NSString stringWithFormat:@"%@ · %ld%% Match", src, (long)a.coverMatchPercent];
        }
        return src;
    });
    statusRow.visible = masterOn;

    NSMutableArray<SGModRow *> *everywhereRows = [NSMutableArray arrayWithArray:@[
        SGWithSymbol(thumbModeRow, @"checkmark.seal.fill"),
        SGWithSymbol(miniBar, @"dock.rectangle"),
        SGWithSymbol(queueRow, @"music.note.list"),
        SGWithSymbol(queueUpcomingRow, @"list.bullet.rectangle.portrait"),
    ]];
    if (hasLockScreenAPI) {
        [everywhereRows addObject:SGWithSymbol(lockScreenRow, @"lock.display")];
        [everywhereRows addObject:lockScreenStatusRow];
    }

    return [[SGModPage alloc] initWithTitle:@"Animated Artwork"
                                      intro:@"All changes apply immediately during playback."
                                   sections:@[
                                       SGNotedSection(@"Playback",
                                                      @[SGWithSymbol(master, @"sparkles.tv.fill"),
                                                        SGWithSymbol(sourceRow, @"arrow.up.arrow.down.circle.fill"),
                                                        statusRow],
                                                      @"Automatically pauses when audio pauses, the screen locks, or power saving is active."),
                                       SGNotedSection(@"Lyrics Screen",
                                                      @[lyricsBgRow],
                                                      @"Choose whether Lyrics appear over the Fluid Background or blurred live artwork."),
                                       SGNotedSection(@"Compact Surfaces & Lock Screen",
                                                      everywhereRows,
                                                      @"Mini Player and Queue thumbnails use lightweight square previews and pause automatically when closed or under thermal load."),
                                       SGNotedSection(@"Storage & Downloads",
                                                      @[SGWithSymbol(cacheToggle, @"internaldrive.fill"),
                                                        SGWithSymbol(limitRow, @"externaldrive.badge.timemachine"),
                                                        SGWithSymbol(pinCurrentRow, @"pin.fill"),
                                                        usageRow,
                                                        SGWithSymbol(clearRow, @"trash.fill")],
                                                      @"Locally saved artwork starts instantly without re-downloading. Pinned items are kept permanently."),
                                   ]
                                     footer:nil];
}

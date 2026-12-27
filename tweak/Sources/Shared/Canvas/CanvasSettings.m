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
    SGModRow *row = SGChoiceRow(@"Lyrics background", nil, SGKeyCanvasLyricsBackground, choices, SGCanvasLyricsBackgroundMoving);
    row.choiceNotes = @[
        @"Uses the fluid Metal moving artwork shader behind lyrics and pauses Canvas video.",
        @"Keeps the live Canvas video running underneath lyrics with full-screen blur and a dark contrast scrim (pauses the Metal shader; falls back cleanly when a track has no canvas).",
    ];
    row.choiceFooter = @"Only one GPU background runs at a time to protect thermals and battery.";
    row.chosen = ^(__unused NSInteger idx) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    return SGWithSymbol(row, @"sparkles.rectangle.stack.fill");
}

#pragma mark - Main Canvas Settings Page

UIViewController *SGCanvasSettingsPage(void) {
    BOOL (^masterOn)(void) = ^BOOL { return SGCanvasEnabled(); };

    SGModRow *master = SGSwitchRow(@"Animated Artwork & Canvas",
                                   @"Full-bleed animated cover in upper Now Playing with stretched frosted lower controls",
                                   SGKeyCanvasEnabled);
    master.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };

    SGModRow *sourceRow = SGPageRow(@"Source priority", ^UIViewController *{ return SGCanvasSourcesPage(); });
    sourceRow.value = ^NSString *{ return SGCanvasSourceOrderSummary(); };
    sourceRow.visible = masterOn;

    SGModRow *lyricsBgRow = SGCanvasLyricsBackgroundRow();
    lyricsBgRow.visible = masterOn;

    NSArray<NSString *> *thumbModes = @[@"Strict", @"Always"];
    SGModRow *thumbModeRow = SGChoiceRow(@"Canvas Everywhere mode", nil, SGKeyCanvasThumbnailMode, thumbModes, SGCanvasThumbnailStrict);
    thumbModeRow.choiceNotes = @[
        @"Only animates thumbnails when the video visually matches the original album cover (Apple Music 1:1 qualifies automatically; Spotify Canvas runs a cover-similarity check).",
        @"Always animates any available Canvas or animated artwork in the Mini Bar & Queue regardless of cover similarity.",
    ];
    thumbModeRow.choiceFooter = @"Compact surfaces always use centered aspect-fill square framing.";
    thumbModeRow.chosen = ^(__unused NSInteger idx) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    thumbModeRow.visible = masterOn;

    SGModRow *miniBar = SGSwitchRow(@"Mini Bar thumbnail",
                                    @"Animate the tab bar mini player artwork",
                                    SGKeyCanvasMiniBar);
    miniBar.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    miniBar.visible = masterOn;

    SGModRow *queueRow = SGSwitchRow(@"Queue active track",
                                     @"Animate the currently playing thumbnail in Queue using a tiny 144×144 proxy",
                                     SGKeyCanvasQueue);
    queueRow.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    queueRow.visible = masterOn;

    SGModRow *queueUpcomingRow = SGSwitchRow(@"Animate unplayed Queue tracks",
                                             @"Prefetch & animate upcoming Queue rows using tiny 144×144 proxies (~100 KB each)",
                                             SGKeyCanvasQueueUpcoming);
    queueUpcomingRow.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    queueUpcomingRow.visible = masterOn;

    BOOL hasLockScreenAPI = (NSClassFromString(@"MPMediaItemAnimatedArtwork") != nil);
    SGModRow *lockScreenRow = SGSwitchRow(@"Lock Screen Animated Artwork",
                                          @"Native iOS 26+ Lock Screen animated cover from local cached .mp4",
                                          SGKeyCanvasLockScreen);
    lockScreenRow.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    lockScreenRow.visible = ^BOOL { return masterOn() && hasLockScreenAPI; };

    SGModRow *lockScreenStatusRow = SGStatRow(@"LockScreen Art", ^NSString *{
        return SGTelemetryLockScreenSummary(SGTelemetrySnapshot());
    });
    lockScreenStatusRow.visible = ^BOOL { return masterOn() && hasLockScreenAPI && SGCanvasLockScreenEnabled(); };

    // Cache & Downloads section
    SGModRow *cacheToggle = SGSwitchRow(@"Cache Animated Artworks",
                                        @"Save full-res .mp4 (Now Playing & Lock Screen) + tiny 144×144 proxies (Mini Bar & Queue)",
                                        SGKeyCanvasCacheEnabled);
    cacheToggle.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    cacheToggle.visible = masterOn;

    NSArray<NSNumber *> *limitValues = @[@100, @250, @500, @1024, @0];
    NSArray<NSString *> *limitLabels = @[@"100 MB", @"250 MB", @"500 MB", @"1 GB", @"Unlimited"];
    SGModRow *limitRow = SGStatActionRow(@"Cache size limit", nil, ^NSString *{
        NSInteger cur = SGCanvasCacheLimitMB();
        NSUInteger idx = [limitValues indexOfObject:@(cur)];
        return (idx != NSNotFound) ? limitLabels[idx] : @"250 MB";
    }, ^{
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Cache Size Limit"
                                                                       message:@"Pinned artworks are exempt from LRU eviction."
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

    SGModRow *pinCurrentRow = SGStatActionRow(@"Pin current artwork",
                                              @"Save permanently (exempt from LRU cache eviction)",
                                              ^NSString *{
        SGCanvasManager *mgr = [SGCanvasManager shared];
        if (!mgr.currentAsset) return @"None active";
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

    SGModRow *usageRow = SGStatRow(@"Cached artworks", ^NSString *{
        return [[SGCanvasCache shared] formattedUsageSummary];
    });
    usageRow.visible = masterOn;

    SGModRow *clearRow = SGActionRow(@"Clear artwork cache", @"Remove cached videos and proxies from disk", ^{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Artwork Cache"
                                                                       message:@"Keep your permanently pinned artworks or clear everything?"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Clear Cache (Keep Pinned)" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            [[SGCanvasCache shared] clearCacheIncludingPinned:NO];
            SGPlayFeedback(SGFeedbackToggle);
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Clear All (Including Pinned)" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            [[SGCanvasCache shared] clearCacheIncludingPinned:YES];
            SGPlayFeedback(SGFeedbackToggle);
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [SGTopController() presentViewController:alert animated:YES completion:nil];
    });
    clearRow.visible = masterOn;

    SGModRow *statusRow = SGStatRow(@"Active stream", ^NSString *{
        SGCanvasManager *mgr = [SGCanvasManager shared];
        SGCanvasAsset *a = mgr.currentAsset;
        if (!SGCanvasEnabled()) return @"Off";
        if (SGCanvasEnabledSourceOrder().count == 0) return @"No sources enabled";
        if (!a) return @"None for track";
        NSString *src = a.sourceKind == SGCanvasSourceAppleMusic ? @"Apple Music HLS" : @"Spotify Canvas";
        if (a.sourceKind == SGCanvasSourceSpotify && SGCanvasCurrentThumbnailMode() == SGCanvasThumbnailStrict && a.coverMatchEvaluated) {
            return [NSString stringWithFormat:@"%@ · %ld%% match", src, (long)a.coverMatchPercent];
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

    return [[SGModPage alloc] initWithTitle:@"Animated Artwork & Canvas"
                                      intro:@"All Animated Artwork & Canvas settings apply live during playback."
                                   sections:@[
                                       SGNotedSection(@"Source",
                                                      @[SGWithSymbol(master, @"sparkles.tv.fill"),
                                                        SGWithSymbol(sourceRow, @"arrow.up.arrow.down.circle.fill"),
                                                        statusRow],
                                                      @"Plays cached local .mp4 files first with automatic stall/route recovery, pauses SGRFluidArtwork's Metal shader while full-bleed video renders, and pauses on pause, lock, background, or Auto Low-Power Throttle."),
                                       SGNotedSection(@"Lyrics Screen",
                                                      @[lyricsBgRow],
                                                      @"Choose whether inline and fullscreen Lyrics run over Moving Background (Metal) or Blurred Canvas."),
                                       SGNotedSection(@"Canvas Everywhere & Lock Screen",
                                                      everywhereRows,
                                                      @"Mini Bar and Queue thumbnails strictly play tiny 144×144 (~100 KB) square proxies and never decode 1080p video. Queue animations pause automatically during fast scrolling."),
                                       SGNotedSection(@"Cache & Downloads",
                                                      @[SGWithSymbol(cacheToggle, @"internaldrive.fill"),
                                                        SGWithSymbol(limitRow, @"externaldrive.badge.timemachine"),
                                                        SGWithSymbol(pinCurrentRow, @"pin.fill"),
                                                        usageRow,
                                                        SGWithSymbol(clearRow, @"trash.fill")],
                                                      @"Full-res .mp4 files power Now Playing & iOS 26+ Lock Screen; tiny 144×144 square proxies power Mini Bar & Queue. Pinned artworks are exempt from LRU eviction."),
                                   ]
                                     footer:nil];
}

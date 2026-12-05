#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Player/PlayerState.h"
#import "Player.h"
#import "PlayerQueue.h"

#pragma mark - Sleep Timer Manager

static NSTimer *sg_sleepTimer;
static NSTimeInterval sg_sleepEndsAt;
static BOOL sg_sleepEndOfTrack;
static NSString *sg_sleepTrackURI;
static NSString *const kSleepChangedNotification = @"SGRSleepTimerDidChangeNotification";

static void cancelSleepTimer(void) {
    [sg_sleepTimer invalidate];
    sg_sleepTimer = nil;
    sg_sleepEndsAt = 0;
    sg_sleepEndOfTrack = NO;
    sg_sleepTrackURI = nil;
    [NSNotificationCenter.defaultCenter postNotificationName:kSleepChangedNotification object:nil];
}

static void pauseForSleepTimer(void) {
    id<SPTPlayer> player = SGPlayer();
    if (player && [player respondsToSelector:@selector(pause:)]) {
        [player pause:nil];
    }
    cancelSleepTimer();
}

static void startSleepTimerMinutes(NSInteger minutes) {
    cancelSleepTimer();
    if (minutes <= 0) return;
    sg_sleepEndsAt = NSDate.date.timeIntervalSinceReferenceDate + minutes * 60.0;
    sg_sleepTimer = [NSTimer scheduledTimerWithTimeInterval:minutes * 60.0 repeats:NO block:^(__unused NSTimer *t) {
        pauseForSleepTimer();
    }];
    [NSNotificationCenter.defaultCenter postNotificationName:kSleepChangedNotification object:nil];
}

static void startSleepEndOfTrack(void) {
    cancelSleepTimer();
    sg_sleepEndOfTrack = YES;
    sg_sleepTrackURI = SGURIString(SGPlayerState().track.URI);
    [NSNotificationCenter.defaultCenter postNotificationName:kSleepChangedNotification object:nil];
}

BOOL SGRSleepTimerActive(void) {
    return sg_sleepTimer != nil || sg_sleepEndOfTrack;
}

NSString *SGRSleepTimerSummary(void) {
    if (sg_sleepEndOfTrack) return @"End of track";
    if (!sg_sleepTimer) return nil;
    NSInteger rem = (NSInteger)MAX(0, ceil(sg_sleepEndsAt - NSDate.date.timeIntervalSinceReferenceDate));
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(rem / 60), (long)(rem % 60)];
}

@interface SGRSleepTrackWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRSleepTrackWatcher
- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!sg_sleepEndOfTrack) return;
    NSString *uri = SGURIString(state.track.URI);
    if (sg_sleepTrackURI.length && uri.length && ![uri isEqualToString:sg_sleepTrackURI]) {
        pauseForSleepTimer();
    }
}
@end

static SGRSleepTrackWatcher *sg_sleepWatcher;

#pragma mark - Helpers

static NSURL *imageURLForTrack(SPTPlayerTrack *track) {
    NSDictionary *meta = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    NSString *raw = meta[@"image_small_url"] ?: meta[@"image_url"] ?: meta[@"image_large_url"];
    if (![raw isKindOfClass:NSString.class] || !raw.length) return nil;
    if ([raw hasPrefix:@"spotify:image:"]) {
        NSString *hash = [raw substringFromIndex:@"spotify:image:".length];
        return [NSURL URLWithString:[@"https://i.scdn.co/image/" stringByAppendingString:hash]];
    }
    return [NSURL URLWithString:raw];
}

static NSString *formatDurationSeconds(double seconds) {
    if (seconds <= 0 || isnan(seconds) || isinf(seconds)) return @"--:--";
    NSInteger total = (NSInteger)llround(seconds);
    NSInteger mins = total / 60;
    NSInteger secs = total % 60;
    return [NSString stringWithFormat:@"%ld:%02ld", (long)mins, (long)secs];
}

static NSString *durationForTrack(SPTPlayerTrack *track) {
    NSDictionary *meta = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    NSString *ms = meta[@"duration"];
    if ([ms isKindOfClass:NSString.class] && ms.doubleValue > 0) {
        return formatDurationSeconds(ms.doubleValue / 1000.0);
    }
    return @"";
}

static NSString *contextSubtitleForState(SPTPlayerState *state) {
    NSDictionary *meta = [state.track respondsToSelector:@selector(metadata)] ? state.track.metadata : nil;
    NSString *ctxDesc = meta[@"context_description"];
    if ([ctxDesc isKindOfClass:NSString.class] && ctxDesc.length) {
        return [@"from " stringByAppendingString:ctxDesc];
    }
    NSString *uri = SGURIString(state.contextURI);
    if ([uri containsString:@":collection"]) return @"from Liked Songs";
    if ([uri containsString:@":album:"]) {
        NSString *album = meta[@"album_title"];
        return album.length ? [@"from " stringByAppendingString:album] : @"from Album";
    }
    if ([uri containsString:@":playlist:"]) return @"from Playlist";
    if ([uri containsString:@":artist:"]) {
        NSString *artist = state.track.artistName;
        return artist.length ? [@"from " stringByAppendingString:artist] : @"from Artist";
    }
    return @"Up next";
}

static UIColor *vibrantAccentFromColor(UIColor *color) {
    if (!color) return SGRAccent();
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([color getHue:&h saturation:&s brightness:&b alpha:&a]) {
        if (s < 0.12) return [UIColor colorWithWhite:1 alpha:0.92];
        return [UIColor colorWithHue:h saturation:MIN(0.85, MAX(0.48, s * 1.25)) brightness:MIN(0.95, MAX(0.68, b * 1.35)) alpha:1.0];
    }
    return SGRAccent();
}

#pragma mark - Queue Track Cell

@interface SGRQueueTrackCell : UITableViewCell
@property (nonatomic, readonly) UIImageView *artView;
@property (nonatomic, readonly) UILabel *titleLabel;
@property (nonatomic, readonly) UILabel *artistLabel;
@property (nonatomic, readonly) UILabel *durationLabel;
@property (nonatomic, copy) NSString *representedKey;
@end

@implementation SGRQueueTrackCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.contentView.backgroundColor = UIColor.clearColor;
    UIView *sel = [UIView new];
    sel.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    self.selectedBackgroundView = sel;

    _artView = [UIImageView new];
    _artView.contentMode = UIViewContentModeScaleAspectFill;
    _artView.clipsToBounds = YES;
    _artView.layer.cornerRadius = 7;
    _artView.layer.cornerCurve = kCACornerCurveContinuous;
    _artView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _titleLabel.textColor = UIColor.whiteColor;

    _artistLabel = [UILabel new];
    _artistLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    _artistLabel.textColor = SGRSecondary();

    _durationLabel = [UILabel new];
    _durationLabel.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular]);
    _durationLabel.textColor = SGRTertiary();
    _durationLabel.textAlignment = NSTextAlignmentRight;

    for (UIView *v in @[_artView, _titleLabel, _artistLabel, _durationLabel]) [self.contentView addSubview:v];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    CGFloat pad = 16;
    CGFloat artSide = 44;
    _artView.frame = CGRectMake(pad, round((b.size.height - artSide) / 2.0), artSide, artSide);

    CGFloat durW = 42;
    CGFloat rightEdge = b.size.width - pad;
    _durationLabel.frame = CGRectMake(rightEdge - durW, round((b.size.height - 18) / 2.0), durW, 18);

    CGFloat textX = CGRectGetMaxX(_artView.frame) + 12;
    CGFloat textW = MAX(40, CGRectGetMinX(_durationLabel.frame) - textX - 8);
    _titleLabel.frame = CGRectMake(textX, round(b.size.height / 2.0) - 19, textW, 20);
    _artistLabel.frame = CGRectMake(textX, round(b.size.height / 2.0) + 1, textW, 18);
}
@end

#pragma mark - 5-Pill Control Button

@interface SGRQueuePillButton : UIButton
@property (nonatomic) BOOL pillActive;
@property (nonatomic, strong) UIColor *activeTint;
@end

@implementation SGRQueuePillButton {
    UIImageView *_iconView;
    UILabel *_badgeLabel;
}

- (instancetype)initWithSymbol:(NSString *)symbol label:(NSString *)a11y {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.accessibilityLabel = a11y;
    self.layer.cornerRadius = 18;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.clipsToBounds = YES;

    _iconView = [[UIImageView alloc] init];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.userInteractionEnabled = NO;
    [self setSymbol:symbol];
    [self addSubview:_iconView];

    _badgeLabel = [UILabel new];
    _badgeLabel.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:9.5 weight:UIFontWeightSemibold]);
    _badgeLabel.textColor = UIColor.blackColor;
    _badgeLabel.textAlignment = NSTextAlignmentCenter;
    _badgeLabel.hidden = YES;
    [self addSubview:_badgeLabel];
    [self refreshStyle];
    return self;
}

- (void)setSymbol:(NSString *)symbol {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIFontWeightSemibold];
    _iconView.image = [UIImage systemImageNamed:symbol withConfiguration:cfg];
}

- (void)setBadgeText:(NSString *)text {
    _badgeLabel.text = text;
    _badgeLabel.hidden = text.length == 0;
    [self setNeedsLayout];
}

- (void)setPillActive:(BOOL)pillActive {
    _pillActive = pillActive;
    [self refreshStyle];
}

- (void)setActiveTint:(UIColor *)activeTint {
    _activeTint = activeTint;
    [self refreshStyle];
}

- (void)refreshStyle {
    UIColor *tint = _activeTint ?: UIColor.whiteColor;
    if (_pillActive) {
        self.backgroundColor = tint;
        _iconView.tintColor = UIColor.blackColor;
        _badgeLabel.textColor = UIColor.blackColor;
    } else {
        self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
        _iconView.tintColor = [UIColor colorWithWhite:1 alpha:0.90];
        _badgeLabel.textColor = UIColor.whiteColor;
    }
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.65 : 1.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (!_badgeLabel.hidden) {
        _iconView.frame = CGRectMake(round((b.size.width - 18) / 2.0), 4, 18, 17);
        _badgeLabel.frame = CGRectMake(2, 22, b.size.width - 4, 12);
    } else {
        _iconView.frame = CGRectMake(round((b.size.width - 20) / 2.0), round((b.size.height - 20) / 2.0), 20, 20);
    }
}
@end

#pragma mark - Continue Playing Sheet Controller

@interface SGRContinuePlayingViewController : UIViewController <UITableViewDataSource, UITableViewDelegate, SGPlayerStateObserver>
@property (nonatomic, weak) UIView *fallbackQueueButton;
@end

@implementation SGRContinuePlayingViewController {
    UIImageView *_bgArt;
    UIVisualEffectView *_bgBlur;
    CAGradientLayer *_bgDim;
    UIColor *_accentColor;

    // Top compact mini-header
    UIImageView *_miniArt;
    UILabel *_miniTitle;
    UILabel *_miniArtist;
    UIButton *_favButton;
    UIButton *_moreButton;
    BOOL _favorited;

    // 5-pill control row
    SGRQueuePillButton *_shufflePill;
    SGRQueuePillButton *_repeatPill;
    SGRQueuePillButton *_autoMixPill;
    SGRQueuePillButton *_autoplayPill;
    SGRQueuePillButton *_sleepPill;

    // Queue section header
    UILabel *_queueTitle;
    UILabel *_queueSubtitle;
    UIButton *_selectButton;
    UIButton *_removeSelectedButton;

    // Queue table
    UITableView *_table;
    NSMutableArray<SPTPlayerTrack *> *_tracks;
    NSMutableSet<NSString *> *_removedURIs;
    BOOL _selecting;

    // Pinned bottom transport dock
    UIView *_dock;
    UISlider *_scrubber;
    UILabel *_elapsedLabel;
    UILabel *_remainingLabel;
    UIButton *_prevButton;
    UIButton *_playButton;
    UIButton *_nextButton;
    BOOL _scrubbing;
    NSTimer *_progressTimer;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1];
    _tracks = [NSMutableArray array];
    _removedURIs = [NSMutableSet set];
    _accentColor = SGRAccent();

    [self buildBackdrop];
    [self buildHeader];
    [self buildPills];
    [self buildQueueHeader];
    [self buildTable];
    [self buildDock];

    SGAddPlayerStateObserver(self);
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(refreshPills) name:kSleepChangedNotification object:nil];
    [nc addObserver:self selector:@selector(stopProgressTimer) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(startProgressTimer) name:UIApplicationWillEnterForegroundNotification object:nil];

    [self syncFromState:SGPlayerState()];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self syncFromState:SGPlayerState()];
    [self startProgressTimer];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopProgressTimer];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_progressTimer invalidate];
    _progressTimer = nil;
}

#pragma mark - UI Construction

- (void)buildBackdrop {
    _bgArt = [UIImageView new];
    _bgArt.contentMode = UIViewContentModeScaleAspectFill;
    _bgArt.clipsToBounds = YES;
    [self.view addSubview:_bgArt];

    _bgBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _bgBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self.view addSubview:_bgBlur];

    _bgDim = [CAGradientLayer layer];
    _bgDim.colors = @[
        (id)[UIColor colorWithWhite:0 alpha:0.35].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.55].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.78].CGColor,
    ];
    [self.view.layer addSublayer:_bgDim];
}

- (UIButton *)glassCircleButtonWithSymbol:(NSString *)symbol action:(SEL)action a11y:(NSString *)a11y {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.accessibilityLabel = a11y;
    btn.tintColor = UIColor.whiteColor;
    btn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
    btn.layer.cornerRadius = 17;
    btn.clipsToBounds = YES;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIFontWeightSemibold];
    [btn setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg] forState:UIControlStateNormal];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)buildHeader {
    _miniArt = [UIImageView new];
    _miniArt.contentMode = UIViewContentModeScaleAspectFill;
    _miniArt.clipsToBounds = YES;
    _miniArt.layer.cornerRadius = 8;
    _miniArt.layer.cornerCurve = kCACornerCurveContinuous;
    _miniArt.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    [self.view addSubview:_miniArt];

    _miniTitle = [UILabel new];
    _miniTitle.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _miniTitle.textColor = UIColor.whiteColor;
    [self.view addSubview:_miniTitle];

    _miniArtist = [UILabel new];
    _miniArtist.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    _miniArtist.textColor = SGRSecondary();
    [self.view addSubview:_miniArtist];

    _favButton = [self glassCircleButtonWithSymbol:@"star" action:@selector(toggleFavorite) a11y:@"Favorite"];
    _moreButton = [self glassCircleButtonWithSymbol:@"ellipsis" action:@selector(openMore) a11y:@"More"];
    [self.view addSubview:_favButton];
    [self.view addSubview:_moreButton];
}

- (void)buildPills {
    _shufflePill = [[SGRQueuePillButton alloc] initWithSymbol:@"shuffle" label:@"Shuffle"];
    _repeatPill = [[SGRQueuePillButton alloc] initWithSymbol:@"repeat" label:@"Repeat"];
    _autoMixPill = [[SGRQueuePillButton alloc] initWithSymbol:@"arrow.triangle.merge" label:@"AutoMix Crossfade"];
    _autoplayPill = [[SGRQueuePillButton alloc] initWithSymbol:@"infinity" label:@"Autoplay"];
    _sleepPill = [[SGRQueuePillButton alloc] initWithSymbol:@"moon.fill" label:@"Sleep Timer"];

    [_shufflePill addTarget:self action:@selector(tapShuffle) forControlEvents:UIControlEventTouchUpInside];
    [_repeatPill addTarget:self action:@selector(tapRepeat) forControlEvents:UIControlEventTouchUpInside];
    [_autoMixPill addTarget:self action:@selector(tapAutoMix) forControlEvents:UIControlEventTouchUpInside];
    [_autoplayPill addTarget:self action:@selector(tapAutoplay) forControlEvents:UIControlEventTouchUpInside];
    [_sleepPill addTarget:self action:@selector(tapSleepTimer) forControlEvents:UIControlEventTouchUpInside];

    for (UIView *v in @[_shufflePill, _repeatPill, _autoMixPill, _autoplayPill, _sleepPill]) {
        [self.view addSubview:v];
    }
}

- (void)buildQueueHeader {
    _queueTitle = [UILabel new];
    _queueTitle.text = @"Continue playing";
    _queueTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    _queueTitle.textColor = UIColor.whiteColor;
    [self.view addSubview:_queueTitle];

    _queueSubtitle = [UILabel new];
    _queueSubtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    _queueSubtitle.textColor = SGRSecondary();
    [self.view addSubview:_queueSubtitle];

    _selectButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_selectButton setTitle:@"Select" forState:UIControlStateNormal];
    _selectButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_selectButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _selectButton.backgroundColor = [UIColor colorWithWhite:1 alpha:0.13];
    _selectButton.layer.cornerRadius = 14;
    _selectButton.layer.cornerCurve = kCACornerCurveContinuous;
    [_selectButton addTarget:self action:@selector(toggleSelectMode) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_selectButton];

    _removeSelectedButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_removeSelectedButton setTitle:@"Remove" forState:UIControlStateNormal];
    _removeSelectedButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_removeSelectedButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _removeSelectedButton.backgroundColor = [UIColor colorWithRed:0.95 green:0.27 blue:0.35 alpha:0.90];
    _removeSelectedButton.layer.cornerRadius = 14;
    _removeSelectedButton.layer.cornerCurve = kCACornerCurveContinuous;
    _removeSelectedButton.hidden = YES;
    [_removeSelectedButton addTarget:self action:@selector(removeSelectedRows) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_removeSelectedButton];
}

- (void)buildTable {
    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.backgroundColor = UIColor.clearColor;
    _table.separatorColor = [UIColor colorWithWhite:1 alpha:0.10];
    _table.separatorInset = UIEdgeInsetsMake(0, 72, 0, 16);
    _table.rowHeight = 60;
    _table.allowsMultipleSelectionDuringEditing = YES;
    _table.dataSource = self;
    _table.delegate = self;
    [_table registerClass:SGRQueueTrackCell.class forCellReuseIdentifier:@"track"];
    [self.view addSubview:_table];
}

- (UIButton *)transportButton:(NSString *)symbol size:(CGFloat)pt action:(SEL)action a11y:(NSString *)a11y {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.accessibilityLabel = a11y;
    b.tintColor = UIColor.whiteColor;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:pt weight:UIFontWeightBold];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:cfg] forState:UIControlStateNormal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)buildDock {
    _dock = [UIView new];
    _dock.backgroundColor = [UIColor colorWithWhite:0 alpha:0.26];
    [self.view addSubview:_dock];

    _scrubber = [UISlider new];
    _scrubber.minimumTrackTintColor = UIColor.whiteColor;
    _scrubber.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:0.25];
    UIImage *thumb = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(12, 12)] imageWithActions:^(UIGraphicsImageRendererContext *c) {
        [UIColor.whiteColor setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0, 0, 12, 12)] fill];
    }];
    [_scrubber setThumbImage:thumb forState:UIControlStateNormal];
    [_scrubber addTarget:self action:@selector(scrubberDown) forControlEvents:UIControlEventTouchDown];
    [_scrubber addTarget:self action:@selector(scrubberChanged) forControlEvents:UIControlEventValueChanged];
    [_scrubber addTarget:self action:@selector(scrubberUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [_dock addSubview:_scrubber];

    _elapsedLabel = [UILabel new];
    _elapsedLabel.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:11 weight:UIFontWeightMedium]);
    _elapsedLabel.textColor = SGRSecondary();
    [_dock addSubview:_elapsedLabel];

    _remainingLabel = [UILabel new];
    _remainingLabel.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:11 weight:UIFontWeightMedium]);
    _remainingLabel.textColor = SGRSecondary();
    _remainingLabel.textAlignment = NSTextAlignmentRight;
    [_dock addSubview:_remainingLabel];

    _prevButton = [self transportButton:@"backward.fill" size:24 action:@selector(tapPrev) a11y:@"Previous"];
    _playButton = [self transportButton:@"pause.fill" size:32 action:@selector(tapPlayPause) a11y:@"Play or Pause"];
    _nextButton = [self transportButton:@"forward.fill" size:24 action:@selector(tapNext) a11y:@"Next"];
    for (UIView *v in @[_prevButton, _playButton, _nextButton]) [_dock addSubview:v];
}

#pragma mark - Layout

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat pad = 16;

    _bgArt.frame = b;
    _bgBlur.frame = b;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _bgDim.frame = b;
    [CATransaction commit];

    // Top mini-header
    CGFloat topY = MAX(22, safe.top + 14);
    CGFloat artSide = 46;
    _miniArt.frame = CGRectMake(pad, topY, artSide, artSide);
    CGFloat btnSide = 34;
    _moreButton.frame = CGRectMake(b.size.width - pad - btnSide, topY + 6, btnSide, btnSide);
    _favButton.frame = CGRectMake(CGRectGetMinX(_moreButton.frame) - 10 - btnSide, topY + 6, btnSide, btnSide);
    CGFloat textX = CGRectGetMaxX(_miniArt.frame) + 12;
    CGFloat textW = MAX(60, CGRectGetMinX(_favButton.frame) - textX - 10);
    _miniTitle.frame = CGRectMake(textX, topY + 3, textW, 21);
    _miniArtist.frame = CGRectMake(textX, topY + 24, textW, 19);

    // 5-pill control row
    CGFloat pillY = CGRectGetMaxY(_miniArt.frame) + 16;
    CGFloat pillGap = 8;
    CGFloat pillW = floor((b.size.width - pad * 2 - pillGap * 4) / 5.0);
    CGFloat pillH = 36;
    NSArray<UIView *> *pills = @[_shufflePill, _repeatPill, _autoMixPill, _autoplayPill, _sleepPill];
    for (NSUInteger i = 0; i < pills.count; i++) {
        pills[i].frame = CGRectMake(pad + i * (pillW + pillGap), pillY, pillW, pillH);
    }

    // Queue header row
    CGFloat qY = pillY + pillH + 18;
    CGFloat selW = 68;
    _selectButton.frame = CGRectMake(b.size.width - pad - selW, qY + 3, selW, 28);
    _removeSelectedButton.frame = CGRectMake(CGRectGetMinX(_selectButton.frame) - 8 - 76, qY + 3, 76, 28);
    CGFloat qTextW = (_selecting ? CGRectGetMinX(_removeSelectedButton.frame) : CGRectGetMinX(_selectButton.frame)) - pad - 8;
    _queueTitle.frame = CGRectMake(pad, qY, MAX(80, qTextW), 22);
    _queueSubtitle.frame = CGRectMake(pad, qY + 22, MAX(80, qTextW), 18);

    // Pinned bottom dock
    CGFloat dockH = 114 + safe.bottom;
    _dock.frame = CGRectMake(0, b.size.height - dockH, b.size.width, dockH);
    _scrubber.frame = CGRectMake(pad, 10, b.size.width - pad * 2, 24);
    _elapsedLabel.frame = CGRectMake(pad, 34, 60, 15);
    _remainingLabel.frame = CGRectMake(b.size.width - pad - 60, 34, 60, 15);
    CGFloat ctrlY = 56;
    CGFloat cx = round(b.size.width / 2.0);
    _playButton.frame = CGRectMake(cx - 26, ctrlY, 52, 48);
    _prevButton.frame = CGRectMake(cx - 102, ctrlY + 4, 44, 40);
    _nextButton.frame = CGRectMake(cx + 58, ctrlY + 4, 44, 40);

    // Queue list between header and dock
    CGFloat listY = qY + 46;
    _table.frame = CGRectMake(0, listY, b.size.width, MAX(40, CGRectGetMinY(_dock.frame) - listY));
}

#pragma mark - State Sync

- (void)playerStateDidChange:(SPTPlayerState *)state {
    [self syncFromState:state];
}

- (void)syncFromState:(SPTPlayerState *)state {
    UIImage *art = SGRNowPlayingArtwork(NULL, NULL);
    if (art && art != _miniArt.image) {
        _miniArt.image = art;
        _bgArt.image = art;
        __weak typeof(self) weakSelf = self;
        SGRPaletteRequest req = {0};
        req.flow = YES;
        [SGRPalette paletteForImage:art identity:SGURIString(state.track.URI) request:req completion:^(SGRPalette *palette) {
            __strong typeof(self) strong = weakSelf;
            if (!strong) return;
            strong->_accentColor = vibrantAccentFromColor(palette.flowColors.lastObject ?: palette.edgeColor);
            [strong refreshPills];
        }];
    }

    _miniTitle.text = state.track.trackTitle ?: @"Not Playing";
    _miniArtist.text = state.track.artistName ?: @"";
    _queueSubtitle.text = contextSubtitleForState(state);

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:32 weight:UIFontWeightBold];
    [_playButton setImage:[UIImage systemImageNamed:state.isPaused ? @"play.fill" : @"pause.fill" withConfiguration:cfg]
                 forState:UIControlStateNormal];

    // Refresh upcoming queue tracks, filtering any items removed during this session.
    NSArray *future = [state respondsToSelector:@selector(future)] ? state.future : nil;
    NSMutableArray<SPTPlayerTrack *> *next = [NSMutableArray array];
    for (id obj in future) {
        if (![obj isKindOfClass:objc_getClass("SPTPlayerTrack")]) continue;
        NSString *u = SGURIString(((SPTPlayerTrack *)obj).URI);
        if (u && [_removedURIs containsObject:u]) continue;
        [next addObject:obj];
    }
    _tracks = next;
    [_table reloadData];
    [self refreshPills];
    [self updateProgress];
}

- (void)refreshPills {
    SPTPlayerState *state = SGPlayerState();
    SPTPlayerOptions *opts = [state respondsToSelector:@selector(options)] ? state.options : nil;
    BOOL shuffling = [opts respondsToSelector:@selector(shufflingContext)] && opts.shufflingContext;
    BOOL repCtx = [opts respondsToSelector:@selector(repeatingContext)] && opts.repeatingContext;
    BOOL repTrk = [opts respondsToSelector:@selector(repeatingTrack)] && opts.repeatingTrack;

    for (SGRQueuePillButton *p in @[_shufflePill, _repeatPill, _autoMixPill, _autoplayPill, _sleepPill]) {
        p.activeTint = _accentColor;
    }
    _shufflePill.pillActive = shuffling;
    [_repeatPill setSymbol:repTrk ? @"repeat.1" : @"repeat"];
    _repeatPill.pillActive = repCtx || repTrk;
    _autoMixPill.pillActive = SGFlag(SGRKeyQueueAutoMix, NO);
    _autoplayPill.pillActive = SGFlag(SGRKeyQueueAutoplay, YES);
    _sleepPill.pillActive = SGRSleepTimerActive();
    [_sleepPill setBadgeText:SGRSleepTimerActive() ? (sg_sleepEndOfTrack ? @"End" : SGRSleepTimerSummary()) : nil];
}

#pragma mark - Progress Timer (strictly paused in background / offscreen)

- (void)startProgressTimer {
    [_progressTimer invalidate];
    _progressTimer = nil;
    if (SGAppIsBackgrounded() || !self.viewIfLoaded.window) return;
    __weak typeof(self) weakSelf = self;
    _progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf updateProgress];
        if (SGRSleepTimerActive()) [weakSelf refreshPills];
    }];
}

- (void)stopProgressTimer {
    [_progressTimer invalidate];
    _progressTimer = nil;
}

- (void)updateProgress {
    if (_scrubbing) return;
    SPTPlayerState *state = SGPlayerState();
    double dur = [state respondsToSelector:@selector(duration)] ? state.duration : 0;
    double pos = [state respondsToSelector:@selector(position)] ? state.position : 0;
    if (!state.isPaused && [state respondsToSelector:@selector(positionAsOfTimestamp)] && state.positionAsOfTimestamp > 0) {
        double nowMs = NSDate.date.timeIntervalSince1970 * 1000.0;
        double delta = (nowMs - state.positionAsOfTimestamp) / 1000.0;
        if (delta > 0 && delta < 3600) pos += delta;
    }
    if (dur > 0) {
        pos = MIN(dur, MAX(0, pos));
        _scrubber.maximumValue = (float)dur;
        _scrubber.value = (float)pos;
        _elapsedLabel.text = formatDurationSeconds(pos);
        _remainingLabel.text = [@"-" stringByAppendingString:formatDurationSeconds(dur - pos)];
    } else {
        _scrubber.maximumValue = 1;
        _scrubber.value = 0;
        _elapsedLabel.text = @"0:00";
        _remainingLabel.text = @"-0:00";
    }
}

#pragma mark - Actions

- (void)toggleFavorite {
    _favorited = !_favorited;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIFontWeightSemibold];
    [_favButton setImage:[UIImage systemImageNamed:_favorited ? @"star.fill" : @"star" withConfiguration:cfg] forState:UIControlStateNormal];
    _favButton.tintColor = _favorited ? _accentColor : UIColor.whiteColor;
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)openMore {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:_miniTitle.text message:_miniArtist.text preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"Open Spotify Native Queue" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        UIView *nativeBtn = weakSelf.fallbackQueueButton;
        [weakSelf dismissViewControllerAnimated:YES completion:^{
            if ([nativeBtn isKindOfClass:UIControl.class]) {
                [(UIControl *)nativeBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
            }
        }];
    }]];
    if (SGRSleepTimerActive()) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel Sleep Timer" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            cancelSleepTimer();
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _moreButton;
    sheet.popoverPresentationController.sourceRect = _moreButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)tapShuffle {
    SPTPlayerOptions *opts = SGPlayerState().options;
    BOOL on = !([opts respondsToSelector:@selector(shufflingContext)] && opts.shufflingContext);
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(setShufflingContext:)]) [player setShufflingContext:on];
    _shufflePill.pillActive = on;
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tapRepeat {
    SPTPlayerOptions *opts = SGPlayerState().options;
    BOOL repCtx = [opts respondsToSelector:@selector(repeatingContext)] && opts.repeatingContext;
    BOOL repTrk = [opts respondsToSelector:@selector(repeatingTrack)] && opts.repeatingTrack;
    id<SPTPlayer> player = SGPlayer();
    if (!repCtx && !repTrk) {
        if ([player respondsToSelector:@selector(setRepeatingContext:)]) [player setRepeatingContext:YES];
    } else if (repCtx && !repTrk) {
        if ([player respondsToSelector:@selector(setRepeatingTrack:)]) [player setRepeatingTrack:YES];
    } else {
        if ([player respondsToSelector:@selector(setRepeatingTrack:)]) [player setRepeatingTrack:NO];
        if ([player respondsToSelector:@selector(setRepeatingContext:)]) [player setRepeatingContext:NO];
    }
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tapAutoMix {
    SGSetEnabled(SGRKeyQueueAutoMix, !SGFlag(SGRKeyQueueAutoMix, NO));
    [self refreshPills];
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tapAutoplay {
    SGSetEnabled(SGRKeyQueueAutoplay, !SGFlag(SGRKeyQueueAutoplay, YES));
    [self refreshPills];
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tapSleepTimer {
    NSString *msg = SGRSleepTimerActive() ? [NSString stringWithFormat:@"Active: %@", SGRSleepTimerSummary()] : @"Pause playback automatically";
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Sleep Timer" message:msg preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *mins in @[@5, @15, @30, @45, @60]) {
        NSString *label = mins.integerValue == 60 ? @"1 hour" : [NSString stringWithFormat:@"%@ minutes", mins];
        [sheet addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            startSleepTimerMinutes(mins.integerValue);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"When Current Track Ends" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        startSleepEndOfTrack();
    }]];
    if (SGRSleepTimerActive()) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Turn Off Timer" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            cancelSleepTimer();
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _sleepPill;
    sheet.popoverPresentationController.sourceRect = _sleepPill.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)toggleSelectMode {
    _selecting = !_selecting;
    [_table setEditing:_selecting animated:YES];
    [_selectButton setTitle:_selecting ? @"Done" : @"Select" forState:UIControlStateNormal];
    _removeSelectedButton.hidden = !_selecting;
    [self.view setNeedsLayout];
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)removeSelectedRows {
    NSArray<NSIndexPath *> *paths = _table.indexPathsForSelectedRows;
    if (!paths.count) return;
    NSArray<NSIndexPath *> *sorted = [paths sortedArrayUsingComparator:^NSComparisonResult(NSIndexPath *a, NSIndexPath *b) {
        return [@(b.row) compare:@(a.row)];
    }];
    for (NSIndexPath *p in sorted) {
        if ((NSUInteger)p.row < _tracks.count) {
            NSString *u = SGURIString(_tracks[(NSUInteger)p.row].URI);
            if (u) [_removedURIs addObject:u];
            [_tracks removeObjectAtIndex:(NSUInteger)p.row];
        }
    }
    [_table deleteRowsAtIndexPaths:sorted withRowAnimation:UITableViewRowAnimationAutomatic];
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)scrubberDown { _scrubbing = YES; }

- (void)scrubberChanged {
    _elapsedLabel.text = formatDurationSeconds(_scrubber.value);
    _remainingLabel.text = [@"-" stringByAppendingString:formatDurationSeconds(MAX(0, _scrubber.maximumValue - _scrubber.value))];
}

- (void)scrubberUp {
    _scrubbing = NO;
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(seekTo:)]) [player seekTo:_scrubber.value];
}

- (void)tapPrev {
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(skipToPreviousTrackWithOptions:)]) [player skipToPreviousTrackWithOptions:nil];
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tapPlayPause {
    id<SPTPlayer> player = SGPlayer();
    if (SGPlayerState().isPaused) {
        if ([player respondsToSelector:@selector(resume:)]) [player resume:nil];
    } else {
        if ([player respondsToSelector:@selector(pause:)]) [player pause:nil];
    }
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tapNext {
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(skipToNextTrackWithOptions:)]) [player skipToNextTrackWithOptions:nil];
    SGPlayFeedback(SGFeedbackToggle);
}

#pragma mark - Table DataSource & Delegate

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_tracks.count;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    SGRQueueTrackCell *cell = [table dequeueReusableCellWithIdentifier:@"track" forIndexPath:path];
    SPTPlayerTrack *track = _tracks[(NSUInteger)path.row];
    cell.titleLabel.text = track.trackTitle ?: @"Unknown Track";
    cell.artistLabel.text = track.artistName ?: @"";
    cell.durationLabel.text = durationForTrack(track);

    NSURL *url = imageURLForTrack(track);
    NSString *cacheKey = url ? [@"queue.art:" stringByAppendingString:url.absoluteString] : nil;
    cell.representedKey = cacheKey;
    cell.artView.image = nil;

    if (cacheKey && url) {
        UIImage *cached = SGCacheReadObject(@"queue.art", cacheKey);
        if ([cached isKindOfClass:UIImage.class]) {
            cell.artView.image = cached;
        } else if (!SGAppIsBackgrounded()) {
            __weak SGRQueueTrackCell *weakCell = cell;
            SGCacheFetchArtwork(url, ^(UIImage *img) {
                if (!img) return;
                SGCacheWriteObject(@"queue.art", cacheKey, img, 1);
                if ([weakCell.representedKey isEqualToString:cacheKey]) weakCell.artView.image = img;
            });
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    if (_selecting) return;
    [table deselectRowAtIndexPath:path animated:YES];
    if ((NSUInteger)path.row >= _tracks.count) return;
    SPTPlayerTrack *track = _tracks[(NSUInteger)path.row];
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) {
        [player skipToNextTrackWithOptions:nil track:track];
    }
    SGPlayFeedback(SGFeedbackToggle);
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return YES;
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    if ((NSUInteger)from.row >= _tracks.count || (NSUInteger)to.row >= _tracks.count) return;
    SPTPlayerTrack *t = _tracks[(NSUInteger)from.row];
    [_tracks removeObjectAtIndex:(NSUInteger)from.row];
    [_tracks insertObject:t atIndex:(NSUInteger)to.row];
}

@end

void SGRPlayerPresentQueue(UIView *fallbackNativeQueueButton) {
    UIViewController *top = SGTopController();
    if (!top || [top isKindOfClass:SGRContinuePlayingViewController.class]) return;
    SGRContinuePlayingViewController *sheet = [SGRContinuePlayingViewController new];
    sheet.fallbackQueueButton = fallbackNativeQueueButton;
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *pres = sheet.sheetPresentationController;
    if (pres) {
        pres.detents = @[UISheetPresentationControllerDetent.largeDetent];
        pres.prefersGrabberVisible = YES;
        pres.preferredCornerRadius = 32;
    }
    [top presentViewController:sheet animated:YES completion:nil];
}

%ctor {
    if (!SGRedesignedUI()) return;
    sg_sleepWatcher = [SGRSleepTrackWatcher new];
    SGAddPlayerStateObserver(sg_sleepWatcher);
}

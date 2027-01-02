// Native Prism Listening Stats Screen.
// Conforms to SPTPageController via SGRegisterPageClass, renders revamped Nunito + tabular-digit
// card UI, loads all SQLite queries & artwork thumbnails asynchronously off the main thread.
#import <CoreText/CoreText.h>
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Typography/Typography.h"
#import "ListeningStats.h"
#import "SGListeningStatsDB.h"
#import "SGListeningStatsPage.h"

#pragma mark - Typography Helpers (Nunito / Active App Font + Tabular Digits)

static UIFont *statsFont(CGFloat size, UIFontWeight weight, BOOL tabularDigits) {
    NSString *choice = SGAppFontCurrentChoiceID();
    NSString *effectiveChoice = (choice.length && ![choice isEqualToString:@"default"]) ? choice : @"nunito";
    UIFont *font = SGAppFontPreviewFontForChoice(effectiveChoice, size, weight, tabularDigits);
    if (!font) {
        font = tabularDigits
            ? [UIFont monospacedDigitSystemFontOfSize:size weight:weight]
            : [UIFont systemFontOfSize:size weight:weight];
    }
    if (tabularDigits && font) {
        UIFontDescriptor *desc = [font.fontDescriptor fontDescriptorByAddingAttributes:@{
            UIFontDescriptorFeatureSettingsAttribute: @[@{
                UIFontFeatureTypeIdentifierKey: @(kNumberSpacingType),
                UIFontFeatureSelectorIdentifierKey: @(kMonospacedNumbersSelector),
            }],
        }];
        if (desc) {
            UIFont *tab = [UIFont fontWithDescriptor:desc size:size];
            if (tab) font = tab;
        }
    }
    return font;
}

static UIColor *rgbHex(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:alpha];
}

static NSString *formatCount(NSUInteger count) {
    static NSNumberFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSNumberFormatter new];
        fmt.numberStyle = NSNumberFormatterDecimalStyle;
    });
    return [fmt stringFromNumber:@(count)] ?: [NSString stringWithFormat:@"%lu", (unsigned long)count];
}

static NSString *formatPlays(NSUInteger plays) {
    return [NSString stringWithFormat:@"%@ %@", formatCount(plays), plays == 1 ? @"play" : @"plays"];
}

static NSString *timeframeEmptySubtitle(SGListeningStatsTimeframe tf) {
    switch (tf) {
        case SGListeningStatsTimeframeToday:
            return @"No valid listens recorded today yet. Play any track for at least 30 seconds to log it locally.";
        case SGListeningStatsTimeframe7Days:
            return @"No listens recorded in the past 7 days. Play tracks for at least 30 seconds to build your charts.";
        case SGListeningStatsTimeframe30Days:
            return @"No listens recorded in the past 30 days. Play tracks for at least 30 seconds to build your charts.";
        case SGListeningStatsTimeframeAllTime:
        default:
            return @"Your listening history is tracked privately on this device once you play a track for 30 seconds or more.";
    }
}

#pragma mark - Metric Summary Tile

@interface SGStatMetricTile : UIView
@property (nonatomic, readonly) UILabel *titleLabel;
@property (nonatomic, readonly) UILabel *valueLabel;
@property (nonatomic, readonly) UILabel *detailLabel;
- (instancetype)initWithTitle:(NSString *)title symbol:(NSString *)symbol tint:(UIColor *)tint;
@end

@implementation SGStatMetricTile

- (instancetype)initWithTitle:(NSString *)title symbol:(NSString *)symbol tint:(UIColor *)tint {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = SGCardBackground();
    self.clipsToBounds = YES;
    self.layer.cornerRadius = 16.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;

    UIView *badge = [UIView new];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.backgroundColor = [tint colorWithAlphaComponent:0.18];
    badge.layer.cornerRadius = 8.0;
    badge.layer.cornerCurve = kCACornerCurveContinuous;

    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:12.5 weight:UIImageSymbolWeightSemibold];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:symCfg]];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.tintColor = tint;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [badge addSubview:icon];

    _titleLabel = [UILabel new];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.font = statsFont(11.5, UIFontWeightSemibold, NO);
    _titleLabel.textColor = [UIColor colorWithWhite:0.66 alpha:1.0];
    _titleLabel.text = title;
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.85;

    _valueLabel = [UILabel new];
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _valueLabel.font = statsFont(21.0, UIFontWeightBold, YES);
    _valueLabel.textColor = UIColor.whiteColor;
    _valueLabel.text = @"—";
    _valueLabel.adjustsFontSizeToFitWidth = YES;
    _valueLabel.minimumScaleFactor = 0.65;
    _valueLabel.numberOfLines = 1;

    _detailLabel = [UILabel new];
    _detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _detailLabel.font = statsFont(11.0, UIFontWeightMedium, YES);
    _detailLabel.textColor = [UIColor colorWithWhite:0.52 alpha:1.0];
    _detailLabel.text = @" ";
    _detailLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    [self addSubview:badge];
    [self addSubview:_titleLabel];
    [self addSubview:_valueLabel];
    [self addSubview:_detailLabel];

    [NSLayoutConstraint activateConstraints:@[
        [badge.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
        [badge.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12.0],
        [badge.widthAnchor constraintEqualToConstant:24.0],
        [badge.heightAnchor constraintEqualToConstant:24.0],

        [icon.centerXAnchor constraintEqualToAnchor:badge.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:badge.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:15.0],
        [icon.heightAnchor constraintEqualToConstant:15.0],

        [_titleLabel.centerYAnchor constraintEqualToAnchor:badge.centerYAnchor],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:badge.trailingAnchor constant:8.0],
        [_titleLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12.0],

        [_valueLabel.topAnchor constraintEqualToAnchor:badge.bottomAnchor constant:10.0],
        [_valueLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12.0],
        [_valueLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12.0],

        [_detailLabel.topAnchor constraintEqualToAnchor:_valueLabel.bottomAnchor constant:2.0],
        [_detailLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12.0],
        [_detailLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12.0],
        [_detailLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-12.0],
    ]];
    return self;
}

@end

#pragma mark - Listening Stats View Controller

@interface SGListeningStatsViewController : UIViewController
@end

@implementation SGListeningStatsViewController {
    UIScrollView *_scrollView;
    UIStackView *_stack;
    UISegmentedControl *_timeframeControl;
    UIActivityIndicatorView *_spinner;

    SGStatMetricTile *_timeTile;
    SGStatMetricTile *_tracksTile;
    SGStatMetricTile *_streakTile;
    SGStatMetricTile *_topArtistTile;

    UIView *_emptyCard;
    UILabel *_emptyTitleLabel;
    UILabel *_emptySubtitleLabel;

    UIView *_topTracksCard;
    UILabel *_topTracksCountLabel;
    UIStackView *_topTracksRows;

    UIView *_topArtistsCard;
    UILabel *_topArtistsCountLabel;
    UIStackView *_topArtistsRows;

    UIView *_resetCard;
    UIButton *_resetButton;

    SGListeningStatsTimeframe _timeframe;
    NSUInteger _loadGeneration;
    BOOL _hasLoadedOnce;
}

+ (void)initialize {
    if (self == SGListeningStatsViewController.class) {
        SGRegisterPageClass(self);
    }
}

- (NSString *)spt_pageIdentifier {
    return @"spotifyglass.listeningstats";
}

- (NSURL *)spt_pageURI {
    return [NSURL URLWithString:@"spotify:internal:spotifyglass:listeningstats"];
}

static UIView *makeStatsCard(void) {
    UIView *v = [UIView new];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    v.backgroundColor = SGCardBackground();
    v.clipsToBounds = YES;
    v.layer.cornerRadius = 16.0;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.layer.borderWidth = 0.5;
    v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    return v;
}

static UIView *makeHairline(void) {
    UIView *sep = [UIView new];
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    sep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [sep.heightAnchor constraintEqualToConstant:0.5].active = YES;
    return sep;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.title = @"Listening Stats";
    self.view.backgroundColor = SGPageBackground();
    self.navigationItem.backButtonDisplayMode = UINavigationItemBackButtonDisplayModeMinimal;

    _timeframe = SGListeningStatsTimeframe7Days;

    _scrollView = [UIScrollView new];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.alwaysBounceHorizontal = NO;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.contentInset = UIEdgeInsetsMake(12.0, 0.0, 124.0, 0.0);
    _scrollView.verticalScrollIndicatorInsets = _scrollView.contentInset;
    if ([self respondsToSelector:@selector(setContentScrollView:forEdge:)]) {
        [self setContentScrollView:_scrollView forEdge:NSDirectionalRectEdgeTop];
    }
    SGApplyTopScrollEdgeEffect(_scrollView);
    [self.view addSubview:_scrollView];

    _stack = [UIStackView new];
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.alignment = UIStackViewAlignmentFill;
    _stack.spacing = 14.0;
    [_scrollView addSubview:_stack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_stack.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [_stack.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor constant:16.0],
        [_stack.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor constant:-16.0],
        [_stack.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor constant:-16.0],
        [_stack.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor constant:-32.0],
    ]];

    [self buildTimeframeControl];
    [self buildSummaryGrid];
    [self buildEmptyStateCard];
    [self buildTopTracksCard];
    [self buildTopArtistsCard];
    [self buildResetCard];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    _spinner.color = UIColor.whiteColor;
    _spinner.hidesWhenStopped = YES;
    [self.view addSubview:_spinner];
    [NSLayoutConstraint activateConstraints:@[
        [_spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
    ]];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(handleStatsDidChange:) name:SGListeningStatsDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(handleFontDidChange:) name:SGAppFontDidChangeNotification object:nil];

    [self reloadStatsShowingSpinner:YES flushActive:YES];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    SGApplyTopScrollEdgeEffect(_scrollView);
    SGModPageDidAppear();
    if (_hasLoadedOnce) {
        [self reloadStatsShowingSpinner:NO flushActive:YES];
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    SGModPageDidDisappear();
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGApplyTopScrollEdgeEffect(_scrollView);
}

#pragma mark - UI Construction

- (void)buildTimeframeControl {
    _timeframeControl = [[UISegmentedControl alloc] initWithItems:@[@"Today", @"7 Days", @"30 Days", @"All Time"]];
    _timeframeControl.translatesAutoresizingMaskIntoConstraints = NO;
    _timeframeControl.selectedSegmentIndex = _timeframe;
    _timeframeControl.backgroundColor = SGCardBackground();
    _timeframeControl.selectedSegmentTintColor = [SGGreen() colorWithAlphaComponent:0.24];
    [_timeframeControl setTitleTextAttributes:@{
        NSFontAttributeName: statsFont(12.5, UIFontWeightSemibold, NO),
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.68 alpha:1.0],
    } forState:UIControlStateNormal];
    [_timeframeControl setTitleTextAttributes:@{
        NSFontAttributeName: statsFont(12.5, UIFontWeightBold, NO),
        NSForegroundColorAttributeName: SGGreen(),
    } forState:UIControlStateSelected];
    [_timeframeControl addTarget:self action:@selector(timeframeChanged:) forControlEvents:UIControlEventValueChanged];
    [_timeframeControl.heightAnchor constraintEqualToConstant:36.0].active = YES;
    [_stack addArrangedSubview:_timeframeControl];
}

- (void)buildSummaryGrid {
    _timeTile = [[SGStatMetricTile alloc] initWithTitle:@"Listening Time" symbol:@"clock.fill" tint:rgbHex(0x30B0C7, 1.0)];
    _tracksTile = [[SGStatMetricTile alloc] initWithTitle:@"Tracks Played" symbol:@"music.note" tint:SGGreen()];
    _streakTile = [[SGStatMetricTile alloc] initWithTitle:@"Current Streak" symbol:@"flame.fill" tint:rgbHex(0xFF9F0A, 1.0)];
    _topArtistTile = [[SGStatMetricTile alloc] initWithTitle:@"Top Artist" symbol:@"music.mic" tint:rgbHex(0xAF52DE, 1.0)];

    UIStackView *row1 = [[UIStackView alloc] initWithArrangedSubviews:@[_timeTile, _tracksTile]];
    row1.translatesAutoresizingMaskIntoConstraints = NO;
    row1.axis = UILayoutConstraintAxisHorizontal;
    row1.distribution = UIStackViewDistributionFillEqually;
    row1.spacing = 10.0;

    UIStackView *row2 = [[UIStackView alloc] initWithArrangedSubviews:@[_streakTile, _topArtistTile]];
    row2.translatesAutoresizingMaskIntoConstraints = NO;
    row2.axis = UILayoutConstraintAxisHorizontal;
    row2.distribution = UIStackViewDistributionFillEqually;
    row2.spacing = 10.0;

    UIStackView *grid = [[UIStackView alloc] initWithArrangedSubviews:@[row1, row2]];
    grid.translatesAutoresizingMaskIntoConstraints = NO;
    grid.axis = UILayoutConstraintAxisVertical;
    grid.spacing = 10.0;
    [_stack addArrangedSubview:grid];
}

- (void)buildEmptyStateCard {
    _emptyCard = makeStatsCard();
    _emptyCard.hidden = YES;

    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:30.0 weight:UIImageSymbolWeightMedium];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chart.bar.xaxis" withConfiguration:symCfg]];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.tintColor = [UIColor colorWithWhite:0.46 alpha:1.0];
    icon.contentMode = UIViewContentModeScaleAspectFit;

    _emptyTitleLabel = [UILabel new];
    _emptyTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _emptyTitleLabel.font = statsFont(16.0, UIFontWeightBold, NO);
    _emptyTitleLabel.textColor = UIColor.whiteColor;
    _emptyTitleLabel.textAlignment = NSTextAlignmentCenter;
    _emptyTitleLabel.text = @"No Listening History Yet";

    _emptySubtitleLabel = [UILabel new];
    _emptySubtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _emptySubtitleLabel.font = statsFont(13.0, UIFontWeightRegular, NO);
    _emptySubtitleLabel.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    _emptySubtitleLabel.textAlignment = NSTextAlignmentCenter;
    _emptySubtitleLabel.numberOfLines = 0;
    _emptySubtitleLabel.text = timeframeEmptySubtitle(_timeframe);

    [_emptyCard addSubview:icon];
    [_emptyCard addSubview:_emptyTitleLabel];
    [_emptyCard addSubview:_emptySubtitleLabel];

    [NSLayoutConstraint activateConstraints:@[
        [icon.topAnchor constraintEqualToAnchor:_emptyCard.topAnchor constant:26.0],
        [icon.centerXAnchor constraintEqualToAnchor:_emptyCard.centerXAnchor],
        [icon.widthAnchor constraintEqualToConstant:36.0],
        [icon.heightAnchor constraintEqualToConstant:36.0],

        [_emptyTitleLabel.topAnchor constraintEqualToAnchor:icon.bottomAnchor constant:12.0],
        [_emptyTitleLabel.leadingAnchor constraintEqualToAnchor:_emptyCard.leadingAnchor constant:20.0],
        [_emptyTitleLabel.trailingAnchor constraintEqualToAnchor:_emptyCard.trailingAnchor constant:-20.0],

        [_emptySubtitleLabel.topAnchor constraintEqualToAnchor:_emptyTitleLabel.bottomAnchor constant:6.0],
        [_emptySubtitleLabel.leadingAnchor constraintEqualToAnchor:_emptyCard.leadingAnchor constant:22.0],
        [_emptySubtitleLabel.trailingAnchor constraintEqualToAnchor:_emptyCard.trailingAnchor constant:-22.0],
        [_emptySubtitleLabel.bottomAnchor constraintEqualToAnchor:_emptyCard.bottomAnchor constant:-26.0],
    ]];
    [_stack addArrangedSubview:_emptyCard];
}

- (UIView *)buildRankedCardWithTitle:(NSString *)title
                          countLabel:(UILabel * __strong *)countLabelOut
                           rowsStack:(UIStackView * __strong *)rowsStackOut {
    UIView *card = makeStatsCard();
    card.hidden = YES;

    UILabel *hdr = [UILabel new];
    hdr.translatesAutoresizingMaskIntoConstraints = NO;
    hdr.font = statsFont(12.0, UIFontWeightBold, NO);
    hdr.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    hdr.text = title.uppercaseString;

    UILabel *cnt = [UILabel new];
    cnt.translatesAutoresizingMaskIntoConstraints = NO;
    cnt.font = statsFont(11.5, UIFontWeightSemibold, YES);
    cnt.textColor = [UIColor colorWithWhite:0.50 alpha:1.0];
    cnt.textAlignment = NSTextAlignmentRight;
    *countLabelOut = cnt;

    UIView *headerSep = makeHairline();

    UIStackView *rows = [UIStackView new];
    rows.translatesAutoresizingMaskIntoConstraints = NO;
    rows.axis = UILayoutConstraintAxisVertical;
    rows.alignment = UIStackViewAlignmentFill;
    rows.spacing = 0.0;
    *rowsStackOut = rows;

    [card addSubview:hdr];
    [card addSubview:cnt];
    [card addSubview:headerSep];
    [card addSubview:rows];

    [NSLayoutConstraint activateConstraints:@[
        [hdr.topAnchor constraintEqualToAnchor:card.topAnchor constant:13.0],
        [hdr.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [hdr.trailingAnchor constraintLessThanOrEqualToAnchor:cnt.leadingAnchor constant:-8.0],

        [cnt.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
        [cnt.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],

        [headerSep.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:10.0],
        [headerSep.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [headerSep.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],

        [rows.topAnchor constraintEqualToAnchor:headerSep.bottomAnchor],
        [rows.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [rows.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        [rows.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
    ]];
    return card;
}

- (void)buildTopTracksCard {
    _topTracksCard = [self buildRankedCardWithTitle:@"Top Tracks" countLabel:&_topTracksCountLabel rowsStack:&_topTracksRows];
    [_stack addArrangedSubview:_topTracksCard];
}

- (void)buildTopArtistsCard {
    _topArtistsCard = [self buildRankedCardWithTitle:@"Top Artists" countLabel:&_topArtistsCountLabel rowsStack:&_topArtistsRows];
    [_stack addArrangedSubview:_topArtistsCard];
}

- (void)buildResetCard {
    _resetCard = makeStatsCard();

    _resetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _resetButton.translatesAutoresizingMaskIntoConstraints = NO;
    _resetButton.tintColor = SGRed();
    [_resetButton setTitle:@"  Reset Listening Stats" forState:UIControlStateNormal];
    [_resetButton setTitleColor:SGRed() forState:UIControlStateNormal];
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:14.0 weight:UIImageSymbolWeightSemibold];
    [_resetButton setImage:[UIImage systemImageNamed:@"trash.fill" withConfiguration:symCfg] forState:UIControlStateNormal];
    _resetButton.titleLabel.font = statsFont(14.5, UIFontWeightBold, NO);
    [_resetButton addTarget:self action:@selector(confirmResetStats) forControlEvents:UIControlEventTouchUpInside];

    [_resetCard addSubview:_resetButton];
    [NSLayoutConstraint activateConstraints:@[
        [_resetButton.topAnchor constraintEqualToAnchor:_resetCard.topAnchor],
        [_resetButton.leadingAnchor constraintEqualToAnchor:_resetCard.leadingAnchor],
        [_resetButton.trailingAnchor constraintEqualToAnchor:_resetCard.trailingAnchor],
        [_resetButton.bottomAnchor constraintEqualToAnchor:_resetCard.bottomAnchor],
        [_resetButton.heightAnchor constraintEqualToConstant:48.0],
    ]];
    [_stack addArrangedSubview:_resetCard];

    UILabel *privacyNote = [UILabel new];
    privacyNote.translatesAutoresizingMaskIntoConstraints = NO;
    privacyNote.font = statsFont(11.5, UIFontWeightRegular, NO);
    privacyNote.textColor = [UIColor colorWithWhite:0.48 alpha:1.0];
    privacyNote.textAlignment = NSTextAlignmentCenter;
    privacyNote.numberOfLines = 0;
    privacyNote.text = @"Stored 100% locally in prism_stats.sqlite. Export or restore anytime from About Prism → Backup & Restore.";
    [_stack addArrangedSubview:privacyNote];
}

#pragma mark - Ranked Row Builder

- (UIView *)makeRankedRowWithRank:(NSUInteger)rank
                            title:(NSString *)title
                         subtitle:(NSString *)subtitle
                            plays:(NSUInteger)plays
                       listenedMs:(int64_t)listenedMs
                       artworkURL:(NSString *)artworkURL
                         circular:(BOOL)circular
                       generation:(NSUInteger)generation {
    UIView *row = [UIView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *rankLabel = [UILabel new];
    rankLabel.translatesAutoresizingMaskIntoConstraints = NO;
    rankLabel.font = statsFont(13.5, UIFontWeightBold, YES);
    rankLabel.textAlignment = NSTextAlignmentCenter;
    rankLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)rank];
    if (rank == 1) rankLabel.textColor = SGGreen();
    else if (rank <= 3) rankLabel.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    else rankLabel.textColor = [UIColor colorWithWhite:0.50 alpha:1.0];

    UIImageView *artView = [UIImageView new];
    artView.translatesAutoresizingMaskIntoConstraints = NO;
    artView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    artView.contentMode = UIViewContentModeScaleAspectFill;
    artView.clipsToBounds = YES;
    artView.layer.cornerRadius = circular ? 20.0 : 8.0;
    if (!circular) artView.layer.cornerCurve = kCACornerCurveContinuous;

    UIImageSymbolConfiguration *phCfg = [UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightMedium];
    UIImageView *placeholder = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:(circular ? @"music.mic" : @"music.note") withConfiguration:phCfg]];
    placeholder.translatesAutoresizingMaskIntoConstraints = NO;
    placeholder.tintColor = [UIColor colorWithWhite:0.44 alpha:1.0];
    placeholder.contentMode = UIViewContentModeScaleAspectFit;
    [artView addSubview:placeholder];
    [NSLayoutConstraint activateConstraints:@[
        [placeholder.centerXAnchor constraintEqualToAnchor:artView.centerXAnchor],
        [placeholder.centerYAnchor constraintEqualToAnchor:artView.centerYAnchor],
    ]];

    if (artworkURL.length) {
        NSURL *url = [NSURL URLWithString:artworkURL];
        if (url) {
            __weak typeof(self) weakSelf = self;
            __weak UIImageView *weakArt = artView;
            __weak UIImageView *weakPh = placeholder;
            SGMediaCacheFetchArtwork(url, ^(UIImage *image) {
                __strong typeof(weakSelf) s = weakSelf;
                __strong UIImageView *imgView = weakArt;
                if (!s || !imgView || s->_loadGeneration != generation || !image) return;
                imgView.image = image;
                weakPh.hidden = YES;
            });
        }
    }

    UILabel *titleLabel = [UILabel new];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.font = statsFont(14.0, UIFontWeightSemibold, NO);
    titleLabel.textColor = UIColor.whiteColor;
    titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    titleLabel.text = title;
    [titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *subLabel = [UILabel new];
    subLabel.translatesAutoresizingMaskIntoConstraints = NO;
    subLabel.font = statsFont(12.0, UIFontWeightRegular, NO);
    subLabel.textColor = [UIColor colorWithWhite:0.60 alpha:1.0];
    subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    subLabel.text = subtitle;
    [subLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *playsLabel = [UILabel new];
    playsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    playsLabel.font = statsFont(13.0, UIFontWeightBold, YES);
    playsLabel.textColor = UIColor.whiteColor;
    playsLabel.textAlignment = NSTextAlignmentRight;
    playsLabel.text = formatPlays(plays);
    [playsLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [playsLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *minsLabel = [UILabel new];
    minsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    minsLabel.font = statsFont(11.5, UIFontWeightMedium, YES);
    minsLabel.textColor = [UIColor colorWithWhite:0.54 alpha:1.0];
    minsLabel.textAlignment = NSTextAlignmentRight;
    minsLabel.text = SGListeningStatsFormatDurationMs(listenedMs);
    [minsLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [minsLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    [row addSubview:rankLabel];
    [row addSubview:artView];
    [row addSubview:titleLabel];
    [row addSubview:subLabel];
    [row addSubview:playsLabel];
    [row addSubview:minsLabel];

    [NSLayoutConstraint activateConstraints:@[
        [rankLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:10.0],
        [rankLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [rankLabel.widthAnchor constraintEqualToConstant:24.0],

        [artView.leadingAnchor constraintEqualToAnchor:rankLabel.trailingAnchor constant:6.0],
        [artView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [artView.widthAnchor constraintEqualToConstant:40.0],
        [artView.heightAnchor constraintEqualToConstant:40.0],

        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:11.0],
        [titleLabel.leadingAnchor constraintEqualToAnchor:artView.trailingAnchor constant:11.0],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:playsLabel.leadingAnchor constant:-10.0],

        [subLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2.0],
        [subLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [subLabel.trailingAnchor constraintLessThanOrEqualToAnchor:minsLabel.leadingAnchor constant:-10.0],
        [subLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-11.0],

        [playsLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:11.0],
        [playsLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14.0],

        [minsLabel.topAnchor constraintEqualToAnchor:playsLabel.bottomAnchor constant:2.0],
        [minsLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14.0],
    ]];
    return row;
}

#pragma mark - Data Loading & Rendering

- (void)clearArrangedSubviews:(UIStackView *)stackView {
    NSArray<UIView *> *existing = [stackView.arrangedSubviews copy];
    for (UIView *v in existing) {
        [stackView removeArrangedSubview:v];
        [v removeFromSuperview];
    }
}

- (void)reloadStatsShowingSpinner:(BOOL)showSpinner flushActive:(BOOL)flushActive {
    _loadGeneration++;
    NSUInteger gen = _loadGeneration;
    SGListeningStatsTimeframe tf = _timeframe;

    if (showSpinner && !_hasLoadedOnce) {
        [_spinner startAnimating];
    }

    __weak typeof(self) weakSelf = self;
    void (^runQuery)(void) = ^{
        [SGListeningStatsDB.shared fetchSummaryForTimeframe:tf completion:^(SGListeningStatsSummary *summary) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s->_loadGeneration != gen) return;
            s->_hasLoadedOnce = YES;
            [s->_spinner stopAnimating];
            [s renderSummary:summary generation:gen];
        }];
    };

    if (flushActive) {
        // Flush active playing track session so ongoing plays >= 30s appear immediately.
        SGListeningStatsFlushActiveSessionWithCompletion(runQuery);
    } else {
        runQuery();
    }
}

- (void)renderSummary:(SGListeningStatsSummary *)summary generation:(NSUInteger)generation {
    BOOL hasPlays = (summary.tracksPlayed > 0);

    _timeTile.valueLabel.text = SGListeningStatsFormatDurationMs(summary.totalListenedMs);
    _timeTile.detailLabel.text = hasPlays
        ? [NSString stringWithFormat:@"%lu completed", (unsigned long)summary.completedCount]
        : @"No listens yet";

    _tracksTile.valueLabel.text = formatCount(summary.tracksPlayed);
    _tracksTile.detailLabel.text = hasPlays
        ? [NSString stringWithFormat:@"%@ unique track%s",
           formatCount(summary.uniqueTrackCount), summary.uniqueTrackCount == 1 ? "" : "s"]
        : @"Play >= 30s to count";

    _streakTile.valueLabel.text = [NSString stringWithFormat:@"%lu %@",
        (unsigned long)summary.currentStreakDays, summary.currentStreakDays == 1 ? @"day" : @"days"];
    _streakTile.detailLabel.text = summary.currentStreakDays > 0 ? @"Active daily streak" : @"Listen today to start";

    if (summary.topArtistName.length) {
        _topArtistTile.valueLabel.text = summary.topArtistName;
        _topArtistTile.detailLabel.text = [NSString stringWithFormat:@"%@ · %@",
            formatPlays(summary.topArtistPlays), SGListeningStatsFormatDurationMs(summary.topArtistListenedMs)];
    } else {
        _topArtistTile.valueLabel.text = @"—";
        _topArtistTile.detailLabel.text = @"No artist data";
    }

    _emptyCard.hidden = hasPlays;
    if (!hasPlays) {
        _emptyTitleLabel.text = (summary.timeframe == SGListeningStatsTimeframeAllTime)
            ? @"No Listening History Yet"
            : @"Nothing Played in This Period";
        _emptySubtitleLabel.text = timeframeEmptySubtitle(summary.timeframe);
    }

    // Top Tracks
    [self clearArrangedSubviews:_topTracksRows];
    _topTracksCard.hidden = (summary.topTracks.count == 0);
    _topTracksCountLabel.text = [NSString stringWithFormat:@"Top %lu", (unsigned long)summary.topTracks.count];
    for (NSUInteger i = 0; i < summary.topTracks.count; i++) {
        SGListeningTrackStat *t = summary.topTracks[i];
        if (i > 0) [_topTracksRows addArrangedSubview:makeHairline()];
        UIView *row = [self makeRankedRowWithRank:(i + 1)
                                            title:t.title
                                         subtitle:t.artist
                                            plays:t.playCount
                                       listenedMs:t.totalListenedMs
                                       artworkURL:t.artworkURL
                                         circular:NO
                                       generation:generation];
        [_topTracksRows addArrangedSubview:row];
    }

    // Top Artists
    [self clearArrangedSubviews:_topArtistsRows];
    _topArtistsCard.hidden = (summary.topArtists.count == 0);
    _topArtistsCountLabel.text = [NSString stringWithFormat:@"Top %lu", (unsigned long)summary.topArtists.count];
    for (NSUInteger i = 0; i < summary.topArtists.count; i++) {
        SGListeningArtistStat *a = summary.topArtists[i];
        if (i > 0) [_topArtistsRows addArrangedSubview:makeHairline()];
        NSString *sub = [NSString stringWithFormat:@"%lu %@",
            (unsigned long)a.uniqueTrackCount, a.uniqueTrackCount == 1 ? @"track" : @"tracks"];
        UIView *row = [self makeRankedRowWithRank:(i + 1)
                                            title:a.artist
                                         subtitle:sub
                                            plays:a.playCount
                                       listenedMs:a.totalListenedMs
                                       artworkURL:a.artworkURL
                                         circular:YES
                                       generation:generation];
        [_topArtistsRows addArrangedSubview:row];
    }

    _resetButton.enabled = YES;
}

#pragma mark - Actions & Notifications

- (void)timeframeChanged:(UISegmentedControl *)sender {
    SGPlayFeedback(SGFeedbackToggle);
    NSInteger idx = sender.selectedSegmentIndex;
    if (idx < SGListeningStatsTimeframeToday || idx > SGListeningStatsTimeframeAllTime) return;
    _timeframe = (SGListeningStatsTimeframe)idx;
    [self reloadStatsShowingSpinner:NO flushActive:YES];
}

- (void)confirmResetStats {
    SGPlayFeedback(SGFeedbackToggle);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Reset Listening Stats?"
                                                                   message:@"This permanently clears all locally recorded listening history, streaks, and top charts on this device. Your Spotify account history is not affected."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    alert.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset Stats" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_resetButton.enabled = NO;
        SGListeningStatsResetAll(^(__unused BOOL ok) {
            SGPlayFeedback(SGFeedbackToggle);
            [weakSelf reloadStatsShowingSpinner:NO flushActive:NO];
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)handleStatsDidChange:(__unused NSNotification *)note {
    if (self.view.window) {
        // Query-only reload so a notification triggered by a flush never re-flushes into a loop.
        [self reloadStatsShowingSpinner:NO flushActive:NO];
    }
}

- (void)handleFontDidChange:(__unused NSNotification *)note {
    // Re-apply font family to controls and refresh rows cleanly.
    [_timeframeControl setTitleTextAttributes:@{
        NSFontAttributeName: statsFont(12.5, UIFontWeightSemibold, NO),
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.68 alpha:1.0],
    } forState:UIControlStateNormal];
    [_timeframeControl setTitleTextAttributes:@{
        NSFontAttributeName: statsFont(12.5, UIFontWeightBold, NO),
        NSForegroundColorAttributeName: SGGreen(),
    } forState:UIControlStateSelected];
    [self reloadStatsShowingSpinner:NO flushActive:NO];
}

@end

UIViewController *SGListeningStatsPage(void) {
    return [SGListeningStatsViewController new];
}

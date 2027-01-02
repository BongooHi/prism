// Native dark glass/card inspection sheet for selective Backup Export and Import.
#import <CoreText/CoreText.h>
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Typography/Typography.h"
#import "BackupSheet.h"

@implementation SGBackupCategoryItem
@end

static UIFont *sheetFont(CGFloat size, UIFontWeight weight, BOOL tabularDigits) {
    NSString *choice = SGAppFontCurrentChoiceID();
    NSString *effective = (choice.length && ![choice isEqualToString:@"default"]) ? choice : @"nunito";
    UIFont *font = SGAppFontPreviewFontForChoice(effective, size, weight, tabularDigits);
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

#pragma mark - Selectable Category Row Control

@interface SGBackupCategoryRowControl : UIControl
@property (nonatomic, strong) SGBackupCategoryItem *item;
@property (nonatomic, copy) void (^onToggle)(SGBackupCategoryItem *item);
- (instancetype)initWithItem:(SGBackupCategoryItem *)item;
- (void)refreshState;
@end

@implementation SGBackupCategoryRowControl {
    UIImageView *_badgeView;
    UILabel *_titleLabel;
    UILabel *_detailLabel;
    UIImageView *_checkView;
}

- (instancetype)initWithItem:(SGBackupCategoryItem *)item {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.item = item;
    self.backgroundColor = UIColor.clearColor;

    _badgeView = [[UIImageView alloc] initWithImage:SGBadgeImage(item.symbol, item.badgeColor)];
    _badgeView.translatesAutoresizingMaskIntoConstraints = NO;
    _badgeView.contentMode = UIViewContentModeScaleAspectFit;
    _badgeView.userInteractionEnabled = NO;

    _titleLabel = [UILabel new];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.font = sheetFont(15.0, UIFontWeightSemibold, NO);
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.text = item.title;
    _titleLabel.numberOfLines = 1;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.userInteractionEnabled = NO;
    [_titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    _detailLabel = [UILabel new];
    _detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _detailLabel.font = sheetFont(12.5, UIFontWeightMedium, YES);
    _detailLabel.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    _detailLabel.text = item.detail;
    _detailLabel.numberOfLines = 2;
    _detailLabel.userInteractionEnabled = NO;
    [_detailLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    _checkView = [UIImageView new];
    _checkView.translatesAutoresizingMaskIntoConstraints = NO;
    _checkView.contentMode = UIViewContentModeScaleAspectFit;
    _checkView.userInteractionEnabled = NO;

    [self addSubview:_badgeView];
    [self addSubview:_titleLabel];
    [self addSubview:_detailLabel];
    [self addSubview:_checkView];

    [NSLayoutConstraint activateConstraints:@[
        [_badgeView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14.0],
        [_badgeView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_badgeView.widthAnchor constraintEqualToConstant:29.0],
        [_badgeView.heightAnchor constraintEqualToConstant:29.0],

        [_checkView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-14.0],
        [_checkView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_checkView.widthAnchor constraintEqualToConstant:24.0],
        [_checkView.heightAnchor constraintEqualToConstant:24.0],

        [_titleLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:13.0],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:_badgeView.trailingAnchor constant:12.0],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_checkView.leadingAnchor constant:-10.0],

        [_detailLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:2.0],
        [_detailLabel.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
        [_detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_checkView.leadingAnchor constant:-10.0],
        [_detailLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-13.0],
    ]];

    [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];
    [self refreshState];
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    if (!self.item.available) return;
    self.backgroundColor = highlighted ? [UIColor colorWithWhite:1.0 alpha:0.06] : UIColor.clearColor;
}

- (void)refreshState {
    BOOL avail = self.item.available;
    BOOL sel = avail && self.item.selected;
    self.enabled = avail;
    self.alpha = avail ? 1.0 : 0.45;
    _titleLabel.text = self.item.title;
    _detailLabel.text = self.item.detail;

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:21.0 weight:UIImageSymbolWeightMedium];
    if (sel) {
        _checkView.image = [UIImage systemImageNamed:@"checkmark.circle.fill" withConfiguration:cfg];
        _checkView.tintColor = SGGreen();
    } else {
        _checkView.image = [UIImage systemImageNamed:@"circle" withConfiguration:cfg];
        _checkView.tintColor = [UIColor colorWithWhite:0.42 alpha:1.0];
    }
}

- (void)handleTap {
    if (!self.item.available) return;
    SGPlayFeedback(SGFeedbackToggle);
    self.item.selected = !self.item.selected;
    [self refreshState];
    if (self.onToggle) self.onToggle(self.item);
}

@end

#pragma mark - Unified Inspection Sheet Controller

@implementation SGBackupInspectionSheetController {
    SGBackupSheetMode _mode;
    NSArray<SGBackupCategoryItem *> *_items;
    NSString *_sourceBadge;
    NSString *_subtitleText;
    NSString *_metaNote;
    BOOL _inspecting;
    BOOL _working;
    SGBackupConflictMode _conflictMode;

    UIScrollView *_scrollView;
    UIStackView *_stack;
    UILabel *_titleLabel;
    UILabel *_subtitleLabel;
    UIView *_sourcePill;
    UILabel *_sourcePillLabel;
    UIButton *_closeButton;

    UIActivityIndicatorView *_inspectSpinner;
    UILabel *_inspectLabel;

    UIView *_categoriesHeaderRow;
    UIButton *_selectAllButton;
    UIView *_categoriesCard;
    UIStackView *_categoriesStack;
    NSMutableArray<SGBackupCategoryRowControl *> *_rowControls;

    UIView *_conflictCard;
    UISegmentedControl *_conflictSegment;
    UILabel *_conflictNoteLabel;

    UILabel *_metaNoteLabel;

    UIVisualEffectView *_footerGlass;
    UIButton *_primaryButton;
    UIActivityIndicatorView *_workSpinner;
}

- (instancetype)initWithMode:(SGBackupSheetMode)mode {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    _mode = mode;
    _conflictMode = SGBackupConflictModeMerge;
    _rowControls = [NSMutableArray array];
    self.modalPresentationStyle = UIModalPresentationPageSheet;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    return self;
}

static UIView *makeSheetCard(void) {
    UIView *v = [UIView new];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    v.backgroundColor = SGCardBackground();
    v.clipsToBounds = YES;
    v.layer.cornerRadius = 16.0;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.layer.borderWidth = 0.5;
    v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.09].CGColor;
    return v;
}

static UIView *makeSheetHairline(void) {
    UIView *sep = [UIView new];
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    sep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [sep.heightAnchor constraintEqualToConstant:0.5].active = YES;
    return sep;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = SGPageBackground();

    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
        sheet.preferredCornerRadius = 24.0;
    }

    [self buildHeader];
    [self buildScrollContent];
    [self buildFooterBar];
    [self applyDataToUI];
}

- (void)buildHeader {
    UIView *header = [UIView new];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:header];

    _titleLabel = [UILabel new];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.font = sheetFont(22.0, UIFontWeightBold, NO);
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.text = (_mode == SGBackupSheetModeExport) ? @"Export Backup" : @"Import Backup";

    _closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *closeCfg = [UIImageSymbolConfiguration configurationWithPointSize:22.0 weight:UIImageSymbolWeightMedium];
    [_closeButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill" withConfiguration:closeCfg] forState:UIControlStateNormal];
    _closeButton.tintColor = [UIColor colorWithWhite:0.55 alpha:1.0];
    [_closeButton addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];

    _sourcePill = [UIView new];
    _sourcePill.translatesAutoresizingMaskIntoConstraints = NO;
    _sourcePill.backgroundColor = [SGGreen() colorWithAlphaComponent:0.18];
    _sourcePill.layer.cornerRadius = 11.0;
    _sourcePill.layer.cornerCurve = kCACornerCurveContinuous;
    _sourcePill.layer.borderWidth = 0.5;
    _sourcePill.layer.borderColor = [SGGreen() colorWithAlphaComponent:0.40].CGColor;
    _sourcePill.hidden = YES;

    _sourcePillLabel = [UILabel new];
    _sourcePillLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _sourcePillLabel.font = sheetFont(12.0, UIFontWeightBold, YES);
    _sourcePillLabel.textColor = SGGreen();
    [_sourcePill addSubview:_sourcePillLabel];

    UIView *sourcePillRow = [UIView new];
    sourcePillRow.translatesAutoresizingMaskIntoConstraints = NO;
    sourcePillRow.hidden = YES;
    sourcePillRow.tag = 9003;
    [sourcePillRow addSubview:_sourcePill];
    [NSLayoutConstraint activateConstraints:@[
        [_sourcePill.topAnchor constraintEqualToAnchor:sourcePillRow.topAnchor],
        [_sourcePill.bottomAnchor constraintEqualToAnchor:sourcePillRow.bottomAnchor],
        [_sourcePill.leadingAnchor constraintEqualToAnchor:sourcePillRow.leadingAnchor],
        [_sourcePill.trailingAnchor constraintLessThanOrEqualToAnchor:sourcePillRow.trailingAnchor],
    ]];

    _subtitleLabel = [UILabel new];
    _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _subtitleLabel.font = sheetFont(13.0, UIFontWeightRegular, NO);
    _subtitleLabel.textColor = [UIColor colorWithWhite:0.64 alpha:1.0];
    _subtitleLabel.numberOfLines = 0;

    UIStackView *metaStack = [[UIStackView alloc] initWithArrangedSubviews:@[sourcePillRow, _subtitleLabel]];
    metaStack.translatesAutoresizingMaskIntoConstraints = NO;
    metaStack.axis = UILayoutConstraintAxisVertical;
    metaStack.alignment = UIStackViewAlignmentFill;
    metaStack.spacing = 8.0;

    [header addSubview:_titleLabel];
    [header addSubview:_closeButton];
    [header addSubview:metaStack];

    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:16.0],
        [header.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20.0],
        [header.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20.0],

        [_titleLabel.topAnchor constraintEqualToAnchor:header.topAnchor],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_closeButton.leadingAnchor constant:-10.0],

        [_closeButton.centerYAnchor constraintEqualToAnchor:_titleLabel.centerYAnchor],
        [_closeButton.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [_closeButton.widthAnchor constraintEqualToConstant:30.0],
        [_closeButton.heightAnchor constraintEqualToConstant:30.0],

        [_sourcePillLabel.topAnchor constraintEqualToAnchor:_sourcePill.topAnchor constant:4.0],
        [_sourcePillLabel.bottomAnchor constraintEqualToAnchor:_sourcePill.bottomAnchor constant:-4.0],
        [_sourcePillLabel.leadingAnchor constraintEqualToAnchor:_sourcePill.leadingAnchor constant:10.0],
        [_sourcePillLabel.trailingAnchor constraintEqualToAnchor:_sourcePill.trailingAnchor constant:-10.0],

        [metaStack.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:8.0],
        [metaStack.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
        [metaStack.trailingAnchor constraintEqualToAnchor:header.trailingAnchor],
        [metaStack.bottomAnchor constraintEqualToAnchor:header.bottomAnchor],
    ]];
    header.tag = 9001;
}

- (void)buildScrollContent {
    UIView *header = [self.view viewWithTag:9001];

    _scrollView = [UIScrollView new];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.alwaysBounceHorizontal = NO;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.contentInset = UIEdgeInsetsMake(12.0, 0.0, 120.0, 0.0);
    _scrollView.verticalScrollIndicatorInsets = UIEdgeInsetsMake(0.0, 0.0, 96.0, 0.0);
    SGApplyTopScrollEdgeEffect(_scrollView);
    [self.view addSubview:_scrollView];

    _stack = [UIStackView new];
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.alignment = UIStackViewAlignmentFill;
    _stack.spacing = 12.0;
    [_scrollView addSubview:_stack];

    [NSLayoutConstraint activateConstraints:@[
        [_scrollView.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:6.0],
        [_scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_stack.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [_stack.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor constant:18.0],
        [_stack.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor constant:-18.0],
        [_stack.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor constant:-16.0],
        [_stack.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor constant:-36.0],
    ]];

    // Inspecting spinner container
    UIStackView *loadingBox = [UIStackView new];
    loadingBox.translatesAutoresizingMaskIntoConstraints = NO;
    loadingBox.axis = UILayoutConstraintAxisVertical;
    loadingBox.alignment = UIStackViewAlignmentCenter;
    loadingBox.spacing = 10.0;
    loadingBox.layoutMargins = UIEdgeInsetsMake(36.0, 0.0, 36.0, 0.0);
    loadingBox.layoutMarginsRelativeArrangement = YES;
    loadingBox.tag = 9002;

    _inspectSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _inspectSpinner.color = UIColor.whiteColor;

    _inspectLabel = [UILabel new];
    _inspectLabel.font = sheetFont(13.5, UIFontWeightMedium, NO);
    _inspectLabel.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    _inspectLabel.text = @"Inspecting local Prism data…";

    [loadingBox addArrangedSubview:_inspectSpinner];
    [loadingBox addArrangedSubview:_inspectLabel];
    [_stack addArrangedSubview:loadingBox];

    // Categories header row ("DATA CATEGORIES" + Select All / Clear)
    _categoriesHeaderRow = [UIView new];
    _categoriesHeaderRow.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *catHdr = [UILabel new];
    catHdr.translatesAutoresizingMaskIntoConstraints = NO;
    catHdr.font = sheetFont(11.5, UIFontWeightBold, NO);
    catHdr.textColor = [UIColor colorWithWhite:0.58 alpha:1.0];
    catHdr.text = (_mode == SGBackupSheetModeExport) ? @"INCLUDE IN BACKUP" : @"SELECT DATA TO IMPORT";

    _selectAllButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _selectAllButton.translatesAutoresizingMaskIntoConstraints = NO;
    _selectAllButton.titleLabel.font = sheetFont(12.5, UIFontWeightSemibold, NO);
    [_selectAllButton setTitleColor:SGGreen() forState:UIControlStateNormal];
    [_selectAllButton addTarget:self action:@selector(toggleAllTapped) forControlEvents:UIControlEventTouchUpInside];

    [_categoriesHeaderRow addSubview:catHdr];
    [_categoriesHeaderRow addSubview:_selectAllButton];
    [NSLayoutConstraint activateConstraints:@[
        [catHdr.leadingAnchor constraintEqualToAnchor:_categoriesHeaderRow.leadingAnchor constant:4.0],
        [catHdr.topAnchor constraintEqualToAnchor:_categoriesHeaderRow.topAnchor constant:2.0],
        [catHdr.bottomAnchor constraintEqualToAnchor:_categoriesHeaderRow.bottomAnchor constant:-2.0],
        [_selectAllButton.trailingAnchor constraintEqualToAnchor:_categoriesHeaderRow.trailingAnchor constant:-4.0],
        [_selectAllButton.centerYAnchor constraintEqualToAnchor:catHdr.centerYAnchor],
    ]];
    [_stack addArrangedSubview:_categoriesHeaderRow];

    // Categories card
    _categoriesCard = makeSheetCard();
    _categoriesStack = [UIStackView new];
    _categoriesStack.translatesAutoresizingMaskIntoConstraints = NO;
    _categoriesStack.axis = UILayoutConstraintAxisVertical;
    _categoriesStack.alignment = UIStackViewAlignmentFill;
    [_categoriesCard addSubview:_categoriesStack];
    [NSLayoutConstraint activateConstraints:@[
        [_categoriesStack.topAnchor constraintEqualToAnchor:_categoriesCard.topAnchor],
        [_categoriesStack.leadingAnchor constraintEqualToAnchor:_categoriesCard.leadingAnchor],
        [_categoriesStack.trailingAnchor constraintEqualToAnchor:_categoriesCard.trailingAnchor],
        [_categoriesStack.bottomAnchor constraintEqualToAnchor:_categoriesCard.bottomAnchor],
    ]];
    [_stack addArrangedSubview:_categoriesCard];

    // Conflict Resolution Card (Import mode only, for Listening Stats & Lyrics Overrides/Offsets)
    _conflictCard = makeSheetCard();
    _conflictCard.hidden = YES;

    UILabel *conflictHdr = [UILabel new];
    conflictHdr.translatesAutoresizingMaskIntoConstraints = NO;
    conflictHdr.font = sheetFont(11.5, UIFontWeightBold, NO);
    conflictHdr.textColor = [UIColor colorWithWhite:0.60 alpha:1.0];
    conflictHdr.text = @"STATS & LYRICS IMPORT MODE";

    _conflictSegment = [[UISegmentedControl alloc] initWithItems:@[@"Merge (Safe)", @"Overwrite"]];
    _conflictSegment.translatesAutoresizingMaskIntoConstraints = NO;
    _conflictSegment.selectedSegmentIndex = _conflictMode;
    _conflictSegment.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    _conflictSegment.selectedSegmentTintColor = [SGGreen() colorWithAlphaComponent:0.24];
    [_conflictSegment setTitleTextAttributes:@{
        NSFontAttributeName: sheetFont(13.0, UIFontWeightSemibold, NO),
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.68 alpha:1.0],
    } forState:UIControlStateNormal];
    [_conflictSegment setTitleTextAttributes:@{
        NSFontAttributeName: sheetFont(13.0, UIFontWeightBold, NO),
        NSForegroundColorAttributeName: SGGreen(),
    } forState:UIControlStateSelected];
    [_conflictSegment addTarget:self action:@selector(conflictModeChanged:) forControlEvents:UIControlEventValueChanged];

    _conflictNoteLabel = [UILabel new];
    _conflictNoteLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _conflictNoteLabel.font = sheetFont(12.0, UIFontWeightRegular, NO);
    _conflictNoteLabel.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    _conflictNoteLabel.numberOfLines = 0;

    [_conflictCard addSubview:conflictHdr];
    [_conflictCard addSubview:_conflictSegment];
    [_conflictCard addSubview:_conflictNoteLabel];
    [NSLayoutConstraint activateConstraints:@[
        [conflictHdr.topAnchor constraintEqualToAnchor:_conflictCard.topAnchor constant:13.0],
        [conflictHdr.leadingAnchor constraintEqualToAnchor:_conflictCard.leadingAnchor constant:14.0],
        [conflictHdr.trailingAnchor constraintEqualToAnchor:_conflictCard.trailingAnchor constant:-14.0],

        [_conflictSegment.topAnchor constraintEqualToAnchor:conflictHdr.bottomAnchor constant:10.0],
        [_conflictSegment.leadingAnchor constraintEqualToAnchor:_conflictCard.leadingAnchor constant:14.0],
        [_conflictSegment.trailingAnchor constraintEqualToAnchor:_conflictCard.trailingAnchor constant:-14.0],
        [_conflictSegment.heightAnchor constraintEqualToConstant:34.0],

        [_conflictNoteLabel.topAnchor constraintEqualToAnchor:_conflictSegment.bottomAnchor constant:9.0],
        [_conflictNoteLabel.leadingAnchor constraintEqualToAnchor:_conflictCard.leadingAnchor constant:14.0],
        [_conflictNoteLabel.trailingAnchor constraintEqualToAnchor:_conflictCard.trailingAnchor constant:-14.0],
        [_conflictNoteLabel.bottomAnchor constraintEqualToAnchor:_conflictCard.bottomAnchor constant:-13.0],
    ]];
    [_stack addArrangedSubview:_conflictCard];

    _metaNoteLabel = [UILabel new];
    _metaNoteLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _metaNoteLabel.font = sheetFont(12.0, UIFontWeightRegular, NO);
    _metaNoteLabel.textColor = [UIColor colorWithWhite:0.54 alpha:1.0];
    _metaNoteLabel.numberOfLines = 0;
    _metaNoteLabel.textAlignment = NSTextAlignmentCenter;
    _metaNoteLabel.hidden = YES;
    [_stack addArrangedSubview:_metaNoteLabel];
}

- (void)buildFooterBar {
    _footerGlass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _footerGlass.translatesAutoresizingMaskIntoConstraints = NO;
    _footerGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self.view addSubview:_footerGlass];

    UIView *topLine = [UIView new];
    topLine.translatesAutoresizingMaskIntoConstraints = NO;
    topLine.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    [_footerGlass.contentView addSubview:topLine];

    _primaryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _primaryButton.translatesAutoresizingMaskIntoConstraints = NO;
    _primaryButton.backgroundColor = SGGreen();
    [_primaryButton setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    [_primaryButton setTitleColor:[UIColor colorWithWhite:0.0 alpha:0.45] forState:UIControlStateDisabled];
    _primaryButton.titleLabel.font = sheetFont(16.0, UIFontWeightBold, YES);
    _primaryButton.layer.cornerRadius = 15.0;
    _primaryButton.layer.cornerCurve = kCACornerCurveContinuous;
    [_primaryButton addTarget:self action:@selector(primaryTapped) forControlEvents:UIControlEventTouchUpInside];
    [_footerGlass.contentView addSubview:_primaryButton];

    _workSpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _workSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    _workSpinner.color = UIColor.blackColor;
    _workSpinner.hidesWhenStopped = YES;
    [_primaryButton addSubview:_workSpinner];

    [NSLayoutConstraint activateConstraints:@[
        [_footerGlass.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_footerGlass.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_footerGlass.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [topLine.topAnchor constraintEqualToAnchor:_footerGlass.contentView.topAnchor],
        [topLine.leadingAnchor constraintEqualToAnchor:_footerGlass.contentView.leadingAnchor],
        [topLine.trailingAnchor constraintEqualToAnchor:_footerGlass.contentView.trailingAnchor],
        [topLine.heightAnchor constraintEqualToConstant:0.5],

        [_primaryButton.topAnchor constraintEqualToAnchor:_footerGlass.contentView.topAnchor constant:12.0],
        [_primaryButton.leadingAnchor constraintEqualToAnchor:_footerGlass.contentView.leadingAnchor constant:18.0],
        [_primaryButton.trailingAnchor constraintEqualToAnchor:_footerGlass.contentView.trailingAnchor constant:-18.0],
        [_primaryButton.heightAnchor constraintEqualToConstant:50.0],
        [_primaryButton.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12.0],

        [_workSpinner.centerYAnchor constraintEqualToAnchor:_primaryButton.centerYAnchor],
        [_workSpinner.trailingAnchor constraintEqualToAnchor:_primaryButton.trailingAnchor constant:-18.0],
    ]];
}

#pragma mark - Public Configuration & State

- (void)configureWithItems:(NSArray<SGBackupCategoryItem *> *)items
               sourceBadge:(NSString *)sourceBadge
              subtitleText:(NSString *)subtitleText
                  metaNote:(NSString *)metaNote {
    _items = [items copy] ?: @[];
    _sourceBadge = [sourceBadge copy];
    _subtitleText = [subtitleText copy];
    _metaNote = [metaNote copy];
    _inspecting = NO;
    if (self.isViewLoaded) {
        [self applyDataToUI];
    }
}

- (void)setInspecting:(BOOL)inspecting {
    _inspecting = inspecting;
    if (self.isViewLoaded) {
        [self applyDataToUI];
    }
}

- (void)setWorking:(BOOL)working statusText:(NSString *)statusText {
    _working = working;
    self.modalInPresentation = working;
    if (!self.isViewLoaded) return;
    _closeButton.enabled = !working;
    _categoriesCard.userInteractionEnabled = !working;
    _conflictCard.userInteractionEnabled = !working;
    _selectAllButton.enabled = !working;
    if (working) {
        _primaryButton.enabled = NO;
        _primaryButton.alpha = 0.85;
        [_primaryButton setTitle:(statusText.length ? statusText : @"Working…") forState:UIControlStateNormal];
        [_workSpinner startAnimating];
    } else {
        [_workSpinner stopAnimating];
        [self updateSelectionDependentUI];
    }
}

- (void)applyDataToUI {
    UIView *loadingBox = [_stack viewWithTag:9002];
    loadingBox.hidden = !_inspecting;
    if (_inspecting) [_inspectSpinner startAnimating];
    else [_inspectSpinner stopAnimating];

    BOOL hasBadge = (_sourceBadge.length > 0);
    _sourcePill.hidden = !hasBadge;
    UIView *pillRow = [self.view viewWithTag:9003];
    pillRow.hidden = !hasBadge;
    _sourcePillLabel.text = _sourceBadge ?: @"";

    _subtitleLabel.text = _subtitleText.length
        ? _subtitleText
        : (_mode == SGBackupSheetModeExport
            ? @"Choose which categories to bundle into a portable prism-backup.json file."
            : @"Review detected categories before applying changes. Unchecked data is left untouched.");

    _categoriesHeaderRow.hidden = _inspecting;
    _categoriesCard.hidden = _inspecting;

    NSArray<UIView *> *oldRows = [_categoriesStack.arrangedSubviews copy];
    for (UIView *v in oldRows) {
        [_categoriesStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    [_rowControls removeAllObjects];

    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < _items.count; i++) {
        SGBackupCategoryItem *item = _items[i];
        if (i > 0) [_categoriesStack addArrangedSubview:makeSheetHairline()];
        SGBackupCategoryRowControl *ctrl = [[SGBackupCategoryRowControl alloc] initWithItem:item];
        ctrl.onToggle = ^(__unused SGBackupCategoryItem *toggled) {
            [weakSelf updateSelectionDependentUI];
        };
        [_rowControls addObject:ctrl];
        [_categoriesStack addArrangedSubview:ctrl];
    }

    _metaNoteLabel.hidden = (_inspecting || !_metaNote.length);
    _metaNoteLabel.text = _metaNote ?: @"";

    [self updateSelectionDependentUI];
}

- (SGBackupCategoryMask)selectedCategoryMask {
    SGBackupCategoryMask mask = SGBackupCategoryNone;
    for (SGBackupCategoryItem *item in _items) {
        if (item.available && item.selected) mask |= item.category;
    }
    return mask;
}

- (void)updateSelectionDependentUI {
    NSUInteger availableCount = 0;
    NSUInteger selectedCount = 0;
    BOOL mergeableSelected = NO;

    for (SGBackupCategoryItem *item in _items) {
        if (!item.available) continue;
        availableCount++;
        if (item.selected) {
            selectedCount++;
            if (item.category == SGBackupCategoryListeningStats ||
                item.category == SGBackupCategoryLyricsOverrides) {
                mergeableSelected = YES;
            }
        }
    }

    _selectAllButton.hidden = (_inspecting || availableCount < 2);
    [_selectAllButton setTitle:(selectedCount == availableCount ? @"Clear All" : @"Select All")
                      forState:UIControlStateNormal];

    BOOL showConflict = (!_inspecting && _mode == SGBackupSheetModeImport && mergeableSelected);
    _conflictCard.hidden = !showConflict;
    if (showConflict) {
        if (_conflictMode == SGBackupConflictModeMerge) {
            _conflictNoteLabel.text = @"Merge safely preserves your existing Listening Stats and Lyrics Overrides/Offsets while adding non-duplicate entries from this backup.";
        } else {
            _conflictNoteLabel.text = @"Overwrite replaces your existing Listening Stats and/or Lyrics Overrides/Offsets (only for checked categories) with this backup's data.";
        }
    }

    if (!_working) {
        BOOL canConfirm = (!_inspecting && selectedCount > 0);
        _primaryButton.enabled = canConfirm;
        _primaryButton.alpha = canConfirm ? 1.0 : 0.38;
        NSString *verb = (_mode == SGBackupSheetModeExport) ? @"Export" : @"Import";
        NSString *btnTitle = canConfirm
            ? [NSString stringWithFormat:@"%@ Selected (%lu %@)",
               verb, (unsigned long)selectedCount, selectedCount == 1 ? @"Category" : @"Categories"]
            : [NSString stringWithFormat:@"Select a Category to %@", verb];
        [_primaryButton setTitle:btnTitle forState:UIControlStateNormal];
    }
}

#pragma mark - Actions

- (void)closeTapped {
    if (_working) return;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)toggleAllTapped {
    if (_working) return;
    SGPlayFeedback(SGFeedbackToggle);
    BOOL allSelected = YES;
    for (SGBackupCategoryItem *item in _items) {
        if (item.available && !item.selected) { allSelected = NO; break; }
    }
    BOOL next = !allSelected;
    for (SGBackupCategoryItem *item in _items) {
        if (item.available) item.selected = next;
    }
    for (SGBackupCategoryRowControl *ctrl in _rowControls) {
        [ctrl refreshState];
    }
    [self updateSelectionDependentUI];
}

- (void)conflictModeChanged:(UISegmentedControl *)sender {
    SGPlayFeedback(SGFeedbackToggle);
    _conflictMode = (sender.selectedSegmentIndex == 1)
        ? SGBackupConflictModeOverwrite
        : SGBackupConflictModeMerge;
    [self updateSelectionDependentUI];
}

- (void)primaryTapped {
    if (_working || _inspecting) return;
    SGBackupCategoryMask mask = [self selectedCategoryMask];
    if (mask == SGBackupCategoryNone) return;
    SGPlayFeedback(SGFeedbackAdd);
    if (self.onConfirm) {
        self.onConfirm(mask, _conflictMode, self);
    }
}

@end

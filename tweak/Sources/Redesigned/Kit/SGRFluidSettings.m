#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "SGRFluidArtwork.h"
#import "SGRBridges.h"
#import "SGRTokens.h"

#pragma mark - Helpers

static UIColor *contrastTintOn(UIColor *bg) {
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![bg getRed:&r green:&g blue:&b alpha:&a]) return UIColor.whiteColor;
    double luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    return luma > 0.56 ? UIColor.blackColor : UIColor.whiteColor;
}

static void refreshModPagesIn(UIViewController *vc) {
    if (!vc) return;
    if ([vc isKindOfClass:SGModPage.class]) {
        [((SGModPage *)vc).tableView reloadData];
    }
    for (UIViewController *child in vc.childViewControllers) refreshModPagesIn(child);
}

static void refreshEnclosingModPage(UIView *view) {
    for (UIResponder *r = view; r; r = r.nextResponder) {
        if ([r isKindOfClass:SGModPage.class]) {
            [((SGModPage *)r).tableView reloadData];
            return;
        }
    }
}

#pragma mark - 4 Live-Preview Preset Cards

@interface SGRFluidPresetCard : UIControl
@property (nonatomic, readonly) SGRFluidPreset preset;
@property (nonatomic) BOOL chosen;
- (void)updateArtwork:(UIImage *)image identity:(NSString *)identity;
@end

@implementation SGRFluidPresetCard {
    UIView *_previewBox;
    SGRFluidArtworkView *_fluid;
    UIImageView *_miniCover;
    UIImageView *_miniPlaceholder;
    UIView *_titleBar;
    UIView *_artistBar;
    UIView *_badge;
    UIImageView *_badgeCheck;
    UILabel *_nameLabel;
}

- (instancetype)initWithPreset:(SGRFluidPreset)preset {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _preset = preset;

    _previewBox = [UIView new];
    _previewBox.userInteractionEnabled = NO;
    _previewBox.clipsToBounds = YES;
    _previewBox.layer.cornerRadius = 13;
    _previewBox.layer.cornerCurve = kCACornerCurveContinuous;
    _previewBox.layer.borderWidth = 1.0;
    _previewBox.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    [self addSubview:_previewBox];

    _fluid = [[SGRFluidArtworkView alloc] initWithFrame:CGRectZero];
    _fluid.usesStoredParams = NO;
    _fluid.params = SGRFluidPresetParams(preset);
    _fluid.ignoresMotionToggle = YES;
    _fluid.activePreferredFPS = 20;
    [_previewBox addSubview:_fluid];

    // Miniature Now Playing card silhouette over the live fluid shader.
    _miniCover = [UIImageView new];
    _miniCover.contentMode = UIViewContentModeScaleAspectFill;
    _miniCover.clipsToBounds = YES;
    _miniCover.backgroundColor = [UIColor colorWithWhite:1 alpha:0.18];
    _miniCover.layer.cornerRadius = 5;
    _miniCover.layer.cornerCurve = kCACornerCurveContinuous;
    _miniCover.layer.borderWidth = 0.5;
    _miniCover.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.28].CGColor;
    [_previewBox addSubview:_miniCover];

    UIImageSymbolConfiguration *noteCfg = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
    _miniPlaceholder = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"music.note" withConfiguration:noteCfg]];
    _miniPlaceholder.contentMode = UIViewContentModeCenter;
    _miniPlaceholder.tintColor = [UIColor colorWithWhite:1 alpha:0.75];
    [_miniCover addSubview:_miniPlaceholder];

    _titleBar = [UIView new];
    _titleBar.backgroundColor = [UIColor colorWithWhite:1 alpha:0.72];
    _titleBar.layer.cornerRadius = 1.5;
    [_previewBox addSubview:_titleBar];

    _artistBar = [UIView new];
    _artistBar.backgroundColor = [UIColor colorWithWhite:1 alpha:0.42];
    _artistBar.layer.cornerRadius = 1.5;
    [_previewBox addSubview:_artistBar];

    _badge = [UIView new];
    _badge.layer.cornerRadius = 9;
    _badge.hidden = YES;
    [_previewBox addSubview:_badge];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:9 weight:UIImageSymbolWeightBold];
    _badgeCheck = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:cfg]];
    _badgeCheck.contentMode = UIViewContentModeCenter;
    [_badge addSubview:_badgeCheck];

    _nameLabel = [UILabel new];
    _nameLabel.text = SGRFluidPresetName(preset);
    _nameLabel.textAlignment = NSTextAlignmentCenter;
    _nameLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    _nameLabel.textColor = SGRSecondary();
    _nameLabel.adjustsFontSizeToFitWidth = YES;
    _nameLabel.minimumScaleFactor = 0.78;
    _nameLabel.userInteractionEnabled = NO;
    [self addSubview:_nameLabel];

    NSString *identity = nil;
    UIImage *art = SGRNowPlayingArtwork(NULL, &identity);
    [self updateArtwork:art identity:identity];
    return self;
}

- (void)updateArtwork:(UIImage *)image identity:(NSString *)identity {
    _miniCover.image = image;
    _miniPlaceholder.hidden = (image != nil);
    [_fluid setArtwork:image identity:identity animated:NO];
}

- (void)setChosen:(BOOL)chosen {
    _chosen = chosen;
    UIColor *accent = SGRAccent();
    _previewBox.layer.borderWidth = chosen ? 2.5 : 1.0;
    _previewBox.layer.borderColor = chosen ? accent.CGColor : [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    _badge.hidden = !chosen;
    _badge.backgroundColor = accent;
    _badgeCheck.tintColor = contrastTintOn(accent);
    _nameLabel.font = [UIFont systemFontOfSize:11.5 weight:chosen ? UIFontWeightSemibold : UIFontWeightMedium];
    _nameLabel.textColor = chosen ? UIColor.whiteColor : SGRSecondary();
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    SGRAnimate(SGRMotionPress, ^{
        self->_previewBox.transform = highlighted ? CGAffineTransformMakeScale(0.95, 0.95) : CGAffineTransformIdentity;
    }, nil);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat labelH = 18;
    CGFloat boxH = MAX(40, h - labelH - 6);

    CGRect boxFrame = CGRectMake(0, 0, w, boxH);
    if (!CGRectEqualToRect(_previewBox.frame, boxFrame)) _previewBox.frame = boxFrame;
    if (!CGRectEqualToRect(_fluid.frame, _previewBox.bounds)) _fluid.frame = _previewBox.bounds;

    CGFloat coverSide = round(MIN(w * 0.48, boxH * 0.36));
    CGFloat coverY = round(boxH * 0.24);
    CGRect coverFrame = CGRectMake(round((w - coverSide) / 2.0), coverY, coverSide, coverSide);
    if (!CGRectEqualToRect(_miniCover.frame, coverFrame)) _miniCover.frame = coverFrame;
    if (!CGRectEqualToRect(_miniPlaceholder.frame, _miniCover.bounds)) _miniPlaceholder.frame = _miniCover.bounds;

    CGFloat barW = round(w * 0.56);
    CGRect titleFrame = CGRectMake(round((w - barW) / 2.0), CGRectGetMaxY(_miniCover.frame) + 9, barW, 3);
    if (!CGRectEqualToRect(_titleBar.frame, titleFrame)) _titleBar.frame = titleFrame;
    CGFloat subW = round(w * 0.36);
    CGRect artistFrame = CGRectMake(round((w - subW) / 2.0), CGRectGetMaxY(_titleBar.frame) + 4, subW, 3);
    if (!CGRectEqualToRect(_artistBar.frame, artistFrame)) _artistBar.frame = artistFrame;

    CGRect badgeFrame = CGRectMake(w - 24, 6, 18, 18);
    if (!CGRectEqualToRect(_badge.frame, badgeFrame)) _badge.frame = badgeFrame;
    if (!CGRectEqualToRect(_badgeCheck.frame, _badge.bounds)) _badgeCheck.frame = _badge.bounds;

    CGRect nameFrame = CGRectMake(0, boxH + 6, w, labelH);
    if (!CGRectEqualToRect(_nameLabel.frame, nameFrame)) _nameLabel.frame = nameFrame;
}

@end

@interface SGRFluidPresetPickerView : UIView
@end

@implementation SGRFluidPresetPickerView {
    NSArray<SGRFluidPresetCard *> *_cards;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;

    NSMutableArray<SGRFluidPresetCard *> *built = [NSMutableArray arrayWithCapacity:4];
    NSArray<NSNumber *> *presets = @[
        @(SGRFluidPresetAppleMusic),
        @(SGRFluidPresetDefault),
        @(SGRFluidPresetSoft),
        @(SGRFluidPresetVivid),
    ];
    for (NSNumber *num in presets) {
        SGRFluidPresetCard *card = [[SGRFluidPresetCard alloc] initWithPreset:(SGRFluidPreset)num.integerValue];
        [card addTarget:self action:@selector(cardTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:card];
        [built addObject:card];
    }
    _cards = built;

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(syncSelection)
                                               name:SGRFluidArtworkSettingsDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(artworkChanged)
                                               name:SGRNowPlayingArtworkDidChangeNotification
                                             object:nil];
    [self syncSelection];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)syncSelection {
    SGRFluidPreset current = SGRCurrentFluidPreset();
    for (SGRFluidPresetCard *card in _cards) {
        card.chosen = (card.preset == current);
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self artworkChanged];
}

- (void)artworkChanged {
    if (!self.window || SGAppIsBackgrounded()) return;
    NSString *identity = nil;
    UIImage *art = SGRNowPlayingArtwork(NULL, &identity);
    for (SGRFluidPresetCard *card in _cards) {
        [card updateArtwork:art identity:identity];
    }
}

- (void)cardTapped:(SGRFluidPresetCard *)card {
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
    SGRApplyFluidPreset(card.preset);
    [self syncSelection];
    refreshEnclosingModPage(self);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat padX = 14, padTop = 12, padBottom = 10, gap = 10;
    CGFloat count = (CGFloat)_cards.count;
    CGFloat cardW = floor((w - padX * 2 - gap * (count - 1)) / count);
    CGFloat cardH = MAX(60, h - padTop - padBottom);
    CGFloat x = padX;
    for (SGRFluidPresetCard *card in _cards) {
        card.frame = CGRectMake(x, padTop, cardW, cardH);
        x += cardW + gap;
    }
}

@end

#pragma mark - Fine-Tune Bottom Sheet ("Fluid artwork")

@interface SGRFluidSliderControl : UIView
@property (nonatomic, copy) NSString *key;
@property (nonatomic) double minVal, maxVal, step;
@property (nonatomic) BOOL isIntegerValue;
@property (nonatomic, readonly) UISlider *slider;
@property (nonatomic, copy) void (^onChange)(double value);
- (instancetype)initWithTitle:(NSString *)title key:(NSString *)key min:(double)min max:(double)max step:(double)step integerValue:(BOOL)isInt;
- (void)setValue:(double)value animated:(BOOL)animated;
@end

@implementation SGRFluidSliderControl {
    UILabel *_titleLabel;
    UILabel *_valueLabel;
    UISlider *_slider;
    double _shown;
}

- (instancetype)initWithTitle:(NSString *)title key:(NSString *)key min:(double)min max:(double)max step:(double)step integerValue:(BOOL)isInt {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _key = [key copy];
    _minVal = min;
    _maxVal = max;
    _step = step;
    _isIntegerValue = isInt;

    _titleLabel = [UILabel new];
    _titleLabel.text = title;
    _titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    [self addSubview:_titleLabel];

    _valueLabel = [UILabel new];
    _valueLabel.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold]);
    _valueLabel.textColor = SGRSecondary();
    _valueLabel.textAlignment = NSTextAlignmentRight;
    [self addSubview:_valueLabel];

    _slider = [UISlider new];
    _slider.minimumValue = (float)min;
    _slider.maximumValue = (float)max;
    _slider.minimumTrackTintColor = SGRAccent();
    _slider.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:0.18];
    [_slider addTarget:self action:@selector(sliderMoved) forControlEvents:UIControlEventValueChanged];
    [_slider addTarget:self action:@selector(sliderReleased) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self addSubview:_slider];
    return self;
}

- (UISlider *)slider { return _slider; }

- (double)snap:(double)v {
    if (_step > 0) v = _minVal + round((v - _minVal) / _step) * _step;
    return fmin(_maxVal, fmax(_minVal, v));
}

- (void)updateReadout:(double)v {
    if (_isIntegerValue) {
        _valueLabel.text = [NSString stringWithFormat:@"%ld", (long)llround(v)];
    } else {
        _valueLabel.text = [NSString stringWithFormat:@"%ld%%", (long)llround(v * 100.0)];
    }
}

- (void)setValue:(double)value animated:(BOOL)animated {
    _shown = [self snap:value];
    [_slider setValue:(float)_shown animated:animated];
    [self updateReadout:_shown];
}

- (void)sliderMoved {
    double v = [self snap:_slider.value];
    if (fabs(v - _shown) < 1e-4) return;
    _shown = v;
    [self updateReadout:v];
    if (_onChange) _onChange(v);
}

- (void)sliderReleased {
    [_slider setValue:(float)_shown animated:YES];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    _titleLabel.frame = CGRectMake(16, 10, w - 110, 20);
    _valueLabel.frame = CGRectMake(w - 94, 10, 78, 20);
    _slider.frame = CGRectMake(16, 32, w - 32, 28);
}

@end

@interface SGRFluidFineTuneController : UIViewController
@property (nonatomic, copy) void (^onDismiss)(void);
- (void)updateTag;
@end

@implementation SGRFluidFineTuneController {
    UIVisualEffectView *_backdrop;
    UIView *_header;
    UIButton *_resetButton;
    UILabel *_titleLabel;
    UIButton *_doneButton;
    UIScrollView *_scroll;
    UIView *_previewWrap;
    SGRFluidArtworkView *_previewFluid;
    UILabel *_previewTag;
    UIView *_card;
    NSArray<SGRFluidSliderControl *> *_sliders;
    NSMutableArray<UIView *> *_hairlines;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.06 blue:0.07 alpha:0.96];

    _backdrop = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    _backdrop.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _backdrop.frame = self.view.bounds;
    _backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_backdrop];

    _header = [UIView new];
    [self.view addSubview:_header];

    _resetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_resetButton setTitle:@"Reset" forState:UIControlStateNormal];
    _resetButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [_resetButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _resetButton.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    _resetButton.layer.cornerRadius = 16;
    _resetButton.layer.cornerCurve = kCACornerCurveContinuous;
    [_resetButton addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
    [_header addSubview:_resetButton];

    _titleLabel = [UILabel new];
    _titleLabel.text = @"Fluid artwork";
    _titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    [_header addSubview:_titleLabel];

    UIColor *accent = SGRAccent();
    _doneButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold];
    [_doneButton setImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:cfg] forState:UIControlStateNormal];
    _doneButton.tintColor = contrastTintOn(accent);
    _doneButton.backgroundColor = accent;
    _doneButton.layer.cornerRadius = 17;
    _doneButton.accessibilityLabel = @"Done";
    [_doneButton addTarget:self action:@selector(doneTapped) forControlEvents:UIControlEventTouchUpInside];
    [_header addSubview:_doneButton];

    _scroll = [UIScrollView new];
    _scroll.showsVerticalScrollIndicator = NO;
    [self.view addSubview:_scroll];

    _previewWrap = [UIView new];
    _previewWrap.clipsToBounds = YES;
    _previewWrap.layer.cornerRadius = 16;
    _previewWrap.layer.cornerCurve = kCACornerCurveContinuous;
    _previewWrap.layer.borderWidth = 0.5;
    _previewWrap.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    [_scroll addSubview:_previewWrap];

    _previewFluid = [[SGRFluidArtworkView alloc] initWithFrame:CGRectZero];
    _previewFluid.usesStoredParams = YES;
    _previewFluid.tracksNowPlayingArtwork = YES;
    _previewFluid.ignoresMotionToggle = YES;
    _previewFluid.isFullscreenOverlay = YES;
    _previewFluid.activePreferredFPS = 24;
    [_previewWrap addSubview:_previewFluid];

    NSString *identity = nil;
    UIImage *art = SGRNowPlayingArtwork(NULL, &identity);
    [_previewFluid setArtwork:art identity:identity animated:NO];

    _previewTag = [UILabel new];
    _previewTag.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    _previewTag.textColor = [UIColor colorWithWhite:1 alpha:0.92];
    _previewTag.textAlignment = NSTextAlignmentCenter;
    _previewTag.layer.shadowColor = UIColor.blackColor.CGColor;
    _previewTag.layer.shadowOffset = CGSizeMake(0, 1);
    _previewTag.layer.shadowRadius = 4;
    _previewTag.layer.shadowOpacity = 0.75;
    [_previewWrap addSubview:_previewTag];

    _card = [UIView new];
    _card.backgroundColor = SGCardBackground();
    _card.layer.cornerRadius = 16;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.clipsToBounds = YES;
    [_scroll addSubview:_card];

    SGRFluidSliderControl *(^makeSlider)(NSString *, NSString *, double, double, double, BOOL) =
    ^SGRFluidSliderControl *(NSString *title, NSString *key, double min, double max, double step, BOOL isInt) {
        SGRFluidSliderControl *ctrl = [[SGRFluidSliderControl alloc] initWithTitle:title key:key min:min max:max step:step integerValue:isInt];
        __weak SGRFluidFineTuneController *weakSelf = self;
        ctrl.onChange = ^(double val) {
            SGRSetFluidParam(key, val);
            [weakSelf updateTag];
        };
        [self->_card addSubview:ctrl];
        return ctrl;
    };

    _sliders = @[
        makeSlider(@"Speed",      SGRKeyFluidSpeed,      0.15, 3.00, 0.05, NO),
        makeSlider(@"Warp",       SGRKeyFluidWarp,       0.00, 2.00, 0.05, NO),
        makeSlider(@"Grain",      SGRKeyFluidGrain,      0.00, 2.00, 0.05, NO),
        makeSlider(@"Blur",       SGRKeyFluidBlur,       0.00, 25.0, 1.00, YES),
        makeSlider(@"Saturation", SGRKeyFluidSaturation, 0.50, 3.00, 0.05, NO),
        makeSlider(@"Brightness", SGRKeyFluidBrightness, 0.50, 1.50, 0.05, NO),
    ];

    _hairlines = [NSMutableArray array];
    for (NSUInteger i = 0; i + 1 < _sliders.count; i++) {
        UIView *line = [UIView new];
        line.backgroundColor = SGRHairline();
        [_card addSubview:line];
        [_hairlines addObject:line];
    }

    [self syncSlidersAnimated:NO];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self syncSlidersAnimated:NO];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if ((self.isBeingDismissed || !self.presentingViewController) && _onDismiss) {
        void (^done)(void) = _onDismiss;
        _onDismiss = nil;
        done();
    }
}

- (void)updateTag {
    NSString *presetName = SGRFluidPresetName(SGRCurrentFluidPreset());
    _previewTag.text = SGRFluidParamsAreCustomized()
        ? [NSString stringWithFormat:@"%@ · CUSTOM", presetName.uppercaseString]
        : [NSString stringWithFormat:@"%@ PRESET", presetName.uppercaseString];
}

- (void)syncSlidersAnimated:(BOOL)animated {
    SGRFluidParams p = SGRCurrentFluidParams();
    double vals[6] = { p.speed, p.warp, p.grain, p.blur, p.saturation, p.brightness };
    for (NSUInteger i = 0; i < _sliders.count; i++) {
        [_sliders[i] setValue:vals[i] animated:animated];
    }
    [self updateTag];
}

- (void)resetTapped {
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];
    SGRResetFluidParamsToPreset();
    [self syncSlidersAnimated:YES];
}

- (void)doneTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    CGFloat topPad = 14;
    CGFloat headerH = 44;
    _header.frame = CGRectMake(0, topPad, w, headerH);
    _resetButton.frame = CGRectMake(16, 6, 70, 32);
    _doneButton.frame = CGRectMake(w - 16 - 34, 5, 34, 34);
    _titleLabel.frame = CGRectMake(94, 0, w - 188, headerH);

    CGFloat scrollY = CGRectGetMaxY(_header.frame) + 8;
    _scroll.frame = CGRectMake(0, scrollY, w, MAX(100, h - scrollY));

    CGFloat margin = 16;
    CGFloat contentW = w - margin * 2;
    CGFloat previewH = 74;
    _previewWrap.frame = CGRectMake(margin, 4, contentW, previewH);
    _previewFluid.frame = _previewWrap.bounds;
    _previewTag.frame = CGRectMake(12, previewH - 22, contentW - 24, 16);

    CGFloat rowH = 64;
    CGFloat cardY = CGRectGetMaxY(_previewWrap.frame) + 14;
    _card.frame = CGRectMake(margin, cardY, contentW, rowH * _sliders.count);

    for (NSUInteger i = 0; i < _sliders.count; i++) {
        _sliders[i].frame = CGRectMake(0, i * rowH, contentW, rowH);
        if (i < _hairlines.count) {
            _hairlines[i].frame = CGRectMake(16, (i + 1) * rowH - 0.5, contentW - 16, 0.5);
        }
    }
    _scroll.contentSize = CGSizeMake(w, CGRectGetMaxY(_card.frame) + MAX(24, self.view.safeAreaInsets.bottom + 16));
}

@end

void SGRPresentFluidFineTuneSheet(UIViewController *presenter, void (^onDismiss)(void)) {
    if (!presenter) return;
    SGRFluidFineTuneController *sheetVC = [SGRFluidFineTuneController new];
    sheetVC.onDismiss = onDismiss;
    sheetVC.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = sheetVC.sheetPresentationController;
    if (sheet) {
        if (@available(iOS 16.0, *)) {
            UISheetPresentationControllerDetent *fit = [UISheetPresentationControllerDetent customDetentWithIdentifier:@"prism.fluid" resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> ctx) {
                return MIN(566.0, ctx.maximumDetentValue * 0.90);
            }];
            sheet.detents = @[fit, UISheetPresentationControllerDetent.largeDetent];
        } else {
            sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        }
        sheet.prefersGrabberVisible = YES;
        sheet.preferredCornerRadius = 28;
    }
    [presenter presentViewController:sheetVC animated:YES completion:nil];
}

#pragma mark - Settings Section & Dedicated Page

SGModSection *SGRFluidMotionSection(BOOL includeToggle) {
    NSMutableArray<SGModRow *> *rows = [NSMutableArray array];

    if (includeToggle) {
        SGModRow *toggle = SGWithSymbol(SGSwitchRow(@"Fluid Background", @"Animated color field behind Now Playing and Lyrics", SGRKeyPlayerMotion), @"sparkles");
        toggle.changed = ^(__unused BOOL on) {
            [NSNotificationCenter.defaultCenter postNotificationName:SGRFluidArtworkSettingsDidChangeNotification object:nil];
        };
        [rows addObject:toggle];
    }

    SGModRow *pickerRow = [SGModRow new];
    pickerRow.customView = [[SGRFluidPresetPickerView alloc] initWithFrame:CGRectZero];
    pickerRow.customHeight = 152;
    [rows addObject:pickerRow];

    SGModRow *fineTune = SGWithSymbol(SGActionRow(@"Fine-Tune", nil, ^{
        UIViewController *top = SGTopController();
        SGRPresentFluidFineTuneSheet(top, ^{
            refreshModPagesIn(top);
        });
    }), @"slider.horizontal.3");
    fineTune.disclosure = YES;
    fineTune.value = ^NSString *{
        NSString *name = SGRFluidPresetName(SGRCurrentFluidPreset());
        return SGRFluidParamsAreCustomized() ? [name stringByAppendingString:@" · Custom"] : name;
    };
    [rows addObject:fineTune];

    return SGNotedSection(@"Presets & Motion", rows, @"Automatically reduces frame rate in Low Power Mode or under thermal load.");
}

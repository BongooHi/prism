// Dedicated Live Resource Monitor page hosted inside Prism's Diagnostics tab.
// Master toggle is OFF by default with strictly zero timers, Mach samplers, or overlays running.
#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Shared/Haptics/Haptics.h"
#import "ResourceMonitor.h"
#import "SGResourceSampler.h"
#import "SGResourcePiP.h"

NSNotificationName const SGResourceMonitorStateDidChangeNotification = @"spotifyglass.diagnostics.resourceMonitor.stateDidChange";

BOOL SGResourceMonitorEnabled(void) {
    return SGFlag(SGKeyResourceMonitorEnabled, NO);
}

void SGSetResourceMonitorEnabled(BOOL on) {
    SGSetEnabled(SGKeyResourceMonitorEnabled, on);
    if (!on) {
        SGSetEnabled(SGKeyResourceMonitorPiPEnabled, NO);
    }
    [[SGResourcePiPController shared] syncVisibility];
    [[SGResourceSampler shared] refreshActivationState];
    [NSNotificationCenter.defaultCenter postNotificationName:SGResourceMonitorStateDidChangeNotification object:nil];
}

BOOL SGResourceMonitorPiPEnabled(void) {
    return SGResourceMonitorEnabled() && SGFlag(SGKeyResourceMonitorPiPEnabled, NO);
}

void SGSetResourceMonitorPiPEnabled(BOOL on) {
    if (on && !SGResourceMonitorEnabled()) {
        SGSetEnabled(SGKeyResourceMonitorEnabled, YES);
    }
    SGSetEnabled(SGKeyResourceMonitorPiPEnabled, on);
    [[SGResourcePiPController shared] syncVisibility];
    [[SGResourceSampler shared] refreshActivationState];
    [NSNotificationCenter.defaultCenter postNotificationName:SGResourceMonitorStateDidChangeNotification object:nil];
}

BOOL SGResourceMonitorNormalizedCPU(void) {
    return SGFlag(SGKeyResourceMonitorNormCPU, YES);
}

void SGSetResourceMonitorNormalizedCPU(BOOL normalized) {
    SGSetEnabled(SGKeyResourceMonitorNormCPU, normalized);
    [NSNotificationCenter.defaultCenter postNotificationName:SGResourceMonitorStateDidChangeNotification object:nil];
}

NSString *SGResourceMonitorSummary(void) {
    if (!SGResourceMonitorEnabled()) return @"Off";
    return SGResourceMonitorPiPEnabled() ? @"On · PiP" : @"On";
}

// Unicode-safe character-boundary truncation (never slices multi-byte UTF-8 or formats via %s).
static NSString *truncateSafe(NSString *raw, NSUInteger maxChars) {
    if (!raw.length || maxChars == 0) return @"";
    if (raw.length <= maxChars) return raw;
    if (maxChars <= 1) return @"…";
    NSRange seq = [raw rangeOfComposedCharacterSequenceAtIndex:maxChars - 1];
    NSUInteger cut = seq.location;
    if (cut == 0) cut = maxChars - 1;
    return [[raw substringToIndex:cut] stringByAppendingString:@"…"];
}

static NSString *formatRAMBytes(unsigned long long bytes) {
    if (bytes == 0) return @"0 KB";
    if (bytes < 1024ULL * 1024ULL) {
        return [NSString stringWithFormat:@"%llu KB", MAX(1ULL, bytes / 1024ULL)];
    }
    return [NSString stringWithFormat:@"%.2f MB", (double)bytes / (1024.0 * 1024.0)];
}

#pragma mark - Full-Row Tappable Switch Row

@interface SGResourceSwitchRow : UIControl
@property (nonatomic, weak) UISwitch *toggleSwitch;
@end

@implementation SGResourceSwitchRow
- (instancetype)initWithTitle:(NSString *)title subtitle:(NSString *)subtitle toggle:(UISwitch *)sw {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = UIColor.clearColor;
    self.toggleSwitch = sw;

    UILabel *t = [UILabel new];
    t.translatesAutoresizingMaskIntoConstraints = NO;
    t.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightSemibold];
    t.textColor = UIColor.whiteColor;
    t.numberOfLines = 0;
    t.lineBreakMode = NSLineBreakByWordWrapping;
    t.text = title;
    t.userInteractionEnabled = NO;
    [t setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [t setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *sub = [UILabel new];
    sub.translatesAutoresizingMaskIntoConstraints = NO;
    sub.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    sub.textColor = [UIColor colorWithWhite:0.64 alpha:1.0];
    sub.numberOfLines = 0;
    sub.lineBreakMode = NSLineBreakByWordWrapping;
    sub.text = subtitle;
    sub.userInteractionEnabled = NO;
    [sub setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [sub setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    sw.translatesAutoresizingMaskIntoConstraints = NO;
    sw.onTintColor = SGGreen();
    [sw setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [sw setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    [self addSubview:t];
    [self addSubview:sub];
    [self addSubview:sw];

    [NSLayoutConstraint activateConstraints:@[
        [sw.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16.0],
        [sw.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

        [t.topAnchor constraintEqualToAnchor:self.topAnchor constant:13.0],
        [t.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16.0],
        [t.trailingAnchor constraintEqualToAnchor:sw.leadingAnchor constant:-12.0],

        [sub.topAnchor constraintEqualToAnchor:t.bottomAnchor constant:3.0],
        [sub.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16.0],
        [sub.trailingAnchor constraintEqualToAnchor:sw.leadingAnchor constant:-12.0],
        [sub.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-13.0],
    ]];

    [self addTarget:self action:@selector(handleRowTap) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? [UIColor colorWithWhite:1.0 alpha:0.06] : UIColor.clearColor;
}

- (void)handleRowTap {
    UISwitch *sw = self.toggleSwitch;
    if (!sw || !sw.enabled) return;
    [sw setOn:!sw.on animated:YES];
    [sw sendActionsForControlEvents:UIControlEventValueChanged];
}
@end

#pragma mark - Resource Monitor Page Controller

@interface SGResourceMonitorController : UIViewController
@end

@implementation SGResourceMonitorController {
    UIScrollView *_scroll;
    UIStackView *_stack;

    // Controls card
    UISwitch *_masterSwitch;
    UISwitch *_pipSwitch;
    UISwitch *_normCPUSwitch;
    UIButton *_pipStyleButton;
    UILabel *_idleBanner;

    // Live dashboard cards (hidden when OFF)
    UIView *_overviewCard;
    UILabel *_cpuVal;
    UILabel *_ramVal;
    UILabel *_thermalVal;
    UILabel *_fpsVal;
    UILabel *_cacheSubLabel;

    UIView *_subsystemsCard;
    UILabel *_subsystemsText;

    UIView *_threadsCard;
    UILabel *_threadsText;

    // Manual one-shot Hot Stack Snapshot card (hidden until user taps "Hot Stacks")
    UIView *_stacksCard;
    UILabel *_stacksText;
    NSString *_lastStacksReport;
    UIBarButtonItem *_stacksBarItem;
}

+ (void)initialize {
    if (self == SGResourceMonitorController.class) {
        SGRegisterPageClass(self);
    }
}

- (NSString *)spt_pageIdentifier {
    return @"spotifyglass.diagnostics.resourcemonitor";
}

- (NSURL *)spt_pageURI {
    return [NSURL URLWithString:@"spotify:internal:spotifyglass:diagnostics:resourcemonitor"];
}

static UIView *makeCard(void) {
    UIView *v = [UIView new];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    v.backgroundColor = [UIColor colorWithWhite:0x18 / 255.0 alpha:1.0];
    v.clipsToBounds = YES;
    v.layer.cornerRadius = 16.0;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.layer.borderWidth = 0.5;
    v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    return v;
}

static UILabel *makeSectionHeader(NSString *text) {
    UILabel *l = [UILabel new];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    l.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
    l.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
    l.text = text.uppercaseString;
    return l;
}

static UIView *makeTile(NSString *title, UILabel * __strong *valueOut) {
    UIView *tile = [UIView new];
    tile.translatesAutoresizingMaskIntoConstraints = NO;
    tile.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    tile.layer.cornerRadius = 12.0;
    tile.layer.cornerCurve = kCACornerCurveContinuous;

    UILabel *k = [UILabel new];
    k.translatesAutoresizingMaskIntoConstraints = NO;
    k.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    k.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
    k.text = title;

    UILabel *val = [UILabel new];
    val.translatesAutoresizingMaskIntoConstraints = NO;
    val.font = [UIFont monospacedDigitSystemFontOfSize:18.5 weight:UIFontWeightBold];
    val.textColor = UIColor.whiteColor;
    val.adjustsFontSizeToFitWidth = YES;
    val.minimumScaleFactor = 0.65;
    val.text = @"--";
    *valueOut = val;

    [tile addSubview:k];
    [tile addSubview:val];
    [NSLayoutConstraint activateConstraints:@[
        [k.topAnchor constraintEqualToAnchor:tile.topAnchor constant:10],
        [k.leadingAnchor constraintEqualToAnchor:tile.leadingAnchor constant:12],
        [k.trailingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:-12],
        [val.topAnchor constraintEqualToAnchor:k.bottomAnchor constant:4],
        [val.leadingAnchor constraintEqualToAnchor:tile.leadingAnchor constant:12],
        [val.trailingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:-12],
        [val.bottomAnchor constraintEqualToAnchor:tile.bottomAnchor constant:-10],
    ]];
    return tile;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.title = @"Resource Monitor";
    self.view.backgroundColor = SGPageBackground();
    self.navigationItem.backButtonDisplayMode = UINavigationItemBackButtonDisplayModeMinimal;
    UIBarButtonItem *copyItem = [[UIBarButtonItem alloc] initWithTitle:@"Copy"
                                                                 style:UIBarButtonItemStylePlain
                                                                target:self
                                                                action:@selector(copyReport)];
    _stacksBarItem = [[UIBarButtonItem alloc] initWithTitle:@"Hot Stacks"
                                                      style:UIBarButtonItemStylePlain
                                                     target:self
                                                     action:@selector(snapshotHotStacks)];
    self.navigationItem.rightBarButtonItems = @[copyItem, _stacksBarItem];

    _scroll = [UIScrollView new];
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.alwaysBounceVertical = YES;
    _scroll.alwaysBounceHorizontal = NO;
    _scroll.showsHorizontalScrollIndicator = NO;
    _scroll.contentInset = UIEdgeInsetsMake(12, 0, 112, 0);
    SGApplyTopScrollEdgeEffect(_scroll);
    [self.view addSubview:_scroll];

    _stack = [UIStackView new];
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.alignment = UIStackViewAlignmentFill;
    _stack.spacing = 14.0;
    [_scroll addSubview:_stack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_stack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor],
        [_stack.leadingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.leadingAnchor constant:16.0],
        [_stack.trailingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.trailingAnchor constant:-16.0],
        [_stack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-16.0],
        [_stack.widthAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.widthAnchor constant:-32.0],
    ]];

    // 1. Controls Card
    UIView *controlsCard = makeCard();
    UIStackView *controlsStack = [UIStackView new];
    controlsStack.translatesAutoresizingMaskIntoConstraints = NO;
    controlsStack.axis = UILayoutConstraintAxisVertical;
    controlsStack.alignment = UIStackViewAlignmentFill;
    [controlsCard addSubview:controlsStack];
    [NSLayoutConstraint activateConstraints:@[
        [controlsStack.topAnchor constraintEqualToAnchor:controlsCard.topAnchor],
        [controlsStack.leadingAnchor constraintEqualToAnchor:controlsCard.leadingAnchor],
        [controlsStack.trailingAnchor constraintEqualToAnchor:controlsCard.trailingAnchor],
        [controlsStack.bottomAnchor constraintEqualToAnchor:controlsCard.bottomAnchor],
    ]];

    _masterSwitch = [UISwitch new];
    [_masterSwitch addTarget:self action:@selector(toggleMaster:) forControlEvents:UIControlEventValueChanged];
    [controlsStack addArrangedSubview:[[SGResourceSwitchRow alloc] initWithTitle:@"Live Resource Monitor"
                                                                        subtitle:@"True CPU delta %, phys_footprint RAM, °C / thermal pressure, FPS & subsystems (1 Hz here, 1.75s mini PiP). Zero overhead when OFF."
                                                                          toggle:_masterSwitch]];

    UIView *sep = [UIView new];
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    sep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.09];
    [sep.heightAnchor constraintEqualToConstant:0.5].active = YES;
    [controlsStack addArrangedSubview:sep];

    _pipSwitch = [UISwitch new];
    [_pipSwitch addTarget:self action:@selector(togglePiP:) forControlEvents:UIControlEventValueChanged];
    [controlsStack addArrangedSubview:[[SGResourceSwitchRow alloc] initWithTitle:@"Floating PiP Overlay"
                                                                        subtitle:@"Draggable corner-snapping mini pill / breakdown card on top of Spotify. Tap to expand/collapse, long-press to hide."
                                                                          toggle:_pipSwitch]];

    UIView *sep2 = [UIView new];
    sep2.translatesAutoresizingMaskIntoConstraints = NO;
    sep2.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.09];
    [sep2.heightAnchor constraintEqualToConstant:0.5].active = YES;
    [controlsStack addArrangedSubview:sep2];

    _normCPUSwitch = [UISwitch new];
    [_normCPUSwitch addTarget:self action:@selector(toggleNormCPU:) forControlEvents:UIControlEventValueChanged];
    [controlsStack addArrangedSubview:[[SGResourceSwitchRow alloc] initWithTitle:@"Normalize CPU % (0-100% Chip)"
                                                                        subtitle:@"ON shows % of total multi-core capacity (0-100%). OFF shows per-core sum (0-600%)."
                                                                          toggle:_normCPUSwitch]];

    _pipStyleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _pipStyleButton.translatesAutoresizingMaskIntoConstraints = NO;
    _pipStyleButton.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [_pipStyleButton setTitleColor:SGGreen() forState:UIControlStateNormal];
    [_pipStyleButton setTitle:@"Toggle PiP Compact / Expanded" forState:UIControlStateNormal];
    [_pipStyleButton addTarget:self action:@selector(togglePiPStyle) forControlEvents:UIControlEventTouchUpInside];
    [_pipStyleButton.heightAnchor constraintEqualToConstant:40].active = YES;
    [controlsStack addArrangedSubview:_pipStyleButton];

    [_stack addArrangedSubview:controlsCard];

    // Idle notice shown when OFF
    _idleBanner = [UILabel new];
    _idleBanner.translatesAutoresizingMaskIntoConstraints = NO;
    _idleBanner.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular];
    _idleBanner.textColor = [UIColor colorWithWhite:0.64 alpha:1.0];
    _idleBanner.textAlignment = NSTextAlignmentCenter;
    _idleBanner.numberOfLines = 0;
    _idleBanner.text = @"Resource Monitor is OFF.\nZero sampling timers, Mach hooks, FPS display links, or floating overlays are active.";
    [_stack addArrangedSubview:_idleBanner];

    // 2. System Overview Card
    _overviewCard = makeCard();
    UILabel *ovHdr = makeSectionHeader(@"System Overview (1 Hz)");
    UIView *t1 = makeTile(@"App CPU", &_cpuVal);
    UIView *t2 = makeTile(@"RAM (phys_footprint)", &_ramVal);
    UIView *t3 = makeTile(@"Thermal", &_thermalVal);
    UIView *t4 = makeTile(@"Live FPS", &_fpsVal);

    UIStackView *row1 = [[UIStackView alloc] initWithArrangedSubviews:@[t1, t2]];
    row1.translatesAutoresizingMaskIntoConstraints = NO;
    row1.axis = UILayoutConstraintAxisHorizontal;
    row1.distribution = UIStackViewDistributionFillEqually;
    row1.spacing = 10;

    UIStackView *row2 = [[UIStackView alloc] initWithArrangedSubviews:@[t3, t4]];
    row2.translatesAutoresizingMaskIntoConstraints = NO;
    row2.axis = UILayoutConstraintAxisHorizontal;
    row2.distribution = UIStackViewDistributionFillEqually;
    row2.spacing = 10;

    _cacheSubLabel = [UILabel new];
    _cacheSubLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _cacheSubLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    _cacheSubLabel.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    _cacheSubLabel.numberOfLines = 0;
    _cacheSubLabel.text = @"SGCache RAM: --";

    [_overviewCard addSubview:ovHdr];
    [_overviewCard addSubview:row1];
    [_overviewCard addSubview:row2];
    [_overviewCard addSubview:_cacheSubLabel];
    [NSLayoutConstraint activateConstraints:@[
        [ovHdr.topAnchor constraintEqualToAnchor:_overviewCard.topAnchor constant:12],
        [ovHdr.leadingAnchor constraintEqualToAnchor:_overviewCard.leadingAnchor constant:14],
        [ovHdr.trailingAnchor constraintEqualToAnchor:_overviewCard.trailingAnchor constant:-14],

        [row1.topAnchor constraintEqualToAnchor:ovHdr.bottomAnchor constant:10],
        [row1.leadingAnchor constraintEqualToAnchor:_overviewCard.leadingAnchor constant:12],
        [row1.trailingAnchor constraintEqualToAnchor:_overviewCard.trailingAnchor constant:-12],

        [row2.topAnchor constraintEqualToAnchor:row1.bottomAnchor constant:10],
        [row2.leadingAnchor constraintEqualToAnchor:_overviewCard.leadingAnchor constant:12],
        [row2.trailingAnchor constraintEqualToAnchor:_overviewCard.trailingAnchor constant:-12],

        [_cacheSubLabel.topAnchor constraintEqualToAnchor:row2.bottomAnchor constant:10],
        [_cacheSubLabel.leadingAnchor constraintEqualToAnchor:_overviewCard.leadingAnchor constant:14],
        [_cacheSubLabel.trailingAnchor constraintEqualToAnchor:_overviewCard.trailingAnchor constant:-14],
        [_cacheSubLabel.bottomAnchor constraintEqualToAnchor:_overviewCard.bottomAnchor constant:-12],
    ]];
    [_stack addArrangedSubview:_overviewCard];

    // 3. Prism Subsystems Card
    _subsystemsCard = makeCard();
    UILabel *subHdr = makeSectionHeader(@"Prism Subsystems");
    _subsystemsText = [UILabel new];
    _subsystemsText.translatesAutoresizingMaskIntoConstraints = NO;
    _subsystemsText.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    _subsystemsText.textColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    _subsystemsText.numberOfLines = 0;
    _subsystemsText.text = @"Waiting for first sample...";
    [_subsystemsCard addSubview:subHdr];
    [_subsystemsCard addSubview:_subsystemsText];
    [NSLayoutConstraint activateConstraints:@[
        [subHdr.topAnchor constraintEqualToAnchor:_subsystemsCard.topAnchor constant:12],
        [subHdr.leadingAnchor constraintEqualToAnchor:_subsystemsCard.leadingAnchor constant:14],
        [subHdr.trailingAnchor constraintEqualToAnchor:_subsystemsCard.trailingAnchor constant:-14],

        [_subsystemsText.topAnchor constraintEqualToAnchor:subHdr.bottomAnchor constant:8],
        [_subsystemsText.leadingAnchor constraintEqualToAnchor:_subsystemsCard.leadingAnchor constant:14],
        [_subsystemsText.trailingAnchor constraintEqualToAnchor:_subsystemsCard.trailingAnchor constant:-14],
        [_subsystemsText.bottomAnchor constraintEqualToAnchor:_subsystemsCard.bottomAnchor constant:-12],
    ]];
    [_stack addArrangedSubview:_subsystemsCard];

    // 4. Top CPU Consumers (Grouped by Subsystem / Image, Real Delta EMA)
    _threadsCard = makeCard();
    UILabel *thHdr = makeSectionHeader(@"Top CPU Consumers (Real Delta · EMA)");
    _threadsText = [UILabel new];
    _threadsText.translatesAutoresizingMaskIntoConstraints = NO;
    _threadsText.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    _threadsText.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    _threadsText.numberOfLines = 0;
    _threadsText.text = @"Waiting for first sample...";
    [_threadsCard addSubview:thHdr];
    [_threadsCard addSubview:_threadsText];
    [NSLayoutConstraint activateConstraints:@[
        [thHdr.topAnchor constraintEqualToAnchor:_threadsCard.topAnchor constant:12],
        [thHdr.leadingAnchor constraintEqualToAnchor:_threadsCard.leadingAnchor constant:14],
        [thHdr.trailingAnchor constraintEqualToAnchor:_threadsCard.trailingAnchor constant:-14],

        [_threadsText.topAnchor constraintEqualToAnchor:thHdr.bottomAnchor constant:8],
        [_threadsText.leadingAnchor constraintEqualToAnchor:_threadsCard.leadingAnchor constant:14],
        [_threadsText.trailingAnchor constraintEqualToAnchor:_threadsCard.trailingAnchor constant:-14],
        [_threadsText.bottomAnchor constraintEqualToAnchor:_threadsCard.bottomAnchor constant:-12],
    ]];
    [_stack addArrangedSubview:_threadsCard];

    // 5. One-Shot Hot Stack Snapshot Card (zero continuous overhead; populated on demand)
    _stacksCard = makeCard();
    _stacksCard.hidden = YES;
    UILabel *stHdr = makeSectionHeader(@"Hot Stack Snapshot (>8% Delta · ARM64 FP)");
    UIButton *copyStacksBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    copyStacksBtn.translatesAutoresizingMaskIntoConstraints = NO;
    copyStacksBtn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    [copyStacksBtn setTitle:@"Copy Stacks" forState:UIControlStateNormal];
    [copyStacksBtn setTitleColor:SGGreen() forState:UIControlStateNormal];
    [copyStacksBtn addTarget:self action:@selector(copyStacksReport) forControlEvents:UIControlEventTouchUpInside];

    _stacksText = [UILabel new];
    _stacksText.translatesAutoresizingMaskIntoConstraints = NO;
    _stacksText.font = [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightRegular];
    _stacksText.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
    _stacksText.numberOfLines = 0;
    _stacksText.text = @"";
    [_stacksCard addSubview:stHdr];
    [_stacksCard addSubview:copyStacksBtn];
    [_stacksCard addSubview:_stacksText];
    [NSLayoutConstraint activateConstraints:@[
        [stHdr.topAnchor constraintEqualToAnchor:_stacksCard.topAnchor constant:12],
        [stHdr.leadingAnchor constraintEqualToAnchor:_stacksCard.leadingAnchor constant:14],
        [stHdr.trailingAnchor constraintLessThanOrEqualToAnchor:copyStacksBtn.leadingAnchor constant:-8],

        [copyStacksBtn.centerYAnchor constraintEqualToAnchor:stHdr.centerYAnchor],
        [copyStacksBtn.trailingAnchor constraintEqualToAnchor:_stacksCard.trailingAnchor constant:-14],

        [_stacksText.topAnchor constraintEqualToAnchor:stHdr.bottomAnchor constant:8],
        [_stacksText.leadingAnchor constraintEqualToAnchor:_stacksCard.leadingAnchor constant:14],
        [_stacksText.trailingAnchor constraintEqualToAnchor:_stacksCard.trailingAnchor constant:-14],
        [_stacksText.bottomAnchor constraintEqualToAnchor:_stacksCard.bottomAnchor constant:-12],
    ]];
    [_stack addArrangedSubview:_stacksCard];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(handleSnapshot:) name:SGResourceSnapshotDidUpdateNotification object:nil];
    [nc addObserver:self selector:@selector(syncControls) name:SGResourceMonitorStateDidChangeNotification object:nil];

    [self syncControls];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [[SGResourceSampler shared] setDiagnosticsPageVisible:NO];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    SGModPageDidAppear();
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self syncControls];
    [[SGResourceSampler shared] setDiagnosticsPageVisible:YES];
    SGResourceSnapshot *latest = [SGResourceSampler shared].latestSnapshot;
    if (latest) [self renderSnapshot:latest];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[SGResourceSampler shared] setDiagnosticsPageVisible:NO];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    SGModPageDidDisappear();
}

- (void)syncControls {
    BOOL on = SGResourceMonitorEnabled();
    BOOL pip = SGResourceMonitorPiPEnabled();
    _masterSwitch.on = on;
    _pipSwitch.on = pip;
    _pipSwitch.enabled = on;
    _normCPUSwitch.on = SGResourceMonitorNormalizedCPU();
    _normCPUSwitch.enabled = on;
    _pipStyleButton.hidden = !pip;

    _idleBanner.hidden = on;
    _overviewCard.hidden = !on;
    _subsystemsCard.hidden = !on;
    _threadsCard.hidden = !on;
    SGResourceSnapshot *latest = [SGResourceSampler shared].latestSnapshot;
    if (on && latest) [self renderSnapshot:latest];
}

- (void)toggleMaster:(UISwitch *)sw {
    SGPlayFeedback(SGFeedbackToggle);
    SGSetResourceMonitorEnabled(sw.on);
    [self syncControls];
}

- (void)togglePiP:(UISwitch *)sw {
    SGPlayFeedback(SGFeedbackToggle);
    SGSetResourceMonitorPiPEnabled(sw.on);
    [self syncControls];
}

- (void)toggleNormCPU:(UISwitch *)sw {
    SGPlayFeedback(SGFeedbackToggle);
    SGSetResourceMonitorNormalizedCPU(sw.on);
    [self syncControls];
}

- (void)togglePiPStyle {
    SGPlayFeedback(SGFeedbackToggle);
    SGResourcePiPController *pip = [SGResourcePiPController shared];
    [pip setExpanded:!pip.isExpanded animated:YES];
}

- (void)copyReport {
    SGResourceSnapshot *snap = [SGResourceSampler shared].latestSnapshot;
    NSMutableString *txt = [NSMutableString stringWithString:snap ? [snap formattedReport] : @"Prism Resource Monitor is OFF."];
    if (_lastStacksReport.length) {
        [txt appendFormat:@"\n\n%@", _lastStacksReport];
    }
    UIPasteboard.generalPasteboard.string = txt;
    SGPlayFeedback(SGFeedbackAdd);
}

- (void)copyStacksReport {
    if (!_lastStacksReport.length) return;
    UIPasteboard.generalPasteboard.string = _lastStacksReport;
    SGPlayFeedback(SGFeedbackAdd);
}

- (void)snapshotHotStacks {
    SGPlayFeedback(SGFeedbackToggle);
    _stacksBarItem.enabled = NO;
    _stacksCard.hidden = NO;
    _stacksText.text = @"Sampling 250ms delta & capturing ARM64 stacks for threads > 8% CPU...";
    __weak typeof(self) weakSelf = self;
    [[SGResourceSampler shared] captureHotStacksWithCompletion:^(NSString *report) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_stacksBarItem.enabled = YES;
        s->_lastStacksReport = [report copy];
        s->_stacksText.text = report.length ? report : @"No hot threads detected.";
        s->_stacksCard.hidden = NO;
        SGPlayFeedback(SGFeedbackAdd);
    }];
}

- (void)handleSnapshot:(NSNotification *)note {
    SGResourceSnapshot *snap = [note.object isKindOfClass:SGResourceSnapshot.class] ? note.object : nil;
    if (snap) [self renderSnapshot:snap];
}

- (void)renderSnapshot:(SGResourceSnapshot *)snap {
    if (!SGResourceMonitorEnabled()) return;
    BOOL normMode = SGResourceMonitorNormalizedCPU();
    _cpuVal.text = normMode
        ? [NSString stringWithFormat:@"%.1f%%", snap.normalizedCPUPercent]
        : [NSString stringWithFormat:@"%.1f%%", snap.totalCPUPercent];
    _ramVal.text = [NSString stringWithFormat:@"%.1f MB", snap.physFootprintMB];
    _thermalVal.text = [snap thermalLevelLabel];
    switch (snap.thermalLevel) {
        case SGThermalLevelNormal:       _thermalVal.textColor = [UIColor colorWithRed:0.22 green:0.86 blue:0.46 alpha:1.0]; break;
        case SGThermalLevelSlightlyWarm: _thermalVal.textColor = [UIColor colorWithRed:0.98 green:0.80 blue:0.20 alpha:1.0]; break;
        case SGThermalLevelHot:          _thermalVal.textColor = [UIColor colorWithRed:1.00 green:0.56 blue:0.18 alpha:1.0]; break;
        case SGThermalLevelCritical:     _thermalVal.textColor = [UIColor colorWithRed:1.00 green:0.27 blue:0.27 alpha:1.0]; break;
    }
    _fpsVal.text = snap.fps >= 0 ? [NSString stringWithFormat:@"%.0f fps", snap.fps] : @"--";

    unsigned long long totalCacheBytes = snap.cacheRAMBytes + snap.mediaCacheRAMBytes;
    _cacheSubLabel.text = [NSString stringWithFormat:
        @"Chip: %.1f%% (%.1f%% / %luc) · Sampler: %.2f%%\n"
         "Thermal: %@ · Throttle: %@\n"
         "SGCache: %@ (Core %@ · Media %@) · %lu th",
        snap.normalizedCPUPercent,
        snap.totalCPUPercent,
        (unsigned long)MAX((NSUInteger)1, snap.activeCoreCount),
        snap.samplerSelfCPUPercent,
        [snap thermalDetailNote],
        snap.powerThrottled ? @"ACTIVE" : @"Normal",
        formatRAMBytes(totalCacheBytes),
        formatRAMBytes(snap.cacheRAMBytes),
        formatRAMBytes(snap.mediaCacheRAMBytes),
        (unsigned long)snap.threadCount];

    SGSubsystemTelemetry sub = snap.subsystem;
    NSString *hapticsMode = @"Off";
    if (sub.hapticsMode == SGTelemetryHapticsIdle) hapticsMode = @"Idle";
    else if (sub.hapticsMode == SGTelemetryHapticsCustom5Band) hapticsMode = @"Custom 5-Band";
    else if (sub.hapticsMode == SGTelemetryHapticsAppleNative) hapticsMode = @"Apple Native Yield";

    NSString *fluidState = sub.fluidPausedForCanvas
        ? @"Paused (Canvas active)"
        : (sub.fluidActiveViews > 0
            ? [NSString stringWithFormat:@"Active (%d view · %.0f/%d fps)", sub.fluidActiveViews, snap.fluidMeasuredFPS, sub.fluidTargetFPS]
            : @"Idle (paused)");

    NSString *canvasSrc = @"None";
    if (sub.canvasSource == SGTelemetryCanvasSourceAppleMusic) canvasSrc = @"Apple Music HLS";
    else if (sub.canvasSource == SGTelemetryCanvasSourceSpotify) canvasSrc = @"Spotify Canvas";
    NSString *canvasState = sub.canvasActive
        ? [NSString stringWithFormat:@"Active · %@\n                  %dx%d · %d surface%s%@",
           canvasSrc, sub.canvasVideoWidth, sub.canvasVideoHeight,
           sub.canvasAttachedSurfaces, sub.canvasAttachedSurfaces == 1 ? "" : "s",
           sub.canvasCoverMatchPercent >= 0 ? [NSString stringWithFormat:@" · match %d%%", sub.canvasCoverMatchPercent] : @""]
        : @"Idle";

    NSString *spicyState = sub.spicyDisplayLinkActive
        ? [NSString stringWithFormat:@"Active (%.0f fps · %d view)", snap.spicyMeasuredFPS, sub.spicyActiveViews]
        : @"Idle";

    _subsystemsText.text = [NSString stringWithFormat:
        @"Main Thread:      %.1f%% CPU\n"
         "Audio/CoreAudio:  %.1f%% CPU (%.0f buf/s)\n"
         "MusicHaptics:     %@ (%.1f%% · %.0f/s)\n"
         "SGRFluidArtwork:  %@\n"
         "Canvas AVPlayer:  %@\n"
         "LockScreen Art:   %@\n"
         "SpicyLyrics DL:   %@\n"
         "Lyrics Net/SQL:   %d active (%llu total) · %llu SQL",
        snap.mainThreadCPUPercent,
        snap.audioCPUPercent, snap.audioBuffersPerSec,
        hapticsMode, snap.hapticsCPUPercent, snap.hapticsSendsPerSec,
        fluidState,
        canvasState,
        SGTelemetryLockScreenSummary(sub),
        spicyState,
        sub.lyricsNetInFlight, (unsigned long long)sub.lyricsNetRequestsTotal,
        (unsigned long long)sub.lyricsSQLiteOpsTotal];

    NSMutableString *th = [NSMutableString string];
    for (NSUInteger i = 0; i < snap.topSubsystems.count; i++) {
        SGSubsystemCPUSample *g = snap.topSubsystems[i];
        NSString *subLabel = truncateSafe(g.subsystem, 20);
        NSString *thTag = g.threadCount > 1 ? [NSString stringWithFormat:@" (%lut)", (unsigned long)g.threadCount] : @"";
        [th appendFormat:@"%5.1f%%  %@%@", g.smoothedCPUPercent, subLabel, thTag];
        if (g.topDetail.length && ![g.topDetail isEqualToString:g.subsystem]) {
            [th appendFormat:@"\n        ↳ %@", truncateSafe(g.topDetail, 34)];
        }
        if (i + 1 < snap.topSubsystems.count) [th appendString:@"\n"];
    }
    _threadsText.text = th.length ? th : @"No active consumers.";
}

@end

UIViewController *SGResourceMonitorPage(void) {
    return [SGResourceMonitorController new];
}

// Restore Floating PiP at launch strictly if the user explicitly enabled BOTH switches.
// When OFF (the default), nothing is allocated or scheduled.
__attribute__((constructor)) static void sg_resourceMonitorLaunchInit(void) {
    if (!SGResourceMonitorEnabled() || !SGResourceMonitorPiPEnabled()) return;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        if (SGResourceMonitorEnabled() && SGResourceMonitorPiPEnabled()) {
            [[SGResourcePiPController shared] syncVisibility];
        }
    }];
}

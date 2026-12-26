// Vibrations settings (Mod Settings > Player > Vibrations) + dedicated Music Haptics page with
// full 5-band per-element control ported from ytkace (Master intensity, Bass cutoff, plus individual
// enable toggles and dedicated intensity sliders for Bass, Kicks, Drums, Melody, and Vocals) and a
// live pipeline diagnostics sheet with an on-demand CoreHaptics hardware test pulse.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Haptics.h"

#pragma mark - Live Diagnostics Sheet

@interface SGMusicHapticsDiagnosticsController : UIViewController
@end

@implementation SGMusicHapticsDiagnosticsController {
    UITextView *_textView;
    UILabel *_pulseStatusLabel;
    UIButton *_pulseButton;
    NSTimer *_timer;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.title = @"Music Haptics Diagnostics";
    self.view.backgroundColor = [UIColor colorWithWhite:0x10 / 255.0 alpha:1.0];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"Copy" style:UIBarButtonItemStylePlain target:self action:@selector(copyReport)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(dismissSelf)];

    _pulseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 15.0, *)) {
        UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
        cfg.title = @"Test Taptic Pulse";
        cfg.image = [UIImage systemImageNamed:@"waveform.path.ecg"];
        cfg.imagePadding = 8.0;
        cfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
        cfg.baseBackgroundColor = SGGreen();
        cfg.baseForegroundColor = UIColor.blackColor;
        _pulseButton.configuration = cfg;
    } else {
        [_pulseButton setTitle:@"Test Taptic Pulse" forState:UIControlStateNormal];
        _pulseButton.backgroundColor = SGGreen();
        [_pulseButton setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
        _pulseButton.layer.cornerRadius = 12.0;
    }
    _pulseButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_pulseButton addTarget:self action:@selector(firePulse) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_pulseButton];

    _pulseStatusLabel = [UILabel new];
    _pulseStatusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _pulseStatusLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    _pulseStatusLabel.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    _pulseStatusLabel.numberOfLines = 2;
    _pulseStatusLabel.textAlignment = NSTextAlignmentCenter;
    _pulseStatusLabel.text = @"Tap to verify CoreHaptics hardware directly.";
    [self.view addSubview:_pulseStatusLabel];

    _textView = [UITextView new];
    _textView.translatesAutoresizingMaskIntoConstraints = NO;
    _textView.editable = NO;
    _textView.selectable = YES;
    _textView.alwaysBounceVertical = YES;
    _textView.backgroundColor = [UIColor colorWithWhite:0x18 / 255.0 alpha:1.0];
    _textView.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    _textView.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    _textView.layer.cornerRadius = 14.0;
    _textView.layer.cornerCurve = kCACornerCurveContinuous;
    _textView.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    SGApplyTopScrollEdgeEffect(_textView);
    [self.view addSubview:_textView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_pulseButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12],
        [_pulseButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_pulseButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_pulseButton.heightAnchor constraintEqualToConstant:46],

        [_pulseStatusLabel.topAnchor constraintEqualToAnchor:_pulseButton.bottomAnchor constant:8],
        [_pulseStatusLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_pulseStatusLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],

        [_textView.topAnchor constraintEqualToAnchor:_pulseStatusLabel.bottomAnchor constant:10],
        [_textView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_textView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [_textView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12],
    ]];

    [self refreshSnapshot];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    SGMusicHapticsSetDiagnosticsVisible(YES);
    [self refreshSnapshot];
    [_timer invalidate];
    __weak typeof(self) weakSelf = self;
    // Update ~2x/sec strictly while visible; stopped immediately on dismiss/disappear.
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf refreshSnapshot];
    }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopTimer];
}

- (void)dealloc {
    [self stopTimer];
}

- (void)stopTimer {
    [_timer invalidate];
    _timer = nil;
    SGMusicHapticsSetDiagnosticsVisible(NO);
}

- (void)refreshSnapshot {
    _textView.text = SGMusicHapticsDiagnosticsText();
}

- (void)firePulse {
    NSString *err = nil;
    BOOL ok = SGMusicHapticsFireTestPulse(&err);
    if (ok) {
        _pulseStatusLabel.textColor = SGGreen();
        _pulseStatusLabel.text = @"Test Taptic Pulse: OK (CoreHaptics transient fired)";
    } else {
        _pulseStatusLabel.textColor = SGRed();
        _pulseStatusLabel.text = [NSString stringWithFormat:@"Test Taptic Pulse FAILED: %@", err ?: @"unknown error"];
    }
    [self refreshSnapshot];
}

- (void)copyReport {
    UIPasteboard.generalPasteboard.string = _textView.text ?: @"";
    _pulseStatusLabel.textColor = SGGreen();
    _pulseStatusLabel.text = @"Diagnostics copied to clipboard.";
}

- (void)dismissSelf {
    [self stopTimer];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

static void presentMusicHapticsDiagnostics(UIViewController *presenter) {
    if (!presenter) return;
    SGMusicHapticsDiagnosticsController *diag = [SGMusicHapticsDiagnosticsController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:diag];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.largeDetent, UISheetPresentationControllerDetent.mediumDetent];
        sheet.selectedDetentIdentifier = UISheetPresentationControllerDetentIdentifierLarge;
        sheet.prefersGrabberVisible = YES;
    }
    [presenter presentViewController:nav animated:YES completion:nil];
}

#pragma mark - Settings helpers & pages

static NSArray<NSString *> *cutoffNames(void) {
    return @[@"80 Hz Sub-Bass", @"120 Hz Punchy Kick", @"250 Hz Full Low-End"];
}

static NSArray<NSString *> *cutoffNotes(void) {
    return @[@"Deep sub-bass rumble only",
             @"Balanced bass and punchy kick separation (recommended)",
             @"Full low-end warmth including bass guitars"];
}

static void strengthRange(NSString *key, NSInteger *minimum, NSInteger *maximum) {
    if ([key isEqualToString:SGKeyMusicStrength]) {
        *minimum = SGMusicStrengthMin;
        *maximum = SGMusicStrengthMax;
    } else if ([key isEqualToString:SGKeyControlStrength]) {
        *minimum = SGControlStrengthMin;
        *maximum = SGControlStrengthMax;
    } else {
        *minimum = SGMusicElementMin;
        *maximum = SGMusicElementMax;
    }
}

double SGHapticsStrength(NSString *key) {
    NSInteger minimum, maximum;
    strengthRange(key, &minimum, &maximum);
    return MAX(minimum, MIN(maximum, SGInt(key, 100))) / 100.0;
}

double SGMusicElementStrength(NSString *key, NSInteger fallbackPercent) {
    NSInteger val = SGInt(key, fallbackPercent);
    return MAX(SGMusicElementMin, MIN(SGMusicElementMax, val)) / 100.0;
}

double SGMusicBassCutoffHz(void) {
    NSInteger idx = SGInt(SGKeyMusicBassCutoff, 1);
    switch (idx) {
        case 0: return 80.0;
        case 2: return 250.0;
        default: return 120.0;
    }
}

SGMusicFollows SGMusicHapticsFollows(void) {
    NSInteger follows = SGInt(SGKeyMusicFollows, SGMusicFollowsEverything);
    return follows >= SGMusicFollowsEverything && follows <= SGMusicFollowsBass ? (SGMusicFollows)follows : SGMusicFollowsEverything;
}

static SGModRow *percentageSliderRow(NSString *title, NSString *subtitle, NSString *key,
                                     NSInteger minimum, NSInteger maximum, NSInteger fallback,
                                     void (^changed)(void)) {
    return SGSliderRow(title, subtitle, minimum, maximum, SGStrengthStep,
        ^double {
            NSInteger val = SGInt(key, fallback);
            return (double)MAX(minimum, MIN(maximum, val));
        },
        ^(double value) {
            SGSetInt(key, lround(value));
            if (changed) changed();
        },
        ^NSString *(double value) { return [NSString stringWithFormat:@"%ld%%", lround(value)]; });
}

static NSArray<SGModRow *> *elementControlRows(NSString *title, NSString *subtitle,
                                               NSString *enableKey, NSString *strengthKey,
                                               NSInteger fallbackPercent,
                                               BOOL (^masterOn)(void)) {
    SGModRow *toggle = SGSwitchRow(title, subtitle, enableKey);
    toggle.changed = ^(__unused BOOL on) { SGMusicHapticsSettingsChanged(); };
    toggle.visible = masterOn;

    SGModRow *slider = percentageSliderRow([NSString stringWithFormat:@"%@ Intensity", title], nil,
                                           strengthKey, SGMusicElementMin, SGMusicElementMax, fallbackPercent, ^{
        SGMusicHapticsSettingsChanged();
    });
    slider.visible = ^BOOL {
        return masterOn() && SGFlag(enableKey, YES);
    };
    return @[toggle, slider];
}

NSString *SGMusicHapticsSummary(void) {
    if (!SGFlag(SGKeyMusicHaptics, NO)) return @"Off";
    NSInteger pct = lround(SGHapticsStrength(SGKeyMusicStrength) * 100.0);
    return [NSString stringWithFormat:@"On · %ld%%", (long)pct];
}

UIViewController *SGMusicHapticsSettingsPage(void) {
    BOOL (^masterOn)(void) = ^BOOL { return SGFlag(SGKeyMusicHaptics, NO); };

    SGModRow *master = SGOptionRow(@"Music Haptics", @"Real-time Taptic Engine feedback synced to audio", SGKeyMusicHaptics);
    master.infoAction = ^(UIViewController *presenter) {
        presentMusicHapticsDiagnostics(presenter);
    };
    master.changed = ^(BOOL on) { SGSetMusicHapticsEnabled(on); };

    SGModRow *masterIntensity = percentageSliderRow(@"Master Intensity", nil, SGKeyMusicStrength,
                                                    SGMusicStrengthMin, SGMusicStrengthMax, 100, ^{
        SGMusicHapticsSettingsChanged();
    });
    masterIntensity.visible = masterOn;

    SGModRow *cutoff = SGChoiceRow(@"Bass Frequency Cutoff", nil, SGKeyMusicBassCutoff, cutoffNames(), 1);
    cutoff.choiceNotes = cutoffNotes();
    cutoff.chosen = ^(__unused NSInteger index) { SGMusicHapticsSettingsChanged(); };
    cutoff.visible = masterOn;

    NSMutableArray<SGModRow *> *elementRows = [NSMutableArray array];
    [elementRows addObjectsFromArray:elementControlRows(@"Bass", @"Deep continuous low-end rumble",
                                                        SGKeyMusicBassEnabled, SGKeyMusicBassStrength, 100, masterOn)];
    [elementRows addObjectsFromArray:elementControlRows(@"Kicks", @"Punchy bass drum hits & drops",
                                                        SGKeyMusicKicksEnabled, SGKeyMusicKicksStrength, 100, masterOn)];
    [elementRows addObjectsFromArray:elementControlRows(@"Drums", @"Snare, clap & percussion groove",
                                                        SGKeyMusicDrumsEnabled, SGKeyMusicDrumsStrength, 80, masterOn)];
    [elementRows addObjectsFromArray:elementControlRows(@"Melody", @"Synths, piano & harmonic leads",
                                                        SGKeyMusicMelodyEnabled, SGKeyMusicMelodyStrength, 80, masterOn)];
    [elementRows addObjectsFromArray:elementControlRows(@"Vocals", @"Expressive vocal formant presence",
                                                        SGKeyMusicVocalsEnabled, SGKeyMusicVocalsStrength, 80, masterOn)];

    __block __weak UIViewController *weakPage = nil;
    SGModRow *diagRow = SGWithSymbol(SGActionRow(@"Live Diagnostics", @"Inspect gates, audio hook, live RMS, bands & test Taptic Engine", ^{
        presentMusicHapticsDiagnostics(weakPage);
    }), @"stethoscope");
    diagRow.disclosure = YES;

    NSArray<SGModSection *> *sections = @[
        SGSection(@"Music Haptics", @[SGWithSymbol(master, @"waveform"), masterIntensity, cutoff, diagRow]),
        SGNotedSection(@"Musical Elements", elementRows,
                       @"All Music Haptics toggles and intensity sliders apply immediately during playback."),
    ];
    SGModPage *page = [[SGModPage alloc] initWithTitle:@"Music Haptics" intro:nil sections:sections footer:nil];
    weakPage = page;
    return page;
}

NSArray<SGModSection *> *SGVibrationsSections(void) {
    SGModRow *controls = SGSwitchRow(@"Controls", @"Subtle haptic taps on playback, lyrics, queue & tab buttons", SGKeyControlHaptics);
    SGModRow *controlStrength = percentageSliderRow(@"Strength", nil, SGKeyControlStrength,
                                                    SGControlStrengthMin, SGControlStrengthMax, 100, ^{
        // Felt as it is set: a tap at the new strength with each step.
        SGPlayFeedback(SGFeedbackAdd);
    });
    controlStrength.visible = ^BOOL { return SGEnabled(SGKeyControlHaptics); };

    SGModRow *musicPage = SGWithSymbol(SGPageRow(@"Music Haptics", ^UIViewController *{
        return SGMusicHapticsSettingsPage();
    }), @"iphone.radiowaves.left.and.right");
    musicPage.value = ^NSString *{ return SGMusicHapticsSummary(); };

    return @[
        SGSection(@"Vibrations", @[SGWithSymbol(controls, @"hand.tap"), controlStrength, musicPage]),
    ];
}

// Vibrations settings (Mod Settings > Player > Vibrations), dedicated Music Haptics page with
// recalibrated defaults + static About (i) alert, and a separate pushable Music Haptics Diagnostics
// page hosted inside Prism's Diagnostics tab.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Haptics.h"

static NSString *const kMusicHapticsAboutInfo =
    @"Translates Spotify's live audio into subtle 5-band Taptic Engine feedback across Bass, Kicks, Drums, Melody, and Vocals.\n\n"
     "In-App Custom Haptics work on every track played on this iPhone (speaker or headphones) and automatically pause when silent, backgrounded, or throttled.\n\n"
     "Background & Lock-Screen Haptics use Apple's system Music Haptics (iOS 18+): turn ON iOS Settings > Accessibility > Music Haptics. Prism injects each track's ISRC and automatically yields whenever Apple's system engine drives a supported track so the two never double-vibrate.";

#pragma mark - Separate Pushable Music Haptics Diagnostics Page (Diagnostics Tab)

@interface SGMusicHapticsDiagnosticsController : UIViewController
@end

@implementation SGMusicHapticsDiagnosticsController {
    UITextView *_textView;
    UILabel *_pulseStatusLabel;
    UIButton *_pulseButton;
    NSTimer *_timer;
}

+ (void)initialize {
    if (self == SGMusicHapticsDiagnosticsController.class) {
        SGRegisterPageClass(self);
    }
}

- (NSString *)spt_pageIdentifier {
    return @"spotifyglass.diagnostics.musichaptics";
}

- (NSURL *)spt_pageURI {
    return [NSURL URLWithString:@"spotify:internal:spotifyglass:diagnostics:musichaptics"];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.title = @"Music Haptics Diagnostics";
    self.view.backgroundColor = SGPageBackground();
    self.navigationItem.backButtonDisplayMode = UINavigationItemBackButtonDisplayModeMinimal;

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"Copy" style:UIBarButtonItemStylePlain target:self action:@selector(copyReport)];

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
    _textView.textContainerInset = UIEdgeInsetsMake(12, 12, 112, 12);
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
    // Update ~2x/sec strictly while this diagnostics page is onscreen; stopped immediately on leave.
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

@end

UIViewController *SGMusicHapticsDiagnosticsPage(void) {
    return [SGMusicHapticsDiagnosticsController new];
}

#pragma mark - Settings helpers & Music Haptics page

static NSArray<NSString *> *cutoffNames(void) {
    return @[@"80 Hz Sub-Bass", @"120 Hz Punchy Kick", @"250 Hz Full Low-End"];
}

static NSArray<NSString *> *cutoffNotes(void) {
    return @[@"Deep sub-bass rumble only",
             @"Balanced bass and punchy kick separation (recommended)",
             @"Full low-end warmth including bass guitars"];
}

static void strengthRange(NSString *key, NSInteger *minimum, NSInteger *maximum, NSInteger *fallback) {
    if ([key isEqualToString:SGKeyMusicStrength]) {
        *minimum = SGMusicStrengthMin;
        *maximum = SGMusicStrengthMax;
        *fallback = SGMusicMasterDefault;
    } else if ([key isEqualToString:SGKeyControlStrength]) {
        *minimum = SGControlStrengthMin;
        *maximum = SGControlStrengthMax;
        *fallback = 100;
    } else {
        *minimum = SGMusicElementMin;
        *maximum = SGMusicElementMax;
        *fallback = SGMusicBassDefault;
    }
}

double SGHapticsStrength(NSString *key) {
    NSInteger minimum, maximum, fallback;
    strengthRange(key, &minimum, &maximum, &fallback);
    return MAX(minimum, MIN(maximum, SGInt(key, fallback))) / 100.0;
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

NSString *SGMusicHapticsMenuStatus(void) {
    SGSubsystemTelemetry snap = SGTelemetrySnapshot();
    if (snap.hapticsMode == SGTelemetryHapticsAppleNative) {
        return @"On · System";
    }
    if (!SGFlag(SGKeyMusicHaptics, NO)) {
        return @"Off";
    }
    return @"On · 5-Band";
}

UIViewController *SGMusicHapticsSettingsPage(void) {
    BOOL (^masterOn)(void) = ^BOOL { return SGFlag(SGKeyMusicHaptics, NO); };

    SGModRow *master = SGOptionRow(@"Music Haptics", @"Real-time Taptic Engine feedback synced to audio", SGKeyMusicHaptics);
    master.info = kMusicHapticsAboutInfo;
    master.changed = ^(BOOL on) { SGSetMusicHapticsEnabled(on); };

    SGModRow *masterIntensity = percentageSliderRow(@"Master Intensity", nil, SGKeyMusicStrength,
                                                    SGMusicStrengthMin, SGMusicStrengthMax, SGMusicMasterDefault, ^{
        SGMusicHapticsSettingsChanged();
    });
    masterIntensity.visible = masterOn;

    SGModRow *cutoff = SGChoiceRow(@"Bass Frequency Cutoff", nil, SGKeyMusicBassCutoff, cutoffNames(), 1);
    cutoff.choiceNotes = cutoffNotes();
    cutoff.chosen = ^(__unused NSInteger index) { SGMusicHapticsSettingsChanged(); };
    cutoff.visible = masterOn;

    NSMutableArray<SGModRow *> *elementRows = [NSMutableArray array];
    [elementRows addObjectsFromArray:elementControlRows(@"Bass", @"Deep continuous low-end rumble",
                                                        SGKeyMusicBassEnabled, SGKeyMusicBassStrength, SGMusicBassDefault, masterOn)];
    [elementRows addObjectsFromArray:elementControlRows(@"Kicks", @"Punchy bass drum hits & drops",
                                                        SGKeyMusicKicksEnabled, SGKeyMusicKicksStrength, SGMusicKicksDefault, masterOn)];
    [elementRows addObjectsFromArray:elementControlRows(@"Drums", @"Snare, clap & percussion groove",
                                                        SGKeyMusicDrumsEnabled, SGKeyMusicDrumsStrength, SGMusicDrumsDefault, masterOn)];
    [elementRows addObjectsFromArray:elementControlRows(@"Melody", @"Synths, piano & harmonic leads",
                                                        SGKeyMusicMelodyEnabled, SGKeyMusicMelodyStrength, SGMusicMelodyDefault, masterOn)];
    [elementRows addObjectsFromArray:elementControlRows(@"Vocals", @"Expressive vocal formant presence",
                                                        SGKeyMusicVocalsEnabled, SGKeyMusicVocalsStrength, SGMusicVocalsDefault, masterOn)];

    NSArray<SGModSection *> *sections = @[
        SGNotedSection(@"Music Haptics",
                       @[SGWithSymbol(master, @"waveform"), masterIntensity, cutoff],
                       @"Background & lock-screen haptics use Apple's system Music Haptics (turn on iOS Settings > Accessibility > Music Haptics for supported tracks). Prism's in-app 5-band engine runs automatically on all other tracks."),
        SGNotedSection(@"Musical Elements", elementRows,
                       @"All Music Haptics toggles and intensity sliders apply immediately during playback. Live pipeline diagnostics live under Prism Settings > Diagnostics."),
    ];
    return [[SGModPage alloc] initWithTitle:@"Music Haptics" intro:nil sections:sections footer:nil];
}

NSString *SGInterfaceHapticsSummary(void) {
    if (!SGEnabled(SGKeyControlHaptics)) return @"Off";
    NSInteger pct = lround(SGHapticsStrength(SGKeyControlStrength) * 100.0);
    return [NSString stringWithFormat:@"On · %ld%%", (long)pct];
}

UIViewController *SGInterfaceHapticsSettingsPage(void) {
    SGModRow *controls = SGSwitchRow(@"Interface Haptics", @"Subtle taps on playback, lyrics, queue, and tab buttons", SGKeyControlHaptics);
    SGModRow *controlStrength = percentageSliderRow(@"Intensity", nil, SGKeyControlStrength,
                                                    SGControlStrengthMin, SGControlStrengthMax, 100, ^{
        SGPlayFeedback(SGFeedbackAdd);
    });
    controlStrength.visible = ^BOOL { return SGEnabled(SGKeyControlHaptics); };

    return [[SGModPage alloc] initWithTitle:@"Interface Haptics"
                                      intro:nil
                                   sections:@[
                                       SGNotedSection(@"Touch Feedback",
                                                      @[SGWithSymbol(controls, @"hand.tap.fill"), controlStrength],
                                                      @"Applies immediately across player controls, scrubbers, tabs, and sheets."),
                                   ]
                                     footer:nil];
}

NSArray<SGModSection *> *SGVibrationsSections(void) {
    SGModRow *controls = SGSwitchRow(@"Interface Haptics", @"Subtle taps on playback, lyrics, queue, and tab buttons", SGKeyControlHaptics);
    SGModRow *controlStrength = percentageSliderRow(@"Intensity", nil, SGKeyControlStrength,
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
        SGSection(@"Haptics", @[SGWithSymbol(controls, @"hand.tap.fill"), controlStrength, musicPage]),
    ];
}

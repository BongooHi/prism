// Vibrations settings (Mod Settings > Player > Vibrations) + dedicated Music Haptics page with
// full 5-band per-element control ported from ytkace (Master intensity, Bass cutoff, plus individual
// enable toggles and dedicated intensity sliders for Bass, Kicks, Drums, Melody, and Vocals).
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Haptics.h"

static NSString *const kMusicHapticsInfo = @"Translates Spotify's live audio into multi-band Taptic Engine feedback across Bass, Kicks, Drums, Melody, and Vocals.\n\nIt follows audio played on this iPhone (speaker or headphones) while Spotify is open and automatically pauses when silent, backgrounded, or throttled.";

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
    master.info = kMusicHapticsInfo;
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

    NSArray<SGModSection *> *sections = @[
        SGSection(@"Music Haptics", @[SGWithSymbol(master, @"waveform"), masterIntensity, cutoff]),
        SGNotedSection(@"Musical Elements", elementRows,
                       @"All Music Haptics toggles and intensity sliders apply immediately during playback."),
    ];
    return [[SGModPage alloc] initWithTitle:@"Music Haptics" intro:nil sections:sections footer:nil];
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

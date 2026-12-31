// The Lyrics page's parts; App/Pages.m assembles the page.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Lyrics.h"
#import "SGSpicyBridge.h"
#import "Shared/LockScreenLyrics/LockScreenLyrics.h"
#import "Shared/LyricsSources/LyricsSources.h"

NSNotificationName const SGLyricsChoreographyDidChangeNotification = @"spotifyglass.lyricsChoreographyDidChange";
NSNotificationName const SGLyricsTimingOffsetDidChangeNotification = @"spotifyglass.lyricsTimingOffsetDidChange";

static void notifyLyricsChoreographyChanged(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SGLyricsChoreographyDidChangeNotification object:nil];
    });
}

static void notifyLyricsTimingOffsetChanged(void) {
    void (^post)(void) = ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SGLyricsTimingOffsetDidChangeNotification object:nil];
    };
    if (NSThread.isMainThread) post();
    else dispatch_async(dispatch_get_main_queue(), post);
}

double SGLyricsTier1TimeoutSeconds(void) {
    double v = SGDouble(SGKeyLyricsTier1Timeout, 2.5);
    v = round(v * 2.0) / 2.0; // snap to 0.5s increments
    if (v < 1.5) return 1.5;
    if (v > 6.0) return 6.0;
    return v;
}

BOOL SGLyricsFastInstrumentalEnabled(void) {
    return SGFlag(SGKeyLyricsFastInstrumental, YES);
}

BOOL SGLyricsPreferSyllableOverLineEnabled(void) {
    BOOL defaultOn = (SGLyricsPreferredSyncPriority() == SGLyricsSyncPrioritySyllable);
    return SGFlag(SGKeyLyricsPreferSyllableOverLine, defaultOn);
}

NSInteger SGLyricsGlobalTimingOffsetMs(void) {
    NSInteger v = SGInt(SGKeyLyricsGlobalTimingOffsetMs, 0);
    if (v < -5000) return -5000;
    if (v > 5000) return 5000;
    return v;
}

void SGLyricsSetGlobalTimingOffsetMs(NSInteger offsetMs) {
    NSInteger clamped = MAX(-5000, MIN(5000, offsetMs));
    SGSetInt(SGKeyLyricsGlobalTimingOffsetMs, clamped);
    notifyLyricsTimingOffsetChanged();
}

NSInteger SGLyricsTrackTimingOffsetMs(NSString *trackID) {
    if (!trackID.length) return 0;
    return [SGSpicyLyricsCache.shared timingOffsetMsForTrackURI:trackID];
}

void SGLyricsSetTrackTimingOffsetMs(NSString *trackID, NSInteger offsetMs) {
    if (!trackID.length) return;
    NSInteger clamped = MAX(-5000, MIN(5000, offsetMs));
    [SGSpicyLyricsCache.shared setTimingOffsetMs:clamped forTrackURI:trackID];
    notifyLyricsTimingOffsetChanged();
}

NSInteger SGLyricsEffectiveTimingOffsetMs(NSString *trackID) {
    NSInteger global = SGLyricsGlobalTimingOffsetMs();
    NSInteger track = trackID.length ? SGLyricsTrackTimingOffsetMs(trackID) : 0;
    return MAX(-10000, MIN(10000, global + track));
}

NSString *SGLyricsFormatTimingOffsetMs(NSInteger offsetMs) {
    if (offsetMs == 0) return @"0 ms";
    return offsetMs > 0
        ? [NSString stringWithFormat:@"+%ld ms", (long)offsetMs]
        : [NSString stringWithFormat:@"%ld ms", (long)offsetMs];
}

NSString *SGLyricsTimingOffsetMenuSummary(NSString *trackID) {
    return SGLyricsFormatTimingOffsetMs(SGLyricsEffectiveTimingOffsetMs(trackID));
}

SGLyricsRendererMode SGLyricsPreferredRendererMode(void) {
    NSInteger raw = SGInt(SGKeyLyricsRendererMode, SGLyricsRendererSpicy);
    return (raw == SGLyricsRendererStandard) ? SGLyricsRendererStandard : SGLyricsRendererSpicy;
}

BOOL SGLyricsRendererIsSpicy(void) {
    return SGLyricsPreferredRendererMode() == SGLyricsRendererSpicy;
}

SGLyricsSyncPriority SGLyricsPreferredSyncPriority(void) {
    NSInteger raw = SGInt(SGKeyLyricsSyncPriority, SGLyricsSyncPrioritySyllable);
    if (raw < SGLyricsSyncPrioritySyllable || raw > SGLyricsSyncPriorityLine) {
        return SGLyricsSyncPrioritySyllable;
    }
    return (SGLyricsSyncPriority)raw;
}

SGLyricsScrollSpeed SGLyricsPreferredScrollSpeed(void) {
    NSInteger raw = SGInt(SGKeyLyricsScrollSpeed, SGLyricsScrollSpeedSlowGraceful);
    if (raw < SGLyricsScrollSpeedSlowGraceful || raw > SGLyricsScrollSpeedSnappy) {
        return SGLyricsScrollSpeedSlowGraceful;
    }
    return (SGLyricsScrollSpeed)raw;
}

SGLyricsEffectStrength SGLyricsPreferredEffectStrength(void) {
    NSInteger raw = SGInt(SGKeyLyricsEffectStrength, SGLyricsEffectStrengthSubtle);
    if (raw < SGLyricsEffectStrengthOff || raw > SGLyricsEffectStrengthExtra) {
        return SGLyricsEffectStrengthSubtle;
    }
    return (SGLyricsEffectStrength)raw;
}

double SGLyricsEffectStrengthMultiplier(void) {
    switch (SGLyricsPreferredEffectStrength()) {
        case SGLyricsEffectStrengthOff:    return 0.0;
        case SGLyricsEffectStrengthSubtle: return 1.0;
        case SGLyricsEffectStrengthSpicy:  return 1.45;
        case SGLyricsEffectStrengthExtra:  return 2.0;
    }
    return 1.0;
}

BOOL SGLyricsInstrumentalDotsEnabled(void) {
    return SGEnabled(SGKeyLyricsInstrumentalDots);
}

double SGLyricsFontSizeScale(void) {
    double v = SGDouble(SGKeyLyricsFontSizeScale, 1.0);
    if (v < 0.75) return 0.75;
    if (v > 1.40) return 1.40;
    return v;
}

NSInteger SGLyricsFontWeightIndex(void) {
    NSInteger raw = SGInt(SGKeyLyricsFontWeight, 3); // Bold default
    if (raw < 0 || raw > 4) return 3;
    return raw;
}

double SGLyricsLineSpacingScale(void) {
    double v = SGDouble(SGKeyLyricsLineSpacingScale, 1.0);
    if (v < 0.60) return 0.60;
    if (v > 1.80) return 1.80;
    return v;
}

double SGLyricsBlurIntensity(void) {
    double v = SGDouble(SGKeyLyricsBlurIntensity, 0.50);
    if (v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return v;
}

NSInteger SGLyricsTextAlignmentIndex(void) {
    return SGInt(SGKeyLyricsTextAlignment, 0) == 1 ? 1 : 0; // 0 = Left, 1 = Center
}

static NSArray<NSString *> *targetLanguageCodes(void) {
    return @[@"en", @"es", @"ja", @"ko", @"zh-CN", @"vi", @"fr", @"de", @"pt", @"it", @"ru", @"ar"];
}

static NSArray<NSString *> *targetLanguageNames(void) {
    return @[@"English", @"Spanish", @"Japanese", @"Korean", @"Chinese (Simplified)",
             @"Vietnamese", @"French", @"German", @"Portuguese", @"Italian", @"Russian", @"Arabic"];
}

NSString *SGLyricsGeminiAPIKey(void) {
    NSString *raw = [NSUserDefaults.standardUserDefaults stringForKey:SGKeyLyricsGeminiAPIKey];
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return trimmed.length ? trimmed : nil;
}

void SGSetLyricsGeminiAPIKey(NSString *key) {
    NSString *trimmed = [key stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length) [NSUserDefaults.standardUserDefaults setObject:trimmed forKey:SGKeyLyricsGeminiAPIKey];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:SGKeyLyricsGeminiAPIKey];
    notifyLyricsChoreographyChanged();
}

NSString *SGLyricsTargetLanguageCode(void) {
    NSArray<NSString *> *codes = targetLanguageCodes();
    NSInteger idx = SGInt(SGKeyLyricsTargetLanguage, 0);
    if (idx < 0 || idx >= (NSInteger)codes.count) idx = 0;
    return codes[(NSUInteger)idx];
}

NSString *SGLyricsTargetLanguageName(void) {
    NSArray<NSString *> *names = targetLanguageNames();
    NSInteger idx = SGInt(SGKeyLyricsTargetLanguage, 0);
    if (idx < 0 || idx >= (NSInteger)names.count) idx = 0;
    return names[(NSUInteger)idx];
}

SGLyricsTextDisplayMode SGLyricsGetTextDisplayMode(void) {
    NSInteger raw = SGInt(SGKeyLyricsTextDisplayMode, SGLyricsTextDisplayOff);
    if (raw < SGLyricsTextDisplayOff || raw > SGLyricsTextDisplayBoth) return SGLyricsTextDisplayOff;
    return (SGLyricsTextDisplayMode)raw;
}

void SGLyricsSetTextDisplayMode(SGLyricsTextDisplayMode mode) {
    SGSetInt(SGKeyLyricsTextDisplayMode, mode);
    notifyLyricsChoreographyChanged();
}

SGModSection *SGLyricsSourcesSection(BOOL namingSource) {
    SGModRow *sources = SGPageRow(@"Sources", ^UIViewController *{ return SGLyricsSourcesPage(); });
    sources.value = ^NSString *{
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (NSString *key in SGLyricsOrder()) {
            NSString *name = SGLyricsProviderFor(key).name;
            if (name.length) [names addObject:name];
        }
        if (names.count == 0) return @"None";
        if (names.count == 1) return names.firstObject;
        return [NSString stringWithFormat:@"%@ +%lu", names.firstObject, (unsigned long)(names.count - 1)];
    };
    NSMutableArray<SGModRow *> *rows = [NSMutableArray arrayWithObjects:sources,
        SGSwitchRow(@"Lyrics for every track", @"Even where Spotify has none", SGKeyLyricsAllTracks), nil];
    if (namingSource) [rows addObject:SGSwitchRow(@"Show source", @"Attribution & mapper credits at bottom of lyrics", SGKeyLyricsCredit)];
    return SGSection(@"Sources", rows);
}

SGModRow *SGLyricsRendererModeRow(void) {
    SGModRow *row = SGChoiceRow(@"Renderer Style", nil, SGKeyLyricsRendererMode,
                                @[@"Spicy Lyrics", @"Standard"], SGLyricsRendererSpicy);
    row.choiceNotes = @[
        @"Expressive word lift, sustained-note letter emphasis, soft glow, and fluid ripple scrolling.",
        @"Clean word-by-word highlight with smooth scrolling and lower visual overhead.",
    ];
    row.choiceFooter = @"Applies immediately. Standard mode engages automatically during Low Power Mode or thermal throttling.";
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsSyncPriorityRow(void) {
    SGModRow *row = SGChoiceRow(@"Timing Granularity", nil, SGKeyLyricsSyncPriority,
                                @[@"Syllable First", @"Word First", @"Line Only"],
                                SGLyricsSyncPrioritySyllable);
    row.choiceNotes = @[
        @"Uses syllable timing when available, falling back to word then line sync.",
        @"Combines syllables into whole-word sweeps, falling back to line sync.",
        @"Highlights one full line at a time.",
    ];
    row.choiceFooter = @"Controls how finely timed lyrics animate during playback.";
    row.chosen = ^(__unused NSInteger index) {
        if (index == SGLyricsSyncPrioritySyllable) {
            SGLyricsInvalidateNonSyllableTrackCache();
        }
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsScrollSpeedRow(void) {
    SGModRow *row = SGChoiceRow(@"Scroll Pace", nil, SGKeyLyricsScrollSpeed,
                                @[@"Graceful", @"Balanced", @"Snappy"],
                                SGLyricsScrollSpeedSlowGraceful);
    row.choiceNotes = @[
        @"Smooth, unhurried glide that carries momentum across consecutive lines.",
        @"Medium-tempo glide suited for most genres.",
        @"Quick arrival with a soft settle for upbeat tracks.",
    ];
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsEffectStrengthRow(void) {
    SGModRow *row = SGChoiceRow(@"Motion & Glow", nil, SGKeyLyricsEffectStrength,
                                @[@"Off", @"Subtle", @"Vivid", @"Expressive"],
                                SGLyricsEffectStrengthSubtle);
    row.choiceNotes = @[
        @"Pure word sweep with no vertical lift or glow.",
        @"Balanced lift, letter glow, and gentle line stagger.",
        @"Stronger lift, brighter text glow, and deeper scroll wave.",
        @"Maximum lift, amplified glow, and pronounced line cascade.",
    ];
    row.choiceFooter = @"Adjusts word lift, text glow, and scroll wave intensity in Spicy Lyrics mode.";
    row.visible = ^BOOL { return SGLyricsRendererIsSpicy(); };
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsInstrumentalDotsRow(void) {
    SGModRow *row = SGSwitchRow(@"Instrumental Indicator",
                                @"Animated three-dot cue during musical interludes",
                                SGKeyLyricsInstrumentalDots);
    row.changed = ^(__unused BOOL on) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLockScreenLyricsRow(void) {
    return SGOptionRow(@"Lock Screen Lyrics", @"Show the active lyric line in place of the artist name", SGKeyLockScreenLyrics);
}

SGModRow *SGLyricsTranslationLanguageRow(void) {
    SGModRow *row = SGChoiceRow(@"Preferred Translation", nil, SGKeyLyricsTranslationLanguage, SGLyricsTranslationLanguageNames(), 0);
    row.choiceFooter = @"Used when a lyrics provider includes native translations.";
    return row;
}

SGModRow *SGLyricsWordTimingRow(void) {
    SGModRow *row = SGOptionRow(@"Estimate Word Timing", @"Simulate word sweeps on line-synced tracks", SGKeyLyricsSimulateWords);
    row.changed = ^(__unused BOOL on) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsSyllableTimingRow(void) {
    SGModRow *row = SGOptionRow(@"Estimate Syllable Timing", @"Split words into syllables locally when needed", SGKeyLyricsSimulateSyllables);
    row.changed = ^(__unused BOOL on) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModSection *SGLyricsChoreographySection(void) {
    return SGNotedSection(@"Animation & Timing", @[
        SGLyricsRendererModeRow(),
        SGLyricsSyncPriorityRow(),
        SGLyricsScrollSpeedRow(),
        SGLyricsEffectStrengthRow(),
        SGLyricsInstrumentalDotsRow(),
        SGLyricsWordTimingRow(),
        SGLyricsSyllableTimingRow(),
    ], @"Changes apply immediately without restarting Spotify.");
}

SGModSection *SGLyricsCustomizationSection(void) {
    SGModRow *fontSize = SGSliderRow(@"Text Size", nil, 0.75, 1.40, 0.05,
        ^double { return SGLyricsFontSizeScale(); },
        ^(double v) {
            SGSetDouble(SGKeyLyricsFontSizeScale, v);
            notifyLyricsChoreographyChanged();
        },
        ^NSString *(double v) { return [NSString stringWithFormat:@"%.0f%%", v * 100.0]; });

    SGModRow *fontWeight = SGChoiceRow(@"Font Weight", nil, SGKeyLyricsFontWeight,
                                       @[@"Regular", @"Medium", @"Semibold", @"Bold", @"Heavy"], 3);
    fontWeight.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };

    SGModRow *lineSpacing = SGSliderRow(@"Line Spacing", nil, 0.60, 1.80, 0.10,
        ^double { return SGLyricsLineSpacingScale(); },
        ^(double v) {
            SGSetDouble(SGKeyLyricsLineSpacingScale, v);
            notifyLyricsChoreographyChanged();
        },
        ^NSString *(double v) { return [NSString stringWithFormat:@"%.1fx", v]; });

    SGModRow *blur = SGSliderRow(@"Inactive Line Blur", @"Softly blur lines away from the active lyric", 0.0, 1.0, 0.05,
        ^double { return SGLyricsBlurIntensity(); },
        ^(double v) {
            SGSetDouble(SGKeyLyricsBlurIntensity, v);
            notifyLyricsChoreographyChanged();
        },
        ^NSString *(double v) {
            return v <= 0.01 ? @"Off" : [NSString stringWithFormat:@"%.0f%%", v * 100.0];
        });

    SGModRow *alignment = SGChoiceRow(@"Text Alignment", nil, SGKeyLyricsTextAlignment,
                                      @[@"Left", @"Center"], 0);
    alignment.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };

    return SGNotedSection(@"Typography & Layout", @[
        fontSize,
        fontWeight,
        lineSpacing,
        blur,
        alignment,
    ], @"Applies immediately across both Spicy Lyrics and Standard modes.");
}

static void confirmClearLyricsCache(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Lyrics Cache?"
                                                                  message:@"Removes saved lyrics and timings from this device. They will be downloaded again as needed."
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Clear Lyrics Cache" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        SGLyricsCacheClearAll();
        SGKaraokeRefreshIfNeeded();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

static void promptGeminiAPIKey(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Gemini API Key"
        message:@"Enter a Google AI Studio API key to translate lyrics on demand. Stored locally on this device."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"AIza...";
        tf.text = SGLyricsGeminiAPIKey() ?: @"";
        tf.secureTextEntry = YES;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        SGSetLyricsGeminiAPIKey(alert.textFields.firstObject.text);
    }]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

SGModRow *SGLyricsGeminiAPIKeyRow(void) {
    SGModRow *row = SGStatActionRow(@"Gemini API Key",
                                    @"Enables on-demand lyric translations",
                                    ^NSString *{ return SGLyricsGeminiAPIKey().length ? @"Configured" : @"Not Set"; },
                                    ^{ promptGeminiAPIKey(); });
    return SGWithSymbol(row, @"sparkles");
}

SGModRow *SGLyricsTargetLanguageRow(void) {
    SGModRow *row = SGChoiceRow(@"Target Language", nil, SGKeyLyricsTargetLanguage, targetLanguageNames(), 0);
    row.choiceFooter = @"Language used for AI-translated lyrics. Results are saved locally per track.";
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return SGWithSymbol(row, @"globe");
}

static void confirmClearMediaCache(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Media Cache?"
                                                                  message:@"Removes cached album artwork and track metadata. Saved lyrics are kept."
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Clear Media Cache" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        SGMediaCacheClearAll();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

SGModRow *SGLyricsClearCacheRow(void) {
    return SGWithSymbol(
        SGStatActionRow(@"Lyrics Cache",
                        @"Saved lyrics and timing data",
                        ^NSString *{ return SGLyricsCacheFormattedSize(); },
                        ^{ confirmClearLyricsCache(); }),
        @"quote.bubble.fill"
    );
}

SGModRow *SGLyricsClearMediaCacheRow(void) {
    return SGWithSymbol(
        SGStatActionRow(@"Media Cache",
                        @"Cached artwork and track metadata",
                        ^NSString *{ return SGMediaCacheFormattedDiskUsage(); },
                        ^{ confirmClearMediaCache(); }),
        @"photo.on.rectangle"
    );
}

SGModRow *SGLyricsTier1TimeoutRow(void) {
    SGModRow *row = SGSliderRow(@"Tier-1 Timeout",
                                @"How long Prism waits for your top 4 sources before moving on",
                                1.5, 6.0, 0.5,
                                ^double { return SGLyricsTier1TimeoutSeconds(); },
                                ^(double v) {
                                    double snapped = round(v * 2.0) / 2.0;
                                    SGSetDouble(SGKeyLyricsTier1Timeout, snapped);
                                },
                                ^NSString *(double v) {
                                    return [NSString stringWithFormat:@"%.1fs", v];
                                });
    return SGWithSymbol(row, @"timer");
}

SGModRow *SGLyricsFastInstrumentalRow(void) {
    SGModRow *row = SGSwitchRow(@"Fast Instrumental Detection",
                                @"Skip secondary sources when top 4 miss and LRCLIB + Spotify confirm instrumental",
                                SGKeyLyricsFastInstrumental);
    return SGWithSymbol(row, @"pianokeys");
}

SGModRow *SGLyricsPreferSyllableOverLineRow(void) {
    SGModRow *row = SGSwitchRow(@"Prefer Syllable Over Line-by-Line",
                                @"Continue checking secondary sources if top 4 only find line-by-line lyrics.",
                                SGKeyLyricsPreferSyllableOverLine);
    row.defaultOn = (SGLyricsPreferredSyncPriority() == SGLyricsSyncPrioritySyllable);
    row.changed = ^(BOOL on) {
        if (on) SGLyricsInvalidateNonSyllableTrackCache();
        notifyLyricsChoreographyChanged();
    };
    return SGWithSymbol(row, @"waveform");
}

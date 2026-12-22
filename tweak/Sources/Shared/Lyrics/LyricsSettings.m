// The Lyrics page's parts; App/Pages.m assembles the page.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Lyrics.h"
#import "Shared/LockScreenLyrics/LockScreenLyrics.h"
#import "Shared/LyricsSources/LyricsSources.h"

NSNotificationName const SGLyricsChoreographyDidChangeNotification = @"spotifyglass.lyricsChoreographyDidChange";

static void notifyLyricsChoreographyChanged(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SGLyricsChoreographyDidChangeNotification object:nil];
    });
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
    SGModRow *fetchTimeout = SGSwitchRow(@"Lyrics Fetch Timeout",
                                         @"Show No lyrics instead of hanging when providers stall",
                                         SGKeyLyricsFetchTimeoutEnabled);
    SGModRow *timeoutDuration = SGSliderRow(@"Timeout duration", nil, 2.0, 15.0, 1.0,
        ^double { return SGLyricsFetchTimeoutSeconds(); },
        ^(double v) {
            NSInteger sec = (NSInteger)llround(v);
            if (sec < 2) sec = 2;
            if (sec > 15) sec = 15;
            SGSetInt(SGKeyLyricsFetchTimeoutSeconds, sec);
        },
        ^NSString *(double v) { return [NSString stringWithFormat:@"%lds", (long)llround(v)]; });
    timeoutDuration.visible = ^BOOL { return SGLyricsFetchTimeoutEnabled(); };

    NSMutableArray<SGModRow *> *rows = [NSMutableArray arrayWithObjects:sources,
        SGSwitchRow(@"Lyrics for every track", @"Even where Spotify has none", SGKeyLyricsAllTracks),
        fetchTimeout,
        timeoutDuration, nil];
    if (namingSource) [rows addObject:SGSwitchRow(@"Show source", @"Attribution & mapper credits at bottom of lyrics", SGKeyLyricsCredit)];
    return SGSection(@"Sources", rows);
}

SGModRow *SGLyricsRendererModeRow(void) {
    SGModRow *row = SGChoiceRow(@"Renderer Mode", nil, SGKeyLyricsRendererMode,
                                @[@"Spicy Lyrics", @"Standard (Word-by-Word)"], SGLyricsRendererSpicy);
    row.choiceNotes = @[
        @"1:1 Spicy Lyrics Mobile engine: spring word lift, held-word letter emphasis, glow, ripple scroll, and 3-dot collapse",
        @"Low-overhead Apple Music style word-by-word sweep with smooth scrolling and zero bounce, glow, or row stagger",
    ];
    row.choiceFooter = @"Applies immediately to full-screen and inline player lyrics. Standard (Word-by-Word) also engages automatically when Low Power / thermal throttling is active.";
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsSyncPriorityRow(void) {
    SGModRow *row = SGChoiceRow(@"Sync Style Priority", nil, SGKeyLyricsSyncPriority,
                                @[@"Syllable > Word > Line", @"Word > Line", @"Line Sync Only"],
                                SGLyricsSyncPrioritySyllable);
    row.choiceNotes = @[
        @"Prioritizes richest syllable timing, falling back to word then line sync",
        @"Merges mid-word syllables into whole-word sweeps, falling back to line sync",
        @"Downgrades syllable and word tracks to clean whole-line highlights",
    ];
    row.choiceFooter = @"Controls how finely timed tracks sweep across words and syllables in both renderer modes.";
    row.chosen = ^(__unused NSInteger index) {
        if (index == SGLyricsSyncPrioritySyllable) {
            SGLyricsInvalidateNonSyllableTrackCache();
        }
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsScrollSpeedRow(void) {
    SGModRow *row = SGChoiceRow(@"Scroll Speed / Smoothness", nil, SGKeyLyricsScrollSpeed,
                                @[@"Slow & Graceful", @"Balanced", @"Snappy"],
                                SGLyricsScrollSpeedSlowGraceful);
    row.choiceNotes = @[
        @"Smooth ~0.8s critically-damped spring glide carrying momentum across consecutive lines",
        @"Medium ~0.55s critically-damped glide for faster-paced tracks",
        @"Front-loaded cubic-bezier(0.4, 0, 0, 1) glide with quick arrival and soft landing",
    ];
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsEffectStrengthRow(void) {
    SGModRow *row = SGChoiceRow(@"Effects & Glow Strength", nil, SGKeyLyricsEffectStrength,
                                @[@"Off", @"Subtle", @"Spicy", @"Extra Eyecandy"],
                                SGLyricsEffectStrengthSubtle);
    row.choiceNotes = @[
        @"0.0x — Word-by-word gradient sweep with no spring lift, glow halo, or row stagger",
        @"1.0x — Reference Spicy Lyrics Mobile spring lift, held-word letter glow, and ripple stagger",
        @"1.45x — Boosted spring lift, brighter word & held-letter halos, and deeper ripple",
        @"2.0x — Maximum spring motion boost, amplified letter bloom, and lush row cascade",
    ];
    row.choiceFooter = @"Scales Spicy Lyrics spring word/letter motion boost, text glow halos, and ripple scroll stagger.";
    row.visible = ^BOOL { return SGLyricsRendererIsSpicy(); };
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsInstrumentalDotsRow(void) {
    SGModRow *row = SGSwitchRow(@"Instrumental Wavy Dots",
                                @"Progressive 3-dot interlude indicator on vocal gaps ≥ 2.2s",
                                SGKeyLyricsInstrumentalDots);
    row.changed = ^(__unused BOOL on) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLockScreenLyricsRow(void) {
    return SGOptionRow(@"Lock screen lyrics", @"Current line in place of the artist", SGKeyLockScreenLyrics);
}

SGModRow *SGLyricsTranslationLanguageRow(void) {
    SGModRow *row = SGChoiceRow(@"Translation language", nil, SGKeyLyricsTranslationLanguage, SGLyricsTranslationLanguageNames(), 0);
    row.choiceFooter = @"Used when the lyrics come with translations. Any shows the first.";
    return row;
}

// Only the redesign's lyrics view sweeps words.
SGModRow *SGLyricsWordTimingRow(void) {
    SGModRow *row = SGOptionRow(@"Simulate word timing", @"Estimate word sweep on line-only tracks", SGKeyLyricsSimulateWords);
    row.changed = ^(__unused BOOL on) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsSyllableTimingRow(void) {
    SGModRow *row = SGOptionRow(@"Simulate syllable timing", @"Split words into syllables locally (chains after word timing)", SGKeyLyricsSimulateSyllables);
    row.changed = ^(__unused BOOL on) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModSection *SGLyricsChoreographySection(void) {
    return SGNotedSection(@"Choreography", @[
        SGLyricsRendererModeRow(),
        SGLyricsSyncPriorityRow(),
        SGLyricsScrollSpeedRow(),
        SGLyricsEffectStrengthRow(),
        SGLyricsInstrumentalDotsRow(),
        SGLyricsWordTimingRow(),
        SGLyricsSyllableTimingRow(),
    ], @"Renderer and choreography settings apply live without restarting Spotify.");
}

SGModSection *SGLyricsCustomizationSection(void) {
    SGModRow *fontSize = SGSliderRow(@"Font size", nil, 0.75, 1.40, 0.05,
        ^double { return SGLyricsFontSizeScale(); },
        ^(double v) {
            SGSetDouble(SGKeyLyricsFontSizeScale, v);
            notifyLyricsChoreographyChanged();
        },
        ^NSString *(double v) { return [NSString stringWithFormat:@"%.0f%%", v * 100.0]; });

    SGModRow *fontWeight = SGChoiceRow(@"Font weight", nil, SGKeyLyricsFontWeight,
                                       @[@"Regular", @"Medium", @"Semibold", @"Bold", @"Heavy"], 3);
    fontWeight.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };

    SGModRow *lineSpacing = SGSliderRow(@"Line spacing", nil, 0.60, 1.80, 0.10,
        ^double { return SGLyricsLineSpacingScale(); },
        ^(double v) {
            SGSetDouble(SGKeyLyricsLineSpacingScale, v);
            notifyLyricsChoreographyChanged();
        },
        ^NSString *(double v) { return [NSString stringWithFormat:@"%.1fx", v]; });

    SGModRow *blur = SGSliderRow(@"Inactive line blur", @"Distance-based depth blur on non-active lines", 0.0, 1.0, 0.05,
        ^double { return SGLyricsBlurIntensity(); },
        ^(double v) {
            SGSetDouble(SGKeyLyricsBlurIntensity, v);
            notifyLyricsChoreographyChanged();
        },
        ^NSString *(double v) {
            return v <= 0.01 ? @"Off" : [NSString stringWithFormat:@"%.0f%%", v * 100.0];
        });

    SGModRow *alignment = SGChoiceRow(@"Text alignment", nil, SGKeyLyricsTextAlignment,
                                      @[@"Left", @"Center"], 0);
    alignment.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };

    return SGNotedSection(@"Appearance & Typography", @[
        fontSize,
        fontWeight,
        lineSpacing,
        blur,
        alignment,
    ], @"Changes apply immediately to both Spicy and Standard lyrics modes.");
}

static void confirmClearLyricsCache(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Lyrics Cache?"
                                                                  message:@"Removes cached lyrics tracks from memory and Documents/PrismCache. They will be re-fetched on playback."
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
        message:@"Enter your Google AI Studio Gemini API key to enable single-batch lyric translations. Stored locally on your device and cached per track."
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
    SGModRow *row = SGStatActionRow(@"Gemini API key",
                                    @"Powers single-batch lyric translations",
                                    ^NSString *{ return SGLyricsGeminiAPIKey().length ? @"Configured" : @"Not set"; },
                                    ^{ promptGeminiAPIKey(); });
    return SGWithSymbol(row, @"sparkles");
}

SGModRow *SGLyricsTargetLanguageRow(void) {
    SGModRow *row = SGChoiceRow(@"Target language", nil, SGKeyLyricsTargetLanguage, targetLanguageNames(), 0);
    row.choiceFooter = @"Target language used for Gemini-powered lyric translations. Results are cached locally per track and language.";
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return SGWithSymbol(row, @"globe");
}

static void confirmClearMediaCache(void) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear Media Cache?"
                                                                  message:@"Removes cached high-res artwork, provider assets, and track metadata (up to 150 MB LRU). Lyrics cache is kept."
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Clear Media Cache" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        SGMediaCacheClearAll();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

SGModRow *SGLyricsClearCacheRow(void) {
    return SGWithSymbol(
        SGStatActionRow(@"Clear Lyrics Cache",
                        @"Removes cached track lyrics & timings",
                        ^NSString *{ return SGLyricsCacheFormattedSize(); },
                        ^{ confirmClearLyricsCache(); }),
        @"trash"
    );
}

SGModRow *SGLyricsClearMediaCacheRow(void) {
    return SGWithSymbol(
        SGStatActionRow(@"Clear Media Cache",
                        @"Artwork, provider assets & metadata (150 MB LRU)",
                        ^NSString *{ return SGMediaCacheFormattedDiskUsage(); },
                        ^{ confirmClearMediaCache(); }),
        @"photo.on.rectangle"
    );
}

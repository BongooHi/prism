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

BOOL SGLyricsDistantBlurEnabled(void) {
    return SGEnabled(SGKeyLyricsDistantBlur);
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
    SGModRow *row = SGChoiceRow(@"Renderer Mode", nil, SGKeyLyricsRendererMode,
                                @[@"Spicy Lyrics", @"Standard (Word-by-Word)"], SGLyricsRendererSpicy);
    row.choiceNotes = @[
        @"1:1 Spicy Lyrics Mobile engine: spring word lift, held-word letter emphasis, glow, ripple scroll, and 3-dot collapse",
        @"Low-overhead Apple Music & Chroma style word-by-word sweep with smooth scrolling and zero bounce, glow, or row stagger",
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

SGModRow *SGLyricsDistantBlurRow(void) {
    SGModRow *row = SGSwitchRow(@"Distant Line Blur",
                                @"Soft depth-of-field on lines far from the active one",
                                SGKeyLyricsDistantBlur);
    row.visible = ^BOOL { return SGLyricsRendererIsSpicy(); };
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

SGModSection *SGLyricsChoreographySection(void) {
    return SGNotedSection(@"Choreography", @[
        SGLyricsRendererModeRow(),
        SGLyricsSyncPriorityRow(),
        SGLyricsScrollSpeedRow(),
        SGLyricsEffectStrengthRow(),
        SGLyricsInstrumentalDotsRow(),
        SGLyricsDistantBlurRow(),
        SGLyricsWordTimingRow(),
    ], @"Renderer and choreography settings apply live without restarting Spotify.");
}

SGModSection *SGLyricsCreditsSection(void) {
    return SGNotedSection(@"Credits", @[
        SGWithSymbol(SGLinkRow(@"Spicy Lyrics Mobile", @"TheX24 · Word-synced mobile lyrics engine", @"https://github.com/spicylyrics/mobile"), @"sparkles"),
        SGWithSymbol(SGLinkRow(@"Spicy Lyrics", @"Spikerko · Original Spicy Lyrics renderer & catalogue", @"https://github.com/Spikerko/spicy-lyrics"), @"music.quarternote.3"),
    ], @"Prism's Spicy Lyrics renderer is a native Swift + CoreAnimation port of Spicy Lyrics Mobile by TheX24, adapted from Spicy Lyrics by Spikerko.");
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

SGModRow *SGLyricsClearCacheRow(void) {
    return SGWithSymbol(
        SGStatActionRow(@"Clear Lyrics Cache",
                        @"Removes cached track lyrics & timings",
                        ^NSString *{ return SGLyricsCacheFormattedSize(); },
                        ^{ confirmClearLyricsCache(); }),
        @"trash"
    );
}

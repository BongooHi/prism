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
    return (raw == SGLyricsRendererNormal) ? SGLyricsRendererNormal : SGLyricsRendererSpicy;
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
    NSInteger raw = SGInt(SGKeyLyricsEffectStrength, SGLyricsEffectStrengthSpicy);
    if (raw < SGLyricsEffectStrengthOff || raw > SGLyricsEffectStrengthExtra) {
        return SGLyricsEffectStrengthSpicy;
    }
    return (SGLyricsEffectStrength)raw;
}

double SGLyricsEffectStrengthMultiplier(void) {
    switch (SGLyricsPreferredEffectStrength()) {
        case SGLyricsEffectStrengthOff:    return 0.0;
        case SGLyricsEffectStrengthSubtle: return 0.55;
        case SGLyricsEffectStrengthSpicy:  return 1.0;
        case SGLyricsEffectStrengthExtra:  return 1.6;
    }
    return 1.0;
}

BOOL SGLyricsInstrumentalDotsEnabled(void) {
    return SGEnabled(SGKeyLyricsInstrumentalDots);
}

SGModSection *SGLyricsSourcesSection(BOOL namingSource) {
    SGModRow *sources = SGPageRow(@"Sources", ^UIViewController *{ return SGLyricsSourcesPage(); });
    sources.value = ^NSString *{
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (NSString *key in SGLyricsOrder()) [names addObject:SGLyricsProviderFor(key).name];
        return names.count ? [names componentsJoinedByString:@", "] : @"None";
    };
    NSMutableArray<SGModRow *> *rows = [NSMutableArray arrayWithObjects:sources,
        SGSwitchRow(@"Lyrics for every track", @"Even where Spotify has none", SGKeyLyricsAllTracks), nil];
    if (namingSource) [rows addObject:SGSwitchRow(@"Show source", @"Attribution & mapper credits at bottom of lyrics", SGKeyLyricsCredit)];
    return SGSection(@"Sources", rows);
}

SGModRow *SGLyricsRendererModeRow(void) {
    SGModRow *row = SGChoiceRow(@"Renderer Mode", nil, SGKeyLyricsRendererMode,
                                @[@"Spicy Lyrics", @"Normal"], SGLyricsRendererSpicy);
    row.choiceNotes = @[
        @"Syllable gradient sweep, bell lift, additive bloom, wave scroll, and wavy dots",
        @"Stock Spotify flat line-by-line lyrics without Spicy choreography",
    ];
    row.choiceFooter = @"Applies immediately to both the full-screen lyrics page and inline player lyrics.";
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
    row.choiceFooter = @"Controls how finely timed tracks sweep across words and syllables.";
    row.visible = ^BOOL { return SGLyricsRendererIsSpicy(); };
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
        @"Smooth ~0.75s critically-damped glide with fluid per-row wave stagger",
        @"Medium ~0.52s glide for faster-paced tracks",
        @"Crisp ~0.34s response with tighter row transitions",
    ];
    row.visible = ^BOOL { return SGLyricsRendererIsSpicy(); };
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsEffectStrengthRow(void) {
    SGModRow *row = SGChoiceRow(@"Effects & Glow Strength", nil, SGKeyLyricsEffectStrength,
                                @[@"Off", @"Subtle", @"Spicy", @"Extra Eyecandy"],
                                SGLyricsEffectStrengthSpicy);
    row.choiceNotes = @[
        @"0.0x — Pure gradient sweep with no text bloom, syllable lift, or wave stagger",
        @"0.55x — Gentle syllable lift, soft text glow, and light wave stagger",
        @"1.0x — Signature Spicy multi-layer text bloom, rise-and-settle lift, and wave",
        @"1.6x — Amplified warm-white outer aura, deeper lift swell, and lush wave",
    ];
    row.choiceFooter = @"Scales multi-layer text bloom, rise-and-settle syllable lift, and per-line wave stagger.";
    row.visible = ^BOOL { return SGLyricsRendererIsSpicy(); };
    row.chosen = ^(__unused NSInteger index) {
        notifyLyricsChoreographyChanged();
    };
    return row;
}

SGModRow *SGLyricsInstrumentalDotsRow(void) {
    SGModRow *row = SGSwitchRow(@"Instrumental Wavy Dots",
                                @"Progressive 3-dot wave on vocal gaps ≥ 2.2s",
                                SGKeyLyricsInstrumentalDots);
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
    row.visible = ^BOOL { return SGLyricsRendererIsSpicy(); };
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
    ], @"Renderer and choreography settings apply live without restarting Spotify.");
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

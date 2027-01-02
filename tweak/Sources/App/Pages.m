#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "AppIcon.h"
#import "Pages.h"
#import "Shared/ArtistBlock/ArtistBlock.h"
#import "Shared/ArtistHeaders/ArtistHeaders.h"
#import "Shared/AudioEffects/AudioEffectsPage.h"
#import "Shared/Canvas/Canvas.h"
#import "Shared/Flags/Flags.h"
#import "Shared/Gestures/Gestures.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/ListeningStats/ListeningStats.h"
#import "Shared/LiveActivity/LiveActivity.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsMeanings/Meanings.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/Player/PlayerSettings.h"
#import "Shared/Power/Power.h"
#import "Shared/Privacy/Privacy.h"
#import "Shared/Typography/Typography.h"
#import "Native/Appearance/Appearance.h"
#import "Native/Home/Home.h"
#import "Native/Navbar/Navbar.h"
#import "Native/NowPlayingBar/NowPlayingBar.h"
#import "Native/Player/NowPlaying.h"
#import "Redesigned/Home/Home.h"
#import "Redesigned/Kit/SGRAccent.h"
#import "Redesigned/Kit/SGRFluidArtwork.h"
#import "Redesigned/Lyrics/LyricsText.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Redesigned/Player/PlayerLayout.h"

NSString *const SGRedesignedUIInfo =
    @"Prism's custom interface featuring translucent glass chrome, full-bleed artwork, and an Apple Music-inspired layout.\n\n"
     "Turning this off restores Spotify's standard interface without resetting your saved preferences.";

void SGSetRedesignedUI(BOOL on) {
    SGSetEnabled(SGKeyRedesign, on);
}

static void offerRestart(BOOL on) {
    SGPresentRestartRequiredSheet(SGTopController(), @"Restart Required",
                                  on ? @"Prism Interface will take effect after restarting Spotify."
                                     : @"Spotify's standard interface will be restored after restarting Spotify.");
}

static SGModRow *unavailableRow(void) {
    SGModRow *row = SGStatActionRow(@"Prism Interface", nil, ^NSString *{ return @"Requires iOS 26"; }, ^{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Requires iOS 26"
            message:[NSString stringWithFormat:@"Prism Interface requires iOS 26 or later. This device is running iOS %@, so Prism uses Spotify's standard layout with all compatible enhancements enabled.", UIDevice.currentDevice.systemVersion]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [SGTopController() presentViewController:alert animated:YES completion:nil];
    });
    return SGWithSymbol(row, @"sparkles");
}

static SGModRow *typographyRow(void) {
    SGModRow *row = SGWithSymbol(SGPageRow(@"Typography", ^UIViewController *{ return SGTypographySettingsPage(); }), @"textformat");
    row.value = ^NSString *{ return SGAppFontCurrentDisplayName(); };
    return row;
}

static NSString *lyricsSourcesSummary(void) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *key in SGLyricsOrder()) {
        NSString *name = SGLyricsProviderFor(key).name;
        if (name.length) [names addObject:name];
    }
    if (names.count == 0) return @"None";
    if (names.count == 1) return names.firstObject;
    return [NSString stringWithFormat:@"%@ +%lu", names.firstObject, (unsigned long)(names.count - 1)];
}

#pragma mark - Composed Subpages

static UIViewController *fluidBackgroundPage(void) {
    return [[SGModPage alloc] initWithTitle:@"Fluid Background"
                                      intro:nil
                                   sections:@[SGRFluidMotionSection(YES)]
                                     footer:@"Live animated color field behind Now Playing and Lyrics. Automatically lowers frame rate in Low Power Mode or under thermal load."];
}

static UIViewController *lyricsExperiencePage(void) {
    BOOL redesigned = SGRedesignedUIStored();
    NSMutableArray<SGModSection *> *sections = [NSMutableArray array];

    NSMutableArray<SGModRow *> *generalRows = [NSMutableArray arrayWithObjects:
        SGWithSymbol(SGSwitchRow(@"Lyrics for Every Track", @"Fetch lyrics even when Spotify provides none", SGKeyLyricsAllTracks), @"music.note"),
        nil];
    if (redesigned) {
        [generalRows addObject:SGWithSymbol(SGSwitchRow(@"Show Source Credit", @"Display lyrics provider attribution at the bottom", SGKeyLyricsCredit), @"text.badge.checkmark")];
    } else {
        [generalRows addObject:SGWithSymbol(SGGlassLyricsRow(), @"sparkles")];
    }
    [generalRows addObject:SGWithSymbol(SGLockScreenLyricsRow(), @"lock.display")];
    if (redesigned) {
        [generalRows addObject:SGLyricsShowLoadingSourceRow()];
    }
    [sections addObject:SGSection(@"General", generalRows)];

    if (redesigned) {
        [sections addObject:SGLyricsChoreographySection()];
        [sections addObject:SGLyricsCustomizationSection()];
        [sections addObject:SGNotedSection(@"Line Meanings", @[
            SGWithSymbol(SGLyricsMeaningsRow(), @"text.book.closed.fill"),
            SGWithSymbol(SGLyricsGeniusTokenRow(), @"key.fill"),
            SGLyricsMeaningsStatusRow(),
        ], @"Touch and hold an underlined lyric line to read annotations. An optional Genius API token queries Genius directly.")];
    }

    return [[SGModPage alloc] initWithTitle:@"Lyrics Experience" intro:nil sections:sections footer:nil];
}

static UIViewController *lyricsTranslationPage(void) {
    NSMutableArray<SGModSection *> *sections = [NSMutableArray array];
    if (SGRedesignedUIStored()) {
        [sections addObject:SGNotedSection(@"Display", @[
            SGWithSymbol(SGRLyricsTextSizesRow(), @"textformat.size"),
            SGWithSymbol(SGLyricsTranslationLanguageRow(), @"character.book.closed.fill"),
        ], @"Control the order of lyrics, pronunciation, and translations when provided by a source.")];
        [sections addObject:SGNotedSection(@"AI Translation", @[
            SGLyricsTargetLanguageRow(),
            SGLyricsGeminiAPIKeyRow(),
        ], @"Optional Gemini-powered line translations cached locally per track.")];
    } else {
        [sections addObject:SGNotedSection(@"Language", @[
            SGWithSymbol(SGLyricsTranslationLanguageRow(), @"character.book.closed.fill"),
        ], @"Translation and romanization overlays are available when Prism Interface is enabled.")];
    }
    return [[SGModPage alloc] initWithTitle:@"Translation & Romanization" intro:nil sections:sections footer:nil];
}

static UIViewController *labsAndFlagsPage(void) {
    return [[SGModPage alloc] initWithTitle:@"Labs & Feature Flags"
                                      intro:SGRestartNote
                                   sections:@[
                                       SGNotedSection(@"Experimental", @[
                                           SGWithSymbol(SGPageRow(@"Labs", ^UIViewController *{ return SGLabsPage(); }), @"testtube.2"),
                                           SGWithSymbol(SGPageRow(@"All Feature Flags", ^UIViewController *{ return SGAllFlagsPage(); }), @"flag.fill"),
                                       ], @"Override Spotify's internal remote-configuration switches. Changes require restarting Spotify."),
                                   ]
                                     footer:nil];
}

UIViewController *SGPlayerSettingsPage(void) {
    BOOL native = !SGRedesignedUIStored();
    NSMutableArray<SGModSection *> *sections = [NSMutableArray array];

    if (native) {
        [sections addObject:SGSection(@"Player & Queue", @[
            SGWithSymbol(SGPageRow(@"Now Playing Bar", ^UIViewController *{ return SGNowPlayingBarSettingsPage(); }), @"play.fill"),
            SGWithSymbol(SGPageRow(@"Queue & Devices", ^UIViewController *{ return SGQueueSettingsPage(); }), @"music.note.list"),
            SGWithSymbol(SGPageRow(@"Gestures", ^UIViewController *{ return SGGesturesSettingsPage(); }), @"hand.tap.fill"),
            SGWithSymbol(SGPageRow(@"Lock Screen Widget", ^UIViewController *{ return SGLockScreenWidgetPage(); }), @"lock.fill"),
        ])];
        [sections addObjectsFromArray:SGNativePlayerScreenSections()];
    } else {
        SGModRow *artLayout = SGWithSymbol(SGPageRow(@"Artwork & Album Disc", ^UIViewController *{ return SGRArtworkLayoutSettingsPage(); }), @"opticaldisc.fill");
        artLayout.value = ^NSString *{ return SGRArtworkLayoutSummary(); };

        [sections addObject:SGSection(@"Layout & Controls", @[
            artLayout,
            SGWithSymbol(SGPageRow(@"Controls & Header Buttons", ^UIViewController *{ return SGRNowPlayingBarSettingsPage(); }), @"slider.horizontal.3"),
            SGWithSymbol(SGPageRow(@"Gestures", ^UIViewController *{ return SGGesturesSettingsPage(); }), @"hand.tap.fill"),
            SGWithSymbol(SGPageRow(@"Lock Screen Widget", ^UIViewController *{ return SGLockScreenWidgetPage(); }), @"lock.fill"),
        ])];
    }

    return [[SGModPage alloc] initWithTitle:@"Player Layout & Controls" intro:nil sections:sections footer:nil];
}

UIViewController *SGNavbarPage(void) {
    return SGRedesignedUIStored() ? SGRNavbarSettingsPage() : SGNavbarSettingsPage();
}

#pragma mark - Root Sections (1. Appearance, 2. Now Playing, 3. Lyrics, 4. Audio & Haptics, 5. General)

SGModSection *SGAppearanceSection(void) {
    NSMutableArray<SGModRow *> *rows = [NSMutableArray array];
    [rows addObject:SGAppIconRow()];
    [rows addObject:typographyRow()];

    if (!SGRedesignAvailable()) {
        [rows addObject:unavailableRow()];
        [rows addObjectsFromArray:SGNativeAppearanceRows()];
        return SGNotedSection(@"Appearance", rows, @"Interface changes take effect after restarting Spotify. App Icon applies immediately.");
    }

    SGModRow *redesign = SGOptionRow(@"Prism Interface", nil, SGKeyRedesign);
    redesign.glows = YES;
    redesign.info = SGRedesignedUIInfo;
    redesign.changed = ^(BOOL on) {
        SGSetRedesignedUI(on);
        offerRestart(on);
    };
    [rows addObject:SGWithSymbol(redesign, @"paintbrush.fill")];
    [rows addObjectsFromArray:SGRedesignedUIStored() ? SGRAppearanceRows() : SGNativeAppearanceRows()];
    if (SGRedesignedUIStored()) {
        SGModRow *appleStyle = SGSwitchRow(@"Apple Music Style", @"Compact floating mini player and navigation chrome", SGRKeyAppleMusicStyle);
        appleStyle.changed = ^(__unused BOOL on) {
            SGPresentRestartRequiredSheet(SGTopController(), @"Restart Required",
                                          @"Restart Spotify to apply the updated navigation style.");
        };
        [rows addObject:SGWithSymbol(appleStyle, @"dock.rectangle")];
    }
    return SGNotedSection(@"Appearance", rows, @"Interface changes take effect after restarting Spotify. App Icon applies immediately.");
}

SGModSection *SGNowPlayingSection(void) {
    BOOL redesigned = SGRedesignedUIStored();
    NSMutableArray<SGModRow *> *rows = [NSMutableArray array];

    SGModRow *canvas = SGWithSymbol(SGPageRow(@"Animated Artwork", ^UIViewController *{ return SGCanvasSettingsPage(); }), @"sparkles.tv.fill");
    canvas.value = ^NSString *{ return SGCanvasSummary(); };
    [rows addObject:canvas];

    if (redesigned) {
        SGModRow *fluid = SGWithSymbol(SGPageRow(@"Fluid Background", ^UIViewController *{ return fluidBackgroundPage(); }), @"sparkles");
        fluid.value = ^NSString *{ return SGRFluidSummary(); };
        [rows addObject:fluid];
    }

    [rows addObject:SGWithSymbol(SGPageRow(@"Player Layout & Controls", ^UIViewController *{ return SGPlayerSettingsPage(); }), @"play.fill")];

    if (@available(iOS 17.0, *)) {
        SGModRow *liveActivity = SGWithSymbol(SGPageRow(@"Live Activity", ^UIViewController *{ return SGLiveActivitySettingsPage(); }), @"platter.filled.top.iphone");
        liveActivity.value = ^NSString *{ return SGLiveActivitySummary(); };
        [rows addObject:liveActivity];
    }

    return SGSection(@"Now Playing", rows);
}

SGModSection *SGLyricsSection(void) {
    NSMutableArray<SGModRow *> *rows = [NSMutableArray array];

    [rows addObject:SGWithSymbol(SGPageRow(@"Lyrics Experience", ^UIViewController *{ return lyricsExperiencePage(); }), @"quote.bubble.fill")];

    SGModRow *sources = SGWithSymbol(SGPageRow(@"Lyrics Sources", ^UIViewController *{ return SGLyricsSourcesPage(); }), @"arrow.up.arrow.down.circle.fill");
    sources.value = ^NSString *{ return lyricsSourcesSummary(); };
    [rows addObject:sources];

    [rows addObject:SGWithSymbol(SGPageRow(@"Translation & Romanization", ^UIViewController *{ return lyricsTranslationPage(); }), @"globe")];

    if (SGRedesignedUIStored()) {
        [rows addObject:SGCanvasLyricsBackgroundRow()];
    }

    return SGSection(@"Lyrics", rows);
}

SGModSection *SGAudioHapticsSection(void) {
    SGModRow *musicHaptics = SGWithSymbol(SGPageRow(@"Music Haptics", ^UIViewController *{ return SGMusicHapticsSettingsPage(); }), @"iphone.radiowaves.left.and.right");
    musicHaptics.value = ^NSString *{ return SGMusicHapticsSummary(); };

    SGModRow *interfaceHaptics = SGWithSymbol(SGPageRow(@"Interface Haptics", ^UIViewController *{ return SGInterfaceHapticsSettingsPage(); }), @"hand.tap.fill");
    interfaceHaptics.value = ^NSString *{ return SGInterfaceHapticsSummary(); };

    SGModRow *audioEffects = SGWithSymbol(SGPageRow(@"Audio Effects & Speed", ^UIViewController *{ return SGDSPSettingsPage(); }), @"waveform");
    audioEffects.value = ^NSString *{ return SGDSPSummary(); };

    return SGSection(@"Audio & Haptics", @[
        musicHaptics,
        interfaceHaptics,
        audioEffects,
    ]);
}

SGModSection *SGGeneralSection(void) {
    SGModRow *listeningStats = SGWithBadge(
        SGPageRow(@"Listening Stats", ^UIViewController *{ return SGListeningStatsPage(); }),
        @"chart.bar.fill",
        [UIColor colorWithRed:0.18 green:0.78 blue:0.44 alpha:1.0]
    );
    listeningStats.value = ^NSString *{ return SGListeningStatsRowSummary(); };

    SGModRow *artistHeaders = SGWithSymbol(SGPageRow(@"Artist Headers", ^UIViewController *{ return SGArtistHeaderSourcesPage(); }), @"music.mic");
    artistHeaders.value = ^NSString *{
        NSUInteger custom = SGCustomArtistHeaderCount();
        return custom > 0 ? [NSString stringWithFormat:@"%lu Custom", (unsigned long)custom] : nil;
    };

    SGModRow *blocked = SGWithSymbol(SGPageRow(@"Blocked Artists", ^UIViewController *{ return SGArtistBlockSettingsPage(); }), @"person.crop.circle.badge.xmark");
    blocked.value = ^NSString *{
        return SGFlag(SGKeyArtistBlock, NO) ? @(SGBlockedArtists().count).stringValue : @"Off";
    };

    SGModRow *power = SGWithSymbol(SGPageRow(@"Battery & Performance", ^UIViewController *{ return SGPowerSettingsPage(); }), @"battery.100percent.bolt");
    power.value = ^NSString *{ return SGPowerStatusSummary(); };

    return SGSection(@"General", @[
        SGWithSymbol(SGPageRow(@"Tab Bar", ^UIViewController *{ return SGNavbarPage(); }), @"dock.rectangle"),
        SGWithSymbol(SGPageRow(SGRedesignedUIStored() ? @"Home" : @"Home & Library", ^UIViewController *{
            return SGRedesignedUIStored() ? SGRHomeSettingsPage() : SGHomeSettingsPage();
        }), @"house.fill"),
        artistHeaders,
        listeningStats,
        blocked,
        SGWithSymbol(SGPageRow(@"Privacy & Clutter", ^UIViewController *{ return SGPrivacySettingsPage(); }), @"hand.raised.fill"),
        power,
        SGWithSymbol(SGPageRow(@"Labs & Feature Flags", ^UIViewController *{ return labsAndFlagsPage(); }), @"testtube.2"),
    ]);
}

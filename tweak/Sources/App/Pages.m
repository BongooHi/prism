#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "AppIcon.h"
#import "Pages.h"
#import "Shared/ArtistBlock/ArtistBlock.h"
#import "Shared/ArtistHeaders/ArtistHeaders.h"
#import "Shared/Canvas/Canvas.h"
#import "Shared/Gestures/Gestures.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsMeanings/Meanings.h"
#import "Shared/Player/PlayerSettings.h"
#import "Native/Appearance/Appearance.h"
#import "Native/Navbar/Navbar.h"
#import "Native/NowPlayingBar/NowPlayingBar.h"
#import "Native/Player/NowPlaying.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/LiveActivity/LiveActivity.h"
#import "Shared/Typography/Typography.h"
#import "Redesigned/Lyrics/LyricsText.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Redesigned/Player/PlayerLayout.h"
#import "Redesigned/Kit/SGRAccent.h"

NSString *const SGRedesignedUIInfo = @"Prism's Liquid Glass interface, inspired by Apple Music. Turning this off reverts to stock/legacy Spotify UI without wiping your saved settings.\n\nThe legacy look keeps Spotify's own screens while letting you customize them.";

void SGSetRedesignedUI(BOOL on) {
    SGSetEnabled(SGKeyRedesign, on);
}

// The whole look changes hands at launch, so the switch asks for the restart straight away rather than
// leaving Spotify half in the old look.
static void offerRestart(BOOL on) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Restart Spotify"
        message:on ? @"The redesign takes over when Spotify starts again. Spotify closes now; open it again to see it." : @"Spotify's own look comes back when Spotify starts again. Spotify closes now; open it again to see it."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Later" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Restart now" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { SGRestartSpotify(); }]];
    [SGTopController() presentViewController:alert animated:YES completion:nil];
}

// Below iOS 26 the row is not a switch: Liquid Glass is the redesign, and the system draws it from
// that version on, so the row reads out what is missing and the card carries the native look's rows alone.
static SGModRow *unavailableRow(void) {
    SGModRow *row = SGStatActionRow(@"Redesigned UI", nil, ^NSString *{ return @"Needs iOS 26"; }, ^{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Redesigned UI"
            message:[NSString stringWithFormat:@"The redesign is built on Liquid Glass, which iOS 26 draws and no earlier version can. This phone runs iOS %@, so the mod gives you its legacy look instead: Spotify's own screens with everything else the mod adds on them.", UIDevice.currentDevice.systemVersion]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [SGTopController() presentViewController:alert animated:YES completion:nil];
    });
    return SGWithSymbol(row, @"sparkles");
}

static SGModRow *appFontRow(void) {
    SGModRow *row = SGWithSymbol(SGPageRow(@"App Font", ^UIViewController *{ return SGTypographySettingsPage(); }), @"textformat");
    row.value = ^NSString *{ return SGAppFontCurrentDisplayName(); };
    return row;
}

SGModSection *SGAppearanceSection(void) {
    if (!SGRedesignAvailable()) {
        NSMutableArray<SGModRow *> *rows = [NSMutableArray arrayWithObject:unavailableRow()];
        [rows addObjectsFromArray:SGNativeAppearanceRows()];
        [rows addObject:appFontRow()];
        [rows addObject:SGAppIconRow()];
        return SGNotedSection(@"Appearance", rows, @"Changes apply after you restart Spotify. App Icon applies immediately.");
    }
    SGModRow *redesign = SGOptionRow(@"Redesigned UI", nil, SGKeyRedesign);
    redesign.glows = YES;
    redesign.info = SGRedesignedUIInfo;
    redesign.changed = ^(BOOL on) {
        SGSetRedesignedUI(on);
        offerRestart(on);
    };
    NSMutableArray<SGModRow *> *rows = [NSMutableArray arrayWithObject:SGWithSymbol(redesign, @"paintbrush.fill")];
    [rows addObjectsFromArray:SGRedesignedUIStored() ? SGRAppearanceRows() : SGNativeAppearanceRows()];
    if (SGRedesignedUIStored()) {
        [rows addObject:SGWithSymbol(SGSwitchRow(@"Apple Music style", nil, SGRKeyAppleMusicStyle), @"dock.rectangle")];

        SGModRow *layout = SGWithSymbol(SGPageRow(@"Artwork & Album CD", ^UIViewController *{ return SGRArtworkLayoutSettingsPage(); }), @"opticaldisc.fill");
        layout.value = ^NSString *{ return SGRArtworkLayoutSummary(); };
        [rows addObject:layout];
    }
    SGModRow *artistHeaders = SGWithSymbol(SGPageRow(@"Artist Headers", ^UIViewController *{ return SGArtistHeaderSourcesPage(); }), @"music.mic");
    artistHeaders.value = ^NSString *{
        NSUInteger custom = SGCustomArtistHeaderCount();
        return custom > 0 ? [NSString stringWithFormat:@"%lu custom", (unsigned long)custom] : nil;
    };
    [rows addObject:artistHeaders];
    [rows addObject:appFontRow()];
    [rows addObject:SGAppIconRow()];
    return SGNotedSection(@"Appearance", rows, @"Changes apply after you restart Spotify. App Icon and Artwork Layout preview apply immediately.");
}

UIViewController *SGNavbarPage(void) {
    return SGRedesignedUIStored() ? SGRNavbarSettingsPage() : SGNavbarSettingsPage();
}

// Pronunciation, translation, word sweeping and line meanings exist only in the redesign's lyrics view.
static UIViewController *lyricsPage(void) {
    BOOL redesigned = SGRedesignedUIStored();
    NSMutableArray<SGModRow *> *more = [NSMutableArray arrayWithObject:SGLockScreenLyricsRow()];
    if (!redesigned) [more insertObject:SGGlassLyricsRow() atIndex:0];
    NSMutableArray<SGModSection *> *sections = [NSMutableArray arrayWithObject:SGLyricsSourcesSection(redesigned)];
    if (redesigned) {
        [sections addObject:SGLyricsChoreographySection()];
        [sections addObject:SGLyricsCustomizationSection()];
        [sections addObject:SGSection(@"Display", @[
            SGCanvasLyricsBackgroundRow(),
            SGRLyricsTextSizesRow(),
            SGLyricsTranslationLanguageRow(),
            SGLyricsTargetLanguageRow(),
            SGLyricsGeminiAPIKeyRow(),
        ])];
        [sections addObject:SGNotedSection(@"Line meanings", @[
            SGLyricsMeaningsRow(),
            SGLyricsGeniusTokenRow(),
            SGLyricsMeaningsStatusRow(),
        ], @"Hold an underlined line to view. Optional Genius API token uses the official api.genius.com endpoint directly.")];
    }
    [sections addObject:SGSection(nil, more)];
    [sections addObject:SGSection(nil, @[SGLyricsClearCacheRow(), SGLyricsClearMediaCacheRow()])];
    return [[SGModPage alloc] initWithTitle:@"Lyrics" intro:SGRestartNote sections:sections footer:nil];
}

UIViewController *SGPlayerSettingsPage(void) {
    SGModRow *blocked = SGPageRow(@"Blocked artists", ^UIViewController *{ return SGArtistBlockSettingsPage(); });
    blocked.value = ^NSString *{
        return SGFlag(SGKeyArtistBlock, NO) ? @(SGBlockedArtists().count).stringValue : @"Off";
    };
    BOOL native = !SGRedesignedUIStored();

    SGModRow *canvas = SGWithSymbol(SGPageRow(@"Animated Artwork & Canvas", ^UIViewController *{ return SGCanvasSettingsPage(); }), @"sparkles.tv.fill");
    canvas.value = ^NSString *{ return SGCanvasSummary(); };

    NSMutableArray<SGModSection *> *sections = [NSMutableArray arrayWithObject:SGSection(nil, @[
        SGWithSymbol(SGPageRow(@"Gestures", ^UIViewController *{ return SGGesturesSettingsPage(); }), @"hand.tap"),
        SGWithSymbol(SGPageRow(@"Lyrics", ^UIViewController *{ return lyricsPage(); }), @"quote.bubble.fill"),
        canvas,
        SGWithSymbol(blocked, @"person.crop.circle.badge.xmark"),
    ])];
    NSMutableArray<SGModRow *> *pages = [NSMutableArray array];
    if (native) {
        [pages addObject:SGWithSymbol(SGPageRow(@"Now playing bar", ^UIViewController *{ return SGNowPlayingBarSettingsPage(); }), @"play.fill")];
        [pages addObject:SGWithSymbol(SGPageRow(@"Queue & devices", ^UIViewController *{ return SGQueueSettingsPage(); }), @"music.note.list")];
    } else {
        [pages addObject:SGWithSymbol(SGPageRow(@"Now playing", ^UIViewController *{ return SGRNowPlayingBarSettingsPage(); }), @"play.fill")];
    }
    [pages addObject:SGWithSymbol(SGPageRow(@"Lock screen widget", ^UIViewController *{ return SGLockScreenWidgetPage(); }), @"lock.fill")];
    [sections addObject:SGSection(nil, pages)];
    if (native) [sections addObjectsFromArray:SGNativePlayerScreenSections()];
    // Vibrations hook Spotify's own controls and its audio, so they answer under either look.
    [sections addObjectsFromArray:SGVibrationsSections()];

    return [[SGModPage alloc] initWithTitle:@"Player" intro:SGRestartNote sections:sections footer:nil];
}

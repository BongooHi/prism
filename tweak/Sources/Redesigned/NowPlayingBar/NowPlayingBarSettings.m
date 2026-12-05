// The Now playing page of the redesign, under Player (App/Pages.m puts it there): the bar and the
// player behind it.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "NowPlayingBar.h"
#import "Redesigned/Player/Player.h"
#import "Redesigned/Player/PlayerLayout.h"
#import "Redesigned/Player/PlayerMenu.h"
#import "Redesigned/Player/PlayerQueue.h"

UIViewController *SGRNowPlayingBarSettingsPage(void) {
    SGModRow *barStyle = SGWithSymbol(
        SGChoiceRow(@"Bar style",
                    @"Collapsing Apple Music or Spotify",
                    SGRKeyBarStyle,
                    @[@"Apple Music", @"Spotify"],
                    0),
        @"dock.rectangle"
    );
    barStyle.choiceNotes = @[
        @"Collapsing bottom pill bar with rounded-square cover",
        @"Full-width miniplayer with progress bar and static tab bar",
    ];

    SGModRow *layout = SGWithSymbol(SGPageRow(@"Artwork & Album CD", ^UIViewController *{ return SGRArtworkLayoutSettingsPage(); }), @"opticaldisc.fill");
    layout.value = ^NSString *{ return SGRArtworkLayoutSummary(); };

    return [[SGModPage alloc] initWithTitle:@"Now playing" intro:SGRestartNote sections:@[
        SGSection(@"Design & Layout", @[
            barStyle,
            layout,
            SGWithSymbol(SGSwitchRow(@"Moving background", @"Animated artwork color field behind Now Playing", SGRKeyPlayerMotion), @"sparkles"),
        ]),
        SGSection(@"Now Playing Controls", @[
            SGWithSymbol(SGSwitchRow(@"Prism ⋯ glass menu", @"Smooth Liquid Glass quick-settings popover on the Now Playing ⋯ button", SGRKeyPlayerGlassMenu), @"ellipsis.circle.fill"),
            SGWithSymbol(SGSwitchRow(@"Continue Playing queue", @"Apple Music-style queue sheet with Shuffle, Repeat, and Sleep Timer", SGRKeyContinuePlayingQueue), @"music.note.list"),
            SGWithSymbol(SGSwitchRow(@"Audio quality badge", @"Flat matte codec badge below the scrub bar; tap for live output route", SGRKeyAudioQualityPill), @"waveform"),
            SGWithSymbol(SGHideRow(@"Hide the device button", nil, SGRHideBarConnect), @"hifispeaker.fill"),
        ]),
    ] footer:nil];
}

// The Now playing page of the redesign, under Player (App/Pages.m puts it there): the bar and the
// player behind it.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "NowPlayingBar.h"
#import "Redesigned/Kit/SGRFluidArtwork.h"
#import "Redesigned/Player/Player.h"
#import "Redesigned/Player/PlayerLayout.h"
#import "Redesigned/Player/PlayerMenu.h"
#import "Redesigned/Player/PlayerQueue.h"
#import "Shared/Canvas/Canvas.h"

UIViewController *SGRNowPlayingBarSettingsPage(void) {
    SGModRow *layout = SGWithSymbol(SGPageRow(@"Artwork & Album CD", ^UIViewController *{ return SGRArtworkLayoutSettingsPage(); }), @"opticaldisc.fill");
    layout.value = ^NSString *{ return SGRArtworkLayoutSummary(); };

    SGModRow *canvas = SGWithSymbol(SGPageRow(@"Animated Artwork & Canvas", ^UIViewController *{ return SGCanvasSettingsPage(); }), @"sparkles.tv.fill");
    canvas.value = ^NSString *{ return SGCanvasSummary(); };

    SGModRow *hdrAdd = SGWithSymbol(SGSwitchRow(@"Like / Plus button", @"Show save/heart button beside the title", SGRKeyPlayerHeaderShowAdd), @"plus.circle.fill");
    hdrAdd.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };
    SGModRow *hdrMore = SGWithSymbol(SGSwitchRow(@"More (⋯) button", @"Show track options menu beside the title", SGRKeyPlayerHeaderShowMore), @"ellipsis.circle.fill");
    hdrMore.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };
    SGModRow *hdrLyrics = SGWithSymbol(SGOptionRow(@"Quick Lyrics button", @"Add a compact lyrics toggle to the title row", SGRKeyPlayerHeaderShowLyrics), @"quote.bubble");
    hdrLyrics.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };
    SGModRow *hdrQueue = SGWithSymbol(SGOptionRow(@"Quick Queue button", @"Add a compact queue toggle to the title row", SGRKeyPlayerHeaderShowQueue), @"list.bullet");
    hdrQueue.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };

    SGModRow *hideSR = SGWithSymbol(SGOptionRow(@"Hide Shuffle & Repeat", @"Spread Previous, Play/Pause, and Next wider apart", SGRKeyHideShuffleRepeat), @"shuffle");
    hideSR.changed = ^(__unused BOOL on) { SGRPlayerRefreshControlsLayout(); };
    SGModRow *likeStar = SGWithSymbol(SGOptionRow(@"Apple Music star Like button", @"Show a white star instead of the Like/Checkmark button", SGRKeyPlayerLikeStarStyle), @"star.fill");
    likeStar.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };

    return [[SGModPage alloc] initWithTitle:@"Now playing" intro:SGRestartNote sections:@[
        SGSection(@"Design & Layout", @[
            layout,
            canvas,
        ]),
        SGNotedSection(@"Header Actions", @[
            hdrAdd,
            hdrMore,
            hdrLyrics,
            hdrQueue,
            likeStar,
        ], @"Changes to header action buttons apply immediately."),
        SGRFluidMotionSection(YES),
        SGSection(@"Now Playing Controls", @[
            hideSR,
            SGWithSymbol(SGSwitchRow(@"Prism ⋯ glass menu", @"Smooth Liquid Glass quick-settings popover on the Now Playing ⋯ button", SGRKeyPlayerGlassMenu), @"ellipsis.circle.fill"),
            SGWithSymbol(SGSwitchRow(@"Continue Playing queue", @"Apple Music-style queue sheet with Shuffle, Repeat, and Sleep Timer", SGRKeyContinuePlayingQueue), @"music.note.list"),
            SGWithSymbol(SGSwitchRow(@"Audio quality badge", @"Flat matte codec badge below the scrub bar; tap for live output route", SGRKeyAudioQualityPill), @"waveform"),
            SGWithSymbol(SGHideRow(@"Hide the device button", nil, SGRHideBarConnect), @"hifispeaker.fill"),
        ]),
    ] footer:nil];
}

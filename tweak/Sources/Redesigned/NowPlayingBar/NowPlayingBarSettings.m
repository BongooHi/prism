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
    SGModRow *hdrAdd = SGWithSymbol(SGSwitchRow(@"Favorite Button", @"Show save button beside the track title", SGRKeyPlayerHeaderShowAdd), @"plus.circle.fill");
    hdrAdd.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };
    SGModRow *hdrMore = SGWithSymbol(SGSwitchRow(@"More Options Button", @"Show track actions menu beside the title", SGRKeyPlayerHeaderShowMore), @"ellipsis.circle.fill");
    hdrMore.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };
    SGModRow *hdrLyrics = SGWithSymbol(SGOptionRow(@"Quick Lyrics Button", @"Add a compact lyrics toggle to the header row", SGRKeyPlayerHeaderShowLyrics), @"quote.bubble");
    hdrLyrics.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };
    SGModRow *hdrQueue = SGWithSymbol(SGOptionRow(@"Quick Queue Button", @"Add a compact queue toggle to the header row", SGRKeyPlayerHeaderShowQueue), @"list.bullet");
    hdrQueue.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };

    SGModRow *hideSR = SGWithSymbol(SGOptionRow(@"Hide Shuffle & Repeat", @"Give transport controls extra breathing room", SGRKeyHideShuffleRepeat), @"shuffle");
    hideSR.changed = ^(__unused BOOL on) { SGRPlayerRefreshControlsLayout(); };
    SGModRow *likeStar = SGWithSymbol(SGOptionRow(@"Star Favorite Icon", @"Use a star icon instead of the checkmark button", SGRKeyPlayerLikeStarStyle), @"star.fill");
    likeStar.changed = ^(__unused BOOL on) { SGRPlayerRefreshHeaderLayout(); };

    return [[SGModPage alloc] initWithTitle:@"Controls & Header Buttons" intro:nil sections:@[
        SGNotedSection(@"Header Actions", @[
            hdrAdd,
            hdrMore,
            hdrLyrics,
            hdrQueue,
            likeStar,
        ], @"Header button changes apply immediately."),
        SGSection(@"Now Playing Controls", @[
            hideSR,
            SGWithSymbol(SGSwitchRow(@"Glass Quick Menu", @"Show Prism's frosted popover menu on the More button", SGRKeyPlayerGlassMenu), @"ellipsis.circle.fill"),
            SGWithSymbol(SGSwitchRow(@"Continue Playing Queue", @"Redesigned queue sheet with Shuffle, Repeat, and Sleep Timer", SGRKeyContinuePlayingQueue), @"music.note.list"),
            SGWithSymbol(SGSwitchRow(@"Audio Quality Badge", @"Display audio quality pill below the scrubber", SGRKeyAudioQualityPill), @"waveform"),
            SGWithSymbol(SGHideRow(@"Hide Device Picker", @"Remove the output device button from the mini player", SGRHideBarConnect), @"hifispeaker.fill"),
        ]),
    ] footer:nil];
}

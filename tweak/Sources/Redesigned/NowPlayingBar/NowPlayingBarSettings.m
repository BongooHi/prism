// The Now playing page of the redesign, under Player (App/Pages.m puts it there): the bar and the
// player behind it.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "NowPlayingBar.h"
#import "Redesigned/Player/Player.h"
#import "Redesigned/Player/PlayerLayout.h"
#import "Redesigned/Player/PlayerQueue.h"

UIViewController *SGRNowPlayingBarSettingsPage(void) {
    SGModRow *layout = SGWithSymbol(SGPageRow(@"Artwork & Layout", ^UIViewController *{ return SGRArtworkLayoutSettingsPage(); }), @"square.stack.fill");
    layout.value = ^NSString *{ return SGRArtworkLayoutSummary(); };

    return [[SGModPage alloc] initWithTitle:@"Now playing" intro:SGRestartNote sections:@[
        SGSection(@"Layout & Visuals", @[
            layout,
            SGWithSymbol(SGSwitchRow(@"Moving background", @"Animated artwork color field behind Now Playing", SGRKeyPlayerMotion), @"sparkles"),
        ]),
        SGSection(@"Controls & Overlays", @[
            SGWithSymbol(SGSwitchRow(@"Continue Playing queue", @"Apple Music-style queue sheet with 5-pill controls and sleep timer", SGRKeyContinuePlayingQueue), @"music.note.list"),
            SGWithSymbol(SGSwitchRow(@"Audio quality & route pill", @"Shows live stream tier/codec and opens the AVAudioSession route popover", SGRKeyAudioQualityPill), @"waveform"),
            SGWithSymbol(SGHideRow(@"Hide the device button", nil, SGRHideBarConnect), @"hifispeaker.fill"),
        ]),
    ] footer:nil];
}

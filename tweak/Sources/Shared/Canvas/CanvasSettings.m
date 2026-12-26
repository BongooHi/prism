// Animated Artwork / Canvas settings page (applies live without restart).
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Canvas.h"

UIViewController *SGCanvasSettingsPage(void) {
    BOOL (^masterOn)(void) = ^BOOL { return SGCanvasEnabled(); };

    SGModRow *master = SGSwitchRow(@"Animated Artwork & Canvas",
                                   @"Full-bleed animated cover in upper Now Playing with frosted lower controls",
                                   SGKeyCanvasEnabled);
    master.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };

    NSArray<NSString *> *priorities = @[
        @"Apple Music first",
        @"Spotify first",
        @"Apple Music only",
        @"Spotify only",
    ];
    SGModRow *sourceRow = SGChoiceRow(@"Source priority", nil, SGKeyCanvasSourcePriority, priorities, SGCanvasPriorityAppleFirst);
    sourceRow.choiceNotes = @[
        @"Fetches Apple Music animated HLS (3:4 & 1:1) first, falls back to direct Spotify Canvas",
        @"Uses Spotify's direct Canvas stream first, falls back to Apple Music animated HLS",
        @"Only plays official Apple Music animated artwork (always matches original album cover)",
        @"Only plays Spotify Canvas streams directly",
    ];
    sourceRow.choiceFooter = @"Fetched off the main thread with bounded disk & memory caching.";
    sourceRow.chosen = ^(__unused NSInteger idx) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    sourceRow.visible = masterOn;

    SGModRow *miniBar = SGSwitchRow(@"Mini Bar thumbnail",
                                    @"Animate the tab bar mini player artwork when it matches the album cover",
                                    SGKeyCanvasMiniBar);
    miniBar.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    miniBar.visible = masterOn;

    SGModRow *queueRow = SGSwitchRow(@"Queue active track",
                                     @"Animate the currently playing thumbnail in Queue when it matches the album cover",
                                     SGKeyCanvasQueue);
    queueRow.changed = ^(__unused BOOL on) {
        [[SGCanvasManager shared] settingsDidChange];
    };
    queueRow.visible = masterOn;

    SGModRow *statusRow = SGStatRow(@"Active stream", ^NSString *{
        SGCanvasManager *mgr = [SGCanvasManager shared];
        SGCanvasAsset *a = mgr.currentAsset;
        if (!SGCanvasEnabled()) return @"Off";
        if (!a) return @"None for track";
        NSString *src = a.sourceKind == SGCanvasSourceAppleMusic ? @"Apple Music HLS" : @"Spotify Canvas";
        if (a.sourceKind == SGCanvasSourceSpotify && a.coverMatchEvaluated) {
            return [NSString stringWithFormat:@"%@ · %ld%% match", src, (long)a.coverMatchPercent];
        }
        return src;
    });
    statusRow.visible = masterOn;

    return [[SGModPage alloc] initWithTitle:@"Animated Artwork & Canvas"
                                      intro:@"All Animated Artwork & Canvas switches apply immediately during playback."
                                   sections:@[
                                       SGNotedSection(@"Source",
                                                      @[SGWithSymbol(master, @"sparkles.tv.fill"),
                                                        SGWithSymbol(sourceRow, @"arrow.up.arrow.down.circle.fill"),
                                                        statusRow],
                                                      @"Uses a single shared AVQueuePlayer capped at 720p, automatically pauses SGRFluidArtwork's Metal shader while full-bleed video renders, and pauses on pause, lock, background, Lyrics, or Auto Low-Power Throttle."),
                                       SGNotedSection(@"Smart Cover-Matched Thumbnails",
                                                      @[SGWithSymbol(miniBar, @"dock.rectangle"),
                                                        SGWithSymbol(queueRow, @"music.note.list")],
                                                      @"Apple Music 1:1 animated artwork qualifies automatically. Spotify Canvas runs a lightweight off-main color + structure similarity check against the static cover and stays static in small thumbnails if the video doesn't match."),
                                   ]
                                     footer:nil];
}

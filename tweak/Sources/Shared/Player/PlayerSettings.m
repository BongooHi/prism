// The player's settings that do not depend on the look: the lock screen widget's flags.
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "PlayerSettings.h"

UIViewController *SGLockScreenWidgetPage(void) {
    return [[SGModPage alloc] initWithTitle:@"Lock Screen Widget" intro:SGRestartNote sections:@[
        SGSection(@"Controls", @[
            SGFlagRow(@"Like & Dislike Buttons", @"ios-feature-lockscreen.like_dislike_enabled"),
            SGFlagRow(@"Podcast Skip Controls", @"ios-feature-lockscreen.skip_button_on_podcasts"),
            SGFlagRow(@"Chapter Skip Controls", @"ios-feature-lockscreen.enable_chapter_skip_controls"),
            SGFlagRow(@"Burst Skip", @"ios-feature-lockscreen.burst_skip_enabled"),
        ]),
        SGSection(@"Artwork", @[
            SGFlagRow(@"Animated Artwork", @"ios-feature-lockscreen.animated_artwork_enabled"),
            SGFlagRow(@"Video Artwork", @"ios-feature-lockscreen.vit_artwork_enabled"),
            SGFlagRow(@"Companion Content", @"ios-feature-lockscreen.companion_content_enabled"),
        ]),
    ] footer:nil];
}

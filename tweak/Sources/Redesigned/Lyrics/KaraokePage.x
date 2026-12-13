// Mounts the native Swift Spicy Lyrics renderer (SGRSpicyLyricsView) over the lyrics stage of
// Spotify's full-screen lyrics page (Lyrics_FullscreenElementPageImpl.LyricsView), right over
// LyricsPage.x's SGRFluidArtworkView + Liquid Glass backdrop, keeping Spotify's top header,
// close button, and bottom playback controls working untouched.
#import "Core/SGCore.h"
#import "SGRSpicyLyricsHost.h"
#import "Shared/Lyrics/Lyrics.h"

static char kSpicyLyricsViewKey;

%hook _TtC32Lyrics_FullscreenElementPageImpl10LyricsView
- (void)layoutSubviews {
    %orig;
    UIView *host = (UIView *)self;
    SGRSpicyLyricsView *view = objc_getAssociatedObject(host, &kSpicyLyricsViewKey);
    if (!view) {
        SGLog(@"spicy-lyrics: fullscreen page opened, playing %@", SGKaraokePlayingTrack());
        view = SGRCreateSpicyLyricsView(host.bounds);
        objc_setAssociatedObject(host, &kSpicyLyricsViewKey, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (view.superview == host) [host bringSubviewToFront:view];
    else [host addSubview:view];
    view.frame = host.bounds;
    [view syncSiblings];
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[@"_TtC32Lyrics_FullscreenElementPageImpl10LyricsView"]);
}

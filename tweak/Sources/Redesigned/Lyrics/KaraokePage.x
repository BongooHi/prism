// Mounts the native Swift Spicy Lyrics renderer (SGRSpicyLyricsView) over the lyrics stage of
// Spotify's full-screen lyrics page (Lyrics_FullscreenElementPageImpl.LyricsView), right over
// LyricsPage.x's SGRFluidArtworkView + Liquid Glass backdrop, keeping Spotify's top header,
// close button, and bottom playback controls working untouched.
#import "Core/SGCore.h"
#import "SGRSpicyLyricsHost.h"
#import "Shared/Lyrics/Lyrics.h"

static char kSpicyLyricsViewKey;

static SGRSpicyLyricsView *spicyViewIn(UIView *host, BOOL createIfMissing) {
    SGRSpicyLyricsView *view = objc_getAssociatedObject(host, &kSpicyLyricsViewKey);
    if (!view && createIfMissing) {
        SGLog(@"spicy-lyrics: fullscreen page opened, playing %@", SGKaraokePlayingTrack());
        view = SGRCreateSpicyLyricsView(host.bounds);
        objc_setAssociatedObject(host, &kSpicyLyricsViewKey, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return view;
}

%hook _TtC32Lyrics_FullscreenElementPageImpl10LyricsView
- (void)didMoveToWindow {
    %orig;
    UIView *host = (UIView *)self;
    if (!host.window) return;
    SGKaraokeRefreshIfNeeded();
    [spicyViewIn(host, NO) refreshLyricsIfNeeded];
}

- (void)layoutSubviews {
    %orig;
    UIView *host = (UIView *)self;
    BOOL created = objc_getAssociatedObject(host, &kSpicyLyricsViewKey) == nil;
    SGRSpicyLyricsView *view = spicyViewIn(host, YES);
    if (view.superview == host) [host bringSubviewToFront:view];
    else [host addSubview:view];
    view.frame = host.bounds;
    if (created) [view refreshLyricsIfNeeded];
    [view syncSiblings];
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[@"_TtC32Lyrics_FullscreenElementPageImpl10LyricsView"]);
}

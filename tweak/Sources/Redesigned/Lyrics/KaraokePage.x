// Mounts the native Swift Spicy Lyrics renderer (SGRSpicyLyricsView) over the lyrics stage of
// Spotify's full-screen lyrics page (Lyrics_FullscreenElementPageImpl.LyricsView), right over
// LyricsPage.x's SGRFluidArtworkView + Liquid Glass backdrop, keeping Spotify's top header,
// close button, and bottom playback controls working untouched.
#import "Core/SGCore.h"
#import "SGRSpicyLyricsHost.h"
#import "Shared/Lyrics/Lyrics.h"

static char kSpicyLyricsViewKey;
static NSHashTable<UIView *> *sg_fullscreenHosts;

static SGRSpicyLyricsView *spicyViewIn(UIView *host, BOOL createIfMissing) {
    SGRSpicyLyricsView *view = objc_getAssociatedObject(host, &kSpicyLyricsViewKey);
    if (!view && createIfMissing) {
        SGLog(@"spicy-lyrics: fullscreen page opened, playing %@", SGKaraokePlayingTrack());
        view = SGRCreateSpicyLyricsView(host.bounds);
        objc_setAssociatedObject(host, &kSpicyLyricsViewKey, view, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return view;
}

static void syncFullscreenRendererMode(UIView *host) {
    if (!host) return;
    if (!SGLyricsRendererIsSpicy()) {
        SGRSpicyLyricsView *existing = spicyViewIn(host, NO);
        if (existing) {
            existing.hidden = YES;
            if (existing.superview == host) [existing removeFromSuperview];
        }
        for (UIView *sibling in host.subviews) {
            if (sibling != existing && sibling.alpha == 0) sibling.alpha = 1;
        }
        return;
    }
    BOOL created = objc_getAssociatedObject(host, &kSpicyLyricsViewKey) == nil;
    SGRSpicyLyricsView *view = spicyViewIn(host, YES);
    BOOL reattached = (view.superview != host);
    if (reattached) [host addSubview:view];
    else [host bringSubviewToFront:view];
    view.frame = host.bounds;
    if (created || reattached) [view refreshLyricsIfNeeded];
    [view syncSiblings];
}

%hook _TtC32Lyrics_FullscreenElementPageImpl10LyricsView
- (void)didMoveToWindow {
    %orig;
    UIView *host = (UIView *)self;
    if (!host.window) return;
    [sg_fullscreenHosts addObject:host];
    if (!SGLyricsRendererIsSpicy()) {
        syncFullscreenRendererMode(host);
        return;
    }
    SGKaraokeRefreshIfNeeded();
    [spicyViewIn(host, NO) refreshLyricsIfNeeded];
}

- (void)layoutSubviews {
    %orig;
    UIView *host = (UIView *)self;
    [sg_fullscreenHosts addObject:host];
    syncFullscreenRendererMode(host);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    sg_fullscreenHosts = [NSHashTable weakObjectsHashTable];
    [NSNotificationCenter.defaultCenter addObserverForName:SGLyricsChoreographyDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        for (UIView *host in [sg_fullscreenHosts allObjects]) {
            syncFullscreenRendererMode(host);
            [host setNeedsLayout];
        }
    }];
    %init;
    SGRequireClasses(@[@"_TtC32Lyrics_FullscreenElementPageImpl10LyricsView"]);
}

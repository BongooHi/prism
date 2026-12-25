// Keeps the areas the redesign stripped transparent when Spotify repaints them, and learns which view
// is the now playing bar's card from the album-colour paint.
#import "Core/SGCore.h"
#import "SGRRepaint.h"

__weak UIView *sgr_nowPlayingRoot = nil;
__weak UIView *sgr_nowPlayingCard = nil;
__weak UIView *sgr_lyricsPageRoot = nil;
__weak UIView *sgr_playlistRoot = nil;
__weak UIView *sgr_albumRoot = nil;
__weak UIView *sgr_artistRoot = nil;

%hook CALayer
- (void)setBackgroundColor:(CGColorRef)color {
    if (color && NSThread.isMainThread) {
        UIView *np = sgr_nowPlayingRoot;
        UIView *lp = sgr_lyricsPageRoot;
        UIView *pl = sgr_playlistRoot;
        UIView *al = sgr_albumRoot;
        UIView *ar = sgr_artistRoot;
        if (np || lp || pl || al || ar) {
            UIView *view = (UIView *)self.delegate;
            if ([view isKindOfClass:UIView.class] && view.layer == self && !SGKeepsColor(view)) {
                BOOL base = (pl || al || ar) && SGIsBaseSurface(color);
                if (np || lp || base) {
                    // Single superview walk instead of up to 5 separate SGIsInside traversals.
                    for (UIView *v = view; v; v = v.superview) {
                        if ([v isKindOfClass:UIVisualEffectView.class]) break;
                        if (v == np) {
                            if (SGLooksLikeCard(view, color) && sgr_nowPlayingCard != view) {
                                sgr_nowPlayingCard = view;
                                UIView *bar = np;
                                dispatch_async(dispatch_get_main_queue(), ^{ [bar.superview setNeedsLayout]; });
                            }
                            color = NULL;
                            break;
                        }
                        if (v == lp) {
                            color = NULL;
                            break;
                        }
                        if (base && (v == pl || v == al || v == ar)) {
                            color = NULL;
                            break;
                        }
                    }
                }
            }
        }
    }
    %orig(color);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
}

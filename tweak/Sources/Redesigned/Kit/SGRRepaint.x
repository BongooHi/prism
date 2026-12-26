// Keeps the areas the redesign stripped transparent when Spotify repaints them, and learns which view
// is the now playing bar's card from the album-colour paint.
#import "Core/SGCore.h"
#import "SGRRepaint.h"

__weak UIView *sgr_nowPlayingRoot = nil;
BOOL sgr_stripNowPlayingRoot = NO;
__weak UIView *sgr_nowPlayingCard = nil;
__weak UIView *sgr_lyricsPageRoot = nil;
__weak UIView *sgr_playlistRoot = nil;
__weak UIView *sgr_albumRoot = nil;
__weak UIView *sgr_artistRoot = nil;

%hook CALayer
- (void)setBackgroundColor:(CGColorRef)color {
    if (color && NSThread.isMainThread) {
        UIView *np = sgr_stripNowPlayingRoot ? sgr_nowPlayingRoot : nil;
        UIView *lp = sgr_lyricsPageRoot;
        BOOL base = NO;
        UIView *pl = nil, *al = nil, *ar = nil;
        // Fast-reject non-base colors BEFORE loading page weak refs, checking self.delegate,
        // reading associated objects, or walking the superview chain.
        if (np || lp || SGIsBaseSurface(color)) {
            if (SGIsBaseSurface(color)) {
                pl = sgr_playlistRoot;
                al = sgr_albumRoot;
                ar = sgr_artistRoot;
                base = (pl || al || ar);
            }
            if (np || lp || base) {
                UIView *view = (UIView *)self.delegate;
                if ([view isKindOfClass:UIView.class] && view.layer == self && !SGKeepsColor(view)) {
                    for (UIView *v = view; v; v = v.superview) {
                        if ([v isKindOfClass:UIVisualEffectView.class]) break;
                        if (np && v == np) {
                            if (SGLooksLikeCard(view, color) && sgr_nowPlayingCard != view) {
                                sgr_nowPlayingCard = view;
                                UIView *bar = np;
                                dispatch_async(dispatch_get_main_queue(), ^{ [bar.superview setNeedsLayout]; });
                            }
                            color = NULL;
                            break;
                        }
                        if (lp && v == lp) {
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

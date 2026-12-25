// Keeps the areas the native look's tweaks stripped transparent when Spotify repaints them.
#import "Core/SGCore.h"
#import "Repaint.h"

__weak UIView *sg_lyricsCardRoot = nil;
__weak UIView *sg_lyricsPageRoot = nil;
__weak UIView *sg_homeRoot = nil;
__weak UIView *sg_npvBackdropRoot = nil;

%hook CALayer
- (void)setBackgroundColor:(CGColorRef)color {
    if (color && NSThread.isMainThread) {
        UIView *lc = sg_lyricsCardRoot;
        UIView *lp = sg_lyricsPageRoot;
        UIView *np = sg_npvBackdropRoot;
        UIView *hm = sg_homeRoot;
        if (lc || lp || np || hm) {
            UIView *view = (UIView *)self.delegate;
            if ([view isKindOfClass:UIView.class] && view.layer == self && !SGKeepsColor(view)) {
                BOOL base = hm && SGIsBaseSurface(color);
                if (lc || lp || np || base) {
                    for (UIView *v = view; v; v = v.superview) {
                        if ([v isKindOfClass:UIVisualEffectView.class]) break;
                        if (v == lc || v == lp || v == np || (base && v == hm)) {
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
    if (!SGNativeUI()) return;
    %init;
}

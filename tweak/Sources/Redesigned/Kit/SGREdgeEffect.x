// The redesign's copy of Native/Appearance/EdgeEffect.x.
// Soft top edge: iOS 27 resolves a scroll view's automatic top edge effect to the hard style, the
// flat dark band under the navigation bar (UIKit.ScrollEdgeEffectView in trees/continuous/1.txt).
// Setting the soft style brings back iOS 26's thin fading blur. Set on every layout pass as well as
// on arrival, in case UIKit resolves the style again after the page appears.
#import <objc/runtime.h>
#import "Core/SGCore.h"

static void soften(UIScrollView *scrollView) {
    if (@available(iOS 26.0, *)) {
        static char setKey;
        static UIScrollEdgeEffectStyle *soft;
        if (!soft) soft = UIScrollEdgeEffectStyle.softStyle;
        UIScrollEdgeEffect *top = scrollView.topEdgeEffect;
        UIScrollEdgeEffect *bottom = scrollView.bottomEdgeEffect;
        id applied = objc_getAssociatedObject(scrollView, &setKey);
        if (applied && top.style == applied && bottom.style == applied && !top.hidden && !bottom.hidden) return;
        if (top.hidden) top.hidden = NO;
        if (top.style != soft && ![top.style isEqual:soft]) {
            top.style = soft;
        }
        // Subtle iOS 26+ soft scroll-edge blur at the bottom (Spotify's solid-black TabBarGradientView
        // remains suppressed, so covers soften gently without a black curtain).
        if (bottom.hidden) bottom.hidden = NO;
        if (bottom.style != soft && ![bottom.style isEqual:soft]) {
            bottom.style = soft;
        }
        objc_setAssociatedObject(scrollView, &setKey, top.style, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        static dispatch_once_t once;
        dispatch_once(&once, ^{ SGLog(@"soft edges: first scroll view %@", NSStringFromClass(scrollView.class)); });
    }
}

%hook UIScrollView
- (void)didMoveToWindow {
    %orig;
    if (self.window) soften(self);
}

- (void)layoutSubviews {
    %orig;
    if (self.window) soften(self);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
}

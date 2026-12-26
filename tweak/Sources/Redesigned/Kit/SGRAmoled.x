// The redesign's AMOLED background, always on: its copy of Native/Appearance/Amoled.x without the switch.
// AMOLED background: Spotify paints its base surface #121212; with the switch on, that grey and
// the gradients fading into it go pure black. Lighter greys stay (#1F1F1F placeholders, #292929
// cards), so elevated surfaces still read against the black.
//
// Trees: #121212 sits on the Home, Search, Library and settings scroll views, on list rows, the
// message bar and the player's bottom gradient view.
#import "Core/SGCore.h"

// Neutral and darker than #1A1A1A, but not already black.
static BOOL isBaseGrey(CGColorRef color) {
    if (!color || CFGetTypeID(color) != CGColorGetTypeID()) return NO;
    const CGFloat *c = CGColorGetComponents(color);
    size_t n = CGColorGetNumberOfComponents(color);
    if (n == 2) return c[0] > 0.01 && c[0] <= 0.10;
    if (n < 3) return NO;
    return c[0] > 0.01 && c[0] <= 0.10 && fabs(c[0] - c[1]) < 0.02 && fabs(c[1] - c[2]) < 0.02;
}

// Layers get set from background threads too, so no autoreleased UIColor here.
// Reuse a single immutable opaque black CGColorRef to avoid thousands of CGColor alloc/free cycles per scroll.
static CGColorRef sg_opaqueBlack;

static CGColorRef blackFor(CGColorRef color, BOOL *needsRelease) {
    CGFloat a = CGColorGetAlpha(color);
    if (a >= 0.999 && sg_opaqueBlack) {
        *needsRelease = NO;
        return sg_opaqueBlack;
    }
    *needsRelease = YES;
    return CGColorCreateGenericGray(0, a);
}

%hook CALayer
- (void)setBackgroundColor:(CGColorRef)color {
    if (!isBaseGrey(color)) {
        %orig;
        return;
    }
    BOOL owned = NO;
    CGColorRef black = blackFor(color, &owned);
    %orig(black);
    if (owned) CGColorRelease(black);
}
%end

%hook CAGradientLayer
- (void)setColors:(NSArray *)colors {
    if (!colors.count) {
        %orig;
        return;
    }
    NSMutableArray *mapped = nil;
    for (NSUInteger i = 0; i < colors.count; i++) {
        id entry = colors[i];
        CGColorRef color = (__bridge CGColorRef)entry;
        if (!isBaseGrey(color)) {
            if (mapped) [mapped addObject:entry];
            continue;
        }
        if (!mapped) {
            mapped = [[NSMutableArray alloc] initWithCapacity:colors.count];
            for (NSUInteger j = 0; j < i; j++) [mapped addObject:colors[j]];
        }
        BOOL owned = NO;
        CGColorRef black = blackFor(color, &owned);
        [mapped addObject:(__bridge id)black];
        if (owned) CGColorRelease(black);
    }
    %orig(mapped ?: colors);
}
%end

// Spotify's settings list and top-level Home/Library feeds can leave transparent voids where dismissed
// layers or lower view controllers show through as faint ghosting. Keep their base surfaces opaque black.
%hook _TtC21Settings_PlatformImpl26SettingsListViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *v = ((UIViewController *)self).viewIfLoaded;
    if (v && ![v.backgroundColor isEqual:UIColor.blackColor]) v.backgroundColor = UIColor.blackColor;
    for (UIView *sub in v.subviews) {
        if ([sub isKindOfClass:UICollectionView.class] && ![sub.backgroundColor isEqual:UIColor.blackColor]) {
            sub.backgroundColor = UIColor.blackColor;
        }
    }
}
%end

%hook _TtC19Home_FunkisPageImpl20FunkisViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *v = ((UIViewController *)self).viewIfLoaded;
    if (v && ![v.backgroundColor isEqual:UIColor.blackColor]) v.backgroundColor = UIColor.blackColor;
    for (UIView *sub in v.subviews) {
        if ([sub isKindOfClass:UICollectionView.class] && ![sub.backgroundColor isEqual:UIColor.blackColor]) {
            sub.backgroundColor = UIColor.blackColor;
        }
    }
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    sg_opaqueBlack = CGColorCreateGenericGray(0, 1.0);
    %init;
}

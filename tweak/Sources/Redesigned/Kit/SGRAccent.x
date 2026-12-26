// The redesign's accent colour, chosen apart from the native look's: its copy of Native/Appearance/Accent.x.
// Accent colour: Spotify's green, #1ED760, is one token. Its three components occur once in the
// whole binary, and every green the app draws, from the play button to the "Zobrazit vše" links
// and the progress bar, is that token or a state blended from it. So it is swapped where it is
// born, in the UIColor initialiser, and the blends follow. Lottie animations carry their own green
// and are caught at the layer, below. Image assets with green baked in, the logo above all, are
// out of reach.
#import "Core/SGCore.h"
#import "SGRAccent.h"
#import "Settings/SGPageStyle.h"

// The greens the app is known to build from literals: the token, and the older brand green the
// upsell backend still names.
static const uint32_t kGreens[] = {0x1ED760, 0x1DB954};

static NSInteger sg_accent = -1;   // 0xRRGGBB once chosen, read at launch

// The redesign's own green until another is picked; Spotify's is a pick of its own, stored as -1.
static const NSInteger kDefaultAccent = 0x37F200;

static NSInteger chosen(void) {
    NSInteger rgb = SGInt(SGRKeyAccent, kDefaultAccent);
    return rgb >= 0 && rgb <= 0xFFFFFF ? rgb : -1;
}

static void unpack(uint32_t rgb, CGFloat *r, CGFloat *g, CGFloat *b) {
    *r = ((rgb >> 16) & 0xFF) / 255.0;
    *g = ((rgb >> 8) & 0xFF) / 255.0;
    *b = (rgb & 0xFF) / 255.0;
}

UIColor *SGRAccentColor(void) {
    NSInteger rgb = chosen();
    if (rgb < 0) return nil;
    CGFloat r, g, b;
    unpack((uint32_t)rgb, &r, &g, &b);
    return [UIColor colorWithRed:r green:g blue:b alpha:1];
}

NSString *SGRAccentLabel(void) {
    NSInteger rgb = chosen();
    return rgb < 0 ? @"Spotify green" : [NSString stringWithFormat:@"#%06lX", (long)rgb];
}

#pragma mark - picker

@interface SGRAccentPicker : NSObject <UIColorPickerViewControllerDelegate>
@end

@implementation SGRAccentPicker

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)picker {
    CGFloat r = 0, g = 0, b = 0, a = 0;
    [picker.selectedColor getRed:&r green:&g blue:&b alpha:&a];
    uint32_t rgb = ((uint32_t)lround(MIN(1, MAX(0, r)) * 255) << 16)
                 | ((uint32_t)lround(MIN(1, MAX(0, g)) * 255) << 8)
                 | (uint32_t)lround(MIN(1, MAX(0, b)) * 255);
    SGSetInt(SGRKeyAccent, rgb);
}

@end

void SGRPickAccent(void) {
    static SGRAccentPicker *delegate;
    if (!delegate) delegate = [SGRAccentPicker new];
    UIColorPickerViewController *picker = [UIColorPickerViewController new];
    picker.supportsAlpha = NO;
    picker.selectedColor = SGRAccentColor() ?: [UIColor colorWithRed:0x1E / 255.0 green:0xD7 / 255.0 blue:0x60 / 255.0 alpha:1];
    picker.delegate = delegate;
    [SGTopController() presentViewController:picker animated:YES completion:nil];
}

// Precomputed RGB float triples for Spotify's two brand greens and their mapped accent equivalents
// so hot UIColor/CALayer/CAShapeLayer hooks reject >98% of non-green colors in 1 branch with 0 divisions.
static CGFloat sg_g0R, sg_g0G, sg_g0B, sg_g1R, sg_g1G, sg_g1B;
static CGFloat sg_t0R, sg_t0G, sg_t0B, sg_t1R, sg_t1G, sg_t1B;
static CGColorRef sg_cachedAccent0, sg_cachedAccent1;

// A darker green than the token comes out as the accent darkened by the same amount, so the two
// keep their relation.
static inline int swap(CGFloat *r, CGFloat *g, CGFloat *b) {
    // 1-branch fast reject: Spotify greens have g in [0.71..0.85] and r in [0.10..0.13].
    if (*g < 0.70 || *r > 0.15) return 0;
    if (fabs(*r - sg_g0R) <= 0.01 && fabs(*g - sg_g0G) <= 0.01 && fabs(*b - sg_g0B) <= 0.01) {
        *r = sg_t0R; *g = sg_t0G; *b = sg_t0B;
        return 1;
    }
    if (fabs(*r - sg_g1R) <= 0.01 && fabs(*g - sg_g1G) <= 0.01 && fabs(*b - sg_g1B) <= 0.01) {
        *r = sg_t1R; *g = sg_t1G; *b = sg_t1B;
        return 2;
    }
    return 0;
}

%hook UIColor
- (UIColor *)initWithRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a {
    swap(&r, &g, &b);
    return %orig(r, g, b, a);
}
+ (UIColor *)colorWithRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a {
    swap(&r, &g, &b);
    return %orig(r, g, b, a);
}
%end

// Lottie draws its animations, the play indicator and the checkmarks among them, from colours
// in the animation file straight onto shape layers, or into colour keyframes, never through
// UIColor. The same swap goes on the CGColor. Layers get set off the main thread too, so the
// copy is made with CoreGraphics alone; NULL when the colour is not one of the greens.
static CGColorRef swappedColor(CGColorRef color, BOOL *needsRelease) {
    *needsRelease = NO;
    if (!color || CFGetTypeID(color) != CGColorGetTypeID() || CGColorGetNumberOfComponents(color) != 4) return NULL;
    const CGFloat *c = CGColorGetComponents(color);
    CGFloat r = c[0], g = c[1], b = c[2];
    int match = swap(&r, &g, &b);
    if (!match) return NULL;
    if (c[3] >= 0.999) {
        CGColorRef cached = (match == 1) ? sg_cachedAccent0 : sg_cachedAccent1;
        if (cached) return cached;
    }
    CGFloat out[] = {r, g, b, c[3]};
    *needsRelease = YES;
    return CGColorCreate(CGColorGetColorSpace(color), out);
}

static id swappedValue(id value) {
    BOOL owned = NO;
    CGColorRef swapped = swappedColor((__bridge CGColorRef)value, &owned);
    if (!swapped) return value;
    if (owned) return (__bridge_transfer id)swapped;
    return (__bridge id)swapped;
}

%hook CAShapeLayer
- (void)setFillColor:(CGColorRef)color {
    BOOL owned = NO;
    CGColorRef swapped = swappedColor(color, &owned);
    %orig(swapped ?: color);
    if (owned) CGColorRelease(swapped);
}
- (void)setStrokeColor:(CGColorRef)color {
    BOOL owned = NO;
    CGColorRef swapped = swappedColor(color, &owned);
    %orig(swapped ?: color);
    if (owned) CGColorRelease(swapped);
}
%end

%hook CALayer
- (void)setBackgroundColor:(CGColorRef)color {
    BOOL owned = NO;
    CGColorRef swapped = swappedColor(color, &owned);
    %orig(swapped ?: color);
    if (owned) CGColorRelease(swapped);
}
%end

%hook CABasicAnimation
- (void)setFromValue:(id)value {
    id used = swappedValue(value);
    %orig(used);
}
- (void)setToValue:(id)value {
    id used = swappedValue(value);
    %orig(used);
}
%end

%hook CAKeyframeAnimation
- (void)setValues:(NSArray *)values {
    NSMutableArray *mapped = nil;
    for (NSUInteger i = 0; i < values.count; i++) {
        id swapped = swappedValue(values[i]);
        if (swapped == values[i] && !mapped) continue;
        if (!mapped) mapped = [values mutableCopy];
        mapped[i] = swapped;
    }
    NSArray *used = mapped ?: values;
    %orig(used);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    sg_accent = chosen();
    if (sg_accent >= 0) {
        unpack(kGreens[0], &sg_g0R, &sg_g0G, &sg_g0B);
        unpack(kGreens[1], &sg_g1R, &sg_g1G, &sg_g1B);
        CGFloat ar, ag, ab;
        unpack((uint32_t)sg_accent, &ar, &ag, &ab);
        CGFloat f0 = MAX(sg_g0R, MAX(sg_g0G, sg_g0B)) / (0xD7 / 255.0);
        CGFloat f1 = MAX(sg_g1R, MAX(sg_g1G, sg_g1B)) / (0xD7 / 255.0);
        sg_t0R = MIN(1, ar * f0); sg_t0G = MIN(1, ag * f0); sg_t0B = MIN(1, ab * f0);
        sg_t1R = MIN(1, ar * f1); sg_t1G = MIN(1, ag * f1); sg_t1B = MIN(1, ab * f1);
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (srgb) {
            CGFloat c0[] = {sg_t0R, sg_t0G, sg_t0B, 1.0};
            CGFloat c1[] = {sg_t1R, sg_t1G, sg_t1B, 1.0};
            sg_cachedAccent0 = CGColorCreate(srgb, c0);
            sg_cachedAccent1 = CGColorCreate(srgb, c1);
            CGColorSpaceRelease(srgb);
        }
        %init;
    }
}

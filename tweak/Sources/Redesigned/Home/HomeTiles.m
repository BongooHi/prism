// Home redesign: a shortcut tile the way an Apple list row holds artwork. The cover sits inset from the tile's
// edges with its own corners, the title follows it in, and the tile is a dark surface tinted faintly towards the
// cover's dominant colour (Kit/SGRPalette.h, +tintForImage:), so the grid is not one grey and white text always
// reads. Until the cover has loaded, the tile is the untinted surface.
//
// The surface sits behind Spotify's stack, over the tile's own fill, so the title, the playing indicator and
// the button's touches stay Spotify's. The inset and the title's move are transforms, which Spotify's layout
// never reads, so its constraints are left as they are. The tint is worked out off the main thread once per
// picture and follows the cover as Spotify sets it (SGRObserveImage), since a cover lands after layout.
//
// Tree (trees/home 3 more scrolled.txt:36-50, 2026-09-17): InteractableLayoutBackingButton id=Shortcut.Card.Home
// 181x48 clips > UIView 181x48 bg=#FFFFFF@0.10 (the fill), then Encore.StackView > AutoLayoutStackView >
// UIView 173x48 (the row) > UIView {0, 0} 48x48 bg=#000000@0.90 r=4 (the cover's square) > Encore.ImageView >
// UIImageView 48x48 and the PlaceholderView; then the row's 8pt spacer and the title's stack at x 56.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Home.h"

// High-radius Liquid Glass pill geometry: outer pill r=18 concentric with inner cover r=13 (18 - 5).
static const CGFloat kInset = 5, kCoverRadius = 13, kTileRadius = 18;

static char kSurfaceKey, kImageKey, kShownKey, kBodyGradKey, kSheenKey, kRimGradKey, kRimMaskKey, kTintColorKey;

// Tints already worked out, by the image object while it lives (main thread only).
static NSMapTable<UIImage *, UIColor *> *tints(void) {
    static NSMapTable *table;
    if (!table) table = [NSMapTable weakToStrongObjectsMapTable];
    return table;
}

static UIColor *untinted(void) {
    static UIColor *color;
    if (!color) color = SGRElevated(UIColor.blackColor);
    return color;
}

@interface SGRTileParts : NSObject
@property (nonatomic, weak) UIView *fill;
@property (nonatomic, weak) UIView *square;
@property (nonatomic, weak) UIImageView *cover;
@end

@implementation SGRTileParts
@end

static SGRTileParts *partsOf(UIView *tile) {
    UIView *holder = SGRFindByIdentifier(tile, @"Encore.ImageView", &kImageKey);
    SGRTileParts *parts = [SGRTileParts new];
    for (UIView *sub in holder.subviews) {
        if ([sub isKindOfClass:UIImageView.class]) parts.cover = (UIImageView *)sub;
    }
    parts.square = holder.superview;
    UIView *first = tile.subviews.firstObject;
    if (object_getClass(first) == UIView.class && CGRectEqualToRect(first.frame, tile.bounds)) parts.fill = first;
    return parts;
}

static NSArray<id> *bodyGradientColorsForTint(UIColor *tintColor) {
    if (tintColor) {
        CGFloat h = 0, s = 0, b = 0, a = 1;
        if ([tintColor getHue:&h saturation:&s brightness:&b alpha:&a] && s >= 0.08) {
            UIColor *top = [UIColor colorWithHue:h saturation:MIN(0.72, MAX(0.32, s * 1.15)) brightness:MIN(0.58, MAX(0.28, b * 1.55)) alpha:0.62];
            UIColor *mid = [UIColor colorWithHue:h saturation:MIN(0.78, MAX(0.36, s * 1.25)) brightness:MIN(0.42, MAX(0.18, b * 1.15)) alpha:0.48];
            UIColor *bot = [UIColor colorWithHue:h saturation:MIN(0.80, MAX(0.36, s * 1.20)) brightness:MIN(0.28, MAX(0.12, b * 0.85)) alpha:0.58];
            return @[(id)top.CGColor, (id)mid.CGColor, (id)bot.CGColor];
        }
    }
    // Sleek glossy dark glass fallback for dark/grey artwork.
    return @[
        (id)[UIColor colorWithWhite:0.26 alpha:0.56].CGColor,
        (id)[UIColor colorWithWhite:0.13 alpha:0.46].CGColor,
        (id)[UIColor colorWithWhite:0.18 alpha:0.54].CGColor,
    ];
}

static NSArray<id> *rimGradientColorsForTint(UIColor *tintColor) {
    UIColor *topSpec = [UIColor colorWithWhite:1.0 alpha:0.42];
    UIColor *botSpec = [UIColor colorWithWhite:1.0 alpha:0.26];
    if (tintColor) {
        CGFloat h = 0, s = 0, b = 0, a = 1;
        if ([tintColor getHue:&h saturation:&s brightness:&b alpha:&a] && s >= 0.10) {
            topSpec = [UIColor colorWithHue:h saturation:MIN(0.25, s * 0.45) brightness:1.0 alpha:0.46];
            botSpec = [UIColor colorWithHue:h saturation:MIN(0.28, s * 0.50) brightness:0.96 alpha:0.30];
        }
    }
    return @[
        (id)topSpec.CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.06].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.05].CGColor,
        (id)botSpec.CGColor,
    ];
}

static UIView *surfaceIn(UIView *tile, UIView *fill) {
    UIView *surface = objc_getAssociatedObject(tile, &kSurfaceKey);
    if (!surface) {
        surface = [UIView new];
        surface.userInteractionEnabled = NO;
        surface.accessibilityElementsHidden = YES;
        surface.backgroundColor = UIColor.clearColor;
        surface.layer.cornerRadius = kTileRadius;
        surface.layer.cornerCurve = kCACornerCurveContinuous;
        surface.layer.masksToBounds = YES;
        objc_setAssociatedObject(tile, &kSurfaceKey, surface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (fill) {
        fill.backgroundColor = UIColor.clearColor;
        fill.layer.backgroundColor = NULL;
    }
    if (surface.superview != tile) {
        if (fill) [tile insertSubview:surface aboveSubview:fill];
        else [tile insertSubview:surface atIndex:0];
    }
    if (!CGRectEqualToRect(surface.frame, tile.bounds)) surface.frame = tile.bounds;

    // 1) Rich translucent cover-tinted gradient body (no flat solid box, no outer muddy shadow).
    CAGradientLayer *body = objc_getAssociatedObject(surface, &kBodyGradKey);
    if (!body) {
        body = [CAGradientLayer layer];
        body.startPoint = CGPointMake(0.0, 0.0);
        body.endPoint = CGPointMake(1.0, 1.0);
        body.locations = @[@0.0, @0.52, @1.0];
        body.colors = bodyGradientColorsForTint(nil);
        body.actions = @{@"bounds": NSNull.null, @"position": NSNull.null};
        [surface.layer insertSublayer:body atIndex:0];
        objc_setAssociatedObject(surface, &kBodyGradKey, body, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // 2) Glossy top-edge meniscus sheen.
    CAGradientLayer *sheen = objc_getAssociatedObject(surface, &kSheenKey);
    if (!sheen) {
        sheen = [CAGradientLayer layer];
        sheen.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.20].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.05].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        ];
        sheen.locations = @[@0.0, @0.34, @0.62];
        sheen.startPoint = CGPointMake(0.5, 0.0);
        sheen.endPoint = CGPointMake(0.5, 1.0);
        sheen.actions = @{@"bounds": NSNull.null, @"position": NSNull.null};
        [surface.layer insertSublayer:sheen above:body];
        objc_setAssociatedObject(surface, &kSheenKey, sheen, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // 3) Directional specular rim bevel: strongest along top and bottom curved edges, fading on sides.
    CAGradientLayer *rimGrad = objc_getAssociatedObject(surface, &kRimGradKey);
    CAShapeLayer *rimMask = objc_getAssociatedObject(surface, &kRimMaskKey);
    if (!rimGrad) {
        rimGrad = [CAGradientLayer layer];
        rimGrad.startPoint = CGPointMake(0.5, 0.0);
        rimGrad.endPoint = CGPointMake(0.5, 1.0);
        rimGrad.locations = @[@0.0, @0.32, @0.68, @1.0];
        rimGrad.colors = rimGradientColorsForTint(nil);
        rimGrad.actions = @{@"bounds": NSNull.null, @"position": NSNull.null};

        rimMask = [CAShapeLayer layer];
        rimMask.fillColor = UIColor.clearColor.CGColor;
        rimMask.strokeColor = UIColor.whiteColor.CGColor;
        rimMask.lineWidth = 1.25;
        rimMask.actions = @{@"path": NSNull.null, @"bounds": NSNull.null, @"position": NSNull.null};
        rimGrad.mask = rimMask;

        [surface.layer addSublayer:rimGrad];
        objc_setAssociatedObject(surface, &kRimGradKey, rimGrad, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(surface, &kRimMaskKey, rimMask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    CGRect sb = surface.bounds;
    if (!CGRectEqualToRect(body.frame, sb)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        body.frame = sb;
        sheen.frame = sb;
        rimGrad.frame = sb;
        rimMask.frame = sb;
        if (sb.size.width > 4 && sb.size.height > 4) {
            CGRect insetRect = CGRectInset(sb, 0.625, 0.625);
            rimMask.path = [UIBezierPath bezierPathWithRoundedRect:insetRect cornerRadius:kTileRadius - 0.625].CGPath;
        }
        [CATransaction commit];
    }
    return surface;
}

// The square scaled about its centre so it clears the tile's edges by kInset, and everything after it in the
// row moved in by what that took off its trailing side.
static void inset(UIView *square) {
    CGFloat side = square.bounds.size.height;
    if (side <= kInset * 4) return;
    CGFloat scale = (side - kInset * 2) / side;
    CGAffineTransform shrink = CGAffineTransformMakeScale(scale, scale);
    if (!CGAffineTransformEqualToTransform(square.transform, shrink)) square.transform = shrink;
    CALayer *layer = square.layer;
    // The radius is drawn scaled with the square.
    CGFloat radius = kCoverRadius / scale;
    if (layer.cornerRadius != radius) layer.cornerRadius = radius;
    if (layer.cornerCurve != kCACornerCurveContinuous) layer.cornerCurve = kCACornerCurveContinuous;
    if (!layer.masksToBounds) layer.masksToBounds = YES;

    CGAffineTransform follow = CGAffineTransformMakeTranslation(-square.bounds.size.width * (1 - scale) / 2, 0);
    BOOL after = NO;
    for (UIView *sibling in square.superview.subviews) {
        if (sibling == square) {
            after = YES;
            continue;
        }
        if (after && !CGAffineTransformEqualToTransform(sibling.transform, follow)) sibling.transform = follow;
    }
}

static void tint(UIView *tile, UIView *surface, UIColor *color, BOOL animated) {
    UIColor *prev = objc_getAssociatedObject(surface, &kTintColorKey);
    if (prev == color || (prev && color && [prev isEqual:color])) return;
    objc_setAssociatedObject(surface, &kTintColorKey, color, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    CAGradientLayer *body = objc_getAssociatedObject(surface, &kBodyGradKey);
    CAGradientLayer *rimGrad = objc_getAssociatedObject(surface, &kRimGradKey);
    NSArray<id> *bodyColors = bodyGradientColorsForTint(color);
    NSArray<id> *rimColors = rimGradientColorsForTint(color);

    [CATransaction begin];
    if (!animated || !tile.window || SGRReduceMotion()) {
        [CATransaction setDisableActions:YES];
    } else {
        [CATransaction setAnimationDuration:0.28];
        [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]];
    }
    body.colors = bodyColors;
    rimGrad.colors = rimColors;
    [CATransaction commit];
}

static void refresh(UIView *tile) {
    SGRTileParts *parts = partsOf(tile);
    UIImageView *cover = parts.cover;
    UIView *square = parts.square;
    if (!cover || !square || square.bounds.size.width < 20 || tile.bounds.size.width <= square.bounds.size.width) return;
    UIView *surface = surfaceIn(tile, parts.fill);
    inset(square);

    UIImage *image = cover.image;
    if (!image) {
        objc_setAssociatedObject(tile, &kShownKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        tint(tile, surface, nil, NO);
        return;
    }
    UIColor *known = [tints() objectForKey:image];
    if (known) {
        objc_setAssociatedObject(tile, &kShownKey, image, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        tint(tile, surface, known, YES);
        return;
    }
    if (objc_getAssociatedObject(tile, &kShownKey) == image) return;
    objc_setAssociatedObject(tile, &kShownKey, image, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    __weak UIView *weakTile = tile;
    [SGRPalette tintForImage:image surface:untinted() completion:^(UIColor *color) {
        UIView *strongTile = weakTile;
        if (color) [tints() setObject:color forKey:image];
        // A tile reused for another cover in the meantime has asked for that one.
        if (!strongTile || objc_getAssociatedObject(strongTile, &kShownKey) != image) return;
        tint(strongTile, surfaceIn(strongTile, partsOf(strongTile).fill), color, YES);
    }];
}

void SGRHomeStyleTile(UIView *tile) {
    CFTimeInterval began = SGRHomeProbeBegin();
    UIImageView *cover = partsOf(tile).cover;
    if (!cover) return;
    __weak UIView *weakTile = tile;
    // The block is replaced on every pass, so a cover taken into another tile tells the tile it is in now.
    SGRObserveImage(cover, ^(UIImageView *view) {
        UIView *strongTile = weakTile;
        if (strongTile && [view isDescendantOfView:strongTile]) refresh(strongTile);
    });
    refresh(tile);
    SGRHomeProbeEnd(SGRHomeProbeTiles, began);
}

void SGRHomeClearTile(UIView *tile) {
    UIView *surface = objc_getAssociatedObject(tile, &kSurfaceKey);
    if (surface) {
        [surface removeFromSuperview];
        objc_setAssociatedObject(tile, &kSurfaceKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(tile, &kShownKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tile, &kImageKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

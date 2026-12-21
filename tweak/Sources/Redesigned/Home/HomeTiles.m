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

// How far the cover sits in from the tile's top, bottom and leading edges, and its corners there.
static const CGFloat kInset = 5, kCoverRadius = 4;

static char kSurfaceKey, kImageKey, kShownKey, kSheenKey, kGlowKey;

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

static UIView *surfaceIn(UIView *tile, UIView *fill) {
    UIView *surface = objc_getAssociatedObject(tile, &kSurfaceKey);
    if (!surface) {
        surface = [UIView new];
        surface.userInteractionEnabled = NO;
        surface.accessibilityElementsHidden = YES;
        surface.backgroundColor = untinted();
        surface.layer.cornerRadius = SGRRadiusCover;
        surface.layer.cornerCurve = kCACornerCurveContinuous;
        surface.layer.masksToBounds = YES;
        // Subtle crisp luminous Liquid Glass rim border (low GPU cost, zero live blur).
        surface.layer.borderWidth = 0.75;
        surface.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        objc_setAssociatedObject(tile, &kSurfaceKey, surface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (surface.superview != tile) {
        if (fill) [tile insertSubview:surface aboveSubview:fill];
        else [tile insertSubview:surface atIndex:0];
    }
    if (!CGRectEqualToRect(surface.frame, tile.bounds)) surface.frame = tile.bounds;

    // Top-lit specular glass sheen inside the card (single static gradient layer).
    CAGradientLayer *sheen = objc_getAssociatedObject(surface, &kSheenKey);
    if (!sheen) {
        sheen = [CAGradientLayer layer];
        sheen.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.15].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.04].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        ];
        sheen.locations = @[@0.0, @0.30, @0.60];
        sheen.startPoint = CGPointMake(0.5, 0.0);
        sheen.endPoint = CGPointMake(0.5, 1.0);
        sheen.actions = @{@"bounds": NSNull.null, @"position": NSNull.null};
        [surface.layer insertSublayer:sheen atIndex:0];
        objc_setAssociatedObject(surface, &kSheenKey, sheen, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!CGRectEqualToRect(sheen.frame, surface.bounds)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        sheen.frame = surface.bounds;
        [CATransaction commit];
    }
    return surface;
}

static UIColor *rimColorFromTint(UIColor *tintColor) {
    if (!tintColor) return [UIColor colorWithWhite:1.0 alpha:0.16];
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([tintColor getHue:&h saturation:&s brightness:&b alpha:&a] && s >= 0.08) {
        return [UIColor colorWithHue:h saturation:MIN(0.45, s * 0.9) brightness:MIN(1.0, MAX(0.78, b * 1.45)) alpha:0.28];
    }
    return [UIColor colorWithWhite:1.0 alpha:0.16];
}

static UIColor *glowColorFromTint(UIColor *tintColor) {
    if (!tintColor) return [UIColor colorWithWhite:1.0 alpha:0.16];
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([tintColor getHue:&h saturation:&s brightness:&b alpha:&a] && s >= 0.08) {
        return [UIColor colorWithHue:h saturation:MIN(0.82, MAX(0.42, s * 1.35)) brightness:MIN(0.95, MAX(0.60, b * 1.50)) alpha:1.0];
    }
    return [UIColor colorWithWhite:0.88 alpha:1.0];
}

// Lightweight shadowPath-backed ambient glow placed behind the clipped shortcut tile so
// CoreAnimation renders it in a single GPU pass with cool thermals at 60/120fps.
static void updateGlowForTile(UIView *tile, UIColor *tintColor) {
    UIView *parent = tile.superview;
    if (!parent || tile.bounds.size.width < 40 || tile.bounds.size.height < 20) return;
    if (parent.clipsToBounds) parent.clipsToBounds = NO;

    CALayer *glow = objc_getAssociatedObject(tile, &kGlowKey);
    if (!glow) {
        glow = [CALayer layer];
        glow.backgroundColor = UIColor.clearColor.CGColor;
        glow.shadowOffset = CGSizeZero;
        glow.shadowRadius = 7.5;
        glow.shadowOpacity = 0.24f;
        glow.shouldRasterize = NO;
        glow.actions = @{@"bounds": NSNull.null, @"position": NSNull.null, @"shadowPath": NSNull.null, @"shadowColor": NSNull.null};
        objc_setAssociatedObject(tile, &kGlowKey, glow, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (glow.superlayer != parent.layer) {
        [parent.layer insertSublayer:glow below:tile.layer];
    }
    CGRect tileFrame = tile.frame;
    if (!CGRectEqualToRect(glow.frame, tileFrame)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        glow.frame = tileFrame;
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:glow.bounds cornerRadius:SGRRadiusCover];
        glow.shadowPath = path.CGPath;
        [CATransaction commit];
    }
    UIColor *gc = glowColorFromTint(tintColor);
    glow.shadowColor = gc.CGColor;
    glow.shadowOpacity = tintColor ? 0.28f : 0.14f;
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
    UIColor *resolved = color ?: untinted();
    CGColorRef rimCG = rimColorFromTint(color).CGColor;
    updateGlowForTile(tile, color);
    if ([surface.backgroundColor isEqual:resolved] && CGColorEqualToColor(surface.layer.borderColor, rimCG)) return;
    if (!animated || !tile.window) {
        surface.backgroundColor = resolved;
        surface.layer.borderColor = rimCG;
        return;
    }
    SGRAnimate(SGRMotionFade, ^{
        surface.backgroundColor = resolved;
        surface.layer.borderColor = rimCG;
    }, nil);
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
    CALayer *glow = objc_getAssociatedObject(tile, &kGlowKey);
    if (glow) {
        [glow removeFromSuperlayer];
        objc_setAssociatedObject(tile, &kGlowKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(tile, &kShownKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tile, &kImageKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

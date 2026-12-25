#import <QuartzCore/QuartzCore.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "PlayerLayout.h"

SGRArtworkLayoutMode SGRCurrentArtworkLayout(void) {
    NSInteger v = SGInt(SGRKeyArtworkLayout, SGRArtworkLayoutSmall);
    return (v == SGRArtworkLayoutFullScreen) ? SGRArtworkLayoutFullScreen : SGRArtworkLayoutSmall;
}

SGRArtworkDiscStyle SGRCurrentDiscStyle(void) {
    NSInteger v = SGInt(SGRKeyArtworkDiscStyle, SGRArtworkDiscSilver);
    return (v >= 0 && v <= 3) ? (SGRArtworkDiscStyle)v : SGRArtworkDiscSilver;
}

SGRAlbumHeaderStyle SGRCurrentAlbumHeaderStyle(void) {
    NSInteger v = SGInt(SGRKeyAlbumHeaderStyle, SGRAlbumHeaderWithCD);
    if (v >= 0 && v <= 2) return (SGRAlbumHeaderStyle)v;
    return SGRAlbumHeaderWithCD;
}

BOOL SGRAnimatedCoversEnabled(void) {
    return SGFlag(SGRKeyAnimatedCovers, YES) && !SGPowerIsThrottled() && !SGAppIsBackgrounded();
}

NSString *SGRArtworkLayoutSummary(void) {
    if (SGRCurrentAlbumHeaderStyle() == SGRAlbumHeaderWithCD) {
        NSArray<NSString *> *names = @[@"Silver CD", @"Vinyl LP", @"Gold CD", @"Clear CD"];
        return names[(NSUInteger)SGRCurrentDiscStyle()];
    }
    return SGRCurrentAlbumHeaderStyle() == SGRAlbumHeaderEditorial ? @"Editorial" : @"Classic";
}

#pragma mark - Curved Typography on Circular Arc

// Draws `text` cleanly along a circular arc centered at `center` with radius `radius`.
// `topArc == YES` curves upright across the top half; `NO` curves upright across the bottom half.
// Dynamically scales font point size & tracking so the text always stays within `maxArcRadians`
// (and never exceeds 330° total circumference), preventing character or opposing-ring overlap.
static void drawCurvedText(CGContextRef ctx, NSString *text, CGPoint center, CGFloat radius,
                           UIFont *font, UIColor *color, BOOL topArc, CGFloat maxArcRadians) {
    if (!text.length || radius < 10) return;
    CGFloat maxAllowed = MIN(maxArcRadians, (330.0 * M_PI / 180.0));
    if (maxAllowed <= 0.05) return;

    UIFont *activeFont = font;
    CGFloat tracking = activeFont.pointSize * 0.14;
    NSDictionary *attrs = @{NSFontAttributeName: activeFont, NSForegroundColorAttributeName: color};
    NSUInteger len = text.length;
    NSMutableArray<NSNumber *> *widths = [NSMutableArray arrayWithCapacity:len];
    CGFloat totalW = 0;
    for (NSUInteger i = 0; i < len; i++) {
        NSString *ch = [text substringWithRange:NSMakeRange(i, 1)];
        CGFloat cw = [ch sizeWithAttributes:attrs].width + (i + 1 < len ? tracking : 0);
        [widths addObject:@(cw)];
        totalW += cw;
    }
    if (totalW <= 0) return;

    CGFloat totalAngle = totalW / radius;
    if (totalAngle > maxAllowed) {
        CGFloat fitScale = maxAllowed / totalAngle;
        CGFloat scaledPt = MAX(3.2, font.pointSize * fitScale);
        activeFont = [font fontWithSize:scaledPt];
        tracking = activeFont.pointSize * 0.09;
        attrs = @{NSFontAttributeName: activeFont, NSForegroundColorAttributeName: color};
        [widths removeAllObjects];
        totalW = 0;
        for (NSUInteger i = 0; i < len; i++) {
            NSString *ch = [text substringWithRange:NSMakeRange(i, 1)];
            CGFloat cw = [ch sizeWithAttributes:attrs].width + (i + 1 < len ? tracking : 0);
            [widths addObject:@(cw)];
            totalW += cw;
        }
        totalAngle = totalW / radius;
    }

    CGFloat advanceScale = 1.0;
    if (totalAngle > maxAllowed) {
        advanceScale = maxAllowed / totalAngle;
        totalAngle = maxAllowed;
    }

    CGFloat midAngle = topArc ? -M_PI_2 : M_PI_2;
    CGFloat cursor = topArc ? (midAngle - totalAngle / 2.0) : (midAngle + totalAngle / 2.0);

    for (NSUInteger i = 0; i < len; i++) {
        NSString *ch = [text substringWithRange:NSMakeRange(i, 1)];
        CGFloat cw = widths[i].doubleValue * advanceScale;
        CGFloat charAngle = cw / radius;
        CGFloat a = topArc ? (cursor + charAngle / 2.0) : (cursor - charAngle / 2.0);
        CGSize glyphSz = [ch sizeWithAttributes:attrs];

        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, center.x + cos(a) * radius, center.y + sin(a) * radius);
        CGContextRotateCTM(ctx, topArc ? (a + M_PI_2) : (a - M_PI_2));
        [ch drawAtPoint:CGPointMake(-glyphSz.width / 2.0, -glyphSz.height / 2.0) withAttributes:attrs];
        CGContextRestoreGState(ctx);

        cursor += topArc ? charAngle : -charAngle;
    }
}

#pragma mark - Detailed Complex Optical Disc Renderer

static UIImage *renderDiffractionGlint(CGFloat diameter, BOOL rainbow) {
    CGFloat d = MAX(64, round(diameter));
    static NSCache<NSString *, UIImage *> *glintCache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        glintCache = [NSCache new];
        glintCache.countLimit = 12;
    });
    NSString *key = [NSString stringWithFormat:@"%.0f_%d", d, rainbow ? 1 : 0];
    UIImage *cached = [glintCache objectForKey:key];
    if (cached) return cached;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIImage *result = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(d, d) format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGRect rect = CGRectMake(0, 0, d, d);
        CGPoint c = CGPointMake(d / 2.0, d / 2.0);
        CGFloat innerR = d * 0.255;

        UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(rect, 2, 2)];
        UIBezierPath *hole = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(c.x - innerR, c.y - innerR, innerR * 2, innerR * 2)];
        [ring appendPath:[hole bezierPathByReversingPath]];
        ring.usesEvenOddFillRule = YES;
        [ring addClip];

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        if (rainbow) {
            // Two opposing iridescent diffraction cones (classic optical CD rainbow reflection)
            for (int pair = 0; pair < 2; pair++) {
                CGFloat baseAngle = pair == 0 ? -0.65 : (M_PI - 0.65);
                NSArray<UIColor *> *bands = @[
                    [UIColor colorWithRed:0.25 green:0.90 blue:1.00 alpha:0.24],
                    [UIColor colorWithRed:0.55 green:0.42 blue:1.00 alpha:0.22],
                    [UIColor colorWithRed:1.00 green:0.38 blue:0.78 alpha:0.20],
                    [UIColor colorWithRed:1.00 green:0.78 blue:0.32 alpha:0.22],
                    [UIColor colorWithRed:0.36 green:0.96 blue:0.68 alpha:0.20],
                ];
                CGFloat span = 0.14;
                for (NSUInteger i = 0; i < bands.count; i++) {
                    CGFloat a0 = baseAngle + i * span;
                    CGFloat a1 = a0 + span * 1.15;
                    UIBezierPath *wedge = [UIBezierPath bezierPath];
                    [wedge moveToPoint:c];
                    [wedge addArcWithCenter:c radius:d * 0.52 startAngle:a0 endAngle:a1 clockwise:YES];
                    [wedge closePath];
                    [bands[i] setFill];
                    [wedge fill];
                }
            }
        } else {
            // Stationary top-left studio specular reflection (does NOT spin with the disc)
            NSArray *glare = @[
                (id)[UIColor colorWithWhite:1 alpha:0.00].CGColor,
                (id)[UIColor colorWithWhite:1 alpha:0.22].CGColor,
                (id)[UIColor colorWithWhite:1 alpha:0.00].CGColor,
                (id)[UIColor colorWithWhite:1 alpha:0.12].CGColor,
                (id)[UIColor colorWithWhite:1 alpha:0.00].CGColor,
            ];
            const CGFloat locs[5] = {0.0, 0.24, 0.48, 0.76, 1.0};
            CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)glare, locs);
            CGContextDrawLinearGradient(ctx, g, CGPointMake(d * 0.1, 0), CGPointMake(d * 0.9, d), 0);
            CGGradientRelease(g);
        }
        CGColorSpaceRelease(cs);
    }];
    if (result) [glintCache setObject:result forKey:key];
    return result;
}

UIImage *SGRRenderDetailedDiscImage(SGRArtworkDiscStyle style, CGFloat diameter, NSString *albumTitle, NSString *artistName) {
    CGFloat d = MAX(64, round(diameter));
    NSString *cleanTitle = albumTitle.length ? albumTitle.uppercaseString : @"PRISM EDITION";
    NSString *cleanArtist = artistName.length ? artistName.uppercaseString : @"DIGITAL AUDIO";
    if (cleanTitle.length > 26) cleanTitle = [[cleanTitle substringToIndex:25] stringByAppendingString:@"…"];
    if (cleanArtist.length > 26) cleanArtist = [[cleanArtist substringToIndex:25] stringByAppendingString:@"…"];

    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 24;
    });
    NSString *key = [NSString stringWithFormat:@"%ld_%.0f_%@_%@", (long)style, d, cleanTitle, cleanArtist];
    UIImage *hit = [cache objectForKey:key];
    if (hit) return hit;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIImage *img = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(d, d) format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGRect rect = CGRectMake(0, 0, d, d);
        CGPoint center = CGPointMake(d / 2.0, d / 2.0);
        CGFloat outerR = d / 2.0 - 1.0;
        CGFloat spindleR = d * 0.135;
        CGFloat hubOuterR = d * 0.265;
        CGFloat matrixR = d * 0.215;

        // Outer disc ring excluding center spindle hole
        UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(rect, 1, 1)];
        UIBezierPath *hole = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - spindleR, center.y - spindleR, spindleR * 2, spindleR * 2)];
        [ring appendPath:[hole bezierPathByReversingPath]];
        ring.usesEvenOddFillRule = YES;
        [ring addClip];

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        UIColor *primaryTextColor = [UIColor colorWithWhite:0.12 alpha:0.86];
        UIColor *secondaryTextColor = [UIColor colorWithWhite:0.16 alpha:0.65];

        if (style == SGRArtworkDiscVinyl) {
            // Deep obsidian micro-grooved LP vinyl
            [[UIColor colorWithWhite:0.065 alpha:1] setFill];
            CGContextFillRect(ctx, rect);
            for (CGFloat r = d * 0.34; r < outerR - 2.0; r += 2.1) {
                CGFloat alpha = ((int)r % 7 == 0) ? 0.11 : 0.055;
                [[UIColor colorWithWhite:1 alpha:alpha] setStroke];
                UIBezierPath *gr = [UIBezierPath bezierPathWithArcCenter:center radius:r startAngle:0 endAngle:M_PI * 2 clockwise:YES];
                gr.lineWidth = 0.6;
                [gr stroke];
            }
            // Subtle vinyl specular wedge
            NSArray *sheen = @[(id)[UIColor colorWithWhite:1 alpha:0.0].CGColor,
                               (id)[UIColor colorWithWhite:1 alpha:0.16].CGColor,
                               (id)[UIColor colorWithWhite:1 alpha:0.0].CGColor];
            CGGradientRef sg = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)sheen, NULL);
            CGContextDrawLinearGradient(ctx, sg, CGPointMake(0, 0), CGPointMake(d, d), 0);
            CGGradientRelease(sg);

            // Printed collector's center LP label disc
            CGFloat labelR = d * 0.33;
            NSArray *labelColors = @[(id)[UIColor colorWithRed:0.84 green:0.24 blue:0.32 alpha:1].CGColor,
                                     (id)[UIColor colorWithRed:0.56 green:0.12 blue:0.22 alpha:1].CGColor];
            CGContextSaveGState(ctx);
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - labelR, center.y - labelR, labelR * 2, labelR * 2)] addClip];
            CGGradientRef lg = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)labelColors, NULL);
            CGContextDrawLinearGradient(ctx, lg, CGPointMake(center.x - labelR, center.y - labelR),
                                        CGPointMake(center.x + labelR, center.y + labelR), 0);
            CGGradientRelease(lg);
            CGContextRestoreGState(ctx);

            primaryTextColor = [UIColor colorWithWhite:1 alpha:0.90];
            secondaryTextColor = [UIColor colorWithWhite:1 alpha:0.62];
        } else if (style == SGRArtworkDiscGold) {
            NSArray *colors = @[(id)[UIColor colorWithRed:0.97 green:0.87 blue:0.58 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.78 green:0.60 blue:0.24 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.99 green:0.93 blue:0.74 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.72 green:0.54 blue:0.20 alpha:1].CGColor];
            CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, NULL);
            CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(d, d), 0);
            CGGradientRelease(grad);
            primaryTextColor = [UIColor colorWithRed:0.24 green:0.16 blue:0.04 alpha:0.88];
            secondaryTextColor = [UIColor colorWithRed:0.28 green:0.19 blue:0.05 alpha:0.68];
        } else if (style == SGRArtworkDiscClear) {
            NSArray *colors = @[(id)[UIColor colorWithWhite:1 alpha:0.28].CGColor,
                                (id)[UIColor colorWithRed:0.68 green:0.88 blue:1.0 alpha:0.16].CGColor,
                                (id)[UIColor colorWithWhite:1 alpha:0.34].CGColor,
                                (id)[UIColor colorWithRed:0.86 green:0.74 blue:1.0 alpha:0.18].CGColor];
            CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, NULL);
            CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(d, d), 0);
            CGGradientRelease(grad);
            primaryTextColor = [UIColor colorWithWhite:1 alpha:0.88];
            secondaryTextColor = [UIColor colorWithWhite:1 alpha:0.62];
        } else {
            // Complex brushed Silver optical CD with micro data tracks & prismatic base sheen
            NSArray *colors = @[(id)[UIColor colorWithRed:0.92 green:0.94 blue:0.98 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.70 green:0.75 blue:0.84 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.96 green:0.98 blue:1.00 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.68 green:0.73 blue:0.82 alpha:1].CGColor];
            CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, NULL);
            CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(d, d), 0);
            CGGradientRelease(grad);
        }

        // Precision laser data rings on Silver / Gold / Clear discs
        if (style != SGRArtworkDiscVinyl) {
            for (CGFloat r = hubOuterR + 4.0; r < outerR - 3.0; r += 3.2) {
                [[UIColor colorWithWhite:style == SGRArtworkDiscClear ? 1.0 : 0.2 alpha:0.055] setStroke];
                UIBezierPath *tr = [UIBezierPath bezierPathWithArcCenter:center radius:r startAngle:0 endAngle:M_PI * 2 clockwise:YES];
                tr.lineWidth = 0.5;
                [tr stroke];
            }
            // Data-zone separator band
            [[UIColor colorWithWhite:1 alpha:0.24] setStroke];
            UIBezierPath *zone = [UIBezierPath bezierPathWithArcCenter:center radius:d * 0.37 startAngle:0 endAngle:M_PI * 2 clockwise:YES];
            zone.lineWidth = 0.8;
            [zone stroke];
        }

        // Radial metallic matrix barcode ticks around inner clamping zone (complex optical detail)
        if (d >= 96) {
            for (int tick = 0; tick < 60; tick++) {
                CGFloat a = (tick / 60.0) * M_PI * 2.0;
                CGFloat len = (tick % 3 == 0) ? (d * 0.032) : (d * 0.018);
                UIBezierPath *bar = [UIBezierPath bezierPath];
                [bar moveToPoint:CGPointMake(center.x + cos(a) * matrixR, center.y + sin(a) * matrixR)];
                [bar addLineToPoint:CGPointMake(center.x + cos(a) * (matrixR + len), center.y + sin(a) * (matrixR + len))];
                [[UIColor colorWithWhite:(style == SGRArtworkDiscVinyl || style == SGRArtworkDiscClear) ? 1.0 : 0.15 alpha:0.26] setStroke];
                bar.lineWidth = (tick % 4 == 0) ? 1.1 : 0.6;
                [bar stroke];
            }
        }

        // Curved typography printed right on the disc!
        if (d >= 96) {
            CGFloat textRadius = (style == SGRArtworkDiscVinyl) ? (d * 0.255) : (d * 0.405);
            CGFloat titlePt = MAX(6.5, round(d * (style == SGRArtworkDiscVinyl ? 0.044 : 0.052)));
            CGFloat artistPt = MAX(5.8, round(d * (style == SGRArtworkDiscVinyl ? 0.038 : 0.043)));
            UIFont *titleFont = [UIFont systemFontOfSize:titlePt weight:UIFontWeightHeavy];
            UIFont *artistFont = [UIFont systemFontOfSize:artistPt weight:UIFontWeightSemibold];

            drawCurvedText(ctx, cleanTitle, center, textRadius, titleFont, primaryTextColor, YES, M_PI * 0.82);
            drawCurvedText(ctx, cleanArtist, center, textRadius, artistFont, secondaryTextColor, NO, M_PI * 0.78);

            // Micro technical rim markings on the inner data ring — combined arc clamped <= 327° (<= 330°)
            // so top & bottom arcs keep a generous clean gap on both left and right sides.
            if (d >= 120 && style != SGRArtworkDiscVinyl) {
                UIFont *specFont = [UIFont monospacedSystemFontOfSize:MAX(4.2, d * 0.026) weight:UIFontWeightMedium];
                drawCurvedText(ctx, @"COMPACT DISC · DIGITAL AUDIO · STEREO · 44.1 KHZ",
                               center, d * 0.308, specFont, secondaryTextColor, YES, 172.0 * M_PI / 180.0);
                drawCurvedText(ctx, @"PRISM OPTICAL MASTER · ALL RIGHTS RESERVED",
                               center, d * 0.308, specFont, secondaryTextColor, NO, 155.0 * M_PI / 180.0);
            }
        }

        // Translucent polycarbonate center hub + inner bevel rings
        [[UIColor colorWithWhite:1 alpha:style == SGRArtworkDiscVinyl ? 0.10 : 0.28] setFill];
        UIBezierPath *hub = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - hubOuterR, center.y - hubOuterR, hubOuterR * 2, hubOuterR * 2)];
        [hub fill];

        [[UIColor colorWithWhite:1 alpha:0.46] setStroke];
        UIBezierPath *hubRing = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - hubOuterR, center.y - hubOuterR, hubOuterR * 2, hubOuterR * 2)];
        hubRing.lineWidth = 1.0;
        [hubRing stroke];

        [[UIColor colorWithWhite:0 alpha:0.35] setStroke];
        UIBezierPath *spindleRing = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - spindleR - 0.5, center.y - spindleR - 0.5, (spindleR + 0.5) * 2, (spindleR + 0.5) * 2)];
        spindleRing.lineWidth = 1.4;
        [spindleRing stroke];

        // Crisp outer specular bevel rim
        [[UIColor colorWithWhite:1 alpha:0.52] setStroke];
        UIBezierPath *rim = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(rect, 1.4, 1.4)];
        rim.lineWidth = 1.1;
        [rim stroke];

        CGColorSpaceRelease(cs);
    }];
    if (img) [cache setObject:img forKey:key];
    return img;
}

UIImage *SGRRenderDiscImage(SGRArtworkDiscStyle style, CGFloat diameter) {
    return SGRRenderDetailedDiscImage(style, diameter, nil, nil);
}

#pragma mark - Multi-Layer Animated Album CD View

@implementation SGRAlbumCDView {
    UIImageView *_discLayer;
    UIImageView *_diffractionLayer;
    UIImageView *_staticLightLayer;
    SGRArtworkDiscStyle _style;
    NSString *_albumTitle;
    NSString *_artistName;
    CGFloat _renderedDiameter;
    CGRect _shadowBounds;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.45f;
    self.layer.shadowRadius = 14;
    self.layer.shadowOffset = CGSizeMake(4, 8);

    _discLayer = [UIImageView new];
    _discLayer.contentMode = UIViewContentModeScaleAspectFit;
    [self addSubview:_discLayer];

    _diffractionLayer = [UIImageView new];
    _diffractionLayer.contentMode = UIViewContentModeScaleAspectFit;
    _diffractionLayer.alpha = 0.85;
    [self addSubview:_diffractionLayer];

    _staticLightLayer = [UIImageView new];
    _staticLightLayer.contentMode = UIViewContentModeScaleAspectFit;
    _staticLightLayer.alpha = 0.80;
    [self addSubview:_staticLightLayer];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(updateMotion) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(updateMotion) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(updateMotion) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(updateMotion) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(updateMotion) name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(updateMotion) name:SGPowerThrottleDidChangeNotification object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)configureWithStyle:(SGRArtworkDiscStyle)style albumTitle:(NSString *)title artistName:(NSString *)artist {
    BOOL changed = (_style != style)
        || (title != _albumTitle && ![title isEqualToString:_albumTitle])
        || (artist != _artistName && ![artist isEqualToString:_artistName]);
    _style = style;
    _albumTitle = [title copy];
    _artistName = [artist copy];
    if (changed) _renderedDiameter = 0;
    [self renderIfNeeded];
    [self updateMotion];
}

- (void)renderIfNeeded {
    CGFloat d = round(MIN(self.bounds.size.width, self.bounds.size.height));
    if (d < 40 || fabs(d - _renderedDiameter) < 1.0) return;
    _renderedDiameter = d;
    _discLayer.image = SGRRenderDetailedDiscImage(_style, d, _albumTitle, _artistName);
    _diffractionLayer.image = renderDiffractionGlint(d, _style != SGRArtworkDiscVinyl);
    _diffractionLayer.hidden = (_style == SGRArtworkDiscVinyl);
    _staticLightLayer.image = renderDiffractionGlint(d, NO);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (!CGRectEqualToRect(b, _shadowBounds)) {
        _shadowBounds = b;
        self.layer.shadowPath = CGRectIsEmpty(b) ? NULL : [UIBezierPath bezierPathWithOvalInRect:b].CGPath;
    }
    CGPoint center = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
    if (!CGRectEqualToRect(_discLayer.bounds, b)) _discLayer.bounds = b;
    if (!CGPointEqualToPoint(_discLayer.center, center)) _discLayer.center = center;
    if (!CGRectEqualToRect(_diffractionLayer.bounds, b)) _diffractionLayer.bounds = b;
    if (!CGPointEqualToPoint(_diffractionLayer.center, center)) _diffractionLayer.center = center;
    if (!CGRectEqualToRect(_staticLightLayer.frame, b)) _staticLightLayer.frame = b;
    [self renderIfNeeded];
    [self updateMotion];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updateMotion];
}

- (void)updateMotion {
    BOOL front = !SGAppIsBackgrounded() && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    BOOL spinning = self.window != nil
        && !self.hidden
        && front
        && !SGPowerIsThrottled()
        && SGRAnimatedCoversEnabled()
        && !UIAccessibilityIsReduceMotionEnabled();

    if (!spinning) {
        [_discLayer.layer removeAnimationForKey:@"prism.cd.spin"];
        [_diffractionLayer.layer removeAnimationForKey:@"prism.cd.glint"];
        return;
    }

    // Main disc body + curved typography rotates smoothly (seamless 2*PI linear revolution).
    if (![_discLayer.layer animationForKey:@"prism.cd.spin"]) {
        CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        spin.fromValue = @0;
        spin.toValue = @(M_PI * 2.0);
        spin.duration = 14.0;
        spin.repeatCount = HUGE_VALF;
        spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        spin.removedOnCompletion = NO;
        [_discLayer.layer addAnimation:spin forKey:@"prism.cd.spin"];
    }

    // Independent counter-rotating holographic rainbow diffraction layer (realistic multi-part motion).
    if (!_diffractionLayer.hidden && ![_diffractionLayer.layer animationForKey:@"prism.cd.glint"]) {
        CABasicAnimation *glint = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        glint.fromValue = @0;
        glint.toValue = @(-M_PI * 2.0);
        glint.duration = 22.0;
        glint.repeatCount = HUGE_VALF;
        glint.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        glint.removedOnCompletion = NO;
        [_diffractionLayer.layer addAnimation:glint forKey:@"prism.cd.glint"];
    }
}

@end

#pragma mark - Live Interactive Preview Header (Album CD Showcase)

@interface SGRArtworkLayoutPreviewView : UIView
- (void)refreshPreview;
@end

@implementation SGRArtworkLayoutPreviewView {
    UIView *_phoneCard;
    CAGradientLayer *_bgGrad;
    SGRAlbumCDView *_cdView;
    UIView *_sleeveView;
    CAGradientLayer *_sleeveGrad;
    UIImageView *_sleeveArt;
    UIView *_sleeveSpine;
    UILabel *_headerTag;
    UILabel *_albumLabel;
    UILabel *_artistLabel;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:CGRectMake(0, 0, MAX(frame.size.width, 320), 238)])) return nil;
    self.backgroundColor = UIColor.clearColor;

    _phoneCard = [UIView new];
    _phoneCard.layer.cornerRadius = 24;
    _phoneCard.layer.cornerCurve = kCACornerCurveContinuous;
    _phoneCard.clipsToBounds = YES;
    _phoneCard.layer.borderWidth = 0.75;
    _phoneCard.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
    [self addSubview:_phoneCard];

    _bgGrad = [CAGradientLayer layer];
    _bgGrad.colors = @[
        (id)[UIColor colorWithRed:0.12 green:0.15 blue:0.26 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.05 green:0.06 blue:0.10 alpha:1].CGColor,
    ];
    [_phoneCard.layer addSublayer:_bgGrad];

    _cdView = [[SGRAlbumCDView alloc] initWithFrame:CGRectZero];
    [_phoneCard addSubview:_cdView];

    _sleeveView = [UIView new];
    _sleeveView.layer.cornerRadius = 11;
    _sleeveView.layer.cornerCurve = kCACornerCurveContinuous;
    _sleeveView.clipsToBounds = YES;
    _sleeveGrad = [CAGradientLayer layer];
    _sleeveGrad.startPoint = CGPointMake(0, 0);
    _sleeveGrad.endPoint = CGPointMake(1, 1);
    _sleeveGrad.colors = @[
        (id)[UIColor colorWithRed:0.20 green:0.58 blue:0.96 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.52 green:0.28 blue:0.92 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.94 green:0.40 blue:0.64 alpha:1].CGColor,
    ];
    [_sleeveView.layer addSublayer:_sleeveGrad];

    _sleeveArt = [UIImageView new];
    _sleeveArt.contentMode = UIViewContentModeScaleAspectFill;
    _sleeveArt.clipsToBounds = YES;
    [_sleeveView addSubview:_sleeveArt];

    // Jewel-case left spine sheen
    _sleeveSpine = [UIView new];
    _sleeveSpine.backgroundColor = [UIColor colorWithWhite:1 alpha:0.22];
    [_sleeveView addSubview:_sleeveSpine];
    [_phoneCard addSubview:_sleeveView];

    _headerTag = [UILabel new];
    _headerTag.font = [UIFont systemFontOfSize:10 weight:UIFontWeightBold];
    _headerTag.textColor = [UIColor colorWithWhite:1 alpha:0.62];
    [_phoneCard addSubview:_headerTag];

    _albumLabel = [UILabel new];
    _albumLabel.text = @"Midnight Prism";
    _albumLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    _albumLabel.textColor = UIColor.whiteColor;
    [_phoneCard addSubview:_albumLabel];

    _artistLabel = [UILabel new];
    _artistLabel.text = @"Optical Sessions";
    _artistLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    _artistLabel.textColor = [UIColor colorWithWhite:1 alpha:0.65];
    [_phoneCard addSubview:_artistLabel];

    [self refreshPreview];
    return self;
}

- (void)refreshPreview {
    UIImage *liveArt = SGRNowPlayingArtwork(NULL, NULL);
    _sleeveArt.image = liveArt;
    _sleeveGrad.hidden = liveArt != nil;
    [_cdView configureWithStyle:SGRCurrentDiscStyle() albumTitle:_albumLabel.text artistName:_artistLabel.text];

    SGRAlbumHeaderStyle hs = SGRCurrentAlbumHeaderStyle();
    if (hs == SGRAlbumHeaderWithCD) _headerTag.text = @"ALBUM PAGE · CD SHOWCASE";
    else if (hs == SGRAlbumHeaderEditorial) _headerTag.text = @"ALBUM PAGE · EDITORIAL";
    else _headerTag.text = @"ALBUM PAGE · CLASSIC";
    _headerTag.textAlignment = (hs == SGRAlbumHeaderEditorial) ? NSTextAlignmentLeft : NSTextAlignmentCenter;

    [self setNeedsLayout];
    [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        [self layoutIfNeeded];
    } completion:nil];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat cardW = MIN(w - 32, 344);
    CGFloat cardH = 212;
    _phoneCard.frame = CGRectMake(round((w - cardW) / 2.0), 14, cardW, cardH);

    CGRect cb = _phoneCard.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _bgGrad.frame = cb;
    [CATransaction commit];

    SGRAlbumHeaderStyle hs = SGRCurrentAlbumHeaderStyle();
    _headerTag.frame = CGRectMake(16, 10, cb.size.width - 32, 14);

    if (hs == SGRAlbumHeaderWithCD) {
        CGFloat side = 120;
        CGFloat discSide = 118;
        // Show ~64% of the spinning optical disc extending boldly out to the right of the sleeve!
        CGFloat groupW = side + round(discSide * 0.64);
        CGFloat sx = round((cb.size.width - groupW) / 2.0);
        CGFloat sy = 30;
        _sleeveView.frame = CGRectMake(sx, sy, side, side);
        _sleeveView.layer.cornerRadius = 11;
        _sleeveSpine.hidden = NO;
        _sleeveSpine.frame = CGRectMake(6, 0, 1.5, side);

        _cdView.alpha = 1;
        _cdView.hidden = NO;
        _cdView.frame = CGRectMake(sx + side - round(discSide * 0.36), sy + 1, discSide, discSide);
        [_cdView updateMotion];
    } else if (hs == SGRAlbumHeaderEditorial) {
        _cdView.alpha = 0;
        _cdView.hidden = YES;
        [_cdView updateMotion];
        _sleeveSpine.hidden = YES;
        _sleeveView.frame = CGRectMake(0, 0, cb.size.width, cb.size.height * 0.72);
        _sleeveView.layer.cornerRadius = 0;
    } else {
        CGFloat side = 118;
        _cdView.alpha = 0;
        _cdView.hidden = YES;
        [_cdView updateMotion];
        _sleeveSpine.hidden = YES;
        _sleeveView.frame = CGRectMake(round((cb.size.width - side) / 2.0), 30, side, side);
        _sleeveView.layer.cornerRadius = 12;
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _sleeveGrad.frame = _sleeveView.bounds;
    [CATransaction commit];
    _sleeveArt.frame = _sleeveView.bounds;

    BOOL editorial = (hs == SGRAlbumHeaderEditorial);
    _albumLabel.textAlignment = editorial ? NSTextAlignmentLeft : NSTextAlignmentCenter;
    _artistLabel.textAlignment = editorial ? NSTextAlignmentLeft : NSTextAlignmentCenter;
    _albumLabel.frame = CGRectMake(16, cb.size.height - 46, cb.size.width - 32, 20);
    _artistLabel.frame = CGRectMake(16, cb.size.height - 26, cb.size.width - 32, 16);
}
@end

#pragma mark - Interactive Layout Settings Controller

@interface SGRArtworkLayoutPage : SGPage
@end

@implementation SGRArtworkLayoutPage {
    SGRArtworkLayoutPreviewView *_preview;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"Artwork & Album CD";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _preview = [[SGRArtworkLayoutPreviewView alloc] initWithFrame:CGRectZero];
    self.tableView.tableHeaderView = _preview;
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    CGFloat w = self.tableView.bounds.size.width;
    if (w > 0 && fabs(_preview.bounds.size.width - w) > 0.5) {
        _preview.frame = CGRectMake(0, 0, w, 238);
        self.tableView.tableHeaderView = _preview;
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return 4;
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3; // Album Header: Classic, Editorial, With CD
    if (section == 1) return 4; // Album CD Style: Silver, Vinyl, Gold, Clear
    if (section == 2) return 2; // Now Playing Artwork: Small, Full screen
    return 1;                   // Motion toggle
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    NSArray<NSString *> *titles = @[@"Album Page Header", @"Album CD Disc Style", @"Now Playing Artwork", @"Motion"];
    return SGSectionHeader(table, titles[(NSUInteger)section]);
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    return SGSectionHeaderHeight;
}

- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section {
    return CGFLOAT_MIN;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = SGDequeueCell(table, @"layout");
    if (path.section == 0) {
        NSArray<NSString *> *names = @[@"Classic", @"Editorial", @"With CD Showcase"];
        NSArray<NSString *> *subs = @[
            @"Full-bleed cover dissolving smoothly into the page",
            @"Editorial full-bleed banner with leading title",
            @"Spinning disc with printed album & artist typography"
        ];
        NSArray<NSString *> *syms = @[@"square.stack.fill", @"rectangle.inset.filled", @"opticaldisc.fill"];
        SGFillCell(cell, names[(NSUInteger)path.row], subs[(NSUInteger)path.row], nil, nil);
        UIListContentConfiguration *c = (UIListContentConfiguration *)cell.contentConfiguration;
        c.image = SGBadgeImage(syms[(NSUInteger)path.row], SGBadgeColorForSymbol(syms[(NSUInteger)path.row], names[(NSUInteger)path.row]));
        cell.contentConfiguration = c;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (path.row == (NSInteger)SGRCurrentAlbumHeaderStyle()) {
            UIImageView *tick = SGSymbolView(@"checkmark", 13, UIImageSymbolWeightSemibold, 16);
            tick.tintColor = SGGreen();
            cell.accessoryView = tick;
        }
    } else if (path.section == 1) {
        NSArray<NSString *> *names = @[@"Silver", @"Vinyl", @"Gold", @"Clear"];
        NSArray<NSString *> *subs = @[
            @"Brushed metallic CD with moving rainbow diffraction",
            @"Matte black micro-grooved LP with printed center label",
            @"Warm champagne gold collector's master disc",
            @"Translucent frosted polycarbonate disc"
        ];
        SGFillCell(cell, names[(NSUInteger)path.row], subs[(NSUInteger)path.row], nil, nil);
        UIListContentConfiguration *c = (UIListContentConfiguration *)cell.contentConfiguration;
        c.image = SGRRenderDetailedDiscImage((SGRArtworkDiscStyle)path.row, 29, nil, nil);
        cell.contentConfiguration = c;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (path.row == (NSInteger)SGRCurrentDiscStyle()) {
            UIImageView *tick = SGSymbolView(@"checkmark", 13, UIImageSymbolWeightSemibold, 16);
            tick.tintColor = SGGreen();
            cell.accessoryView = tick;
        }
    } else if (path.section == 2) {
        NSArray<NSString *> *names = @[@"Small", @"Full screen"];
        NSArray<NSString *> *subs = @[@"Framed square artwork with soft shadow", @"Edge-to-edge hero artwork on Now Playing"];
        SGFillCell(cell, names[(NSUInteger)path.row], subs[(NSUInteger)path.row], nil, nil);
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (path.row == (NSInteger)SGRCurrentArtworkLayout()) {
            UIImageView *tick = SGSymbolView(@"checkmark", 13, UIImageSymbolWeightSemibold, 16);
            tick.tintColor = SGGreen();
            cell.accessoryView = tick;
        }
    } else {
        SGFillCell(cell, @"Spinning CD & animated covers", @"Automatically paused under Auto Low-Power Throttle", nil, nil);
        UISwitch *sw = [UISwitch new];
        sw.onTintColor = SGGreen();
        sw.on = SGFlag(SGRKeyAnimatedCovers, YES);
        [sw addTarget:self action:@selector(toggleAnimatedCovers:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    }
    return cell;
}

- (void)toggleAnimatedCovers:(UISwitch *)sw {
    SGSetEnabled(SGRKeyAnimatedCovers, sw.on);
    [_preview refreshPreview];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) SGSetInt(SGRKeyAlbumHeaderStyle, path.row);
    else if (path.section == 1) SGSetInt(SGRKeyArtworkDiscStyle, path.row);
    else if (path.section == 2) SGSetInt(SGRKeyArtworkLayout, path.row);
    else return;
    [table reloadData];
    [_preview refreshPreview];
}

@end

UIViewController *SGRArtworkLayoutSettingsPage(void) {
    return [SGRArtworkLayoutPage new];
}

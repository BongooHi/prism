#import <QuartzCore/QuartzCore.h>
#import "Core/SGCore.h"
#import "PrismHeroHeader.h"

@interface CAFilter : NSObject
+ (instancetype)filterWithType:(NSString *)type;
@end

static const CGFloat kHeaderHeight = 104;
static const CGFloat kMarkHeight = 46;
static const CGFloat kMarkAspect = 920.0 / 600.0;   // viewBox (60, 200, 920, 600)
static const CGFloat kWordFontSize = 38;
static const CGFloat kLockupGap = 4;
static const CGFloat kGlowRadius = 5.0;
static const float kGlowOpacity = 0.42f;
static const CFTimeInterval kFlowDuration = 6.2;
static const CFTimeInterval kSheenDuration = 4.4;
static const CFTimeInterval kBeamBreathDuration = 3.6;

static UIColor *rgb(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:alpha];
}

// Formats SG_VERSION cleanly for the hero subtitle: "1.0.0" -> "v1.0", "1.0.1" -> "v1.0.1".
static NSString *displayVersion(void) {
    NSString *raw = @(SG_VERSION);
    if ([raw hasSuffix:@".0"]) {
        NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"."];
        if (parts.count == 3 && [parts[2] isEqualToString:@"0"]) {
            return [NSString stringWithFormat:@"v%@.%@", parts[0], parts[1]];
        }
    }
    return [@"v" stringByAppendingString:raw];
}

// Exact rounded equilateral glass prism path from design/icons/prism-classic.svg
// mapped into the cropped viewBox (60, 200, 920, 600).
static CGPathRef createPrismPath(void) {
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, 458.82, 264.00);
    CGPathAddCurveToPoint(p, NULL, 478.78, 229.44, 501.22, 229.44, 521.18, 264.00);
    CGPathAddLineToPoint(p, NULL, 770.59, 696.00);
    CGPathAddCurveToPoint(p, NULL, 790.55, 730.56, 779.32, 750.00, 739.42, 750.00);
    CGPathAddLineToPoint(p, NULL, 240.58, 750.00);
    CGPathAddCurveToPoint(p, NULL, 200.68, 750.00, 189.45, 730.56, 209.41, 696.00);
    CGPathCloseSubpath(p);
    return p;
}

static void fillLinearQuad(CGContextRef ctx, const CGPoint pts[4], CGPoint p0, CGPoint p1,
                           NSArray<UIColor *> *colors, const CGFloat *locs, size_t count) {
    CGContextSaveGState(ctx);
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, pts[0].x, pts[0].y);
    for (int i = 1; i < 4; i++) CGContextAddLineToPoint(ctx, pts[i].x, pts[i].y);
    CGContextClosePath(ctx);
    CGContextClip(ctx);
    NSMutableArray *cgColors = [NSMutableArray arrayWithCapacity:count];
    for (UIColor *c in colors) [cgColors addObject:(id)c.CGColor];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cgColors, locs);
    CGContextDrawLinearGradient(ctx, grad, p0, p1, 0);
    CGGradientRelease(grad);
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);
}

static void fillLinearPath(CGContextRef ctx, CGPathRef path, CGPoint p0, CGPoint p1,
                           NSArray<UIColor *> *colors, const CGFloat *locs, size_t count) {
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextClip(ctx);
    NSMutableArray *cgColors = [NSMutableArray arrayWithCapacity:count];
    for (UIColor *c in colors) [cgColors addObject:(id)c.CGColor];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cgColors, locs);
    CGContextDrawLinearGradient(ctx, grad, p0, p1, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(grad);
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);
}

// Renders either the outgoing spectral dispersion fan (`spectrumOnly == YES`) or the faceted glass
// prism + incoming white beam (`spectrumOnly == NO`) on a pure transparent background.
static UIImage *renderBorderlessPrism(CGSize size, BOOL spectrumOnly) {
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    fmt.scale = UIScreen.mainScreen.scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGFloat sx = size.width / 920.0, sy = size.height / 600.0;
        CGContextScaleCTM(ctx, sx, sy);
        CGContextTranslateCTM(ctx, -60.0, -200.0);

        CGPathRef prism = createPrismPath();

        if (spectrumOnly) {
            // Clip outside the prism so spectral rays emerge cleanly from the right glass face.
            CGContextSaveGState(ctx);
            CGMutablePathRef outside = CGPathCreateMutable();
            CGPathAddRect(outside, NULL, CGRectMake(60, 200, 920, 600));
            CGPathAddPath(outside, NULL, prism);
            CGContextAddPath(ctx, outside);
            CGContextEOClip(ctx);
            CGPathRelease(outside);

            const CGFloat locs[3] = {0.0, 0.48, 1.0};
            const CGPoint cyan[4] = {{618.5, 457.8}, {972, 496}, {972, 562}, {647.5, 509.0}};
            const CGPoint violet[4] = {{645.5, 503.0}, {972, 558}, {972, 626}, {672.4, 552.2}};
            const CGPoint amber[4] = {{670.4, 546.2}, {972, 620}, {972, 688}, {697.4, 597.4}};

            fillLinearQuad(ctx, cyan, CGPointMake(625, 480), CGPointMake(966, 535),
                           @[rgb(0x7AF2FF, 0.96), rgb(0x28D4FF, 0.72), rgb(0x0EA5E9, 0.0)], locs, 3);
            fillLinearQuad(ctx, violet, CGPointMake(650, 526), CGPointMake(966, 594),
                           @[rgb(0xC8A0FF, 0.94), rgb(0x8B5CF6, 0.70), rgb(0x6D28D9, 0.0)], locs, 3);
            fillLinearQuad(ctx, amber, CGPointMake(676, 570), CGPointMake(966, 654),
                           @[rgb(0xFFD482, 0.95), rgb(0xFFA33E, 0.70), rgb(0xF97316, 0.0)], locs, 3);
            CGContextRestoreGState(ctx);
            CGPathRelease(prism);
            return;
        }

        // Incoming crisp white light beam (fading smoothly from 0% opacity on the left).
        CGContextSaveGState(ctx);
        CGMutablePathRef outside = CGPathCreateMutable();
        CGPathAddRect(outside, NULL, CGRectMake(60, 200, 920, 600));
        CGPathAddPath(outside, NULL, prism);
        CGContextAddPath(ctx, outside);
        CGContextEOClip(ctx);
        CGPathRelease(outside);

        const CGFloat inLocs[3] = {0.0, 0.48, 1.0};
        const CGPoint beamIn[4] = {{78, 552}, {331.4, 498.4}, {337.4, 527.4}, {78, 576}};
        const CGPoint beamCore[4] = {{88, 558}, {331.4, 506.9}, {333.4, 517.9}, {88, 569}};
        fillLinearQuad(ctx, beamIn, CGPointMake(78, 555), CGPointMake(336, 512),
                       @[rgb(0xFFFFFF, 0.0), rgb(0xEFF6FF, 0.62), rgb(0xFFFFFF, 0.96)], inLocs, 3);
        fillLinearQuad(ctx, beamCore, CGPointMake(88, 560), CGPointMake(334, 512),
                       @[rgb(0xFFFFFF, 0.0), rgb(0xFFFFFF, 0.88), rgb(0xFFFFFF, 1.0)], inLocs, 3);
        CGContextRestoreGState(ctx);

        // Frosted-white faceted glass prism body.
        const CGFloat baseLocs[3] = {0.0, 0.48, 1.0};
        fillLinearPath(ctx, prism, CGPointMake(280, 260), CGPointMake(720, 730),
                       @[rgb(0xFFFFFF, 0.46), rgb(0xE4EEFF, 0.22), rgb(0xFFFFFF, 0.34)], baseLocs, 3);

        // Internal refracted beam + 3 crystal facets clipped inside the prism.
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, prism);
        CGContextClip(ctx);

        const CGPoint internal[4] = {{307.4, 498.4}, {644.5, 459.8}, {719.4, 597.4}, {307.4, 527.4}};
        const CGFloat intLocs[3] = {0.0, 0.52, 1.0};
        fillLinearQuad(ctx, internal, CGPointMake(310, 512), CGPointMake(710, 535),
                       @[rgb(0xFFFFFF, 0.80), rgb(0xE4F2FF, 0.40), rgb(0xD6C4FF, 0.54)], intLocs, 3);

        CGMutablePathRef leftFacet = CGPathCreateMutable();
        CGPathMoveToPoint(leftFacet, NULL, 490.0, 186.0);
        CGPathAddLineToPoint(leftFacet, NULL, 490.0, 570.0);
        CGPathAddLineToPoint(leftFacet, NULL, 154.2, 774.0);
        CGPathCloseSubpath(leftFacet);
        fillLinearPath(ctx, leftFacet, CGPointMake(220, 240), CGPointMake(510, 670),
                       @[rgb(0xFFFFFF, 0.60), rgb(0xF0F6FF, 0.26), rgb(0xFFFFFF, 0.08)], baseLocs, 3);
        CGPathRelease(leftFacet);

        CGMutablePathRef rightFacet = CGPathCreateMutable();
        CGPathMoveToPoint(rightFacet, NULL, 490.0, 186.0);
        CGPathAddLineToPoint(rightFacet, NULL, 825.8, 774.0);
        CGPathAddLineToPoint(rightFacet, NULL, 490.0, 570.0);
        CGPathCloseSubpath(rightFacet);
        fillLinearPath(ctx, rightFacet, CGPointMake(520, 240), CGPointMake(760, 740),
                       @[rgb(0xC8DDFF, 0.16), rgb(0x7A96D0, 0.08), rgb(0xFFFFFF, 0.18)], baseLocs, 3);
        CGPathRelease(rightFacet);

        // Internal facet ridge lines.
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetStrokeColorWithColor(ctx, rgb(0xFFFFFF, 0.36).CGColor);
        CGContextSetLineWidth(ctx, 4.0);
        CGContextMoveToPoint(ctx, 490.0, 224.0);
        CGContextAddLineToPoint(ctx, 490.0, 570.0);
        CGContextStrokePath(ctx);

        CGContextSetStrokeColorWithColor(ctx, rgb(0xFFFFFF, 0.20).CGColor);
        CGContextSetLineWidth(ctx, 3.0);
        CGContextMoveToPoint(ctx, 490.0, 570.0);
        CGContextAddLineToPoint(ctx, 196.0, 742.0);
        CGContextMoveToPoint(ctx, 490.0, 570.0);
        CGContextAddLineToPoint(ctx, 784.0, 742.0);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);

        // Crisp luminous crystal rim stroke.
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, prism);
        CGContextSetLineWidth(ctx, 14.0);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextSetStrokeColorWithColor(ctx, rgb(0xF0F6FF, 0.90).CGColor);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);

        CGPathRelease(prism);
    }];
}

// Seamless 2x-repeating optical prism spectrum so translating by -W loops with zero seam.
static CAGradientLayer *makePrismaticFlowLayer(void) {
    CAGradientLayer *g = [CAGradientLayer layer];
    g.startPoint = CGPointMake(0.0, 0.30);
    g.endPoint = CGPointMake(1.0, 0.70);
    g.colors = @[
        // First cycle [0.0 .. 0.5]
        (id)rgb(0x74ECFF, 1).CGColor,   // cyan
        (id)rgb(0xEDF8FF, 1).CGColor,   // crystal white core
        (id)rgb(0xC2A2FF, 1).CGColor,   // prism violet
        (id)rgb(0xF898DC, 1).CGColor,   // rose magenta
        (id)rgb(0xFFD292, 1).CGColor,   // warm amber
        (id)rgb(0xF4F9FF, 1).CGColor,   // white bridge
        // Identical second cycle [0.5 .. 1.0]
        (id)rgb(0x74ECFF, 1).CGColor,
        (id)rgb(0xEDF8FF, 1).CGColor,
        (id)rgb(0xC2A2FF, 1).CGColor,
        (id)rgb(0xF898DC, 1).CGColor,
        (id)rgb(0xFFD292, 1).CGColor,
        (id)rgb(0xF4F9FF, 1).CGColor,
        (id)rgb(0x74ECFF, 1).CGColor,
    ];
    g.locations = @[
        @0.000, @0.090, @0.190, @0.290, @0.390, @0.455,
        @0.500, @0.590, @0.690, @0.790, @0.890, @0.955,
        @1.000,
    ];
    return g;
}

static CATextLayer *makeWordMaskLayer(NSAttributedString *attributed) {
    CATextLayer *mask = [CATextLayer layer];
    mask.string = attributed;
    mask.contentsScale = UIScreen.mainScreen.scale;
    mask.alignmentMode = kCAAlignmentLeft;
    mask.backgroundColor = UIColor.clearColor.CGColor;
    return mask;
}

@implementation SGPrismHeroHeader {
    UIImageView *_prismSpectrumView;
    UIImageView *_prismBodyView;
    UIView *_wordHost;
    CALayer *_glowBlurWrap;
    CALayer *_glowGroup;
    CAGradientLayer *_glowGradient;
    CATextLayer *_glowMask;
    CALayer *_textGroup;
    CAGradientLayer *_fillGradient;
    CAGradientLayer *_sheenGradient;
    CATextLayer *_textMask;
    UILabel *_versionLabel;
    NSAttributedString *_wordAttributed;
    CGSize _wordSize;
    CGFloat _lastAnimatedWidth;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:CGRectMake(0, 0, MAX(frame.size.width, 320), kHeaderHeight)])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.clipsToBounds = NO;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitHeader;
    self.accessibilityLabel = [NSString stringWithFormat:@"Prism %@", displayVersion()];

    UIFont *font = [UIFont systemFontOfSize:kWordFontSize weight:UIFontWeightBold];
    _wordAttributed = [[NSAttributedString alloc] initWithString:@"Prism" attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSKernAttributeName: @(-0.8),
    }];
    CGRect bounds = [_wordAttributed boundingRectWithSize:CGSizeMake(300, 100)
                                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                  context:nil];
    _wordSize = CGSizeMake(ceil(bounds.size.width) + 2, ceil(bounds.size.height) + 2);

    CGSize markSize = CGSizeMake(round(kMarkHeight * kMarkAspect), kMarkHeight);
    _prismSpectrumView = [[UIImageView alloc] initWithImage:renderBorderlessPrism(markSize, YES)];
    _prismBodyView = [[UIImageView alloc] initWithImage:renderBorderlessPrism(markSize, NO)];
    _prismSpectrumView.contentMode = UIViewContentModeScaleAspectFit;
    _prismBodyView.contentMode = UIViewContentModeScaleAspectFit;
    [self addSubview:_prismSpectrumView];
    [self addSubview:_prismBodyView];

    _wordHost = [[UIView alloc] initWithFrame:CGRectMake(0, 0, _wordSize.width, _wordSize.height)];
    _wordHost.backgroundColor = UIColor.clearColor;
    _wordHost.clipsToBounds = NO;
    [self addSubview:_wordHost];

    // Style 3 tight letter-edge luminescence synchronized to the live inside-letter spectrum.
    _glowGroup = [CALayer layer];
    _glowGroup.opacity = kGlowOpacity;
    _glowGradient = makePrismaticFlowLayer();
    _glowMask = makeWordMaskLayer(_wordAttributed);
    [_glowGroup addSublayer:_glowGradient];
    _glowGroup.mask = _glowMask;
    Class caFilter = NSClassFromString(@"CAFilter");
    CAFilter *blur = [caFilter respondsToSelector:@selector(filterWithType:)] ? [caFilter filterWithType:@"gaussianBlur"] : nil;
    if (blur) {
        [blur setValue:@(kGlowRadius) forKey:@"inputRadius"];
        _glowBlurWrap = [CALayer layer];
        _glowBlurWrap.filters = @[blur];
        [_glowBlurWrap addSublayer:_glowGroup];
        [_wordHost.layer addSublayer:_glowBlurWrap];
    } else {
        [_wordHost.layer addSublayer:_glowGroup];
    }

    // Crisp filled 'Prism' lettering with flowing optical refraction + specular sweep inside the glyphs.
    _textGroup = [CALayer layer];
    _fillGradient = makePrismaticFlowLayer();
    _sheenGradient = [CAGradientLayer layer];
    _sheenGradient.startPoint = CGPointMake(0.0, 0.25);
    _sheenGradient.endPoint = CGPointMake(1.0, 0.75);
    _sheenGradient.colors = @[
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.78).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
    ];
    _sheenGradient.locations = @[@0.0, @0.38, @0.50, @0.62, @1.0];
    _textMask = makeWordMaskLayer(_wordAttributed);
    [_textGroup addSublayer:_fillGradient];
    [_textGroup addSublayer:_sheenGradient];
    _textGroup.mask = _textMask;
    [_wordHost.layer addSublayer:_textGroup];

    // Subtle version caption (no "Liquid Glass" text).
    _versionLabel = [UILabel new];
    _versionLabel.text = displayVersion();
    _versionLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    _versionLabel.textColor = [UIColor colorWithWhite:1 alpha:0.44];
    _versionLabel.textAlignment = NSTextAlignmentCenter;
    [_versionLabel sizeToFit];
    [self addSubview:_versionLabel];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(updateMotion) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(updateMotion) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(updateMotion) name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(updateMotion) name:SGPowerThrottleDidChangeNotification object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (CGSize)sizeThatFits:(CGSize)size {
    return CGSizeMake(size.width, kHeaderHeight);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGSize markSize = CGSizeMake(round(kMarkHeight * kMarkAspect), kMarkHeight);
    // Optical width accounts for the soft fading beam margins on the left & right of the borderless mark.
    CGFloat visualMarkW = round(markSize.width * 0.80);
    CGFloat lockupW = visualMarkW + kLockupGap + _wordSize.width;
    CGFloat startX = round((w - lockupW) / 2.0);
    CGFloat centerY = 40;

    CGRect markFrame = CGRectMake(startX - round(markSize.width * 0.10), round(centerY - markSize.height / 2.0) - 1,
                                  markSize.width, markSize.height);
    _prismSpectrumView.frame = markFrame;
    _prismBodyView.frame = markFrame;

    _wordHost.frame = CGRectMake(startX + visualMarkW + kLockupGap, round(centerY - _wordSize.height / 2.0),
                                 _wordSize.width, _wordSize.height);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGRect wordBounds = _wordHost.bounds;
    _glowBlurWrap.frame = wordBounds;
    _glowGroup.frame = wordBounds;
    _glowMask.frame = wordBounds;
    _textGroup.frame = wordBounds;
    _textMask.frame = wordBounds;

    // Double-wide seamless gradient layers so translating by -wordBounds.size.width loops seamlessly.
    CGRect flowFrame = CGRectMake(0, 0, wordBounds.size.width * 2.0, wordBounds.size.height);
    _glowGradient.frame = flowFrame;
    _fillGradient.frame = flowFrame;
    _sheenGradient.frame = CGRectMake(-wordBounds.size.width, 0, wordBounds.size.width * 1.4, wordBounds.size.height);
    [CATransaction commit];

    _versionLabel.center = CGPointMake(round(w / 2.0), CGRectGetMaxY(_wordHost.frame) + 14);

    if (fabs(_lastAnimatedWidth - wordBounds.size.width) > 0.5) {
        _lastAnimatedWidth = wordBounds.size.width;
        [self updateMotion];
    }
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updateMotion];
}

- (void)updateMotion {
    BOOL active = self.window != nil
        && !SGAppIsBackgrounded()
        && !UIAccessibilityIsReduceMotionEnabled()
        && !SGPowerIsThrottled()
        && _wordSize.width > 1;

    if (!active) {
        [_fillGradient removeAnimationForKey:@"prism.flow"];
        [_glowGradient removeAnimationForKey:@"prism.flow"];
        [_sheenGradient removeAnimationForKey:@"prism.sheen"];
        [_prismSpectrumView.layer removeAnimationForKey:@"prism.beam"];
        return;
    }

    // Continuous seamless prismatic color flow inside the letters + synchronized edge glow.
    if (![_fillGradient animationForKey:@"prism.flow"]) {
        CABasicAnimation *flow = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        flow.fromValue = @0;
        flow.toValue = @(-_wordSize.width);
        flow.duration = kFlowDuration;
        flow.repeatCount = HUGE_VALF;
        flow.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        flow.removedOnCompletion = NO;
        [_fillGradient addAnimation:flow forKey:@"prism.flow"];
        [_glowGradient addAnimation:flow forKey:@"prism.flow"];
    }

    // Sweeping specular glass sheen gliding diagonally across the letters.
    if (![_sheenGradient animationForKey:@"prism.sheen"]) {
        CABasicAnimation *sheen = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        sheen.fromValue = @0;
        sheen.toValue = @(_wordSize.width * 2.6);
        sheen.duration = kSheenDuration;
        sheen.repeatCount = HUGE_VALF;
        sheen.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        sheen.removedOnCompletion = NO;
        [_sheenGradient addAnimation:sheen forKey:@"prism.sheen"];
    }

    // Gentle living shimmer on the crystal prism's outgoing dispersion fan.
    if (![_prismSpectrumView.layer animationForKey:@"prism.beam"]) {
        CABasicAnimation *breath = [CABasicAnimation animationWithKeyPath:@"opacity"];
        breath.fromValue = @0.80;
        breath.toValue = @1.0;
        breath.duration = kBeamBreathDuration;
        breath.autoreverses = YES;
        breath.repeatCount = HUGE_VALF;
        breath.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        breath.removedOnCompletion = NO;
        [_prismSpectrumView.layer addAnimation:breath forKey:@"prism.beam"];
    }
}

@end

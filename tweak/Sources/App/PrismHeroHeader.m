#import <QuartzCore/QuartzCore.h>
#import "Core/SGCore.h"
#import "PrismHeroHeader.h"

@interface CAFilter : NSObject
+ (instancetype)filterWithType:(NSString *)type;
@end

static const CGFloat kHeaderHeight = 140;
static const CGFloat kMarkHeight = 70;
static const CGFloat kMarkAspect = 920.0 / 600.0;   // viewBox (60, 200, 920, 600)
static const CGFloat kWordFontSize = 52;
static const CGFloat kLockupGap = 6;
static const CGFloat kGlowRadius = 5.5;
static const float kGlowOpacity = 0.44f;
static const CFTimeInterval kFlowDuration = 7.2;
static const CFTimeInterval kSheenDuration = 4.8;
static const CFTimeInterval kFloatDuration = 3.2;
static const CFTimeInterval kTiltDuration = 4.6;
static const CFTimeInterval kBeamFlowDuration = 5.4;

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
                           @[rgb(0x7AF2FF, 0.98), rgb(0x28D4FF, 0.78), rgb(0x0EA5E9, 0.0)], locs, 3);
            fillLinearQuad(ctx, violet, CGPointMake(650, 526), CGPointMake(966, 594),
                           @[rgb(0xC8A0FF, 0.96), rgb(0x8B5CF6, 0.74), rgb(0x6D28D9, 0.0)], locs, 3);
            fillLinearQuad(ctx, amber, CGPointMake(676, 570), CGPointMake(966, 654),
                           @[rgb(0xFFD482, 0.96), rgb(0xFFA33E, 0.74), rgb(0xF97316, 0.0)], locs, 3);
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
                       @[rgb(0xFFFFFF, 0.0), rgb(0xEFF6FF, 0.65), rgb(0xFFFFFF, 0.98)], inLocs, 3);
        fillLinearQuad(ctx, beamCore, CGPointMake(88, 560), CGPointMake(334, 512),
                       @[rgb(0xFFFFFF, 0.0), rgb(0xFFFFFF, 0.92), rgb(0xFFFFFF, 1.0)], inLocs, 3);
        CGContextRestoreGState(ctx);

        // Frosted-white faceted glass prism body.
        const CGFloat baseLocs[3] = {0.0, 0.48, 1.0};
        fillLinearPath(ctx, prism, CGPointMake(280, 260), CGPointMake(720, 730),
                       @[rgb(0xFFFFFF, 0.48), rgb(0xE4EEFF, 0.24), rgb(0xFFFFFF, 0.36)], baseLocs, 3);

        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, prism);
        CGContextClip(ctx);

        const CGPoint internal[4] = {{307.4, 498.4}, {644.5, 459.8}, {719.4, 597.4}, {307.4, 527.4}};
        const CGFloat intLocs[3] = {0.0, 0.52, 1.0};
        fillLinearQuad(ctx, internal, CGPointMake(310, 512), CGPointMake(710, 535),
                       @[rgb(0xFFFFFF, 0.84), rgb(0xE4F2FF, 0.44), rgb(0xD6C4FF, 0.58)], intLocs, 3);

        CGMutablePathRef leftFacet = CGPathCreateMutable();
        CGPathMoveToPoint(leftFacet, NULL, 490.0, 186.0);
        CGPathAddLineToPoint(leftFacet, NULL, 490.0, 570.0);
        CGPathAddLineToPoint(leftFacet, NULL, 154.2, 774.0);
        CGPathCloseSubpath(leftFacet);
        fillLinearPath(ctx, leftFacet, CGPointMake(220, 240), CGPointMake(510, 670),
                       @[rgb(0xFFFFFF, 0.62), rgb(0xF0F6FF, 0.28), rgb(0xFFFFFF, 0.10)], baseLocs, 3);
        CGPathRelease(leftFacet);

        CGMutablePathRef rightFacet = CGPathCreateMutable();
        CGPathMoveToPoint(rightFacet, NULL, 490.0, 186.0);
        CGPathAddLineToPoint(rightFacet, NULL, 825.8, 774.0);
        CGPathAddLineToPoint(rightFacet, NULL, 490.0, 570.0);
        CGPathCloseSubpath(rightFacet);
        fillLinearPath(ctx, rightFacet, CGPointMake(520, 240), CGPointMake(760, 740),
                       @[rgb(0xC8DDFF, 0.18), rgb(0x7A96D0, 0.08), rgb(0xFFFFFF, 0.20)], baseLocs, 3);
        CGPathRelease(rightFacet);

        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetStrokeColorWithColor(ctx, rgb(0xFFFFFF, 0.40).CGColor);
        CGContextSetLineWidth(ctx, 4.0);
        CGContextMoveToPoint(ctx, 490.0, 224.0);
        CGContextAddLineToPoint(ctx, 490.0, 570.0);
        CGContextStrokePath(ctx);

        CGContextSetStrokeColorWithColor(ctx, rgb(0xFFFFFF, 0.22).CGColor);
        CGContextSetLineWidth(ctx, 3.0);
        CGContextMoveToPoint(ctx, 490.0, 570.0);
        CGContextAddLineToPoint(ctx, 196.0, 742.0);
        CGContextMoveToPoint(ctx, 490.0, 570.0);
        CGContextAddLineToPoint(ctx, 784.0, 742.0);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);

        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, prism);
        CGContextSetLineWidth(ctx, 14.0);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);
        CGContextSetStrokeColorWithColor(ctx, rgb(0xF2F7FF, 0.94).CGColor);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);

        CGPathRelease(prism);
    }];
}

// Strictly horizontal (y = 0.5 -> 0.5) 2x-repeating optical spectrum so translating by -W wraps
// with bit-identical pixels at every y coordinate — zero jump or snap even after watching for hours.
static CAGradientLayer *makeSeamlessHorizontalFlowLayer(void) {
    CAGradientLayer *g = [CAGradientLayer layer];
    g.startPoint = CGPointMake(0.0, 0.5);
    g.endPoint = CGPointMake(1.0, 0.5);
    g.colors = @[
        // Cycle 1: [0.000 .. 0.500]
        (id)rgb(0x6EEBFF, 1).CGColor,   // optical cyan
        (id)rgb(0xEFF8FF, 1).CGColor,   // crystal white core
        (id)rgb(0xC2A0FF, 1).CGColor,   // prism violet
        (id)rgb(0xFA94DA, 1).CGColor,   // refracted rose
        (id)rgb(0xFFD08C, 1).CGColor,   // warm amber
        (id)rgb(0xF2F8FF, 1).CGColor,   // crystal bridge
        // Cycle 2: [0.500 .. 1.000] — exact duplicate of Cycle 1
        (id)rgb(0x6EEBFF, 1).CGColor,
        (id)rgb(0xEFF8FF, 1).CGColor,
        (id)rgb(0xC2A0FF, 1).CGColor,
        (id)rgb(0xFA94DA, 1).CGColor,
        (id)rgb(0xFFD08C, 1).CGColor,
        (id)rgb(0xF2F8FF, 1).CGColor,
        (id)rgb(0x6EEBFF, 1).CGColor,
    ];
    g.locations = @[
        @0.000, @0.085, @0.185, @0.285, @0.385, @0.450,
        @0.500, @0.585, @0.685, @0.785, @0.885, @0.950,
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
    UIView *_prismContainer;
    UIImageView *_prismSpectrumView;
    CALayer *_beamShimmerGroup;
    CAGradientLayer *_beamShimmerGrad;
    CALayer *_beamMaskLayer;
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
    CGSize _markSize;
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
        NSKernAttributeName: @(-1.0),
    }];
    CGRect bounds = [_wordAttributed boundingRectWithSize:CGSizeMake(340, 120)
                                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                  context:nil];
    _wordSize = CGSizeMake(ceil(bounds.size.width) + 2, ceil(bounds.size.height) + 2);
    _markSize = CGSizeMake(round(kMarkHeight * kMarkAspect), kMarkHeight);

    // Floating, continuously moving borderless Prism icon container.
    _prismContainer = [[UIView alloc] initWithFrame:(CGRect){CGPointZero, _markSize}];
    _prismContainer.backgroundColor = UIColor.clearColor;
    _prismContainer.clipsToBounds = NO;
    [self addSubview:_prismContainer];

    UIImage *spectrumImg = renderBorderlessPrism(_markSize, YES);
    _prismSpectrumView = [[UIImageView alloc] initWithImage:spectrumImg];
    _prismSpectrumView.contentMode = UIViewContentModeScaleAspectFit;
    [_prismContainer addSubview:_prismSpectrumView];

    // Live seamless light stream gliding through the outgoing rainbow dispersion rays.
    _beamShimmerGroup = [CALayer layer];
    _beamShimmerGroup.opacity = 0.55f;
    _beamShimmerGrad = [CAGradientLayer layer];
    _beamShimmerGrad.startPoint = CGPointMake(0.0, 0.5);
    _beamShimmerGrad.endPoint = CGPointMake(1.0, 0.5);
    _beamShimmerGrad.colors = @[
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.85).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.85).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
    ];
    _beamShimmerGrad.locations = @[@0.00, @0.18, @0.36, @0.50, @0.68, @0.86];
    [_beamShimmerGroup addSublayer:_beamShimmerGrad];
    _beamMaskLayer = [CALayer layer];
    _beamMaskLayer.contents = (__bridge id)spectrumImg.CGImage;
    _beamMaskLayer.contentsGravity = kCAGravityResizeAspect;
    _beamMaskLayer.contentsScale = UIScreen.mainScreen.scale;
    _beamShimmerGroup.mask = _beamMaskLayer;
    [_prismContainer.layer addSublayer:_beamShimmerGroup];

    _prismBodyView = [[UIImageView alloc] initWithImage:renderBorderlessPrism(_markSize, NO)];
    _prismBodyView.contentMode = UIViewContentModeScaleAspectFit;
    [_prismContainer addSubview:_prismBodyView];

    _wordHost = [[UIView alloc] initWithFrame:CGRectMake(0, 0, _wordSize.width, _wordSize.height)];
    _wordHost.backgroundColor = UIColor.clearColor;
    _wordHost.clipsToBounds = NO;
    [self addSubview:_wordHost];

    // Tight letter-edge luminescence synchronized to the seamless flowing inside-letter spectrum.
    _glowGroup = [CALayer layer];
    _glowGroup.opacity = kGlowOpacity;
    _glowGradient = makeSeamlessHorizontalFlowLayer();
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

    // Crisp filled 'Prism' lettering with seamless continuous flow + smooth autoreversing glass sheen.
    _textGroup = [CALayer layer];
    _fillGradient = makeSeamlessHorizontalFlowLayer();
    _sheenGradient = [CAGradientLayer layer];
    _sheenGradient.startPoint = CGPointMake(0.0, 0.35);
    _sheenGradient.endPoint = CGPointMake(1.0, 0.65);
    _sheenGradient.colors = @[
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.62).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
        (id)rgb(0xFFFFFF, 0.0).CGColor,
    ];
    _sheenGradient.locations = @[@0.0, @0.38, @0.50, @0.62, @1.0];
    _textMask = makeWordMaskLayer(_wordAttributed);
    [_textGroup addSublayer:_fillGradient];
    [_textGroup addSublayer:_sheenGradient];
    _textGroup.mask = _textMask;
    [_wordHost.layer addSublayer:_textGroup];

    _versionLabel = [UILabel new];
    _versionLabel.text = displayVersion();
    _versionLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _versionLabel.textColor = [UIColor colorWithWhite:1 alpha:0.46];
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
    CGFloat visualMarkW = round(_markSize.width * 0.78);
    CGFloat lockupW = visualMarkW + kLockupGap + _wordSize.width;
    CGFloat startX = round((w - lockupW) / 2.0);
    CGFloat centerY = 54;

    CGRect markFrame = CGRectMake(startX - round(_markSize.width * 0.11), round(centerY - _markSize.height / 2.0) - 1,
                                  _markSize.width, _markSize.height);
    if (!CGRectEqualToRect(_prismContainer.frame, markFrame)) {
        _prismContainer.frame = markFrame;
        _prismSpectrumView.frame = _prismContainer.bounds;
        _prismBodyView.frame = _prismContainer.bounds;
    }

    CGRect wordFrame = CGRectMake(startX + visualMarkW + kLockupGap, round(centerY - _wordSize.height / 2.0),
                                  _wordSize.width, _wordSize.height);
    if (!CGRectEqualToRect(_wordHost.frame, wordFrame)) {
        _wordHost.frame = wordFrame;
    }

    CGRect wordBounds = _wordHost.bounds;
    if (fabs(_lastAnimatedWidth - wordBounds.size.width) > 0.5) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CGRect markBounds = _prismContainer.bounds;
        _beamShimmerGroup.frame = markBounds;
        _beamMaskLayer.frame = markBounds;
        _beamShimmerGrad.frame = CGRectMake(-markBounds.size.width, 0, markBounds.size.width * 2.0, markBounds.size.height);

        _glowBlurWrap.frame = wordBounds;
        _glowGroup.frame = wordBounds;
        _glowMask.frame = wordBounds;
        _textGroup.frame = wordBounds;
        _textMask.frame = wordBounds;

        CGRect flowFrame = CGRectMake(0, 0, wordBounds.size.width * 2.0, wordBounds.size.height);
        _glowGradient.frame = flowFrame;
        _fillGradient.frame = flowFrame;
        _sheenGradient.frame = CGRectMake(0, 0, wordBounds.size.width, wordBounds.size.height);
        [CATransaction commit];

        _lastAnimatedWidth = wordBounds.size.width;
        [self updateMotion];
    }

    _versionLabel.center = CGPointMake(round(w / 2.0), CGRectGetMaxY(_wordHost.frame) + 18);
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
        [_beamShimmerGrad removeAnimationForKey:@"prism.beamflow"];
        [_prismContainer.layer removeAnimationForKey:@"prism.float"];
        [_prismContainer.layer removeAnimationForKey:@"prism.tilt"];
        return;
    }

    // 1) Bit-identical seamless horizontal color flow inside 'Prism' + tight edge glow.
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

    // 2) Smooth autoreversing specular sheen gliding back & forth inside the letters (zero snap).
    if (![_sheenGradient animationForKey:@"prism.sheen"]) {
        CABasicAnimation *sheen = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        sheen.fromValue = @(-_wordSize.width * 0.45);
        sheen.toValue = @(_wordSize.width * 0.45);
        sheen.duration = kSheenDuration;
        sheen.autoreverses = YES;
        sheen.repeatCount = HUGE_VALF;
        sheen.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        sheen.removedOnCompletion = NO;
        [_sheenGradient addAnimation:sheen forKey:@"prism.sheen"];
    }

    // 3) Seamless light stream flowing outward through the crystal prism's rainbow dispersion rays.
    if (![_beamShimmerGrad animationForKey:@"prism.beamflow"]) {
        CABasicAnimation *bf = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        bf.fromValue = @0;
        bf.toValue = @(_markSize.width);
        bf.duration = kBeamFlowDuration;
        bf.repeatCount = HUGE_VALF;
        bf.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        bf.removedOnCompletion = NO;
        [_beamShimmerGrad addAnimation:bf forKey:@"prism.beamflow"];
    }

    // 4) Continuous gentle levitation & micro-tilt on the borderless crystal Prism mark itself.
    if (![_prismContainer.layer animationForKey:@"prism.float"]) {
        CABasicAnimation *lev = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
        lev.fromValue = @(-3.0);
        lev.toValue = @(3.0);
        lev.duration = kFloatDuration;
        lev.autoreverses = YES;
        lev.repeatCount = HUGE_VALF;
        lev.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        lev.removedOnCompletion = NO;
        [_prismContainer.layer addAnimation:lev forKey:@"prism.float"];
    }
    if (![_prismContainer.layer animationForKey:@"prism.tilt"]) {
        CABasicAnimation *tilt = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        tilt.fromValue = @(-0.028);
        tilt.toValue = @(0.028);
        tilt.duration = kTiltDuration;
        tilt.autoreverses = YES;
        tilt.repeatCount = HUGE_VALF;
        tilt.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        tilt.removedOnCompletion = NO;
        [_prismContainer.layer addAnimation:tilt forKey:@"prism.tilt"];
    }
}

@end

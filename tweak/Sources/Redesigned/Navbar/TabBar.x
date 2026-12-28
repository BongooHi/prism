// Tab bar: Spotify's own bar stays where it is but goes invisible, and a system UITabBar sits on top
// of it. On iOS 26+ with UIDesignRequiresCompatibility off, UIKit draws that bar as real Liquid Glass
// (selection bubble, lensing, light/dark adaptation) with no glass API of ours. Spotify's bar keeps
// its frame, so the page insets and the now playing bar stay where Spotify puts them; where the system
// bar is taller than Spotify's, Spotify is made to leave it the room (see "room for the glass bar").
//
// A tab picked on the system bar is passed on as a tap on the hidden Spotify item it mirrors, and the
// system bar's selection follows whichever Spotify label is painted white. Navbar.x composes the
// hidden row, so its order, hidden tabs and tabs of the mod's own carry over. Always on in the redesign.
//
// Tree (trees/home.txt): NavigationUI_TabBarImpl.TabBarView > TabBarCompactView > UIStackView of
//   ElementContentView<TabBarItemElement>, each with an SPTEncoreIconView and an SPTEncoreLabel.
#import "Core/SGCore.h"
#import "Navbar.h"
#import "Redesigned/Kit/SGRTokens.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Settings/SGPage.h"
#import "Shared/Haptics/Haptics.h"
#import "Headers/SPTEncoreIconView.h"
#import <objc/message.h>

static char kBarKey, kHostKey, kAppleTabKey;
static __weak UIView *sg_stockBar;
static CGFloat sg_room, sg_glassHeight;   // see "room for the glass bar"

@interface SGRSystemTabBar : UITabBar <UITabBarDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *stockBar;
@property (nonatomic, copy) NSArray<UIView *> *sources;
@property (nonatomic, weak) UILongPressGestureRecognizer *hold;
@property (nonatomic) BOOL holding;
@property (nonatomic, strong) UIViewPropertyAnimator *springAnimator;
- (void)animateSelectionSpring;
@end

@interface SGRAppleTabBar : UIView <UITabBarDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *stockBar;
@property (nonatomic) BOOL scrollCollapsed;
- (void)syncWithSources:(NSArray<UIView *> *)sources items:(NSArray<UITabBarItem *> *)items selectedIndex:(NSUInteger)selectedIndex;
- (void)setScrollCollapsed:(BOOL)collapsed animated:(BOOL)animated;
- (void)updateBottomBackdropForCollapsed:(BOOL)collapsed;
- (BOOL)isMorphAnimating;
- (CGRect)compactCenterSlot;
- (CGFloat)expandedHorizontalInset;
@end

static __weak SGRAppleTabBar *sg_liveAppleBar;

static void syncBar(UIView *stockBar);

#pragma mark - reading Spotify's items

// The items the bar shows, left to right as Navbar/Navbar.x placed them.
static NSArray<UIView *> *tabItems(UIView *tabBar) {
    NSMutableArray<UIView *> *items = [NSMutableArray array];
    for (UIView *item in SGRowIn(tabBar).arrangedSubviews) {
        if (!item.hidden && item.bounds.size.width >= 20) [items addObject:item];
    }
    return [items sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return [@(SGFrameIn(a, tabBar).origin.x) compare:@(SGFrameIn(b, tabBar).origin.x)];
    }];
}

// Navbar.x never reorders Spotify's row and appends the mod's own tabs after it, so Home stays first.
static BOOL isHome(UIView *item, UIView *tabBar) {
    return item && item == SGRowIn(tabBar).arrangedSubviews.firstObject;
}

static UILabel *labelIn(UIView *item) {
    __block UILabel *label = nil;
    SGForEachView(item, ^(UIView *v) {
        if (!label && [v isKindOfClass:UILabel.class] && ((UILabel *)v).text.length) label = (UILabel *)v;
    });
    return label;
}

static UIView *iconIn(UIView *item) {
    __block UIView *icon = nil;
    SGForEachView(item, ^(UIView *v) {
        if (icon || v.bounds.size.width < 2) return;
        if ([v isKindOfClass:UIImageView.class] || [NSStringFromClass(v.class) containsString:@"IconView"]) icon = v;
    });
    return icon;
}

// Spotify paints the selected tab's label white and the rest #B3B3B3.
static BOOL isActive(UIView *item) {
    UIColor *color = labelIn(item).textColor;
    CGFloat white = 0, alpha = 0, r, g, b;
    if (![color getWhite:&white alpha:&alpha] && [color getRed:&r green:&g blue:&b alpha:&alpha]) white = MIN(r, MIN(g, b));
    return white > 0.95;
}

static BOOL hasInk(UIImage *image) {
    CGImageRef cg = image.CGImage;
    size_t width = CGImageGetWidth(cg), height = CGImageGetHeight(cg);
    if (!width || !height) return NO;
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height];
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, width, height, 8, width, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), cg);
    CGContextRelease(context);
    const uint8_t *alpha = pixels.bytes;
    for (size_t i = 0; i < pixels.length; i++) if (alpha[i] > 16) return YES;
    return NO;
}

static UIImage *renderLayer(CALayer *layer, CGSize size) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [layer renderInContext:context.CGContext];
    }];
    return hasInk(image) ? [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] : nil;
}

// The SPTEncoreIcon an icon view was built with. Encore keeps it in a Swift ivar with no getter.
static id encoreIconOf(UIView *view) {
    Ivar ivar = class_getInstanceVariable(view.class, "icon");
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return type && type[0] == '@' ? object_getIvar(view, ivar) : nil;
}

// Encore draws a tab's icon from one SPTEncoreIcon in two states: isActive picks its filled variant.
// Both are drawn on an icon view of our own, off screen, so the images do not wait for Spotify's
// views to lay out and paint, and UITabBar swaps image and selectedImage itself.
static UIImage *glyphOf(UIView *item, BOOL active) {
    UIView *live = iconIn(item);
    if (!live) return nil;
    CGSize size = live.bounds.size;
    id icon = encoreIconOf(live);
    Class viewClass = NSClassFromString(@"SPTEncoreIconView");
    if (icon && viewClass) {
        static NSCache<NSString *, UIImage *> *cache;
        if (!cache) cache = [NSCache new];
        NSString *key = [NSString stringWithFormat:@"%@ %d %@", [icon respondsToSelector:@selector(name)] ? [icon name] : icon, active, NSStringFromCGSize(size)];
        UIImage *cached = [cache objectForKey:key];
        if (cached) return cached;
        SPTEncoreIconView *view = [[viewClass alloc] initWithIcon:icon];
        view.frame = (CGRect){CGPointZero, size};
        [view setForegroundColor:UIColor.whiteColor];
        if ([view respondsToSelector:@selector(setActiveForegroundColor:)]) [view setActiveForegroundColor:UIColor.whiteColor];
        if ([view respondsToSelector:@selector(setIsActive:)]) [view setIsActive:active];
        [view layoutIfNeeded];
        UIImage *image = renderLayer(view.layer, size);
        if (image) {
            [cache setObject:image forKey:key];
            return image;
        }
    }
    // Tabs of the mod's own draw a UIImageView, or an icon Encore would not draw off screen.
    return size.width >= 2 ? renderLayer(live.layer, size) : nil;
}

#pragma mark - passing a tap on

// NavigationUI_TabBarImpl's TabBarItemElementUI answers a tap recognizer (-handleTap), so the tap is
// replayed through the recognizer's own target-action pairs, the same call a real touch ends in.
static BOOL fireTapRecognizers(UIView *view) {
    Ivar targetsIvar = class_getInstanceVariable(UIGestureRecognizer.class, "_targets");
    if (!targetsIvar) return NO;
    BOOL fired = NO;
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        if (![recognizer isKindOfClass:UITapGestureRecognizer.class] || !recognizer.enabled) continue;
        for (id pair in object_getIvar(recognizer, targetsIvar)) {
            Ivar targetIvar = class_getInstanceVariable([pair class], "_target");
            Ivar actionIvar = class_getInstanceVariable([pair class], "_action");
            if (!targetIvar || !actionIvar) continue;
            id target = object_getIvar(pair, targetIvar);
            SEL action = *(SEL *)((char *)(__bridge void *)pair + ivar_getOffset(actionIvar));
            if (!target || !action || ![target respondsToSelector:action]) continue;
            SGLog(@"tab bar: tap -> %@ %@", NSStringFromClass([target class]), NSStringFromSelector(action));
            ((void (*)(id, SEL, id))objc_msgSend)(target, action, recognizer);
            fired = YES;
        }
    }
    return fired;
}

static void forwardTap(UIView *item) {
    __block BOOL sent = NO;
    SGForEachView(item, ^(UIView *v) {
        if (!sent) sent = fireTapRecognizers(v);
    });
    SGForEachView(item, ^(UIView *v) {
        if (sent || ![v isKindOfClass:UIControl.class]) return;
        SGLog(@"tab bar: tap -> control %@", NSStringFromClass(v.class));
        [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
        sent = YES;
    });
    if (!sent) {
        NSMutableString *out = [NSMutableString stringWithFormat:@"tab bar: nothing to tap in %@", NSStringFromClass(item.class)];
        SGForEachView(item, ^(UIView *v) {
            for (UIGestureRecognizer *r in v.gestureRecognizers) [out appendFormat:@"\n  %@ on %@", r, NSStringFromClass(v.class)];
        });
        SGLogLong(@"navbar", out);
    }
}

#pragma mark - the system bar

@implementation SGRSystemTabBar

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSUInteger index = [self.items indexOfObject:item];
    if (index == NSNotFound || index >= self.sources.count) return;
    SGPlayFeedback(SGFeedbackTab);
    [self animateSelectionSpring];
    // Home tapped while on Home pops Spotify's stack, which would take Mod Settings straight off it.
    if (!self.holding) forwardTap(self.sources[index]);
    // Spotify repaints its labels a moment later; a tap it did not take snaps the selection back.
    UIView *stockBar = self.stockBar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (stockBar) syncBar(stockBar);
    });
}

- (void)animateSelectionSpring {
    if (SGRReduceMotion() || SGPowerIsThrottled() || SGAppIsBackgrounded()) return;
    [self.springAnimator stopAnimation:YES];
    // Uniform micro-scale only so tab icons & text never squash or blur mid-spring.
    self.transform = CGAffineTransformMakeScale(0.985, 0.985);
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.72 initialVelocity:CGVectorMake(0, 0.6)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.38 timingParameters:timing];
    __weak typeof(self) weakSelf = self;
    [anim addAnimations:^{
        weakSelf.transform = CGAffineTransformIdentity;
    }];
    self.springAnimator = anim;
    [anim startAnimation];
}

// UIKit's item views are private, so the item under a touch is the one whose title label or glyph is
// nearest. With the labels hidden only the glyph is left; UIKit shows the item's own image instance.
- (UITabBarItem *)itemAt:(CGPoint)point {
    __block UITabBarItem *nearest = nil;
    __block CGFloat best = CGFLOAT_MAX;
    SGForEachView(self, ^(UIView *v) {
        BOOL label = [v isKindOfClass:UILabel.class], glyph = [v isKindOfClass:UIImageView.class];
        if ((!label && !glyph) || v.bounds.size.width < 1) return;
        CGFloat distance = fabs([v convertPoint:CGPointMake(CGRectGetMidX(v.bounds), 0) toView:self].x - point.x);
        if (distance >= best) return;
        for (UITabBarItem *item in self.items) {
            UIImage *image = glyph ? ((UIImageView *)v).image : nil;
            if (label ? ![((UILabel *)v).text isEqualToString:item.title] : !image || (image != item.image && image != item.selectedImage)) continue;
            best = distance;
            nearest = item;
            break;
        }
    });
    return nearest;
}

// UIView asks itself this for its own recognizers too, so only the hold is answered here.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    if (recognizer != self.hold) return [super gestureRecognizerShouldBegin:recognizer];
    NSUInteger index = [self.items indexOfObject:[self itemAt:[recognizer locationInView:self]]];
    return index < self.sources.count && isHome(self.sources[index], self.stockBar);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)held:(UILongPressGestureRecognizer *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) {
        self.holding = YES;
        SGPlayFeedback(SGFeedbackAdd);
        SGOpenModSettings(self);
    } else if (hold.state != UIGestureRecognizerStateChanged) {
        // The bar may still pick Home as the finger lifts, after this.
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            weakSelf.holding = NO;
        });
    }
}

@end

#pragma mark - Apple Music split Liquid Glass tab bar (real iOS 26 UITabBar + detached interactive glass circle)

static const CGFloat kAppleCompactMargin = 16.0;
static const CGFloat kAppleCompactH = 48.0;
static const CGFloat kAppleCompactGap = 10.0;
static const CGFloat kAppleFallbackMargin = 20.0;
static const CGFloat kAppleFallbackSide = 62.0;

static UIImage *fallbackSymbolForTab(NSString *title, NSUInteger index, BOOL active) {
    NSString *t = title.lowercaseString ?: @"";
    NSString *sym = active ? @"house.fill" : @"house";
    if ([t containsString:@"search"]) sym = @"magnifyingglass";
    else if ([t containsString:@"library"]) sym = active ? @"books.vertical.fill" : @"books.vertical";
    else if ([t containsString:@"home"]) sym = active ? @"house.fill" : @"house";
    else if (index == 1) sym = @"magnifyingglass";
    else if (index >= 2) sym = active ? @"books.vertical.fill" : @"books.vertical";
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
    return [[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static BOOL isCreateTab(UIView *source) {
    if (!source) return NO;
    __block BOOL found = [NSStringFromClass(source.class) containsString:@"CreateMenu"];
    if (!found) {
        SGForEachView(source, ^(UIView *v) {
            if (!found && [NSStringFromClass(v.class) containsString:@"CreateMenu"]) found = YES;
        });
    }
    if (found) return YES;
    NSString *t = labelIn(source).text.lowercaseString ?: @"";
    return [t isEqualToString:@"create"];
}

static BOOL isLibraryTab(UIView *source) {
    if (!source) return NO;
    NSString *t = labelIn(source).text.lowercaseString ?: @"";
    if ([t containsString:@"library"]) return YES;
    UIView *live = iconIn(source);
    id icon = live ? encoreIconOf(live) : nil;
    NSString *name = [icon respondsToSelector:@selector(name)] ? [[icon name] lowercaseString] : nil;
    return name.length && ([name containsString:@"collection"] || [name containsString:@"library"]);
}

static UIView *findPlatterIn(UIView *view) {
    if (!view) return nil;
    __block UIView *found = nil;
    SGForEachView(view, ^(UIView *v) {
        if (found || v.hidden || v.alpha < 0.01) return;
        if ([NSStringFromClass(v.class) hasSuffix:@"PlatterView"] && v.bounds.size.width >= 40.0 && v.bounds.size.height >= 40.0) {
            found = v;
        }
    });
    return found;
}

@interface SGRProgressiveBlurView : UIView
@end

@implementation SGRProgressiveBlurView
+ (Class)layerClass {
    Class cls = NSClassFromString(@"CABackdropLayer");
    return cls ?: CALayer.class;
}
@end

static void configureProgressiveBlurView(SGRProgressiveBlurView *blurView) {
    CALayer *layer = blurView.layer;
    layer.backgroundColor = UIColor.clearColor.CGColor;
    Class filterCls = NSClassFromString(@"CAFilter");
    Class backdropCls = NSClassFromString(@"CABackdropLayer");
    SEL filterSel = NSSelectorFromString(@"filterWithType:");
    if (backdropCls && [layer isKindOfClass:backdropCls] && [filterCls respondsToSelector:filterSel]) {
        id blur = ((id (*)(id, SEL, id))objc_msgSend)(filterCls, filterSel, @"gaussianBlur");
        if (blur) {
            [blur setValue:@20.0 forKey:@"inputRadius"];
            [blur setValue:@YES forKey:@"inputNormalizeEdges"];
            layer.filters = @[blur];
        }
        SEL scaleSel = NSSelectorFromString(@"setScale:");
        if ([layer respondsToSelector:scaleSel]) {
            ((void (*)(id, SEL, CGFloat))objc_msgSend)(layer, scaleSel, 0.25);
        }
    }
}

@implementation SGRAppleTabBar {
    // Clear, color-neutral progressive Gaussian blur beneath the floating Liquid Glass controls
    // (CABackdropLayer masked from 0% top to 100% bottom; zero milky white tint, zero black scrim).
    SGRProgressiveBlurView *_bottomBlur;
    CAGradientLayer *_bottomBlurMask;
    CGFloat _restingBackdropTop;

    // Real iOS 26 UITabBar for the left pill (Home + Search) — natively renders Apple's interactive
    // expanding chromatic-dispersion Liquid Glass refracting loupe on press-and-drag.
    UITabBar *_leftTabBar;
    UILongPressGestureRecognizer *_homeHold;

    // Detached right interactive Liquid Glass circle (Your Library) aligned to the live PlatterView.
    UIView *_rightCircle;
    UIVisualEffectView *_rightGlass;
    UIImageView *_rightIcon;

    // Scroll-collapse 48pt left interactive Liquid Glass circle (takes over from _leftTabBar on scroll).
    // Also hosts lightweight _morphActivePill + _morphExpandedIcons so the active-tab dark circle and
    // expanded tab glyphs appear from frame 0 of the expand/collapse morph with zero late pop-in.
    UIView *_compactLeftCircle;
    UIVisualEffectView *_compactLeftGlass;
    UIView *_morphActivePill;
    UIImageView *_compactLeftIcon;
    NSMutableArray<UIImageView *> *_morphExpandedIcons;
    NSMutableArray<NSNumber *> *_cachedExpandedSlotRatios;

    NSArray<UIView *> *_sources;
    NSArray<UITabBarItem *> *_sourceItems;
    NSMutableArray<NSNumber *> *_leftSourceIndices;
    NSUInteger _rightSourceIndex;
    NSUInteger _selectedSourceIndex;
    CGRect _cachedPlatterRect;
    UIViewPropertyAnimator *_morphAnim;
    BOOL _animTargetContracted;
    BOOL _inMorphAnim;
    BOOL _holdingHome;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.clipsToBounds = NO;
    _leftSourceIndices = [NSMutableArray array];
    _morphExpandedIcons = [NSMutableArray array];
    _cachedExpandedSlotRatios = [NSMutableArray array];
    _rightSourceIndex = NSNotFound;
    _selectedSourceIndex = 0;
    _cachedPlatterRect = CGRectNull;
    _restingBackdropTop = -36.0;

    CGFloat initW = MAX(320.0, frame.size.width);
    CGFloat initH = MAX(83.0, frame.size.height);
    CGRect initBackdropFrame = CGRectMake(0, -36.0, initW, initH + 36.0);

    // 1) Clear color-neutral progressive Gaussian blur beneath the bars (no milky tint, no black overlay).
    _bottomBlur = [[SGRProgressiveBlurView alloc] initWithFrame:initBackdropFrame];
    _bottomBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _bottomBlur.userInteractionEnabled = NO;
    _bottomBlur.layer.zPosition = -10;
    configureProgressiveBlurView(_bottomBlur);
    _bottomBlurMask = [CAGradientLayer layer];
    _bottomBlurMask.frame = _bottomBlur.bounds;
    _bottomBlurMask.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.18].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.58].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.90].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
    ];
    _bottomBlurMask.locations = @[@0.0, @0.25, @0.55, @0.80, @1.0];
    _bottomBlur.layer.mask = _bottomBlurMask;
    [self addSubview:_bottomBlur];

    // 2) Real Apple iOS 26 UITabBar for the left capsule (Home + Search, icon-only).
    _leftTabBar = [[UITabBar alloc] initWithFrame:CGRectMake(0, 0, 240.0, initH)];
    _leftTabBar.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _leftTabBar.delegate = self;
    _leftTabBar.tintColor = SGRAccent();
    _leftTabBar.unselectedItemTintColor = UIColor.whiteColor;
    _leftTabBar.clipsToBounds = NO;
    UITabBarAppearance *tabApp = [[UITabBarAppearance alloc] init];
    [tabApp configureWithTransparentBackground];
    tabApp.backgroundColor = UIColor.clearColor;
    tabApp.shadowColor = UIColor.clearColor;
    _leftTabBar.standardAppearance = tabApp;
    _leftTabBar.scrollEdgeAppearance = tabApp;
    _homeHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(homeHeld:)];
    _homeHold.minimumPressDuration = 0.85;
    _homeHold.allowableMovement = 8.0;
    _homeHold.delegate = self;
    [_leftTabBar addGestureRecognizer:_homeHold];
    [self addSubview:_leftTabBar];

    // 3) Compact left interactive native iOS 26 Liquid Glass circle (shown only when contracted;
    // kept hidden while expanded so two live UIGlassEffect views never stack or refract each other).
    CGRect initCompactBounds = CGRectMake(0, 0, kAppleCompactH, kAppleCompactH);
    _compactLeftCircle = [[UIView alloc] initWithFrame:initCompactBounds];
    _compactLeftCircle.clipsToBounds = NO;
    _compactLeftCircle.hidden = YES;
    _compactLeftCircle.alpha = 1.0;
    _compactLeftCircle.userInteractionEnabled = NO;
    [self addSubview:_compactLeftCircle];

    _compactLeftGlass = [[UIVisualEffectView alloc] initWithEffect:SGInteractiveGlassEffect()];
    _compactLeftGlass.frame = initCompactBounds;
    _compactLeftGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _compactLeftGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _compactLeftGlass.alpha = 1.0;
    _compactLeftGlass.contentView.clipsToBounds = YES;
    _compactLeftGlass.userInteractionEnabled = YES;
    SGShapeGlass(_compactLeftGlass, kAppleCompactH / 2.0, YES);
    [_compactLeftCircle addSubview:_compactLeftGlass];

    _morphActivePill = [UIView new];
    _morphActivePill.userInteractionEnabled = NO;
    _morphActivePill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    _morphActivePill.layer.cornerCurve = kCACornerCurveContinuous;
    _morphActivePill.alpha = 0.0;
    [_compactLeftGlass.contentView addSubview:_morphActivePill];

    _compactLeftIcon = [UIImageView new];
    _compactLeftIcon.contentMode = UIViewContentModeScaleAspectFit;
    _compactLeftIcon.userInteractionEnabled = NO;
    [_compactLeftGlass.contentView addSubview:_compactLeftIcon];

    UITapGestureRecognizer *compactLeftTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(compactLeftTapped)];
    compactLeftTap.cancelsTouchesInView = NO;
    compactLeftTap.delegate = self;
    [_compactLeftGlass addGestureRecognizer:compactLeftTap];

    // 4) Detached right interactive native iOS 26 Liquid Glass circle (Your Library).
    CGRect initRightBounds = CGRectMake(0, 0, kAppleFallbackSide, kAppleFallbackSide);
    _rightCircle = [[UIView alloc] initWithFrame:initRightBounds];
    _rightCircle.clipsToBounds = NO;
    [self addSubview:_rightCircle];

    _rightGlass = [[UIVisualEffectView alloc] initWithEffect:SGInteractiveGlassEffect()];
    _rightGlass.frame = initRightBounds;
    _rightGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _rightGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _rightGlass.alpha = 1.0;
    _rightGlass.contentView.clipsToBounds = YES;
    _rightGlass.userInteractionEnabled = YES;
    SGShapeGlass(_rightGlass, kAppleFallbackSide / 2.0, YES);
    [_rightCircle addSubview:_rightGlass];

    _rightIcon = [UIImageView new];
    _rightIcon.contentMode = UIViewContentModeScaleAspectFit;
    _rightIcon.userInteractionEnabled = NO;
    [_rightGlass.contentView addSubview:_rightIcon];

    UITapGestureRecognizer *rightTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(rightCircleTapped)];
    rightTap.cancelsTouchesInView = NO;
    [_rightGlass addGestureRecognizer:rightTap];

    return self;
}

- (CGRect)resolvedPlatterRect {
    if (!_scrollCollapsed) {
        UIView *platter = findPlatterIn(_leftTabBar);
        if (platter) {
            CGRect r = [self convertRect:platter.bounds fromView:platter];
            // Only cache resting platter geometry (not enlarged mid-loupe distortion frames).
            if (r.size.height >= 48.0 && r.size.height <= 68.0 && r.origin.x >= 8.0 && r.origin.x <= 34.0) {
                _cachedPlatterRect = r;
            }
        }
    }
    if (!CGRectIsNull(_cachedPlatterRect)) return _cachedPlatterRect;
    CGFloat safeBottom = self.superview ? self.superview.safeAreaInsets.bottom : self.safeAreaInsets.bottom;
    CGFloat y = MAX(0.0, round(self.bounds.size.height - safeBottom - kAppleFallbackSide - 2.0));
    CGFloat leftW = MAX(140.0, _leftTabBar.bounds.size.width - kAppleFallbackMargin * 2.0);
    return CGRectMake(kAppleFallbackMargin, y, leftW, kAppleFallbackSide);
}

- (CGFloat)expandedHorizontalInset {
    CGRect p = [self resolvedPlatterRect];
    return (p.origin.x >= 10.0 && p.origin.x <= 34.0) ? round(p.origin.x) : kAppleFallbackMargin;
}

- (CGFloat)compactY {
    CGRect p = [self resolvedPlatterRect];
    return round(p.origin.y + (p.size.height - kAppleCompactH) / 2.0);
}

- (CGRect)compactCenterSlot {
    CGFloat w = self.bounds.size.width;
    CGFloat leftEdge = kAppleCompactMargin + kAppleCompactH + kAppleCompactGap;
    CGFloat slotW = MAX(120.0, w - leftEdge * 2.0);
    return CGRectMake(leftEdge, [self compactY], slotW, kAppleCompactH);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (_scrollCollapsed) {
        BOOL inLeft = _compactLeftCircle.userInteractionEnabled && !_compactLeftCircle.hidden && CGRectContainsPoint(_compactLeftCircle.frame, point);
        BOOL inRight = _rightCircle.userInteractionEnabled && !_rightCircle.hidden && CGRectContainsPoint(_rightCircle.frame, point);
        if (!inLeft && !inRight) {
            return SGRNowPlayingBarHitTest(self, point, event);
        }
    }
    UIView *hit = [super hitTest:point withEvent:event];
    if (!hit || hit == self || hit == _bottomBlur) return nil;
    // Pass touches in the empty transparent area of _leftTabBar outside its glass platter through to the page.
    if (!_scrollCollapsed && hit == _leftTabBar) {
        CGRect platter = [self resolvedPlatterRect];
        if (!CGRectContainsPoint(CGRectInset(platter, -6.0, -6.0), point)) return nil;
    }
    return hit;
}

- (UIImage *)iconForSourceIndex:(NSUInteger)srcIdx active:(BOOL)active {
    if (srcIdx < _sourceItems.count) {
        UIImage *img = active ? (_sourceItems[srcIdx].selectedImage ?: _sourceItems[srcIdx].image) : _sourceItems[srcIdx].image;
        if (img) return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    NSString *title = srcIdx < _sources.count ? labelIn(_sources[srcIdx]).text : nil;
    return fallbackSymbolForTab(title, srcIdx, active);
}

- (void)syncWithSources:(NSArray<UIView *> *)sources items:(NSArray<UITabBarItem *> *)items selectedIndex:(NSUInteger)selectedIndex {
    _sources = [sources copy];
    _sourceItems = [items copy];
    _leftTabBar.tintColor = SGRAccent();

    // Exclude Create (+) in Apple Music style; place Your Library in the detached right circle,
    // and primary tabs (Home, Search) in the real iOS 26 UITabBar on the left.
    NSMutableArray<NSNumber *> *eligible = [NSMutableArray array];
    for (NSUInteger i = 0; i < sources.count; i++) {
        if (!isCreateTab(sources[i])) [eligible addObject:@(i)];
    }
    if (!eligible.count) {
        for (NSUInteger i = 0; i < sources.count; i++) [eligible addObject:@(i)];
    }

    NSUInteger rightIdx = NSNotFound;
    for (NSNumber *num in eligible) {
        NSUInteger idx = num.unsignedIntegerValue;
        if (isLibraryTab(sources[idx])) { rightIdx = idx; break; }
    }
    if (rightIdx == NSNotFound && eligible.count >= 2) {
        rightIdx = eligible.lastObject.unsignedIntegerValue;
    }

    NSMutableArray<NSNumber *> *newLeft = [NSMutableArray array];
    for (NSNumber *num in eligible) {
        if (num.unsignedIntegerValue != rightIdx) [newLeft addObject:num];
    }

    BOOL structureChanged = (rightIdx != _rightSourceIndex) || ![newLeft isEqualToArray:_leftSourceIndices] || _leftTabBar.items.count != newLeft.count;
    _rightSourceIndex = rightIdx;
    _leftSourceIndices = newLeft;

    if (structureChanged) {
        // Clear cached slot geometry whenever tabs change so Home/Search icons can never overlap.
        [_cachedExpandedSlotRatios removeAllObjects];
        _cachedPlatterRect = CGRectNull;
        NSMutableArray<UITabBarItem *> *leftItems = [NSMutableArray arrayWithCapacity:newLeft.count];
        for (NSNumber *num in newLeft) {
            NSUInteger srcIdx = num.unsignedIntegerValue;
            UIImage *img = [self iconForSourceIndex:srcIdx active:NO];
            UIImage *selImg = [self iconForSourceIndex:srcIdx active:YES];
            UITabBarItem *tabItem = [[UITabBarItem alloc] initWithTitle:nil image:img selectedImage:selImg];
            tabItem.tag = (NSInteger)srcIdx;
            [leftItems addObject:tabItem];
        }
        [_leftTabBar setItems:leftItems animated:NO];
    } else {
        // Update images in-place without calling setItems: so an active Liquid Glass drag-loupe is never interrupted.
        for (NSUInteger i = 0; i < _leftSourceIndices.count && i < _leftTabBar.items.count; i++) {
            NSUInteger srcIdx = _leftSourceIndices[i].unsignedIntegerValue;
            UITabBarItem *tabItem = _leftTabBar.items[i];
            UIImage *img = [self iconForSourceIndex:srcIdx active:NO];
            UIImage *selImg = [self iconForSourceIndex:srcIdx active:YES];
            if (img && tabItem.image != img) tabItem.image = img;
            if (selImg && tabItem.selectedImage != selImg) tabItem.selectedImage = selImg;
            if (tabItem.title != nil) tabItem.title = nil;
        }
    }

    if (selectedIndex != NSNotFound) _selectedSourceIndex = selectedIndex;

    if (_selectedSourceIndex == _rightSourceIndex) {
        if (_leftTabBar.selectedItem != nil) _leftTabBar.selectedItem = nil;
    } else {
        UITabBarItem *match = nil;
        for (NSUInteger i = 0; i < _leftSourceIndices.count && i < _leftTabBar.items.count; i++) {
            if (_leftSourceIndices[i].unsignedIntegerValue == _selectedSourceIndex) {
                match = _leftTabBar.items[i];
                break;
            }
        }
        if (match && _leftTabBar.selectedItem != match) _leftTabBar.selectedItem = match;
    }

    [self refreshCircleIcons];
    BOOL animating = _inMorphAnim || (_morphAnim && _morphAnim.state == UIViewAnimatingStateActive);
    if (!animating && (structureChanged || CGRectIsNull(_cachedPlatterRect))) {
        [self applyLayoutForCollapsed:_scrollCollapsed];
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strong = weakSelf;
            if (strong && !strong->_inMorphAnim && (!strong->_morphAnim || strong->_morphAnim.state != UIViewAnimatingStateActive)) {
                [strong applyLayoutForCollapsed:strong->_scrollCollapsed];
            }
        });
    }
}

- (void)refreshCircleIcons {
    UIColor *accent = SGRAccent();

    _rightCircle.hidden = (_rightSourceIndex == NSNotFound);
    if (_rightSourceIndex != NSNotFound) {
        BOOL rightActive = (_rightSourceIndex == _selectedSourceIndex);
        _rightIcon.image = [self iconForSourceIndex:_rightSourceIndex active:rightActive];
        _rightIcon.tintColor = rightActive ? accent : UIColor.whiteColor;
        _rightIcon.alpha = 1.0;
    }

    NSUInteger focalLeftSrc = _leftSourceIndices.count ? _leftSourceIndices[0].unsignedIntegerValue : 0;
    BOOL leftActive = NO;
    for (NSNumber *num in _leftSourceIndices) {
        if (num.unsignedIntegerValue == _selectedSourceIndex) {
            focalLeftSrc = _selectedSourceIndex;
            leftActive = YES;
            break;
        }
    }
    _compactLeftIcon.image = [self iconForSourceIndex:focalLeftSrc active:YES];
    _compactLeftIcon.tintColor = leftActive ? accent : UIColor.whiteColor;

    // Keep lightweight expanded morph icons in sync with _leftSourceIndices so expand/collapse
    // animates all glyphs concurrently inside the single persistent Liquid Glass capsule.
    NSUInteger leftCount = _leftSourceIndices.count;
    while (_morphExpandedIcons.count > leftCount) {
        UIImageView *extra = _morphExpandedIcons.lastObject;
        [extra removeFromSuperview];
        [_morphExpandedIcons removeLastObject];
    }
    while (_morphExpandedIcons.count < leftCount) {
        UIImageView *iv = [UIImageView new];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        [_compactLeftGlass.contentView addSubview:iv];
        [_morphExpandedIcons addObject:iv];
    }
    for (NSUInteger i = 0; i < leftCount; i++) {
        NSUInteger srcIdx = _leftSourceIndices[i].unsignedIntegerValue;
        BOOL isSel = (srcIdx == _selectedSourceIndex);
        UIImageView *iv = _morphExpandedIcons[i];
        iv.image = [self iconForSourceIndex:srcIdx active:isSel];
        iv.tintColor = isSel ? accent : UIColor.whiteColor;
    }
}

- (void)captureExpandedSlotRatios {
    if (_scrollCollapsed || _leftTabBar.hidden || _leftTabBar.alpha < 0.5 || !_leftSourceIndices.count) return;
    CGRect pill = [self expandedLeftPillRect];
    if (pill.size.width < 60.0) return;
    NSMutableArray<NSNumber *> *xs = [NSMutableArray array];
    SGForEachView(_leftTabBar, ^(UIView *v) {
        if (![v isKindOfClass:UIImageView.class] || v.hidden || v.alpha < 0.01) return;
        UIImage *img = ((UIImageView *)v).image;
        if (!img) return;
        BOOL matches = NO;
        for (UITabBarItem *it in self->_leftTabBar.items) {
            if (img == it.image || img == it.selectedImage) { matches = YES; break; }
        }
        if (!matches) return;
        CGFloat cx = [self convertPoint:CGPointMake(CGRectGetMidX(v.bounds), CGRectGetMidY(v.bounds)) fromView:v].x;
        CGFloat ratio = (cx - pill.origin.x) / pill.size.width;
        if (ratio > 0.05 && ratio < 0.95) [xs addObject:@(ratio)];
    });
    if (xs.count == _leftSourceIndices.count) {
        [xs sortUsingSelector:@selector(compare:)];
        _cachedExpandedSlotRatios = xs;
    }
}

#pragma mark - UITabBarDelegate & gestures

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    if (tabBar != _leftTabBar) return;
    NSUInteger srcIdx = (NSUInteger)item.tag;
    if (_holdingHome || srcIdx >= _sources.count) return;
    SGPlayFeedback(SGFeedbackTab);
    _selectedSourceIndex = srcIdx;
    [self refreshCircleIcons];
    forwardTap(_sources[srcIdx]);
    UIView *stockBar = self.stockBar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (stockBar) syncBar(stockBar);
    });
}

- (UITabBarItem *)leftItemAt:(CGPoint)point {
    __block UITabBarItem *nearest = nil;
    __block CGFloat best = CGFLOAT_MAX;
    SGForEachView(_leftTabBar, ^(UIView *v) {
        if (![v isKindOfClass:UIImageView.class] || v.bounds.size.width < 1) return;
        UIImage *image = ((UIImageView *)v).image;
        if (!image) return;
        CGFloat distance = fabs([v convertPoint:CGPointMake(CGRectGetMidX(v.bounds), 0) toView:_leftTabBar].x - point.x);
        if (distance >= best) return;
        for (UITabBarItem *item in _leftTabBar.items) {
            if (image != item.image && image != item.selectedImage) continue;
            best = distance;
            nearest = item;
            break;
        }
    });
    return nearest;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    if (recognizer != _homeHold) return YES;
    if (_scrollCollapsed) return NO;
    UITabBarItem *hit = [self leftItemAt:[recognizer locationInView:_leftTabBar]];
    if (!hit) return NO;
    NSUInteger srcIdx = (NSUInteger)hit.tag;
    return srcIdx < _sources.count && isHome(_sources[srcIdx], self.stockBar);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)homeHeld:(UILongPressGestureRecognizer *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) {
        _holdingHome = YES;
        SGPlayFeedback(SGFeedbackAdd);
        SGOpenModSettings(self);
    } else if (hold.state != UIGestureRecognizerStateChanged) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strong = weakSelf;
            if (strong) strong->_holdingHome = NO;
        });
    }
}

- (void)compactLeftTapped {
    SGPlayFeedback(SGFeedbackTab);
    [self setScrollCollapsed:NO animated:YES];
}

- (void)rightCircleTapped {
    if (_rightSourceIndex == NSNotFound || _rightSourceIndex >= _sources.count) return;
    SGPlayFeedback(SGFeedbackTab);
    _selectedSourceIndex = _rightSourceIndex;
    _leftTabBar.selectedItem = nil;
    [self refreshCircleIcons];
    forwardTap(_sources[_rightSourceIndex]);
    if (_scrollCollapsed) [self setScrollCollapsed:NO animated:YES];
    UIView *stockBar = self.stockBar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (stockBar) syncBar(stockBar);
    });
}

#pragma mark - Layout & scroll collapse

- (BOOL)isMorphAnimating {
    return _inMorphAnim || (_morphAnim && _morphAnim.state == UIViewAnimatingStateActive);
}

- (void)updateBottomBackdropForCollapsed:(BOOL)collapsed {
    CGRect b = self.bounds;
    if (b.size.width < 1 || b.size.height < 1) return;

    // Keep _bottomBlur at ONE constant resting height so its CABackdropLayer bounds and
    // _bottomBlurMask NEVER resize or flash mid-transition; collapse/expand glides via transform.
    static const CGFloat kMinBackdropH = 168.0;
    static const CGFloat kMiniFeatherTop = 52.0;

    CGFloat minTop = floor(b.size.height - kMinBackdropH);
    BOOL animating = [self isMorphAnimating];
    if (!animating) {
        CGRect miniRect = SGRNowPlayingCardFrameIn(self, NULL);
        BOOL hasMini = !CGRectIsNull(miniRect) && miniRect.size.height > 10.0;
        // Pre-reserve height for the stacked Mini Player (52pt + 6pt gap + 52pt feather above tab bar)
        // even before expand starts so frame 0 already has full glass blur behind the song title.
        CGFloat stackedMiniTop = hasMini ? floor(MIN(minTop, -58.0 - kMiniFeatherTop)) : minTop;
        if (!collapsed && hasMini && miniRect.origin.y < 0.0) {
            _restingBackdropTop = MIN(stackedMiniTop, floor(CGRectGetMinY(miniRect) - kMiniFeatherTop));
        } else if (!hasMini) {
            _restingBackdropTop = minTop;
        } else {
            _restingBackdropTop = MIN(_restingBackdropTop, stackedMiniTop);
        }

        CGFloat restTopY = MIN(minTop, _restingBackdropTop);
        CGFloat restH = MAX(1.0, b.size.height - restTopY);
        CGRect restBounds = CGRectMake(0, 0, b.size.width, restH);
        CGPoint restCenter = CGPointMake(b.size.width / 2.0, restTopY + restH / 2.0);
        if (!CGRectEqualToRect(_bottomBlur.bounds, restBounds)) _bottomBlur.bounds = restBounds;
        if (!CGPointEqualToPoint(_bottomBlur.center, restCenter)) _bottomBlur.center = restCenter;

        if (_bottomBlur.layer.mask != _bottomBlurMask) _bottomBlur.layer.mask = _bottomBlurMask;
        if (!CGRectEqualToRect(_bottomBlurMask.frame, restBounds)) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            _bottomBlurMask.frame = restBounds;
            [CATransaction commit];
        }
    }

    _bottomBlur.hidden = NO;
    _bottomBlur.alpha = 1.0;
    CGFloat restTopY = MIN(minTop, _restingBackdropTop);
    CGFloat collapsedTopY = floor(b.size.height - 132.0);
    CGFloat shiftY = MAX(0.0, collapsedTopY - restTopY);
    CGAffineTransform targetTx = collapsed ? CGAffineTransformMakeTranslation(0.0, shiftY) : CGAffineTransformIdentity;
    if (!CGAffineTransformEqualToTransform(_bottomBlur.transform, targetTx)) {
        _bottomBlur.transform = targetTx;
    }
}

static void restoreTabBarPlatterVisibility(UITabBar *tabBar) {
    SGForEachView(tabBar, ^(UIView *v) {
        if ([NSStringFromClass(v.class) hasSuffix:@"PlatterView"]) {
            if (v.hidden) v.hidden = NO;
            if (v.alpha < 1.0) v.alpha = 1.0;
        }
    });
}

- (CGRect)expandedLeftPillRect {
    CGRect platter = [self resolvedPlatterRect];
    CGFloat w = self.bounds.size.width;
    CGFloat expSide = platter.size.height;
    CGFloat expY = platter.origin.y;
    CGFloat expMargin = (platter.origin.x >= 10.0 && platter.origin.x <= 34.0) ? round(platter.origin.x) : kAppleFallbackMargin;
    CGFloat pillW = platter.size.width;
    if (pillW < 100.0 || pillW > w - 80.0) {
        NSUInteger leftCount = MAX((NSUInteger)1, _leftSourceIndices.count);
        CGFloat targetBarW = (leftCount <= 2)
            ? MIN(w - 96.0, MAX(224.0, round(w * 0.59)))
            : MIN(w - 92.0, leftCount * 82.0 + 72.0);
        pillW = MAX(140.0, targetBarW - expMargin * 2.0);
    }
    return CGRectMake(expMargin, expY, pillW, expSide);
}

- (void)applyGeometryForCollapsed:(BOOL)collapsed {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 120 || h < 40) return;

    [self updateBottomBackdropForCollapsed:collapsed];

    // 1) Left real iOS 26 UITabBar sized to match Apple Music's compact Home+Search capsule proportions.
    NSUInteger leftCount = MAX((NSUInteger)1, _leftSourceIndices.count);
    CGFloat targetBarW = (leftCount <= 2)
        ? MIN(w - 96.0, MAX(224.0, round(w * 0.59)))
        : MIN(w - 92.0, leftCount * 82.0 + 72.0);
    CGRect leftBarBounds = CGRectMake(0, 0, targetBarW, h);
    BOOL leftBoundsChanged = !CGRectEqualToRect(_leftTabBar.bounds, leftBarBounds);
    if (leftBoundsChanged) {
        _leftTabBar.bounds = leftBarBounds;
    }

    CGRect expandedPill = [self expandedLeftPillRect];
    CGFloat expSide = expandedPill.size.height;
    CGFloat expY = expandedPill.origin.y;
    CGFloat expMargin = expandedPill.origin.x;
    CGFloat cmpY = round(expY + (expSide - kAppleCompactH) / 2.0);

    CGPoint leftBarCenter = CGPointMake(targetBarW / 2.0, h / 2.0);
    if (!CGPointEqualToPoint(_leftTabBar.center, leftBarCenter)) {
        _leftTabBar.center = leftBarCenter;
    }

    BOOL animating = [self isMorphAnimating];
    if (!collapsed && !animating && leftBoundsChanged) {
        [_leftTabBar setNeedsLayout];
        [_leftTabBar layoutIfNeeded];
    }

    // 2) Single persistent morphing left Liquid Glass capsule (_compactLeftCircle / _compactLeftGlass).
    // Animates smoothly between expandedPill (~240x62) and compactFrame (48x48); _compactLeftGlass
    // resizes solely via autoresizingMask so UIGlassEffect + capsuleConfiguration never flicker or snap.
    if (!CGAffineTransformIsIdentity(_compactLeftCircle.transform)) _compactLeftCircle.transform = CGAffineTransformIdentity;
    CGRect leftTargetFrame = collapsed
        ? CGRectMake(kAppleCompactMargin, cmpY, kAppleCompactH, kAppleCompactH)
        : expandedPill;
    if (!CGRectEqualToRect(_compactLeftCircle.frame, leftTargetFrame)) {
        _compactLeftCircle.frame = leftTargetFrame;
    }

    // Synchronized active-tab highlight capsule + icon crossfade inside _compactLeftGlass.contentView:
    // Active-tab dark/translucent selection pill and expanded tab glyphs animate from frame 0 so the
    // expanded pill never flashes bare icons without the active highlight circle.
    CGPoint compactCenter = CGPointMake(kAppleCompactH / 2.0, kAppleCompactH / 2.0);
    CGFloat focalRatio = 0.25;
    BOOL hasActiveLeftTab = NO;
    if (_leftSourceIndices.count > 0) {
        NSUInteger focalSlot = 0;
        for (NSUInteger i = 0; i < _leftSourceIndices.count; i++) {
            if (_leftSourceIndices[i].unsignedIntegerValue == _selectedSourceIndex) {
                focalSlot = i;
                hasActiveLeftTab = YES;
                break;
            }
        }
        focalRatio = (focalSlot < _cachedExpandedSlotRatios.count)
            ? _cachedExpandedSlotRatios[focalSlot].doubleValue
            : (((CGFloat)focalSlot + 0.5) / (CGFloat)_leftSourceIndices.count);
    }

    NSUInteger activeSlotCount = MAX((NSUInteger)1, _leftSourceIndices.count);
    CGFloat pillH = MAX(40.0, expandedPill.size.height - 8.0);
    CGFloat pillW = MAX(pillH, MIN(98.0, round(expandedPill.size.width / (CGFloat)activeSlotCount) - 6.0));
    CGRect activePillBounds = collapsed
        ? CGRectMake(0, 0, kAppleCompactH - 8.0, kAppleCompactH - 8.0)
        : CGRectMake(0, 0, pillW, pillH);
    CGPoint activePillCenter = collapsed
        ? compactCenter
        : CGPointMake(round(expandedPill.size.width * focalRatio), expandedPill.size.height / 2.0);
    _morphActivePill.bounds = activePillBounds;
    _morphActivePill.center = activePillCenter;
    _morphActivePill.layer.cornerRadius = activePillBounds.size.height / 2.0;
    _morphActivePill.alpha = (collapsed || !hasActiveLeftTab) ? 0.0 : 1.0;

    // Constant 24x24 icon bounds across compact/expanded so glyphs never reshape or blur during morph.
    static const CGFloat kTabIconSide = 24.0;
    CGRect fixedIconBounds = CGRectMake(0, 0, kTabIconSide, kTabIconSide);
    if (!CGRectEqualToRect(_compactLeftIcon.bounds, fixedIconBounds)) _compactLeftIcon.bounds = fixedIconBounds;
    CGPoint leftIconCenter = collapsed
        ? compactCenter
        : CGPointMake(round(expandedPill.size.width * focalRatio), expandedPill.size.height / 2.0);
    if (!CGPointEqualToPoint(_compactLeftIcon.center, leftIconCenter)) _compactLeftIcon.center = leftIconCenter;
    _compactLeftIcon.alpha = collapsed ? 1.0 : 0.0;
    if (!CGAffineTransformIsIdentity(_compactLeftIcon.transform)) _compactLeftIcon.transform = CGAffineTransformIdentity;

    NSUInteger morphCount = _morphExpandedIcons.count;
    for (NSUInteger i = 0; i < morphCount; i++) {
        UIImageView *iv = _morphExpandedIcons[i];
        CGFloat ratio = (i < _cachedExpandedSlotRatios.count)
            ? _cachedExpandedSlotRatios[i].doubleValue
            : (((CGFloat)i + 0.5) / (CGFloat)MAX((NSUInteger)1, morphCount));
        if (!CGRectEqualToRect(iv.bounds, fixedIconBounds)) iv.bounds = fixedIconBounds;
        CGPoint ic = collapsed
            ? compactCenter
            : CGPointMake(round(expandedPill.size.width * ratio), expandedPill.size.height / 2.0);
        if (!CGPointEqualToPoint(iv.center, ic)) iv.center = ic;
        iv.alpha = collapsed ? 0.0 : 1.0;
        if (!CGAffineTransformIsIdentity(iv.transform)) iv.transform = CGAffineTransformIdentity;
    }

    // 3) Detached right interactive native iOS 26 Liquid Glass circle (Your Library).
    // _rightGlass resizes solely via autoresizingMask (zero conflicting manual frame writes mid-animation).
    CGFloat rightSide = collapsed ? kAppleCompactH : expSide;
    CGFloat rightMargin = collapsed ? kAppleCompactMargin : expMargin;
    CGFloat rightY = collapsed ? cmpY : expY;
    if (!CGAffineTransformIsIdentity(_rightCircle.transform)) _rightCircle.transform = CGAffineTransformIdentity;
    CGRect rightFrame = CGRectMake(w - rightMargin - rightSide, rightY, rightSide, rightSide);
    if (!CGRectEqualToRect(_rightCircle.frame, rightFrame)) _rightCircle.frame = rightFrame;
    if (!CGRectEqualToRect(_rightIcon.bounds, fixedIconBounds)) _rightIcon.bounds = fixedIconBounds;
    CGPoint iconCenter = CGPointMake(rightSide / 2.0, rightSide / 2.0);
    if (!CGPointEqualToPoint(_rightIcon.center, iconCenter)) _rightIcon.center = iconCenter;
    if (!CGAffineTransformIsIdentity(_rightIcon.transform)) _rightIcon.transform = CGAffineTransformIdentity;
}

- (void)applyRestingVisibilityForCollapsed:(BOOL)collapsed {
    if (collapsed) {
        _leftTabBar.hidden = YES;
        _leftTabBar.alpha = 0.0;
        _leftTabBar.userInteractionEnabled = NO;

        _compactLeftCircle.hidden = NO;
        _compactLeftCircle.alpha = 1.0;
        _compactLeftCircle.userInteractionEnabled = YES;
    } else {
        _compactLeftCircle.hidden = YES;
        _compactLeftCircle.alpha = 0.0;
        _compactLeftCircle.userInteractionEnabled = NO;

        BOOL wasHidden = _leftTabBar.hidden;
        _leftTabBar.hidden = NO;
        if (!CGAffineTransformIsIdentity(_leftTabBar.transform)) _leftTabBar.transform = CGAffineTransformIdentity;
        _leftTabBar.alpha = 1.0;
        _leftTabBar.userInteractionEnabled = YES;
        if (wasHidden) {
            [_leftTabBar setNeedsLayout];
            [_leftTabBar layoutIfNeeded];
        }
        restoreTabBarPlatterVisibility(_leftTabBar);
        [self captureExpandedSlotRatios];
    }
}

- (void)applyLayoutForCollapsed:(BOOL)collapsed {
    [self applyGeometryForCollapsed:collapsed];
    if (![self isMorphAnimating]) {
        [self applyRestingVisibilityForCollapsed:collapsed];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if ([self isMorphAnimating]) return;
    [self applyLayoutForCollapsed:_scrollCollapsed];
}

// Snappy native Apple Music spring (0.36s, damping 0.90), fully interruptible on scroll reversal,
// driving one persistent left Liquid Glass capsule (_compactLeftCircle) with synchronized icon
// crossfades inside its contentView so expanded icons glide into place during the morph (zero late
// pop, zero double-glass overlap, zero mask resizing, zero blur flicker).
- (void)setScrollCollapsed:(BOOL)collapsed animated:(BOOL)animated {
    if (!SGRUsesAppleMusicBars()) collapsed = NO;

    if (!animated || SGRReduceMotion() || SGPowerIsThrottled() || SGAppIsBackgrounded()) {
        if (_morphAnim) {
            [_morphAnim stopAnimation:YES];
            _morphAnim = nil;
        }
        _scrollCollapsed = collapsed;
        _animTargetContracted = collapsed;
        _inMorphAnim = NO;
        [self applyLayoutForCollapsed:collapsed];
        SGRNowPlayingBarFinishCoordinatedState(collapsed);
        return;
    }

    if (_morphAnim && _morphAnim.state == UIViewAnimatingStateActive) {
        if (_animTargetContracted == collapsed) return;
        _animTargetContracted = collapsed;
        _scrollCollapsed = collapsed;
        // _compactLeftCircle is already the sole animating left view in both directions — reverse
        // cleanly in-place with zero .hidden swaps or glass flashes.
        [_morphAnim pauseAnimation];
        _morphAnim.reversed = !_morphAnim.reversed;
        UISpringTimingParameters *revTiming = [[UISpringTimingParameters alloc] initWithDampingRatio:0.90 initialVelocity:CGVectorMake(0, 0)];
        [_morphAnim continueAnimationWithTimingParameters:revTiming durationFactor:0.80];
        return;
    }

    if (_scrollCollapsed == collapsed) return;
    if (!collapsed) [self refreshCircleIcons];
    else [self captureExpandedSlotRatios];

    BOOL fromCollapsed = _scrollCollapsed;
    _scrollCollapsed = collapsed;
    _animTargetContracted = collapsed;

    // Synchronously size _bottomBlur and lay out _compactLeftCircle / _morphActivePill BEFORE
    // marking _inMorphAnim = YES so frame 0 already matches settled glass blur & active-tab geometry.
    [UIView performWithoutAnimation:^{
        [self updateBottomBackdropForCollapsed:fromCollapsed];
        self->_inMorphAnim = YES;
        [self applyGeometryForCollapsed:fromCollapsed];
        self->_leftTabBar.hidden = YES;
        self->_leftTabBar.alpha = 0.0;
        self->_leftTabBar.userInteractionEnabled = NO;
        self->_compactLeftCircle.hidden = NO;
        self->_compactLeftCircle.alpha = 1.0;
        self->_compactLeftCircle.userInteractionEnabled = YES;
        [self->_compactLeftCircle layoutIfNeeded];
        [self->_compactLeftGlass layoutIfNeeded];
        [self layoutIfNeeded];
    }];

    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.90 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.36 timingParameters:timing];
    __weak typeof(self) weakSelf = self;
    [anim addAnimations:^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong) return;
        [strong applyGeometryForCollapsed:collapsed];
        SGRNowPlayingBarApplyCoordinatedState(collapsed);
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong->_morphAnim != anim) return;
        BOOL finalState = strong->_animTargetContracted;
        strong->_morphAnim = nil;
        strong->_inMorphAnim = NO;
        strong->_scrollCollapsed = finalState;
        [strong applyGeometryForCollapsed:finalState];
        [strong applyRestingVisibilityForCollapsed:finalState];
        SGRNowPlayingBarFinishCoordinatedState(finalState);
    }];
    _morphAnim = anim;
    [anim startAnimation];
}

@end

CGRect SGRTabBarCompactCenterSlotIn(UIView *targetView) {
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (!apple || !apple.window || !targetView || apple.bounds.size.width < 120) return CGRectNull;
    return [targetView convertRect:[apple compactCenterSlot] fromView:apple];
}

CGFloat SGRTabBarExpandedHorizontalInset(void) {
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (!apple || apple.bounds.size.width < 120) return kAppleFallbackMargin;
    return [apple expandedHorizontalInset];
}

void SGRRefreshTabBarBackdrop(void) {
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (!apple || apple.hidden || [apple isMorphAnimating]) return;
    [apple updateBottomBackdropForCollapsed:apple.scrollCollapsed];
    [apple setNeedsLayout];
}

// The system bar's own view in Spotify's bar. UIKit measures the system bar and lays it out by the safe
// area of the view it stands in, and the room made under Spotify's bar is not the phone's: on a phone
// with a home button it went under the platter as well, squeezing it to 49 pt. So this view hands the
// bar the safe area without the room.
@interface SGRTabBarHost : UIView
@end

@implementation SGRTabBarHost
- (UIEdgeInsets)safeAreaInsets {
    UIEdgeInsets insets = [super safeAreaInsets];
    insets.bottom = MAX(0, insets.bottom - sg_room);
    return insets;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (apple && !apple.hidden && apple.superview == self && apple.scrollCollapsed) {
        CGPoint p = [apple convertPoint:point fromView:self];
        return [apple hitTest:p withEvent:event];
    }
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

@interface SGRHomeHold : UILongPressGestureRecognizer
@end

@implementation SGRHomeHold
+ (void)held:(SGRHomeHold *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) {
        SGPlayFeedback(SGFeedbackAdd);
        SGOpenModSettings(hold.view);
    }
}
@end

// On Spotify's own bar a hold that begins fails the item's tap recognizer, so Home is not tapped too.
static void holdHome(UIView *stockBar) {
    UIView *home = SGRowIn(stockBar).arrangedSubviews.firstObject;
    if (!home) return;
    for (UIGestureRecognizer *recognizer in home.gestureRecognizers) {
        if ([recognizer isKindOfClass:SGRHomeHold.class]) return;
    }
    [home addGestureRecognizer:[[SGRHomeHold alloc] initWithTarget:SGRHomeHold.class action:@selector(held:)]];
}

static void logBarOnce(UITabBar *bar) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SGLogLong(@"navbar", [NSString stringWithFormat:@"system tab bar %@\n%@", NSStringFromCGRect(bar.superview.frame), [bar recursiveDescription]]);
        });
    });
}

#pragma mark - room for the glass bar

// UIKit's glass bar asks for 83 pt, the platter the top 62 of it, over no more safe area than a Face ID
// phone's 34 (simulator, iOS 26.5 and 27). Spotify's bar is its 49 pt row over the bottom safe area of
// TabBarContainerImpl's view: a guide from 49 pt above the safe area's bottom to the view's bottom sets
// its height (its viewDidLoad, 0x100840a2c), the now playing bar stands on that guide's top
// (MainUIContainer's chrome bottom anchor, 0x100ae0178), the bar slides away by the inset plus 49 when
// Spotify hides it (0x1037169a4) and the pages get 49 on top of the inset (0x10707bde4). A Face ID
// phone gives the view 34 and the two bars match. A phone with a home button gives it none, and so does
// Spotify's message bar (LimitedExperienceIndicatorBar: Offline, Private Session) coming in under the
// tab bar, which takes the home indicator's inset for itself: the glass bar stood 34 pt above
// Spotify's, over the now playing bar. So the view gets the rest of the glass bar's height as safe
// area, and Spotify lays its bar, the now playing bar, the pages and the hide out for the glass bar
// itself, and moves them all with the message bar.
static const CGFloat kStockRow = 49;

// UIKit asks for 62 + max(21, inset) on a phone with a home button, max(83, 49 + inset) on a Face ID
// phone, by the safe area of the view the bar stands in. SGRTabBarHost keeps the room out of that; if
// it ever reached the bar again, the bar would ask for more room every pass, so what it asks for with
// no room made is what is kept.
static CGFloat glassHeight(UITabBar *bar, UIView *stockBar) {
    if (sg_room < 0.5 || sg_glassHeight <= 0) sg_glassHeight = [bar sizeThatFits:CGSizeMake(stockBar.bounds.size.width, kStockRow)].height;
    return sg_glassHeight;
}

static UIViewController *containerOf(UIView *stockBar) {
    Class containerClass = NSClassFromString(@"_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl");
    for (UIResponder *r = stockBar.nextResponder; r; r = r.nextResponder) {
        if ([r isKindOfClass:containerClass]) return (UIViewController *)r;
    }
    return nil;
}

static void makeRoom(UIViewController *container) {
    UIView *stockBar = sg_stockBar;
    UITabBar *bar = stockBar ? objc_getAssociatedObject(stockBar, &kBarKey) : nil;
    if (!bar.window || !container.isViewLoaded || ![stockBar isDescendantOfView:container.view]) return;
    UIEdgeInsets extra = container.additionalSafeAreaInsets;
    CGFloat inset = container.view.safeAreaInsets.bottom - extra.bottom;
    CGFloat height = glassHeight(bar, stockBar);
    // Spotify's regular width bar is a fixed 76 pt that ignores the inset.
    BOOL compact = container.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassCompact;
    CGFloat room = compact ? MAX(0, ceil(height - kStockRow - inset)) : 0;
    if (fabs(extra.bottom - room) < 0.5) return;
    sg_room = extra.bottom = room;
    container.additionalSafeAreaInsets = extra;
    SGLog(@"tab bar: %.0f pt of room made under Spotify's bar for the glass bar's %.0f, over an inset of %.0f", room, height, inset);
}

static void syncBar(UIView *stockBar) {
    sg_stockBar = stockBar;

    SGRSystemTabBar *bar = objc_getAssociatedObject(stockBar, &kBarKey);
    if (!bar) {
        bar = [[SGRSystemTabBar alloc] initWithFrame:stockBar.bounds];
        // UIKit draws the glass in the appearance the bar inherits, and the bar is outside the navigation
        // stacks Spotify makes dark itself (-[SPNavigationController viewDidLoad] while +[SPTLiquidGlass
        // isEnabled]), so a phone in light mode had it light over Spotify's black. Spotify is dark whatever
        // the system is, and so is the bar.
        bar.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        bar.delegate = bar;
        bar.stockBar = stockBar;
        UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:bar action:@selector(held:)];
        hold.delegate = bar;
        [bar addGestureRecognizer:hold];
        bar.hold = hold;
        objc_setAssociatedObject(stockBar, &kBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SGRTabBarHost *host = [SGRTabBarHost new];
        [host addSubview:bar];
        objc_setAssociatedObject(stockBar, &kHostKey, host, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    bar.tintColor = SGRAccent();
    UIView *host = objc_getAssociatedObject(stockBar, &kHostKey);

    for (UIView *sub in stockBar.subviews) {
        if (sub == host) continue;
        sub.alpha = 0;
        sub.userInteractionEnabled = NO;
    }
    stockBar.superview.layer.backgroundColor = NULL;

    NSArray<UIView *> *sources = tabItems(stockBar);
    if (!sources.count) return;
    // An item with no title is drawn by UIKit as its glyph alone, centred, on a bar of the same height.
    BOOL hideLabels = SGHidden(SGRKeyNavbarHideLabels);

    if (![sources isEqualToArray:bar.sources]) {
        NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
        for (UIView *source in sources) [items addObject:[[UITabBarItem alloc] initWithTitle:hideLabels ? nil : labelIn(source).text image:nil tag:items.count]];
        bar.sources = sources;
        [bar setItems:items animated:NO];
        NSMutableString *out = [NSMutableString stringWithString:@"tab bar icons"];
        for (UIView *source in sources) {
            UIView *live = iconIn(source);
            id icon = live ? encoreIconOf(live) : nil;
            id variant = [icon respondsToSelector:NSSelectorFromString(@"active")] ? ((id (*)(id, SEL))objc_msgSend)(icon, NSSelectorFromString(@"active")) : nil;
            [out appendFormat:@"\n  %@: %@ icon %@ active-variant %@ live-isActive %d label-white %d", labelIn(source).text, NSStringFromClass(live.class),
                 [icon respondsToSelector:@selector(name)] ? [icon name] : icon, [variant respondsToSelector:@selector(name)] ? [variant name] : variant,
                 [live respondsToSelector:@selector(isActive)] ? [(SPTEncoreIconView *)live isActive] : -1, isActive(source)];
        }
        SGLogLong(@"navbar", out);
    }

    UITabBarItem *selected = nil;
    BOOL missing = NO;
    for (NSUInteger i = 0; i < sources.count; i++) {
        UITabBarItem *item = bar.items[i];
        if (!item.image) item.image = glyphOf(sources[i], NO);
        if (!item.selectedImage || item.selectedImage == item.image) item.selectedImage = glyphOf(sources[i], YES);
        missing |= !item.image || !item.selectedImage;
        NSString *title = hideLabels ? nil : labelIn(sources[i]).text;
        if (hideLabels ? item.title != nil : title.length && ![title isEqualToString:item.title]) item.title = title;
        if (!selected && isActive(sources[i])) selected = item;
    }
    NSUInteger selectedIdx = NSNotFound;
    if (selected) {
        selectedIdx = [bar.items indexOfObject:selected];
        if (bar.selectedItem != selected) bar.selectedItem = selected;
    }
    // An icon view Spotify has not built yet is looked for again shortly, not on the next touch.
    static NSUInteger retries;
    if (missing && retries++ < 40) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            syncBar(stockBar);
        });
    }

    CGRect bounds = stockBar.bounds;
    CGFloat width = bounds.size.width;
    CGFloat height = MAX(bounds.size.height, glassHeight(bar, stockBar));
    CGRect frame = CGRectMake(0, CGRectGetMaxY(bounds) - height, width, height);
    if (!CGRectEqualToRect(host.frame, frame)) host.frame = frame;
    if (!CGRectEqualToRect(bar.bounds, host.bounds)) bar.bounds = host.bounds;
    CGPoint barCenter = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds));
    if (!CGPointEqualToPoint(bar.center, barCenter)) bar.center = barCenter;

    BOOL appleStyle = SGRUsesAppleMusicBars();
    bar.hidden = appleStyle;
    bar.userInteractionEnabled = !appleStyle;

    SGRAppleTabBar *apple = objc_getAssociatedObject(stockBar, &kAppleTabKey);
    if (appleStyle) {
        if (!apple) {
            apple = [[SGRAppleTabBar alloc] initWithFrame:host.bounds];
            apple.stockBar = stockBar;
            objc_setAssociatedObject(stockBar, &kAppleTabKey, apple, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        apple.hidden = NO;
        apple.userInteractionEnabled = YES;
        if (apple.superview != host) [host addSubview:apple];
        if (!CGRectEqualToRect(apple.frame, host.bounds)) apple.frame = host.bounds;
        [apple syncWithSources:sources items:bar.items selectedIndex:selectedIdx];
        sg_liveAppleBar = apple;
    } else if (apple) {
        apple.hidden = YES;
        apple.userInteractionEnabled = NO;
    }

    if (host.superview != stockBar) [stockBar addSubview:host];
    else if (stockBar.subviews.lastObject != host) [stockBar bringSubviewToFront:host];
    logBarOnce(bar);
    makeRoom(containerOf(stockBar));
}

#pragma mark - hooks

static UIView *tabBarOf(UIView *item) {
    Class barClass = NSClassFromString(@"_TtC23NavigationUI_TabBarImpl10TabBarView");
    for (UIView *v = item.superview; v; v = v.superview) if ([v isKindOfClass:barClass]) return v;
    return nil;
}

static BOOL sg_inTabBarLayout;

%hook _TtC23NavigationUI_TabBarImpl10TabBarView
- (void)layoutSubviews {
    %orig;
    sg_inTabBarLayout = YES;
    SGRComposeTabBar((UIView *)self);
    for (UIView *sub in ((UIView *)self).subviews) {
        if (![sub isKindOfClass:SGRTabBarHost.class]) [sub layoutIfNeeded];
    }
    holdHome((UIView *)self);
    syncBar((UIView *)self);
    SGRLogTabBarRow((UIView *)self);
    sg_inTabBarLayout = NO;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (%orig) return YES;
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (SGRUsesAppleMusicBars() && apple && !apple.hidden && apple.scrollCollapsed && [apple isDescendantOfView:(UIView *)self]) {
        CGPoint p = [apple convertPoint:point fromView:(UIView *)self];
        if (SGRNowPlayingBarHitTest(apple, p, event) != nil) return YES;
    }
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = %orig;
    if (SGRUsesAppleMusicBars() && hit == (UIView *)self) return nil;
    return hit;
}
%end

// The bar's own pass runs before Spotify has filled the row; the items lay out as they arrive.
static void itemDidLayOut(UIView *item) {
    if (sg_inTabBarLayout) return;
    UIView *bar = tabBarOf(item);
    if (!bar) return;
    SGRComposeTabBar(bar);
    holdHome(bar);
    syncBar(bar);
    SGRLogTabBarRow(bar);
}

%hook _TtC23NavigationUI_TabBarImpl21TabBarItemElementView
- (void)layoutSubviews {
    %orig;
    itemDidLayOut((UIView *)self);
}
%end

%hook _TtC25CreateMenu_TabBarItemImpl24CreateMenuTabBarItemView
- (void)layoutSubviews {
    %orig;
    itemDidLayOut((UIView *)self);
}
%end

// A tab changed from elsewhere (a link, the side drawer) repaints the labels without a layout pass.
%hook _TtC23NavigationUI_TabBarImpl19TabBarContainerImpl
- (void)setSelectedViewController:(UIViewController *)controller {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *bar = sg_stockBar;
        if (bar) syncBar(bar);
    });
}
// The message bar coming or going changes the view's safe area before Spotify lays the bar out for it,
// so the room follows in that same pass, and inside the message bar's animation.
- (void)viewSafeAreaInsetsDidChange {
    %orig;
    makeRoom((UIViewController *)self);
}
%end

// Responsive iOS 26 minimize-on-scroll: always expands near top, ignores bottom rubber-band rebound
// and horizontal carousels, uses lowered drag thresholds (22pt down / 18pt up) plus fast-flick
// velocity checks (even during deceleration), and prevents jitter with a short 0.20s cooldown.
// Uses a reusable box object so 120Hz scrolling allocates zero NSNumber/associated objects per tick.
@interface SGRScrollAnchorBox : NSObject {
@public
    CGFloat y;
    BOOL valid;
}
@end
@implementation SGRScrollAnchorBox
@end

static char kLastOffsetKey;
static CFTimeInterval sg_lastTabBarFlipTime;
%hook UIScrollView
- (void)setContentOffset:(CGPoint)offset {
    %orig;
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (!apple || apple.hidden || !apple.window || !SGRUsesAppleMusicBars() || SGAppIsBackgrounded()) return;
    if (self.window != apple.window || self.hidden || self.alpha < 0.01) return;
    if (self.bounds.size.height < 420 || self.contentSize.height <= self.bounds.size.height + 160) return;

    // Ignore horizontal carousels embedded inside vertical feeds.
    if (self.contentSize.width > self.bounds.size.width + 20 && self.contentSize.height <= self.bounds.size.height + 20) return;

    CGFloat minY = -self.adjustedContentInset.top;
    // Fast exit for programmatic/non-interactive scroll updates (e.g. lyrics auto-scroll) above top zone.
    if (!self.isDragging && !self.isDecelerating && offset.y > minY + 24.0) return;

    CGPoint vel = (self.isDragging || self.isDecelerating) ? [self.panGestureRecognizer velocityInView:self] : CGPointZero;
    if (fabs(vel.x) > fabs(vel.y) + 10.0 && (self.isDragging || self.isDecelerating)) return;

    CGFloat maxY = MAX(minY, self.contentSize.height + self.adjustedContentInset.bottom - self.bounds.size.height);
    CFTimeInterval now = CACurrentMediaTime();

    SGRScrollAnchorBox *anchor = objc_getAssociatedObject(self, &kLastOffsetKey);
    if (!anchor) {
        anchor = [SGRScrollAnchorBox new];
        anchor->y = offset.y;
        anchor->valid = YES;
        objc_setAssociatedObject(self, &kLastOffsetKey, anchor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // Always expand at or near the top resting offset, and never contract on top rubber-band rebound.
    if (offset.y <= minY + 24.0) {
        anchor->y = offset.y;
        anchor->valid = YES;
        if (apple.scrollCollapsed) {
            sg_lastTabBarFlipTime = now;
            [apple setScrollCollapsed:NO animated:YES];
        }
        return;
    }

    // Ignore bottom-edge rubber-band rebound only.
    if (offset.y >= maxY - 12.0) return;

    if (!self.isDragging && !self.isDecelerating) {
        anchor->valid = NO;
        return;
    }

    if (!anchor->valid) {
        anchor->y = offset.y;
        anchor->valid = YES;
    }

    if ((now - sg_lastTabBarFlipTime) < 0.25) {
        anchor->y = offset.y;
        return;
    }

    CGFloat anchorY = anchor->y;
    CGFloat delta = offset.y - anchorY;
    // Fast-flick velocity check works right as dragging transitions into deceleration:
    // positive vel.y (swiping content down toward top) expands; negative vel.y contracts.
    if (!apple.scrollCollapsed && (vel.y < -350.0 || delta >= 22.0)) {
        sg_lastTabBarFlipTime = now;
        anchor->y = offset.y;
        [apple setScrollCollapsed:YES animated:YES];
    } else if (apple.scrollCollapsed && (vel.y > 350.0 || delta <= -18.0)) {
        sg_lastTabBarFlipTime = now;
        anchor->y = offset.y;
        [apple setScrollCollapsed:NO animated:YES];
    } else if ((apple.scrollCollapsed && offset.y > anchorY) || (!apple.scrollCollapsed && offset.y < anchorY)) {
        // Advance anchor while moving further in the current state's direction so reversal measures cleanly.
        anchor->y = offset.y;
    }
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[
        @"_TtC23NavigationUI_TabBarImpl10TabBarView",
        @"_TtC23NavigationUI_TabBarImpl21TabBarItemElementView",
        @"_TtC25CreateMenu_TabBarItemImpl24CreateMenuTabBarItemView",
        @"_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl",
    ]);
}

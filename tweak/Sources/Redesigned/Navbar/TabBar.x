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

@interface SGRAppleTabBar : UIView
@property (nonatomic, weak) UIView *stockBar;
@property (nonatomic) BOOL scrollCollapsed;
- (void)syncWithSources:(NSArray<UIView *> *)sources items:(NSArray<UITabBarItem *> *)items selectedIndex:(NSUInteger)selectedIndex;
- (void)setScrollCollapsed:(BOOL)collapsed animated:(BOOL)animated;
- (CGRect)compactCenterSlot;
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
    self.transform = CGAffineTransformMakeScale(0.975, 0.96);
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

#pragma mark - Apple Music split Liquid Glass tab bar (expanded pill + right circle <-> 46pt morph)

static const CGFloat kAppleMargin = 16.0;
static const CGFloat kAppleExpandedH = 54.0;
static const CGFloat kAppleCompactH = 46.0;
static const CGFloat kAppleCompactGap = 10.0;

static UIImage *fallbackSymbolForTab(NSString *title, NSUInteger index, BOOL active) {
    NSString *t = title.lowercaseString ?: @"";
    NSString *sym = active ? @"house.fill" : @"house";
    if ([t containsString:@"search"]) sym = @"magnifyingglass";
    else if ([t containsString:@"library"]) sym = active ? @"books.vertical.fill" : @"books.vertical";
    else if ([t containsString:@"create"]) sym = @"plus";
    else if ([t containsString:@"home"]) sym = active ? @"house.fill" : @"house";
    else if (index == 1) sym = @"magnifyingglass";
    else if (index == 2) sym = active ? @"books.vertical.fill" : @"books.vertical";
    else if (index >= 3) sym = @"plus";
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightSemibold];
    return [UIImage systemImageNamed:sym withConfiguration:cfg];
}

static UIVisualEffect *fullFillGlassEffect(void) {
    UIVisualEffect *effect = SGGlassEffect();
    if ([effect respondsToSelector:@selector(setTintColor:)]) {
        [(id)effect setTintColor:[UIColor colorWithWhite:0.15 alpha:0.42]];
    }
    return effect;
}

static UIView *makeGlassInnerFill(CAGradientLayer **outSheen) {
    UIView *fill = [UIView new];
    fill.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.52];
    fill.layer.cornerCurve = kCACornerCurveContinuous;
    fill.clipsToBounds = YES;
    fill.userInteractionEnabled = NO;
    CAGradientLayer *sheen = [CAGradientLayer layer];
    sheen.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.02].CGColor,
        (id)[UIColor colorWithWhite:0.0 alpha:0.06].CGColor,
    ];
    sheen.locations = @[@0.0, @0.45, @1.0];
    [fill.layer addSublayer:sheen];
    if (outSheen) *outSheen = sheen;
    return fill;
}

static UIColor *brightActiveTabColor(void) {
    UIColor *accent = SGRAccent();
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([accent getHue:&h saturation:&s brightness:&b alpha:&a]) {
        return [UIColor colorWithHue:h saturation:s brightness:MAX(0.95, b) alpha:1.0];
    }
    return UIColor.whiteColor;
}

static UIVisualEffectView *makeBackdropBlur(void) {
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    blur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    blur.layer.cornerCurve = kCACornerCurveContinuous;
    blur.clipsToBounds = YES;
    blur.userInteractionEnabled = NO;
    return blur;
}

@implementation SGRAppleTabBar {
    UIView *_leftPill;
    UIVisualEffectView *_leftBlur;
    UIVisualEffectView *_leftGlass;
    UIView *_leftFill;
    CAGradientLayer *_leftSheen;
    UIView *_leftLens;
    NSMutableArray<UIControl *> *_leftSlots;
    NSMutableArray<UIImageView *> *_leftIcons;

    UIControl *_rightCircle;
    UIVisualEffectView *_rightBlur;
    UIVisualEffectView *_rightGlass;
    UIView *_rightFill;
    CAGradientLayer *_rightSheen;
    UIView *_rightLens;
    UIImageView *_rightIcon;

    NSArray<UIView *> *_sources;
    NSArray<UITabBarItem *> *_items;
    NSMutableArray<NSNumber *> *_leftSourceIndices;
    NSUInteger _rightSourceIndex;
    NSUInteger _selectedSourceIndex;
    UIViewPropertyAnimator *_morphAnim;
    UIViewPropertyAnimator *_lensAnim;
    BOOL _holdingHome;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.clipsToBounds = NO;
    _leftSlots = [NSMutableArray array];
    _leftIcons = [NSMutableArray array];
    _leftSourceIndices = [NSMutableArray array];
    _rightSourceIndex = NSNotFound;
    _selectedSourceIndex = 0;

    // Left Liquid Glass pill: full-bounds SystemChromeMaterialDark blur at index 0 for genuine frosted blur
    // across 100% of the pill interior, topped by iOS 26 Liquid Glass rim + lens strictly below tab icons.
    _leftPill = [UIView new];
    _leftPill.clipsToBounds = NO;
    [self addSubview:_leftPill];

    _leftBlur = makeBackdropBlur();
    [_leftPill insertSubview:_leftBlur atIndex:0];

    _leftGlass = [[UIVisualEffectView alloc] initWithEffect:fullFillGlassEffect()];
    _leftGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    SGShapeGlass(_leftGlass, kAppleExpandedH / 2.0, YES);
    [_leftPill addSubview:_leftGlass];

    CAGradientLayer *ls = nil;
    _leftFill = makeGlassInnerFill(&ls);
    _leftFill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.24];
    _leftFill.layer.zPosition = 0;
    _leftSheen = ls;
    [_leftGlass.contentView addSubview:_leftFill];

    _leftLens = [UIView new];
    _leftLens.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    _leftLens.layer.cornerCurve = kCACornerCurveContinuous;
    _leftLens.layer.zPosition = 1;
    _leftLens.userInteractionEnabled = NO;
    [_leftGlass.contentView addSubview:_leftLens];

    // Right detached Liquid Glass circle (Library / trailing tab) with matching full-bounds blur.
    _rightCircle = [UIControl new];
    _rightCircle.clipsToBounds = NO;
    [_rightCircle addTarget:self action:@selector(rightCircleTapped) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_rightCircle];

    _rightBlur = makeBackdropBlur();
    [_rightCircle insertSubview:_rightBlur atIndex:0];

    _rightGlass = [[UIVisualEffectView alloc] initWithEffect:fullFillGlassEffect()];
    _rightGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _rightGlass.userInteractionEnabled = NO;
    SGShapeGlass(_rightGlass, kAppleExpandedH / 2.0, YES);
    [_rightCircle addSubview:_rightGlass];

    CAGradientLayer *rs = nil;
    _rightFill = makeGlassInnerFill(&rs);
    _rightFill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.24];
    _rightFill.layer.zPosition = 0;
    _rightSheen = rs;
    [_rightGlass.contentView addSubview:_rightFill];

    _rightLens = [UIView new];
    _rightLens.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    _rightLens.layer.zPosition = 1;
    _rightLens.userInteractionEnabled = NO;
    [_rightGlass.contentView addSubview:_rightLens];

    _rightIcon = [UIImageView new];
    _rightIcon.contentMode = UIViewContentModeScaleAspectFit;
    _rightIcon.layer.zPosition = 2;
    _rightIcon.userInteractionEnabled = NO;
    [_rightGlass.contentView addSubview:_rightIcon];

    return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

- (CGFloat)expandedY {
    CGFloat safeBottom = self.superview ? self.superview.safeAreaInsets.bottom : self.safeAreaInsets.bottom;
    return MAX(4.0, round(self.bounds.size.height - safeBottom - kAppleExpandedH - 2.0));
}

- (CGFloat)compactY {
    return round([self expandedY] + (kAppleExpandedH - kAppleCompactH) / 2.0);
}

- (CGRect)compactCenterSlot {
    CGFloat w = self.bounds.size.width;
    CGFloat leftEdge = kAppleMargin + kAppleCompactH + kAppleCompactGap;
    CGFloat slotW = MAX(120.0, w - leftEdge * 2.0);
    return CGRectMake(leftEdge, [self compactY], slotW, kAppleCompactH);
}

- (UIImage *)iconForSourceIndex:(NSUInteger)srcIdx active:(BOOL)active {
    if (srcIdx < _items.count) {
        UIImage *img = active ? (_items[srcIdx].selectedImage ?: _items[srcIdx].image) : _items[srcIdx].image;
        if (img) return img;
    }
    NSString *title = srcIdx < _sources.count ? labelIn(_sources[srcIdx]).text : nil;
    return fallbackSymbolForTab(title, srcIdx, active);
}

- (void)rebuildLeftSlots {
    for (UIControl *slot in _leftSlots) [slot removeFromSuperview];
    [_leftSlots removeAllObjects];
    [_leftIcons removeAllObjects];

    for (NSUInteger i = 0; i < _leftSourceIndices.count; i++) {
        NSUInteger srcIdx = _leftSourceIndices[i].unsignedIntegerValue;
        UIControl *slot = [UIControl new];
        slot.tag = (NSInteger)srcIdx;
        slot.layer.zPosition = 2;
        [slot addTarget:self action:@selector(leftSlotTapped:) forControlEvents:UIControlEventTouchUpInside];
        if (srcIdx < _sources.count && isHome(_sources[srcIdx], self.stockBar)) {
            UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(homeHeld:)];
            [slot addGestureRecognizer:hold];
        }
        UIImageView *iv = [UIImageView new];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        [slot addSubview:iv];
        [_leftGlass.contentView addSubview:slot];
        [_leftSlots addObject:slot];
        [_leftIcons addObject:iv];
    }
}

- (void)syncWithSources:(NSArray<UIView *> *)sources items:(NSArray<UITabBarItem *> *)items selectedIndex:(NSUInteger)selectedIndex {
    _sources = [sources copy];
    _items = [items copy];

    // Partition tabs to match Apple Music iOS 26: Library goes in the detached right Liquid Glass circle,
    // and primary tabs (Home, Search, ...) sit cleanly inside the left Liquid Glass pill.
    NSUInteger rightIdx = NSNotFound;
    for (NSUInteger i = 0; i < sources.count; i++) {
        NSString *t = labelIn(sources[i]).text.lowercaseString ?: @"";
        if ([t containsString:@"library"]) { rightIdx = i; break; }
    }
    if (rightIdx == NSNotFound && sources.count >= 2) rightIdx = sources.count - 1;

    NSMutableArray<NSNumber *> *newLeft = [NSMutableArray array];
    for (NSUInteger i = 0; i < sources.count; i++) {
        if (i != rightIdx) [newLeft addObject:@(i)];
    }

    BOOL structureChanged = (rightIdx != _rightSourceIndex) || ![newLeft isEqualToArray:_leftSourceIndices] || _leftSlots.count != newLeft.count;
    _rightSourceIndex = rightIdx;
    _leftSourceIndices = newLeft;
    if (structureChanged) [self rebuildLeftSlots];

    BOOL selectionChanged = (selectedIndex != NSNotFound && selectedIndex != _selectedSourceIndex);
    if (selectedIndex != NSNotFound) _selectedSourceIndex = selectedIndex;

    [self refreshIconsAndTint];
    if (structureChanged) {
        [self applyLayoutForCollapsed:_scrollCollapsed];
    } else if (selectionChanged && !_scrollCollapsed && !_morphAnim) {
        [self animateSelectionLens];
    }
}

- (void)refreshIconsAndTint {
    UIColor *activeColor = brightActiveTabColor();
    UIColor *inactiveColor = [UIColor colorWithWhite:1.0 alpha:0.74];

    for (NSUInteger i = 0; i < _leftSourceIndices.count && i < _leftIcons.count; i++) {
        NSUInteger srcIdx = _leftSourceIndices[i].unsignedIntegerValue;
        BOOL active = (srcIdx == _selectedSourceIndex);
        UIImageView *iv = _leftIcons[i];
        UIImage *img = [self iconForSourceIndex:srcIdx active:active];
        iv.image = [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        iv.tintColor = active ? activeColor : inactiveColor;
        iv.alpha = 1.0;
    }

    _rightCircle.hidden = (_rightSourceIndex == NSNotFound);
    if (_rightSourceIndex != NSNotFound) {
        BOOL rightActive = (_rightSourceIndex == _selectedSourceIndex);
        UIImage *img = [self iconForSourceIndex:_rightSourceIndex active:rightActive];
        _rightIcon.image = [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        _rightIcon.tintColor = rightActive ? activeColor : inactiveColor;
        _rightIcon.alpha = 1.0;
    }
}

- (void)homeHeld:(UILongPressGestureRecognizer *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) {
        _holdingHome = YES;
        SGOpenModSettings(self);
    } else if (hold.state != UIGestureRecognizerStateChanged) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strong = weakSelf;
            if (strong) strong->_holdingHome = NO;
        });
    }
}

- (void)leftSlotTapped:(UIControl *)sender {
    if (_scrollCollapsed) {
        [self setScrollCollapsed:NO animated:YES];
        return;
    }
    NSUInteger srcIdx = (NSUInteger)sender.tag;
    if (_holdingHome || srcIdx >= _sources.count) return;
    _selectedSourceIndex = srcIdx;
    [self refreshIconsAndTint];
    [self animateSelectionLens];
    forwardTap(_sources[srcIdx]);
    UIView *stockBar = self.stockBar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (stockBar) syncBar(stockBar);
    });
}

- (void)rightCircleTapped {
    if (_rightSourceIndex == NSNotFound || _rightSourceIndex >= _sources.count) return;
    _selectedSourceIndex = _rightSourceIndex;
    [self refreshIconsAndTint];
    forwardTap(_sources[_rightSourceIndex]);
    if (_scrollCollapsed) {
        [self setScrollCollapsed:NO animated:YES];
    } else {
        [self animateSelectionLens];
    }
    UIView *stockBar = self.stockBar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (stockBar) syncBar(stockBar);
    });
}

- (void)animateSelectionLens {
    if (SGRReduceMotion() || SGPowerIsThrottled() || SGAppIsBackgrounded()) {
        [self applyLayoutForCollapsed:_scrollCollapsed];
        return;
    }
    [_lensAnim stopAnimation:YES];
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.78 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.36 timingParameters:timing];
    __weak typeof(self) weakSelf = self;
    [anim addAnimations:^{
        [weakSelf applyLayoutForCollapsed:weakSelf.scrollCollapsed];
    }];
    _lensAnim = anim;
    [anim startAnimation];
}

- (void)applyLayoutForCollapsed:(BOOL)collapsed {
    CGFloat w = self.bounds.size.width;
    if (w < 120) return;

    CGFloat expY = [self expandedY];
    CGFloat cmpY = [self compactY];
    NSUInteger leftCount = MAX((NSUInteger)1, _leftSourceIndices.count);
    CGFloat slotW = (leftCount <= 2) ? 74.0 : 66.0;
    CGFloat maxLeftW = MAX(kAppleCompactH, w - kAppleMargin * 2.0 - kAppleExpandedH - 18.0);
    CGFloat expLeftW = MIN(maxLeftW, leftCount * slotW + 14.0);
    CGFloat actualSlotW = (expLeftW - 14.0) / (CGFloat)leftCount;

    // 1) Left pill <-> sleek 46pt left circle (real frame morph, zero stretching).
    CGRect leftFrame = collapsed
        ? CGRectMake(kAppleMargin, cmpY, kAppleCompactH, kAppleCompactH)
        : CGRectMake(kAppleMargin, expY, expLeftW, kAppleExpandedH);
    _leftPill.frame = leftFrame;
    _leftBlur.frame = _leftPill.bounds;
    _leftBlur.layer.cornerRadius = leftFrame.size.height / 2.0;
    _leftGlass.frame = _leftPill.bounds;
    SGShapeGlass(_leftGlass, leftFrame.size.height / 2.0, YES);
    _leftFill.frame = _leftGlass.contentView.bounds;
    _leftFill.layer.cornerRadius = leftFrame.size.height / 2.0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _leftSheen.frame = _leftFill.bounds;
    [CATransaction commit];

    NSUInteger activeLeftPos = NSNotFound;
    for (NSUInteger i = 0; i < _leftSourceIndices.count; i++) {
        if (_leftSourceIndices[i].unsignedIntegerValue == _selectedSourceIndex) { activeLeftPos = i; break; }
    }
    NSUInteger focalLeftPos = (activeLeftPos != NSNotFound) ? activeLeftPos : 0;

    CGPoint compactCenter = CGPointMake(kAppleCompactH / 2.0, kAppleCompactH / 2.0);
    for (NSUInteger i = 0; i < _leftSlots.count; i++) {
        UIControl *slot = _leftSlots[i];
        UIImageView *iv = _leftIcons[i];
        CGFloat slotH = collapsed ? kAppleCompactH : kAppleExpandedH;
        CGFloat slotWidth = collapsed ? kAppleCompactH : actualSlotW;
        CGPoint expCenter = CGPointMake(7.0 + actualSlotW * (i + 0.5), kAppleExpandedH / 2.0);

        slot.bounds = CGRectMake(0, 0, slotWidth, slotH);
        slot.center = collapsed ? compactCenter : expCenter;
        iv.bounds = CGRectMake(0, 0, 23.0, 23.0);
        iv.center = CGPointMake(slotWidth / 2.0, slotH / 2.0);

        if (collapsed) {
            BOOL focal = (i == focalLeftPos);
            slot.alpha = focal ? 1.0 : 0.0;
            slot.transform = focal ? CGAffineTransformMakeScale(0.90, 0.90) : CGAffineTransformMakeScale(0.42, 0.42);
            slot.userInteractionEnabled = focal;
        } else {
            slot.alpha = 1.0;
            slot.transform = CGAffineTransformIdentity;
            slot.userInteractionEnabled = YES;
        }
    }

    if (!collapsed && activeLeftPos != NSNotFound) {
        CGFloat lensH = kAppleExpandedH - 10.0;
        CGFloat lensW = MAX(46.0, actualSlotW - 4.0);
        CGFloat lensX = 7.0 + activeLeftPos * actualSlotW + (actualSlotW - lensW) / 2.0;
        _leftLens.frame = CGRectMake(lensX, 5.0, lensW, lensH);
        _leftLens.layer.cornerRadius = lensH / 2.0;
        _leftLens.alpha = 1.0;
    } else {
        _leftLens.frame = CGRectMake(compactCenter.x - 18.0, compactCenter.y - 18.0, 36.0, 36.0);
        _leftLens.layer.cornerRadius = 18.0;
        _leftLens.alpha = 0.0;
    }

    // 2) Right detached circle <-> 46pt right circle on the EXACT same compactY centerline.
    CGFloat rightSide = collapsed ? kAppleCompactH : kAppleExpandedH;
    CGRect rightFrame = CGRectMake(w - kAppleMargin - rightSide, collapsed ? cmpY : expY, rightSide, rightSide);
    _rightCircle.frame = rightFrame;
    _rightBlur.frame = _rightCircle.bounds;
    _rightBlur.layer.cornerRadius = rightSide / 2.0;
    _rightGlass.frame = _rightCircle.bounds;
    SGShapeGlass(_rightGlass, rightSide / 2.0, YES);
    _rightFill.frame = _rightGlass.contentView.bounds;
    _rightFill.layer.cornerRadius = rightSide / 2.0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _rightSheen.frame = _rightFill.bounds;
    [CATransaction commit];

    _rightIcon.bounds = CGRectMake(0, 0, 23.0, 23.0);
    _rightIcon.center = CGPointMake(rightSide / 2.0, rightSide / 2.0);
    _rightIcon.transform = collapsed ? CGAffineTransformMakeScale(0.90, 0.90) : CGAffineTransformIdentity;

    BOOL rightActive = (_rightSourceIndex != NSNotFound && _rightSourceIndex == _selectedSourceIndex);
    _rightLens.frame = CGRectInset(_rightCircle.bounds, 5.0, 5.0);
    _rightLens.layer.cornerRadius = _rightLens.bounds.size.height / 2.0;
    _rightLens.alpha = (!collapsed && rightActive) ? 1.0 : 0.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (_morphAnim && _morphAnim.state == UIViewAnimatingStateActive) return;
    [self applyLayoutForCollapsed:_scrollCollapsed];
}

- (void)setScrollCollapsed:(BOOL)collapsed animated:(BOOL)animated {
    if (!SGRUsesAppleMusicBars()) collapsed = NO;
    if (_scrollCollapsed == collapsed) return;
    _scrollCollapsed = collapsed;
    SGRNowPlayingBarSetCollapsed(collapsed, animated);

    if (!animated || SGRReduceMotion() || SGPowerIsThrottled() || SGAppIsBackgrounded()) {
        [_morphAnim stopAnimation:YES];
        _morphAnim = nil;
        [self applyLayoutForCollapsed:collapsed];
        return;
    }
    [_morphAnim stopAnimation:YES];
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.84 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.46 timingParameters:timing];
    __weak typeof(self) weakSelf = self;
    [anim addAnimations:^{
        [weakSelf applyLayoutForCollapsed:collapsed];
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        __strong typeof(weakSelf) strong = weakSelf;
        if (strong) strong->_morphAnim = nil;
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
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

@interface SGRHomeHold : UILongPressGestureRecognizer
@end

@implementation SGRHomeHold
+ (void)held:(SGRHomeHold *)hold {
    if (hold.state == UIGestureRecognizerStateBegan) SGOpenModSettings(hold.view);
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

%hook _TtC23NavigationUI_TabBarImpl10TabBarView
- (void)layoutSubviews {
    %orig;
    SGRComposeTabBar((UIView *)self);
    for (UIView *sub in ((UIView *)self).subviews) {
        if (![sub isKindOfClass:SGRTabBarHost.class]) [sub layoutIfNeeded];
    }
    holdHome((UIView *)self);
    syncBar((UIView *)self);
    SGRLogTabBarRow((UIView *)self);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = %orig;
    if (SGRUsesAppleMusicBars() && hit == (UIView *)self) return nil;
    return hit;
}
%end

// The bar's own pass runs before Spotify has filled the row; the items lay out as they arrive.
static void itemDidLayOut(UIView *item) {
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

// Matched spring scroll-collapse: when dragging vertically down a full-screen feed, morph the split
// Liquid Glass tab bar into sleek 46pt left/right circles flanking the centered miniplayer pill.
static char kLastOffsetKey;
%hook UIScrollView
- (void)setContentOffset:(CGPoint)offset {
    %orig;
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (!apple || apple.hidden || !apple.window || !SGRUsesAppleMusicBars() || SGAppIsBackgrounded()) return;
    if (!self.isDragging || self.bounds.size.height < 420 || self.contentSize.height <= self.bounds.size.height + 160) return;
    NSNumber *prev = objc_getAssociatedObject(self, &kLastOffsetKey);
    objc_setAssociatedObject(self, &kLastOffsetKey, @(offset.y), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!prev) return;
    CGFloat delta = offset.y - prev.doubleValue;
    if (offset.y <= -self.adjustedContentInset.top + 16) {
        [apple setScrollCollapsed:NO animated:YES];
    } else if (delta > 6.0) {
        [apple setScrollCollapsed:YES animated:YES];
    } else if (delta < -6.0) {
        [apple setScrollCollapsed:NO animated:YES];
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

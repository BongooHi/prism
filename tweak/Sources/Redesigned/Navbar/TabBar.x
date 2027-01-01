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

@interface SGRAppleTabBar : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *stockBar;
@property (nonatomic) BOOL scrollCollapsed;
- (void)syncWithSources:(NSArray<UIView *> *)sources items:(NSArray<UITabBarItem *> *)items selectedIndex:(NSUInteger)selectedIndex;
- (void)setScrollCollapsed:(BOOL)collapsed animated:(BOOL)animated;
- (void)updateBottomBackdropForCollapsed:(BOOL)collapsed;
- (BOOL)isMorphAnimating;
- (CGRect)compactCenterSlot;
- (CGFloat)compactY;
- (CGRect)expandedLeftPillRect;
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

static char kClearPlatterKey, kBottomBlurViewKey, kConnBannerPillKey, kZeroHeightConstraintKey, kLimitedBarObserverKey;
static const NSInteger kSGRTabBarProgressiveBlurTag = 0x50525442; // 'PRTB'
static const NSInteger kSGRConnectionBannerPillTag = 0x53474342;  // 'SGCB'
static const CGFloat kTabBarProgressiveBlurMaxRadius = 18.0;
// Top 62% of the tall feathered backdrop ramps gently via a nonlinear ease-in power curve (pow(u, 2.2))
// from 0.0 -> 1.0 so sharp covers melt imperceptibly into blur with zero horizontal cutoff shelf;
// bottom 38% holds full peak blur directly behind the Mini Player and Tab Bar pills.
static const double kTabBarProgressiveBlurRampFraction = 0.62;

// Cached once per process (1x512 RGBA8 = 2 KB): nonlinear ease-in pow(u, 2.2) ramp
// (0%: 0.00, 15%: 0.02, 30%: 0.07, 45%: 0.17, 60%: 0.33, 75%: 0.53, 88%: 0.76, 100%: 1.00)
// with ZERO black alpha curtain or per-frame bitmap work.
static CGImageRef cachedTabBarBlurMaskImage(void) {
    static CGImageRef maskImg = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const size_t h = 512;
        uint8_t *buf = (uint8_t *)calloc(h, 4);
        if (!buf) return;
        for (size_t y = 0; y < h; y++) {
            double t = (double)y / (double)(h - 1);
            double u = t / kTabBarProgressiveBlurRampFraction;
            if (u < 0.0) u = 0.0;
            if (u > 1.0) u = 1.0;
            double eased = pow(u, 2.2);
            uint8_t a = (uint8_t)lrint(eased * 255.0);
            buf[y * 4 + 0] = a;
            buf[y * 4 + 1] = a;
            buf[y * 4 + 2] = a;
            buf[y * 4 + 3] = a;
        }
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(buf, 1, h, 8, 4, cs,
                                                 (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
        CGColorSpaceRelease(cs);
        if (ctx) {
            maskImg = CGBitmapContextCreateImage(ctx);
            CGContextRelease(ctx);
        }
        free(buf);
    });
    return maskImg;
}

@interface SGRTabBarProgressiveBlurView : UIView
@property (nonatomic, getter=isBlurActive) BOOL blurActive;
@end

@implementation SGRTabBarProgressiveBlurView {
    BOOL _blurActive;
    BOOL _supported;
    id _varBlurFilter;
}

+ (Class)layerClass {
    Class cls = NSClassFromString(@"CABackdropLayer");
    return cls ?: CALayer.class;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.tag = kSGRTabBarProgressiveBlurTag;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.layer.backgroundColor = NULL;
    self.hidden = YES;

    Class backdropCls = NSClassFromString(@"CABackdropLayer");
    Class filterCls = NSClassFromString(@"CAFilter");
    SEL filterSel = NSSelectorFromString(@"filterWithType:");
    CGImageRef mask = cachedTabBarBlurMaskImage();
    if (backdropCls && [self.layer isKindOfClass:backdropCls] && [filterCls respondsToSelector:filterSel] && mask) {
        id vblur = ((id (*)(id, SEL, id))objc_msgSend)(filterCls, filterSel, @"variableBlur");
        if (vblur) {
            [vblur setValue:@(kTabBarProgressiveBlurMaxRadius) forKey:@"inputRadius"];
            [vblur setValue:(__bridge id)mask forKey:@"inputMaskImage"];
            [vblur setValue:@YES forKey:@"inputNormalizeEdges"];
            _varBlurFilter = vblur;
            SEL scaleSel = NSSelectorFromString(@"setScale:");
            if ([self.layer respondsToSelector:scaleSel]) {
                ((void (*)(id, SEL, CGFloat))objc_msgSend)(self.layer, scaleSel, 0.5);
            }
            self.layer.filters = nil;
            _supported = YES;
        }
    }
    return self;
}

- (void)dealloc {
    self.layer.filters = nil;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        _blurActive = NO;
        self.layer.filters = nil;
        self.hidden = YES;
    }
}

- (BOOL)isBlurActive { return _blurActive; }

- (void)setBlurActive:(BOOL)active {
    BOOL want = active && _supported && _varBlurFilter != nil && !SGAppIsBackgrounded() && (self.window != nil || self.superview != nil);
    if (_blurActive == want && self.hidden == !want) {
        if (want && (self.layer.filters.count != 1 || self.layer.filters.firstObject != _varBlurFilter)) {
            self.layer.filters = @[_varBlurFilter];
        } else if (!want && self.layer.filters.count > 0) {
            self.layer.filters = nil;
        }
        return;
    }
    _blurActive = want;
    self.layer.filters = want ? @[_varBlurFilter] : nil;
    self.hidden = !want;
}

@end

static UIViewController *containerOf(UIView *stockBar);
static void syncBottomProgressiveBlur(UIViewController *container, BOOL collapsed);

#pragma mark - Floating Liquid Glass Connection Banner Pill (replaces stock black bottom bar)

@interface SGRConnectionBannerPill : UIView
@property (nonatomic, copy) NSString *messageText;
@property (nonatomic, readonly) BOOL shown;
- (void)setMessageText:(NSString *)text visible:(BOOL)visible animated:(BOOL)animated;
- (CGSize)preferredPillSizeForMaxWidth:(CGFloat)maxWidth;
@end

@implementation SGRConnectionBannerPill {
    UIVisualEffectView *_glass;
    UIImageView *_iconView;
    UILabel *_label;
    BOOL _shown;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.tag = kSGRConnectionBannerPillTag;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.clipsToBounds = NO;
    self.hidden = YES;

    self.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.32].CGColor;
    self.layer.shadowOpacity = 1.0f;
    self.layer.shadowRadius = 10.0;
    self.layer.shadowOffset = CGSizeMake(0.0, 4.0);

    _glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.backgroundColor = UIColor.clearColor;
    _glass.opaque = NO;
    _glass.contentView.backgroundColor = UIColor.clearColor;
    _glass.contentView.opaque = NO;
    _glass.clipsToBounds = YES;
    _glass.layer.cornerCurve = kCACornerCurveContinuous;
    _glass.layer.borderWidth = 0.5;
    _glass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    _glass.userInteractionEnabled = NO;
    [self addSubview:_glass];

    _iconView = [UIImageView new];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.userInteractionEnabled = NO;
    [_glass.contentView addSubview:_iconView];

    _label = [UILabel new];
    _label.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    _label.textColor = [UIColor colorWithWhite:1.0 alpha:0.94];
    _label.numberOfLines = 1;
    _label.lineBreakMode = NSLineBreakByTruncatingTail;
    _label.userInteractionEnabled = NO;
    _label.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.35].CGColor;
    _label.layer.shadowOpacity = 1.0f;
    _label.layer.shadowRadius = 2.0;
    _label.layer.shadowOffset = CGSizeMake(0.0, 0.5);
    [_glass.contentView addSubview:_label];

    return self;
}

- (void)updateIconForMessage:(NSString *)text {
    NSString *lower = text.lowercaseString ?: @"";
    NSString *symbol = @"exclamationmark.circle.fill";
    UIColor *tint = [UIColor colorWithWhite:1.0 alpha:0.90];
    // Classify strictly from the real live banner text: slow/weak/reconnecting states ALWAYS get
    // amber wifi.exclamationmark, and only genuinely offline/no-internet states get wifi.slash.
    if ([lower containsString:@"slow"] || [lower containsString:@"poor"] ||
        [lower containsString:@"weak"] || [lower containsString:@"reconnect"] ||
        [lower containsString:@"unstable"] || [lower containsString:@"limited"]) {
        symbol = @"wifi.exclamationmark";
        tint = [UIColor colorWithRed:1.0 green:0.78 blue:0.32 alpha:0.98];
    } else if ([lower containsString:@"offline"] || [lower containsString:@"no internet"] ||
               [lower containsString:@"no connection"] || [lower containsString:@"not connected"]) {
        symbol = @"wifi.slash";
        tint = [UIColor colorWithRed:1.0 green:0.56 blue:0.36 alpha:0.96];
    } else if ([lower containsString:@"private"]) {
        symbol = @"eye.slash.fill";
        tint = [UIColor colorWithWhite:1.0 alpha:0.90];
    } else if ([lower containsString:@"data saver"]) {
        symbol = @"antenna.radiowaves.left.and.right";
        tint = [UIColor colorWithWhite:1.0 alpha:0.90];
    }
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:12.0 weight:UIImageSymbolWeightSemibold];
    _iconView.image = [UIImage systemImageNamed:symbol withConfiguration:cfg];
    _iconView.tintColor = tint;
}

- (CGSize)preferredPillSizeForMaxWidth:(CGFloat)maxWidth {
    CGFloat iconW = 15.0;
    CGFloat gap = 6.0;
    CGFloat hPad = 12.0;
    CGFloat maxTextW = MAX(40.0, maxWidth - hPad * 2.0 - iconW - gap);
    CGSize fit = [_label sizeThatFits:CGSizeMake(maxTextW, 20.0)];
    CGFloat w = MIN(maxWidth, ceil(fit.width) + hPad * 2.0 + iconW + gap + 2.0);
    CGFloat h = MAX(28.0, ceil(fit.height) + 12.0);
    return CGSizeMake(w, h);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _glass.frame = self.bounds;
    CGFloat r = self.bounds.size.height * 0.5;
    if (fabs(_glass.layer.cornerRadius - r) > 0.1) {
        _glass.layer.cornerRadius = r;
    }
    CGFloat iconSide = 14.0;
    CGFloat hPad = 12.0;
    CGFloat gap = 6.0;
    _iconView.frame = CGRectMake(hPad, round((self.bounds.size.height - iconSide) * 0.5), iconSide, iconSide);
    CGFloat textX = hPad + iconSide + gap;
    CGFloat textW = MAX(0.0, self.bounds.size.width - textX - hPad);
    _label.frame = CGRectMake(textX, 0.0, textW, self.bounds.size.height);
}

- (void)setMessageText:(NSString *)text visible:(BOOL)visible animated:(BOOL)animated {
    BOOL shouldShow = visible && text.length > 0;
    if (shouldShow && ![_messageText isEqualToString:text]) {
        _messageText = [text copy];
        _label.text = text;
        [self updateIconForMessage:text];
        [self setNeedsLayout];
    } else if (!shouldShow) {
        _messageText = nil;
    }

    if (shouldShow == _shown) {
        if (shouldShow && self.hidden) self.hidden = NO;
        return;
    }
    _shown = shouldShow;

    if (!animated || SGRReduceMotion() || SGPowerIsThrottled() || SGAppIsBackgrounded()) {
        self.transform = CGAffineTransformIdentity;
        self.hidden = !shouldShow;
        return;
    }

    if (shouldShow) {
        self.hidden = NO;
        self.transform = CGAffineTransformMakeTranslation(0.0, 10.0);
        [UIView animateWithDuration:0.34
                              delay:0.0
             usingSpringWithDamping:0.86
              initialSpringVelocity:0.2
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        [UIView animateWithDuration:0.20
                              delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseIn
                         animations:^{
            self.transform = CGAffineTransformMakeTranslation(0.0, 8.0);
        } completion:^(__unused BOOL finished) {
            if (!self->_shown) {
                self.hidden = YES;
                self.transform = CGAffineTransformIdentity;
            }
        }];
    }
}

@end

static NSMutableArray *sg_activeMessageBarItems;
static __weak UIView *sg_limitedIndicatorBar;
static NSString *sg_liveConnectionBannerText;
static BOOL sg_spotifyBannerHeightRequested;

static void suppressLimitedIndicatorBar(UIView *bar);
static void refreshActiveConnectionBanner(BOOL animated);

static NSString *extractTextFromMessageBarItem(id item) {
    if (!item) return nil;
    NSString *raw = nil;
    if ([item respondsToSelector:@selector(message)]) {
        id val = ((id (*)(id, SEL))objc_msgSend)(item, @selector(message));
        if ([val isKindOfClass:NSString.class]) raw = (NSString *)val;
    }
    if (!raw.length && [item respondsToSelector:@selector(accessibilityLabel)]) {
        id val = ((id (*)(id, SEL))objc_msgSend)(item, @selector(accessibilityLabel));
        if ([val isKindOfClass:NSString.class]) raw = (NSString *)val;
    }
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return trimmed.length ? trimmed : nil;
}

// Extracts Spotify's exact live connectivity text directly from LimitedExperienceIndicatorBar's
// subview hierarchy (prioritizing LimitedExperienceIndicatorBar.Label over HighlightedLabel and
// checking UILabel.text, attributedText.string, UITextView.text, and accessibilityLabel).
static NSString *extractTextFromIndicatorBarView(UIView *bar) {
    if (!bar) return nil;
    __block NSString *primaryText = nil;
    __block NSString *fallbackText = nil;
    __block NSString *a11yFallback = nil;
    SGForEachView(bar, ^(UIView *v) {
        NSString *ident = v.accessibilityIdentifier ?: @"";
        if ([v isKindOfClass:UILabel.class]) {
            UILabel *lbl = (UILabel *)v;
            NSString *raw = lbl.text.length ? lbl.text : lbl.attributedText.string;
            NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length) {
                BOOL isPrimary = [ident isEqualToString:@"LimitedExperienceIndicatorBar.Label"];
                if (isPrimary) {
                    primaryText = trimmed;
                } else if (!fallbackText.length && !lbl.hidden) {
                    fallbackText = trimmed;
                } else if (!fallbackText.length) {
                    fallbackText = trimmed;
                }
            }
        } else if ([v isKindOfClass:UITextView.class]) {
            UITextView *tv = (UITextView *)v;
            NSString *raw = tv.text.length ? tv.text : tv.attributedText.string;
            NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length && !fallbackText.length) fallbackText = trimmed;
        }
        if (!a11yFallback.length && v.accessibilityLabel.length) {
            NSString *trimmed = [v.accessibilityLabel stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length) a11yFallback = trimmed;
        }
    });
    return primaryText ?: fallbackText ?: a11yFallback;
}

// KVO observer attached strictly to Spotify's single LimitedExperienceIndicatorBar instance.
// Holds strong references to its observed NSLayoutConstraints & UILabels so dealloc can cleanly
// unregister KVO with zero crash risk and zero global hook overhead.
@interface SGRLimitedBarObserver : NSObject
@property (nonatomic, weak) UIView *bar;
- (void)observeConstraint:(NSLayoutConstraint *)constraint;
- (void)observeLabel:(UILabel *)label;
- (BOOL)hasObservedConstraints;
- (BOOL)hasAnyRequestedHeight;
@end

@implementation SGRLimitedBarObserver {
    NSMutableArray<NSLayoutConstraint *> *_constraints;
    NSMutableArray<UILabel *> *_labels;
    BOOL _inCallback;
}

- (instancetype)initWithBar:(UIView *)bar {
    if (!(self = [super init])) return nil;
    _bar = bar;
    _constraints = [NSMutableArray array];
    _labels = [NSMutableArray array];
    return self;
}

- (void)observeConstraint:(NSLayoutConstraint *)constraint {
    if (!constraint || [_constraints containsObject:constraint]) return;
    [_constraints addObject:constraint];
    [constraint addObserver:self forKeyPath:@"constant" options:NSKeyValueObservingOptionNew context:NULL];
    [constraint addObserver:self forKeyPath:@"active" options:NSKeyValueObservingOptionNew context:NULL];
}

- (void)observeLabel:(UILabel *)label {
    if (!label || [_labels containsObject:label]) return;
    [_labels addObject:label];
    [label addObserver:self forKeyPath:@"text" options:NSKeyValueObservingOptionNew context:NULL];
    [label addObserver:self forKeyPath:@"attributedText" options:NSKeyValueObservingOptionNew context:NULL];
}

- (BOOL)hasObservedConstraints {
    return _constraints.count > 0;
}

- (BOOL)hasAnyRequestedHeight {
    for (NSLayoutConstraint *c in _constraints) {
        if (c.constant > 0.5) return YES;
    }
    return NO;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    (void)change;
    (void)context;
    if (_inCallback) return;
    _inCallback = YES;
    UIView *bar = _bar;
    if ([object isKindOfClass:NSLayoutConstraint.class]) {
        NSLayoutConstraint *c = (NSLayoutConstraint *)object;
        if ([keyPath isEqualToString:@"active"] && c.active) {
            c.active = NO;
        }
        sg_spotifyBannerHeightRequested = [self hasAnyRequestedHeight];
    }
    if (bar) {
        suppressLimitedIndicatorBar(bar);
    }
    _inCallback = NO;
}

- (void)dealloc {
    for (NSLayoutConstraint *c in _constraints) {
        @try { [c removeObserver:self forKeyPath:@"constant"]; } @catch (__unused NSException *e) {}
        @try { [c removeObserver:self forKeyPath:@"active"]; } @catch (__unused NSException *e) {}
    }
    for (UILabel *l in _labels) {
        @try { [l removeObserver:self forKeyPath:@"text"]; } @catch (__unused NSException *e) {}
        @try { [l removeObserver:self forKeyPath:@"attributedText"]; } @catch (__unused NSException *e) {}
    }
}

@end

static void syncConnectionBannerPill(UIViewController *container, BOOL collapsed, CGFloat topOfBars, BOOL barVisible, BOOL animated) {
    (void)collapsed;
    if (!container || !container.isViewLoaded) return;
    UIView *root = container.view;
    if (root.bounds.size.width < 120.0 || root.bounds.size.height < 200.0) return;

    SGRConnectionBannerPill *pill = objc_getAssociatedObject(root, &kConnBannerPillKey);
    NSString *text = sg_liveConnectionBannerText;
    BOOL shouldShow = barVisible && text.length > 0 && !SGAppIsBackgrounded();

    if (!shouldShow && !pill) return;

    if (!pill) {
        for (UIView *sub in [root.subviews copy]) {
            if (sub.tag == kSGRConnectionBannerPillTag) [sub removeFromSuperview];
        }
        pill = [[SGRConnectionBannerPill alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(root, &kConnBannerPillKey, pill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if (pill.superview != root) {
        [root addSubview:pill];
    } else if (shouldShow && root.subviews.lastObject != pill) {
        [root bringSubviewToFront:pill];
    }

    if (shouldShow) {
        [pill setMessageText:text visible:YES animated:animated];
        CGFloat maxW = MAX(140.0, root.bounds.size.width - 48.0);
        CGSize sz = [pill preferredPillSizeForMaxWidth:maxW];
        CGFloat safeTop = root.window ? root.window.safeAreaInsets.top : root.safeAreaInsets.top;
        CGFloat pillY = MAX(safeTop + 8.0, round(topOfBars - sz.height - 10.0));
        CGFloat pillX = round((root.bounds.size.width - sz.width) * 0.5);
        CGRect target = CGRectMake(pillX, pillY, sz.width, sz.height);
        CGAffineTransform savedTransform = pill.transform;
        BOOL hasTransform = !CGAffineTransformIsIdentity(savedTransform);
        if (hasTransform) pill.transform = CGAffineTransformIdentity;
        if (!CGRectEqualToRect(pill.frame, target)) {
            pill.frame = target;
            [pill layoutIfNeeded];
        }
        if (hasTransform) pill.transform = savedTransform;
    } else {
        [pill setMessageText:nil visible:NO animated:animated];
    }
}

// Tracks the last confirmed non-zero window bottom safe area inset (e.g. 34pt portrait / 21pt landscape
// on Face ID devices) so a transient 0pt report during sheet dismissal or view attachment never slams
// the floating Tab Bar flush against the bottom bezel.
static CGFloat sg_lastStableWindowSafeBottom = 0.0;

static CGFloat effectiveWindowSafeBottom(UIWindow *win) {
    if (!win) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState == UISceneActivationStateForegroundActive) {
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow) { win = w; break; }
                }
                if (!win) win = ws.windows.firstObject;
                if (win) break;
            }
        }
    }
    CGFloat live = win ? win.safeAreaInsets.bottom : 0.0;
    if (live > 0.5) {
        if (live >= 20.0) sg_lastStableWindowSafeBottom = live;
        return live;
    }
    BOOL isLandscape = win ? (win.bounds.size.width > win.bounds.size.height)
                           : (UIScreen.mainScreen.bounds.size.width > UIScreen.mainScreen.bounds.size.height);
    BOOL isHomeIndicatorDevice = (sg_lastStableWindowSafeBottom >= 20.0)
        || (win && win.safeAreaInsets.top >= 44.0)
        || (MAX(UIScreen.mainScreen.bounds.size.width, UIScreen.mainScreen.bounds.size.height) >= 812.0);
    if (isHomeIndicatorDevice) {
        return isLandscape ? 21.0 : (sg_lastStableWindowSafeBottom >= 28.0 ? sg_lastStableWindowSafeBottom : 34.0);
    }
    return 0.0;
}

// Single-source-of-truth physical bottom resting distance (from the bottom edge of the 62pt floating
// Tab Bar pills to the absolute physical bottom of the UIWindow). Matches native iOS 26 floating
// UITabBar geometry (83pt total height - 62pt platter = 21pt on Face ID portrait) without ever
// double-counting the 34pt safe area inset or dropping to 0pt against the bezel:
//   - Face ID portrait (34pt hw safe area): 20.0pt (cleanly kissing above the home indicator)
//   - Face ID landscape (21pt hw safe area): 14.0pt
//   - Non-Face-ID / Home button (0pt hw safe area): 12.0pt hard floor
static CGFloat floatingTabBarBottomRestInset(UIWindow *win) {
    CGFloat hwSafeBottom = effectiveWindowSafeBottom(win);
    if (hwSafeBottom >= 28.0) return 20.0;
    if (hwSafeBottom >= 15.0) return 14.0;
    return 12.0;
}

static void syncBottomProgressiveBlur(UIViewController *container, BOOL collapsed) {
    if (!container || !container.isViewLoaded) return;
    UIView *root = container.view;
    if (root.bounds.size.width < 120.0 || root.bounds.size.height < 200.0) return;

    SGRTabBarProgressiveBlurView *blur = objc_getAssociatedObject(root, &kBottomBlurViewKey);
    if (!blur) {
        for (UIView *sub in [root.subviews copy]) {
            if (sub.tag == kSGRTabBarProgressiveBlurTag) [sub removeFromSuperview];
        }
        blur = [[SGRTabBarProgressiveBlurView alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(root, &kBottomBlurViewKey, blur, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    UIView *stockBar = sg_stockBar;
    BOOL barVisible = stockBar != nil && stockBar.window != nil && !stockBar.hidden && stockBar.alpha > 0.05 && [stockBar isDescendantOfView:root];
    if (!barVisible || SGAppIsBackgrounded()) {
        blur.blurActive = NO;
        syncConnectionBannerPill(container, collapsed, root.bounds.size.height, NO, NO);
        return;
    }
    if (!SGRUsesAppleMusicBars()) {
        blur.blurActive = NO;
        CGRect sf = [root convertRect:stockBar.bounds fromView:stockBar];
        BOOL onScreen = CGRectGetMinY(sf) < root.bounds.size.height - 4.0;
        CGRect miniCard = SGRNowPlayingCardFrameIn(root, NULL);
        BOOL hasMini = !CGRectIsNull(miniCard) && miniCard.size.height >= 30.0 && miniCard.size.width >= 100.0;
        CGFloat topEdge = hasMini ? MIN(CGRectGetMinY(sf), miniCard.origin.y) : CGRectGetMinY(sf);
        syncConnectionBannerPill(container, NO, topEdge, onScreen, NO);
        return;
    }

    // Place strictly behind stockBar (and therefore behind both the floating Tab Bar & Mini Player)
    // and above contentViewController.view so scrolling covers & headers blur smoothly behind the pills.
    UIView *barAncestor = stockBar;
    while (barAncestor.superview && barAncestor.superview != root) {
        barAncestor = barAncestor.superview;
    }
    if (barAncestor.superview == root) {
        NSUInteger barIdx = [root.subviews indexOfObject:barAncestor];
        if (blur.superview != root || [root.subviews indexOfObject:blur] != (barIdx > 0 ? barIdx - 1 : 0)) {
            [root insertSubview:blur belowSubview:barAncestor];
        }
    } else if (blur.superview != root) {
        [root addSubview:blur];
    }

    CGRect stockFrame = [root convertRect:stockBar.bounds fromView:stockBar];
    CGFloat rootH = root.bounds.size.height;
    if (CGRectGetMinY(stockFrame) >= rootH - 4.0) {
        blur.blurActive = NO;
        syncConnectionBannerPill(container, collapsed, rootH, NO, NO);
        return;
    }

    SGRAppleTabBar *apple = sg_liveAppleBar;
    UIWindow *win = root.window;
    CGFloat restBottom = floatingTabBarBottomRestInset(win);
    CGFloat localWinBottom = win ? [root convertPoint:CGPointMake(0.0, win.bounds.size.height) fromView:win].y : rootH;
    CGFloat blurBottom = MAX(rootH, localWinBottom);
    if (blurBottom > rootH + 0.5 && root.clipsToBounds) root.clipsToBounds = NO;

    // Anchor topOfBars strictly from the live rendered frames of the window-locked Tab Bar and
    // rigidly pinned Mini Player so the blur & connectivity pill never drift or overlap.
    CGRect miniCard = SGRNowPlayingCardFrameIn(root, NULL);
    BOOL hasMini = !CGRectIsNull(miniCard) && miniCard.size.height >= 30.0 && miniCard.size.width >= 100.0;
    CGFloat topOfBars;
    if (collapsed) {
        CGFloat compactY = apple ? [root convertPoint:CGPointMake(0, [apple compactY]) fromView:apple].y
                                 : (blurBottom - restBottom - kAppleCompactH - 7.0);
        topOfBars = hasMini ? MIN(compactY, miniCard.origin.y) : compactY;
    } else {
        CGFloat expandedTabY = apple
            ? [root convertPoint:CGPointMake(0, [apple expandedLeftPillRect].origin.y) fromView:apple].y
            : (blurBottom - restBottom - kAppleFallbackSide);
        topOfBars = hasMini ? MIN(expandedTabY - 58.0, miniCard.origin.y) : expandedTabY;
    }

    // Generous feather runway above the floating pills (+40-44pt higher than before) so the
    // pow(u, 2.2) ease-in curve begins gently with near-zero blur and extends 100% to window bottom.
    CGFloat leadIn = collapsed ? 68.0 : 78.0;
    CGFloat blurTop = MAX(0.0, round(topOfBars - leadIn));
    CGFloat blurH = MAX(0.0, blurBottom - blurTop);
    CGRect targetFrame = CGRectMake(0.0, blurTop, root.bounds.size.width, blurH);
    if (!CGRectEqualToRect(blur.frame, targetFrame)) {
        blur.frame = targetFrame;
    }
    blur.blurActive = (blurH >= 40.0);
    syncConnectionBannerPill(container, collapsed, topOfBars, YES, NO);
}

static void refreshActiveConnectionBanner(BOOL animated) {
    UIView *bar = sg_stockBar;
    UIViewController *container = bar ? containerOf(bar) : nil;
    if (!container || !container.isViewLoaded) return;
    SGRAppleTabBar *apple = sg_liveAppleBar;
    BOOL collapsed = apple ? apple.scrollCollapsed : NO;
    if (!animated) {
        syncBottomProgressiveBlur(container, collapsed);
        return;
    }
    UIView *root = container.view;
    BOOL barVisible = bar != nil && bar.window != nil && !bar.hidden && bar.alpha > 0.05 && [bar isDescendantOfView:root];
    CGFloat rootH = root.bounds.size.height;
    UIWindow *win = root.window;
    CGFloat restBottom = floatingTabBarBottomRestInset(win);
    CGFloat localWinBottom = win ? [root convertPoint:CGPointMake(0.0, win.bounds.size.height) fromView:win].y : rootH;
    CGFloat blurBottom = MAX(rootH, localWinBottom);
    CGRect stockFrame = [root convertRect:bar.bounds fromView:bar];
    if (CGRectGetMinY(stockFrame) >= blurBottom - 4.0) barVisible = NO;
    CGRect miniCard = SGRNowPlayingCardFrameIn(root, NULL);
    BOOL hasMini = !CGRectIsNull(miniCard) && miniCard.size.height >= 30.0 && miniCard.size.width >= 100.0;
    CGFloat topOfBars;
    if (!SGRUsesAppleMusicBars()) {
        topOfBars = hasMini ? MIN(CGRectGetMinY(stockFrame), miniCard.origin.y) : CGRectGetMinY(stockFrame);
    } else if (collapsed) {
        CGFloat compactY = apple ? [root convertPoint:CGPointMake(0, [apple compactY]) fromView:apple].y
                                 : (blurBottom - restBottom - kAppleCompactH - 7.0);
        topOfBars = hasMini ? MIN(compactY, miniCard.origin.y) : compactY;
    } else {
        CGFloat expandedTabY = apple
            ? [root convertPoint:CGPointMake(0, [apple expandedLeftPillRect].origin.y) fromView:apple].y
            : (blurBottom - restBottom - kAppleFallbackSide);
        topOfBars = hasMini ? MIN(expandedTabY - 58.0, miniCard.origin.y) : expandedTabY;
    }
    syncConnectionBannerPill(container, collapsed, topOfBars, barVisible, YES);
}

static void reconcileLiveConnectionBannerState(UIView *bar, BOOL animated) {
    NSString *liveBarText = extractTextFromIndicatorBarView(bar);
    SGRLimitedBarObserver *obs = bar ? objc_getAssociatedObject(bar, &kLimitedBarObserverKey) : nil;
    BOOL hasConstraintTruth = obs && [obs hasObservedConstraints];
    if (hasConstraintTruth) {
        sg_spotifyBannerHeightRequested = [obs hasAnyRequestedHeight];
        if (!sg_spotifyBannerHeightRequested) {
            [sg_activeMessageBarItems removeAllObjects];
        }
    }
    BOOL bannerActive = hasConstraintTruth
        ? sg_spotifyBannerHeightRequested
        : (sg_spotifyBannerHeightRequested || (sg_activeMessageBarItems.count > 0));
    NSString *resolvedText = nil;
    if (bannerActive) {
        // ALWAYS prefer the exact live string currently rendered inside LimitedExperienceIndicatorBar's
        // label hierarchy over sg_activeMessageBarItems so multi-item priority transitions (e.g.
        // "Slow connection" vs a stale/lower-priority "You're offline" item) never mislabel state.
        if (liveBarText.length > 0) {
            resolvedText = liveBarText;
        } else if (sg_activeMessageBarItems.count > 0) {
            resolvedText = extractTextFromMessageBarItem(sg_activeMessageBarItems.lastObject);
        }
    }
    BOOL changed = (resolvedText != sg_liveConnectionBannerText) &&
                   ![resolvedText isEqualToString:sg_liveConnectionBannerText];
    if (changed) {
        sg_liveConnectionBannerText = [resolvedText copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            refreshActiveConnectionBanner(animated);
        });
    }
}

static void suppressLimitedIndicatorBar(UIView *bar) {
    if (!bar) return;
    sg_limitedIndicatorBar = bar;

    SGRLimitedBarObserver *obs = objc_getAssociatedObject(bar, &kLimitedBarObserverKey);
    if (!obs) {
        obs = [[SGRLimitedBarObserver alloc] initWithBar:bar];
        objc_setAssociatedObject(bar, &kLimitedBarObserverKey, obs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // 1. Install our own permanent UILayoutPriorityRequired (1000) height == 0 constraint so
    // LimitedExperienceIndicatorBar reserves strictly 0.0pt at the bottom of RootViewController
    // and never shrinks MainUIContainer or exposes a black strip under the progressive blur.
    NSLayoutConstraint *zeroHeight = objc_getAssociatedObject(bar, &kZeroHeightConstraintKey);
    if (!zeroHeight) {
        zeroHeight = [bar.heightAnchor constraintEqualToConstant:0.0];
        zeroHeight.priority = UILayoutPriorityRequired;
        objc_setAssociatedObject(bar, &kZeroHeightConstraintKey, zeroHeight, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (zeroHeight.constant != 0.0) zeroHeight.constant = 0.0;
    if (!zeroHeight.active) zeroHeight.active = YES;

    // 2. Deactivate Spotify's own barHeightConstraint (while observing its live .constant via KVO
    // so we know the exact moment Spotify raises or lowers it without letting it take layout space)
    // and lower internal vertical constraint priorities so height == 0 solves with zero conflicts.
    for (NSLayoutConstraint *c in [bar.constraints copy]) {
        if (c == zeroHeight) continue;
        if (c.firstItem == bar && c.firstAttribute == NSLayoutAttributeHeight && c.secondItem == nil) {
            [obs observeConstraint:c];
            if (c.active) c.active = NO;
        } else if (c.priority >= UILayoutPriorityRequired &&
                   (c.firstAttribute == NSLayoutAttributeTop || c.firstAttribute == NSLayoutAttributeBottom ||
                    c.firstAttribute == NSLayoutAttributeHeight || c.secondAttribute == NSLayoutAttributeTop ||
                    c.secondAttribute == NSLayoutAttributeBottom || c.secondAttribute == NSLayoutAttributeHeight)) {
            c.priority = UILayoutPriorityDefaultHigh;
        }
    }
    for (NSLayoutConstraint *c in [bar.superview.constraints copy]) {
        if (c == zeroHeight) continue;
        if (c.firstItem == bar && c.firstAttribute == NSLayoutAttributeHeight && c.secondItem == nil) {
            [obs observeConstraint:c];
            if (c.active) c.active = NO;
        }
    }

    // 3. Observe every UILabel inside LimitedExperienceIndicatorBar so live text switches
    // ("Slow connection" <-> "No internet connection" <-> "You're offline") propagate immediately.
    SGForEachView(bar, ^(UIView *v) {
        if ([v isKindOfClass:UILabel.class]) {
            [obs observeLabel:(UILabel *)v];
        }
    });

    if ([obs hasAnyRequestedHeight]) {
        sg_spotifyBannerHeightRequested = YES;
    }

    // 4. Keep bar.hidden = NO with alpha = 0, clipsToBounds = YES, height = 0 so UIKit never skips
    // layout/KVO updates while rendering literally 0x0 invisible pixels and zero black bar.
    if (bar.hidden) bar.hidden = NO;
    if (bar.alpha != 0.0) bar.alpha = 0.0;
    if (!bar.clipsToBounds) bar.clipsToBounds = YES;
    if (bar.userInteractionEnabled) bar.userInteractionEnabled = NO;
    bar.backgroundColor = UIColor.clearColor;

    if (bar.bounds.size.height > 0.5 && bar.superview) {
        [bar.superview setNeedsLayout];
        [bar.superview layoutIfNeeded];
    }

    reconcileLiveConnectionBannerState(bar, YES);
}

// Upgrades SGRSystemTabBar's internal iOS 26 glass platter (Spotify bar style) to unified UIGlassEffectStyleRegular.
static void upgradeTabBarPlatterToRegularGlass(UITabBar *tabBar) {
    if (!tabBar) return;
    SGForEachView(tabBar, ^(UIView *v) {
        if ([v isKindOfClass:UIVisualEffectView.class]) {
            UIVisualEffectView *vev = (UIVisualEffectView *)v;
            NSString *effCls = vev.effect ? NSStringFromClass(vev.effect.class) : @"";
            if ([effCls containsString:@"Glass"] && !objc_getAssociatedObject(vev, &kClearPlatterKey)) {
                vev.effect = SGInteractiveGlassEffect();
                vev.backgroundColor = UIColor.clearColor;
                vev.contentView.backgroundColor = UIColor.clearColor;
                objc_setAssociatedObject(vev, &kClearPlatterKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        } else if ([NSStringFromClass(v.class) hasSuffix:@"PlatterView"]) {
            if (v.backgroundColor && ![v.backgroundColor isEqual:UIColor.clearColor]) {
                v.backgroundColor = UIColor.clearColor;
            }
        }
    });
}

// Permanently suppresses Spotify's bottom gradient/blur curtains (TabBarGradientView, TabBarBlurView)
// so colorful rows and album artwork pass cleanly behind Clear Liquid Glass pills instead of black.
static void suppressTabBarCurtainView(UIView *view) {
    if (!view) return;
    if (!view.hidden) view.hidden = YES;
    if (view.alpha != 0.0) view.alpha = 0.0;
    if (view.userInteractionEnabled) view.userInteractionEnabled = NO;
    view.backgroundColor = UIColor.clearColor;
    view.layer.backgroundColor = NULL;
    if ([view.layer isKindOfClass:CAGradientLayer.class]) {
        ((CAGradientLayer *)view.layer).colors = @[];
    }
    if (!view.layer.mask) view.layer.mask = [CALayer layer];
}

static id pointerIvarOf(id obj, const char *name) {
    if (!obj || !name) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    return iv ? object_getIvar(obj, iv) : nil;
}

static void suppressTabBarContainerCurtains(UIViewController *container) {
    if (!container || !container.isViewLoaded) return;
    id grad = pointerIvarOf(container, "tabBarGradientView");
    if ([grad isKindOfClass:UIView.class]) suppressTabBarCurtainView((UIView *)grad);
    id backdrop = pointerIvarOf(container, "backdropView");
    if ([backdrop isKindOfClass:UIView.class]) suppressTabBarCurtainView((UIView *)backdrop);
    id blur = pointerIvarOf(container, "blurView");
    if ([blur isKindOfClass:UIView.class]) suppressTabBarCurtainView((UIView *)blur);

    UIView *root = container.view;
    for (UIView *sub in root.subviews) {
        NSString *cls = NSStringFromClass(sub.class);
        if ([cls containsString:@"TabBarGradientView"] || [cls containsString:@"TabBarBlurView"]) {
            suppressTabBarCurtainView(sub);
        }
    }
}

static void applyClearIconShadow(UIView *view) {
    view.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.45].CGColor;
    view.layer.shadowOpacity = 1.0f;
    view.layer.shadowRadius = 2.5;
    view.layer.shadowOffset = CGSizeMake(0.0, 0.5);
}

@implementation SGRAppleTabBar {
    // Single persistent left interactive Clear Liquid Glass pill (always mounted at alpha = 1.0;
    // morphs smoothly between expanded ~204x62 pill and compact 48x48 circle with zero completion swap).
    UIView *_leftCircle;
    UIVisualEffectView *_leftGlass;
    UIView *_activePill;
    UIImageView *_compactLeftIcon;
    NSMutableArray<UIImageView *> *_expandedIcons;

    UITapGestureRecognizer *_leftTap;
    UIPanGestureRecognizer *_leftPan;
    UILongPressGestureRecognizer *_homeHold;
    NSInteger _scrubSlot;
    BOOL _scrubbing;

    // Single persistent detached right interactive Clear Liquid Glass circle (Your Library, always alpha = 1.0).
    UIView *_rightCircle;
    UIVisualEffectView *_rightGlass;
    UIImageView *_rightIcon;

    NSArray<UIView *> *_sources;
    NSArray<UITabBarItem *> *_sourceItems;
    NSMutableArray<NSNumber *> *_leftSourceIndices;
    NSUInteger _rightSourceIndex;
    NSUInteger _selectedSourceIndex;
    UIViewPropertyAnimator *_morphAnim;
    UIViewPropertyAnimator *_pillSlideAnim;
    BOOL _animTargetContracted;
    BOOL _inMorphAnim;
    BOOL _holdingHome;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.backgroundColor = UIColor.clearColor;
    self.clipsToBounds = NO;
    _leftSourceIndices = [NSMutableArray array];
    _expandedIcons = [NSMutableArray array];
    _rightSourceIndex = NSNotFound;
    _selectedSourceIndex = 0;
    _scrubSlot = -1;

    // 1) Single persistent left interactive Regular Liquid Glass pill (UIGlassEffectStyleRegular, ALWAYS alpha = 1.0).
    CGRect initLeftBounds = CGRectMake(0, 0, 200.0, kAppleFallbackSide);
    _leftCircle = [[UIView alloc] initWithFrame:initLeftBounds];
    _leftCircle.backgroundColor = UIColor.clearColor;
    _leftCircle.clipsToBounds = NO;
    _leftCircle.hidden = NO;
    _leftCircle.alpha = 1.0;
    _leftCircle.userInteractionEnabled = YES;
    [self addSubview:_leftCircle];

    _leftGlass = [[UIVisualEffectView alloc] initWithEffect:SGInteractiveGlassEffect()];
    _leftGlass.frame = initLeftBounds;
    _leftGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _leftGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _leftGlass.backgroundColor = UIColor.clearColor;
    _leftGlass.contentView.backgroundColor = UIColor.clearColor;
    _leftGlass.alpha = 1.0;
    _leftGlass.contentView.clipsToBounds = YES;
    _leftGlass.userInteractionEnabled = YES;
    SGShapeGlass(_leftGlass, kAppleFallbackSide / 2.0, YES);
    [_leftCircle addSubview:_leftGlass];

    // Single persistent active-tab selection capsule inside _leftGlass.contentView.
    // Never swapped or re-tinted on animation completion so it looks identical from frame 0 to settled.
    _activePill = [UIView new];
    _activePill.userInteractionEnabled = NO;
    _activePill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    _activePill.layer.borderWidth = 0.5;
    _activePill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    _activePill.layer.cornerCurve = kCACornerCurveContinuous;
    _activePill.alpha = 1.0;
    [_leftGlass.contentView addSubview:_activePill];

    _compactLeftIcon = [UIImageView new];
    _compactLeftIcon.contentMode = UIViewContentModeScaleAspectFit;
    _compactLeftIcon.userInteractionEnabled = NO;
    _compactLeftIcon.alpha = 0.0;
    applyClearIconShadow(_compactLeftIcon);
    [_leftGlass.contentView addSubview:_compactLeftIcon];

    _leftTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(leftPillTapped:)];
    _leftTap.cancelsTouchesInView = NO;
    _leftTap.delegate = self;
    [_leftGlass addGestureRecognizer:_leftTap];

    _leftPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(leftPillPanned:)];
    _leftPan.maximumNumberOfTouches = 1;
    _leftPan.cancelsTouchesInView = YES;
    _leftPan.delegate = self;
    [_leftGlass addGestureRecognizer:_leftPan];
    [_leftTap requireGestureRecognizerToFail:_leftPan];

    _homeHold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(homeHeld:)];
    _homeHold.minimumPressDuration = 0.85;
    _homeHold.allowableMovement = 8.0;
    _homeHold.delegate = self;
    [_leftGlass addGestureRecognizer:_homeHold];

    // 2) Single persistent right interactive Regular Liquid Glass circle (Your Library, identical style/brightness).
    CGRect initRightBounds = CGRectMake(0, 0, kAppleFallbackSide, kAppleFallbackSide);
    _rightCircle = [[UIView alloc] initWithFrame:initRightBounds];
    _rightCircle.backgroundColor = UIColor.clearColor;
    _rightCircle.clipsToBounds = NO;
    _rightCircle.alpha = 1.0;
    [self addSubview:_rightCircle];

    _rightGlass = [[UIVisualEffectView alloc] initWithEffect:SGInteractiveGlassEffect()];
    _rightGlass.frame = initRightBounds;
    _rightGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _rightGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _rightGlass.backgroundColor = UIColor.clearColor;
    _rightGlass.contentView.backgroundColor = UIColor.clearColor;
    _rightGlass.alpha = 1.0;
    _rightGlass.contentView.clipsToBounds = YES;
    _rightGlass.userInteractionEnabled = YES;
    SGShapeGlass(_rightGlass, kAppleFallbackSide / 2.0, YES);
    [_rightCircle addSubview:_rightGlass];

    _rightIcon = [UIImageView new];
    _rightIcon.contentMode = UIViewContentModeScaleAspectFit;
    _rightIcon.userInteractionEnabled = NO;
    applyClearIconShadow(_rightIcon);
    [_rightGlass.contentView addSubview:_rightIcon];

    UITapGestureRecognizer *rightTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(rightCircleTapped)];
    rightTap.cancelsTouchesInView = NO;
    [_rightGlass addGestureRecognizer:rightTap];

    return self;
}

- (CGRect)expandedLeftPillRect {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat expSide = kAppleFallbackSide;
    CGFloat expMargin = kAppleFallbackMargin;
    // Anchor strictly ONCE from the live UIWindow's absolute physical bottom edge using the
    // native iOS 26 floating tab bar resting inset (20pt Face ID portrait / 14pt landscape /
    // 12pt non-Face-ID). Never subtract full 34pt safeAreaInsets on top of an already-inset
    // container, never drop to 0pt against the bezel, and never jump when Spotify's banner triggers.
    UIWindow *win = self.window ?: self.superview.window ?: sg_stockBar.window;
    CGFloat restBottom = floatingTabBarBottomRestInset(win);
    CGFloat expY;
    if (win && self.window == win) {
        CGRect selfInWin = [win convertRect:self.bounds fromView:self];
        if (CGRectGetMaxY(selfInWin) <= win.bounds.size.height + 2.0) {
            CGFloat localWinBottom = [self convertPoint:CGPointMake(0.0, win.bounds.size.height) fromView:win].y;
            expY = round(localWinBottom - restBottom - expSide);
        } else {
            // Spotify is sliding stockBar downward off-screen (e.g. full-screen push): ride along smoothly.
            expY = round(h - restBottom - expSide);
        }
    } else {
        expY = round(h - restBottom - expSide);
    }
    NSUInteger leftCount = MAX((NSUInteger)1, _leftSourceIndices.count);
    CGFloat maxLeftW = MAX(expSide, w - expMargin * 2.0 - (_rightSourceIndex != NSNotFound ? (expSide + 14.0) : 0.0));
    CGFloat pillW;
    if (leftCount == 1) {
        pillW = expSide;
    } else if (leftCount == 2) {
        pillW = MIN(maxLeftW, MAX(188.0, round(w * 0.50)));
    } else {
        pillW = MIN(maxLeftW, leftCount * 76.0 + 28.0);
    }
    return CGRectMake(expMargin, expY, pillW, expSide);
}

- (CGFloat)expandedHorizontalInset {
    return kAppleFallbackMargin;
}

- (CGFloat)compactY {
    CGRect p = [self expandedLeftPillRect];
    return round(p.origin.y + (p.size.height - kAppleCompactH) / 2.0);
}

- (CGRect)compactCenterSlot {
    CGFloat w = self.bounds.size.width;
    CGFloat leftEdge = kAppleCompactMargin + kAppleCompactH + kAppleCompactGap;
    CGFloat slotW = MAX(120.0, w - leftEdge * 2.0);
    return CGRectMake(leftEdge, [self compactY], slotW, kAppleCompactH);
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if ([super pointInside:point withEvent:event]) return YES;
    if (_leftCircle.userInteractionEnabled && !_leftCircle.hidden && CGRectContainsPoint(_leftCircle.frame, point)) return YES;
    if (_rightCircle.userInteractionEnabled && !_rightCircle.hidden && CGRectContainsPoint(_rightCircle.frame, point)) return YES;
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    BOOL inLeft = _leftCircle.userInteractionEnabled && !_leftCircle.hidden && CGRectContainsPoint(_leftCircle.frame, point);
    BOOL inRight = _rightCircle.userInteractionEnabled && !_rightCircle.hidden && CGRectContainsPoint(_rightCircle.frame, point);
    if (!inLeft && !inRight) {
        UIView *miniHit = SGRNowPlayingBarHitTest(self, point, event);
        if (miniHit) return miniHit;
        if (_scrollCollapsed) return nil;
    }
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self) ? nil : hit;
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

    // Exclude Create (+) in Apple Music style; place Your Library in the detached right circle,
    // and primary tabs (Home, Search) in the persistent left Clear Liquid Glass pill.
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

    BOOL structureChanged = (rightIdx != _rightSourceIndex) || ![newLeft isEqualToArray:_leftSourceIndices];
    BOOL selectionChanged = (selectedIndex != NSNotFound && selectedIndex != _selectedSourceIndex);
    _rightSourceIndex = rightIdx;
    _leftSourceIndices = newLeft;
    if (selectedIndex != NSNotFound) _selectedSourceIndex = selectedIndex;

    [self refreshCircleIcons];
    BOOL animating = [self isMorphAnimating];
    if (!animating && (structureChanged || selectionChanged)) {
        [self applyGeometryForCollapsed:_scrollCollapsed];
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

    NSUInteger leftCount = _leftSourceIndices.count;
    while (_expandedIcons.count > leftCount) {
        UIImageView *extra = _expandedIcons.lastObject;
        [extra removeFromSuperview];
        [_expandedIcons removeLastObject];
    }
    while (_expandedIcons.count < leftCount) {
        UIImageView *iv = [UIImageView new];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.userInteractionEnabled = NO;
        applyClearIconShadow(iv);
        [_leftGlass.contentView addSubview:iv];
        [_expandedIcons addObject:iv];
    }
    for (NSUInteger i = 0; i < leftCount; i++) {
        NSUInteger srcIdx = _leftSourceIndices[i].unsignedIntegerValue;
        BOOL isSel = (srcIdx == _selectedSourceIndex);
        UIImageView *iv = _expandedIcons[i];
        iv.image = [self iconForSourceIndex:srcIdx active:isSel];
        iv.tintColor = isSel ? accent : UIColor.whiteColor;
    }
}

#pragma mark - Slot math & gestures

- (NSUInteger)leftSlotForPointInGlass:(CGPoint)pt {
    NSUInteger count = _leftSourceIndices.count;
    if (count <= 1) return 0;
    CGFloat w = MAX(1.0, _leftGlass.bounds.size.width);
    CGFloat clamped = MAX(0.0, MIN(w - 0.01, pt.x));
    NSUInteger idx = (NSUInteger)floor((clamped / w) * (CGFloat)count);
    return MIN(idx, count - 1);
}

- (void)animateActivePillToCurrentState {
    if (SGRReduceMotion() || SGPowerIsThrottled() || SGAppIsBackgrounded()) {
        [self applyGeometryForCollapsed:_scrollCollapsed];
        return;
    }
    [_pillSlideAnim stopAnimation:YES];
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.80 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.32 timingParameters:timing];
    __weak typeof(self) weakSelf = self;
    [anim addAnimations:^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (strong && !strong->_inMorphAnim) {
            [strong applyGeometryForCollapsed:strong->_scrollCollapsed];
        }
    }];
    _pillSlideAnim = anim;
    [anim startAnimation];
}

- (void)selectLeftSlot:(NSUInteger)slot {
    if (_holdingHome || slot >= _leftSourceIndices.count) return;
    NSUInteger srcIdx = _leftSourceIndices[slot].unsignedIntegerValue;
    if (srcIdx >= _sources.count) return;
    SGPlayFeedback(SGFeedbackTab);
    _selectedSourceIndex = srcIdx;
    [self refreshCircleIcons];
    [self animateActivePillToCurrentState];
    forwardTap(_sources[srcIdx]);
    UIView *stockBar = self.stockBar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (stockBar) syncBar(stockBar);
    });
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    if (recognizer == _homeHold) {
        if (_scrollCollapsed || !_leftSourceIndices.count) return NO;
        NSUInteger slot = [self leftSlotForPointInGlass:[recognizer locationInView:_leftGlass]];
        NSUInteger srcIdx = _leftSourceIndices[slot].unsignedIntegerValue;
        return srcIdx < _sources.count && isHome(_sources[srcIdx], self.stockBar);
    }
    if (recognizer == _leftPan) {
        if (_scrollCollapsed || _leftSourceIndices.count < 2) return NO;
        CGPoint v = [_leftPan velocityInView:_leftGlass];
        return fabs(v.x) > fabs(v.y) * 0.9 && fabs(v.x) > 10.0;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    if (recognizer == _leftPan || other == _leftPan) return NO;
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

- (void)leftPillTapped:(UITapGestureRecognizer *)tap {
    if (_scrollCollapsed) {
        SGPlayFeedback(SGFeedbackTab);
        [self setScrollCollapsed:NO animated:YES];
        return;
    }
    NSUInteger slot = [self leftSlotForPointInGlass:[tap locationInView:_leftGlass]];
    [self selectLeftSlot:slot];
}

- (void)leftPillPanned:(UIPanGestureRecognizer *)pan {
    if (_scrollCollapsed || _leftSourceIndices.count < 2) return;
    CGPoint pt = [pan locationInView:_leftGlass];
    NSUInteger slot = [self leftSlotForPointInGlass:pt];
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        if (!_scrubbing || _scrubSlot != (NSInteger)slot) {
            if (_scrubbing) SGPlayFeedback(SGFeedbackTab);
            _scrubbing = YES;
            _scrubSlot = (NSInteger)slot;
            NSUInteger srcIdx = _leftSourceIndices[slot].unsignedIntegerValue;
            _selectedSourceIndex = srcIdx;
            [self refreshCircleIcons];
            [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
                [self applyGeometryForCollapsed:NO];
                self->_activePill.transform = CGAffineTransformMakeScale(1.04, 1.04);
            } completion:nil];
        }
        return;
    }
    BOOL commit = (pan.state == UIGestureRecognizerStateEnded);
    NSUInteger finalSlot = _scrubSlot >= 0 ? (NSUInteger)_scrubSlot : slot;
    _scrubbing = NO;
    _scrubSlot = -1;
    [UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self->_activePill.transform = CGAffineTransformIdentity;
    } completion:nil];
    if (commit && finalSlot < _leftSourceIndices.count) {
        [self selectLeftSlot:finalSlot];
    }
}

- (void)rightCircleTapped {
    if (_rightSourceIndex == NSNotFound || _rightSourceIndex >= _sources.count) return;
    SGPlayFeedback(SGFeedbackTab);
    _selectedSourceIndex = _rightSourceIndex;
    [self refreshCircleIcons];
    [self animateActivePillToCurrentState];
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
    UIViewController *container = containerOf(self.stockBar ?: sg_stockBar);
    if (container) syncBottomProgressiveBlur(container, collapsed);
}

- (void)applyGeometryForCollapsed:(BOOL)collapsed {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 120 || h < 40) return;

    CGRect expandedPill = [self expandedLeftPillRect];
    CGFloat expSide = expandedPill.size.height;
    CGFloat expY = expandedPill.origin.y;
    CGFloat expMargin = expandedPill.origin.x;
    CGFloat cmpY = round(expY + (expSide - kAppleCompactH) / 2.0);

    // 1) Single persistent left Clear Liquid Glass capsule (_leftCircle / _leftGlass).
    // Stays alpha = 1.0 & hidden = NO forever; _leftGlass resizes cleanly via autoresizingMask.
    if (!CGAffineTransformIsIdentity(_leftCircle.transform)) _leftCircle.transform = CGAffineTransformIdentity;
    CGRect leftTargetFrame = collapsed
        ? CGRectMake(kAppleCompactMargin, cmpY, kAppleCompactH, kAppleCompactH)
        : expandedPill;
    if (!CGRectEqualToRect(_leftCircle.frame, leftTargetFrame)) {
        _leftCircle.frame = leftTargetFrame;
    }

    // Active-tab highlight capsule + icons inside _leftGlass.contentView.
    CGPoint compactCenter = CGPointMake(kAppleCompactH / 2.0, kAppleCompactH / 2.0);
    NSUInteger leftCount = MAX((NSUInteger)1, _leftSourceIndices.count);
    NSUInteger focalSlot = 0;
    BOOL hasActiveLeftTab = NO;
    for (NSUInteger i = 0; i < _leftSourceIndices.count; i++) {
        if (_leftSourceIndices[i].unsignedIntegerValue == _selectedSourceIndex) {
            focalSlot = i;
            hasActiveLeftTab = YES;
            break;
        }
    }
    CGFloat focalRatio = ((CGFloat)focalSlot + 0.5) / (CGFloat)leftCount;

    CGFloat pillH = MAX(42.0, expandedPill.size.height - 10.0);
    CGFloat slotW = expandedPill.size.width / (CGFloat)leftCount;
    CGFloat pillW = MAX(pillH, MIN(slotW - 10.0, 96.0));
    CGRect activePillBounds = collapsed
        ? CGRectMake(0, 0, kAppleCompactH - 8.0, kAppleCompactH - 8.0)
        : CGRectMake(0, 0, pillW, pillH);
    CGPoint activePillCenter = collapsed
        ? compactCenter
        : CGPointMake(round(expandedPill.size.width * focalRatio), expandedPill.size.height / 2.0);
    _activePill.bounds = activePillBounds;
    _activePill.center = activePillCenter;
    _activePill.layer.cornerRadius = activePillBounds.size.height / 2.0;
    _activePill.alpha = (collapsed || !hasActiveLeftTab) ? 0.0 : 1.0;

    // Constant 24x24 icon bounds across compact/expanded so glyphs never reshape or blur mid-spring.
    static const CGFloat kTabIconSide = 24.0;
    CGRect fixedIconBounds = CGRectMake(0, 0, kTabIconSide, kTabIconSide);
    if (!CGRectEqualToRect(_compactLeftIcon.bounds, fixedIconBounds)) _compactLeftIcon.bounds = fixedIconBounds;
    CGPoint leftIconCenter = collapsed
        ? compactCenter
        : CGPointMake(round(expandedPill.size.width * focalRatio), expandedPill.size.height / 2.0);
    if (!CGPointEqualToPoint(_compactLeftIcon.center, leftIconCenter)) _compactLeftIcon.center = leftIconCenter;
    _compactLeftIcon.alpha = collapsed ? 1.0 : 0.0;
    if (!CGAffineTransformIsIdentity(_compactLeftIcon.transform)) _compactLeftIcon.transform = CGAffineTransformIdentity;

    NSUInteger iconCount = _expandedIcons.count;
    for (NSUInteger i = 0; i < iconCount; i++) {
        UIImageView *iv = _expandedIcons[i];
        CGFloat ratio = ((CGFloat)i + 0.5) / (CGFloat)MAX((NSUInteger)1, iconCount);
        if (!CGRectEqualToRect(iv.bounds, fixedIconBounds)) iv.bounds = fixedIconBounds;
        CGPoint ic = collapsed
            ? compactCenter
            : CGPointMake(round(expandedPill.size.width * ratio), expandedPill.size.height / 2.0);
        if (!CGPointEqualToPoint(iv.center, ic)) iv.center = ic;
        iv.alpha = collapsed ? 0.0 : 1.0;
        if (!CGAffineTransformIsIdentity(iv.transform)) iv.transform = CGAffineTransformIdentity;
    }

    // 2) Single persistent right interactive Clear Liquid Glass circle (Your Library, ALWAYS alpha = 1.0).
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

- (void)layoutSubviews {
    [super layoutSubviews];
    if ([self isMorphAnimating]) return;
    [self applyGeometryForCollapsed:_scrollCollapsed];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && ![self isMorphAnimating]) {
        [self applyGeometryForCollapsed:_scrollCollapsed];
        [self updateBottomBackdropForCollapsed:_scrollCollapsed];
        SGRNowPlayingBarFinishCoordinatedState(_scrollCollapsed);
    }
}

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    if (self.window && ![self isMorphAnimating]) {
        [self applyGeometryForCollapsed:_scrollCollapsed];
        [self updateBottomBackdropForCollapsed:_scrollCollapsed];
        SGRNowPlayingBarFinishCoordinatedState(_scrollCollapsed);
    }
}

// Interruptible Apple Music spring (0.36s, damping 0.90) operating strictly on frame/bounds of the
// ONE persistent left Clear Liquid Glass capsule and ONE persistent right glass circle (always alpha = 1.0).
// Zero view swaps, zero effect reassignments, and zero capsule/glass pops in completion:.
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
        [self applyGeometryForCollapsed:collapsed];
        [self updateBottomBackdropForCollapsed:collapsed];
        SGRNowPlayingBarFinishCoordinatedState(collapsed);
        return;
    }

    if (_morphAnim && _morphAnim.state == UIViewAnimatingStateActive) {
        if (_animTargetContracted == collapsed) return;
        _animTargetContracted = collapsed;
        _scrollCollapsed = collapsed;
        [_morphAnim pauseAnimation];
        _morphAnim.reversed = !_morphAnim.reversed;
        UISpringTimingParameters *revTiming = [[UISpringTimingParameters alloc] initWithDampingRatio:0.90 initialVelocity:CGVectorMake(0, 0)];
        [_morphAnim continueAnimationWithTimingParameters:revTiming durationFactor:0.80];
        return;
    }

    if (_scrollCollapsed == collapsed) return;
    [self refreshCircleIcons];

    BOOL fromCollapsed = _scrollCollapsed;
    _scrollCollapsed = collapsed;
    _animTargetContracted = collapsed;

    [UIView performWithoutAnimation:^{
        self->_inMorphAnim = YES;
        [self applyGeometryForCollapsed:fromCollapsed];
        [self layoutIfNeeded];
    }];

    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.90 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.36 timingParameters:timing];
    __weak typeof(self) weakSelf = self;
    [anim addAnimations:^{
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong) return;
        [strong applyGeometryForCollapsed:collapsed];
        [strong updateBottomBackdropForCollapsed:collapsed];
        SGRNowPlayingBarApplyCoordinatedState(collapsed);
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        __strong typeof(weakSelf) strong = weakSelf;
        if (!strong || strong->_morphAnim != anim) return;
        BOOL finalState = strong->_animTargetContracted;
        strong->_morphAnim = nil;
        strong->_inMorphAnim = NO;
        strong->_scrollCollapsed = finalState;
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

CGRect SGRTabBarExpandedPillFrameIn(UIView *targetView) {
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (!apple || !apple.window || !targetView || apple.bounds.size.width < 120) return CGRectNull;
    return [targetView convertRect:[apple expandedLeftPillRect] fromView:apple];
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
- (void)didMoveToWindow {
    [super didMoveToWindow];
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (self.window && apple && apple.superview == self && ![apple isMorphAnimating]) {
        [apple setNeedsLayout];
        [apple layoutIfNeeded];
        [apple updateBottomBackdropForCollapsed:apple.scrollCollapsed];
        SGRNowPlayingBarFinishCoordinatedState(apple.scrollCollapsed);
    }
}
- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (self.window && apple && apple.superview == self && ![apple isMorphAnimating]) {
        [apple setNeedsLayout];
        [apple layoutIfNeeded];
        [apple updateBottomBackdropForCollapsed:apple.scrollCollapsed];
        SGRNowPlayingBarFinishCoordinatedState(apple.scrollCollapsed);
    }
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if ([super pointInside:point withEvent:event]) return YES;
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (apple && !apple.hidden && apple.superview == self) {
        CGPoint p = [apple convertPoint:point fromView:self];
        if ([apple pointInside:p withEvent:event]) return YES;
    }
    return NO;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    SGRAppleTabBar *apple = sg_liveAppleBar;
    if (apple && !apple.hidden && apple.superview == self) {
        CGPoint p = [apple convertPoint:point fromView:self];
        UIView *hit = [apple hitTest:p withEvent:event];
        if (hit) return hit;
        if (apple.scrollCollapsed) return nil;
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
    // Skip room recalculation if a home-indicator window transiently reports 0 safe-area during sheet dismissal.
    if (container.view.window.safeAreaInsets.bottom <= 0.5 && sg_lastStableWindowSafeBottom >= 20.0) return;
    UIEdgeInsets extra = container.additionalSafeAreaInsets;
    CGFloat inset = container.view.safeAreaInsets.bottom - extra.bottom;
    // Never let a suppressed banner or transient safe-area drop cause makeRoom to inject bogus
    // extra bottom inset that pushes Spotify's NowPlayingBarContainer upward.
    CGFloat effectiveInset = MAX(inset, effectiveWindowSafeBottom(container.view.window));
    CGFloat height = glassHeight(bar, stockBar);
    // Spotify's regular width bar is a fixed 76 pt that ignores the inset.
    BOOL compact = container.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassCompact;
    CGFloat room = compact ? MAX(0, ceil(height - kStockRow - effectiveInset)) : 0;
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
    if (!appleStyle) upgradeTabBarPlatterToRegularGlass(bar);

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
    stockBar.clipsToBounds = NO;
    host.clipsToBounds = NO;
    logBarOnce(bar);
    UIViewController *container = containerOf(stockBar);
    suppressTabBarContainerCurtains(container);
    makeRoom(container);
    if (appleStyle && apple && !apple.hidden && ![apple isMorphAnimating]) {
        SGRNowPlayingBarFinishCoordinatedState(apple.scrollCollapsed);
    }
    if (container) syncBottomProgressiveBlur(container, sg_liveAppleBar ? sg_liveAppleBar.scrollCollapsed : NO);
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
    if (SGRUsesAppleMusicBars() && apple && !apple.hidden && [apple isDescendantOfView:(UIView *)self]) {
        CGPoint p = [apple convertPoint:point fromView:(UIView *)self];
        if ([apple pointInside:p withEvent:event]) return YES;
        if (apple.scrollCollapsed && SGRNowPlayingBarHitTest(apple, p, event) != nil) return YES;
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
- (void)viewDidLayoutSubviews {
    %orig;
    suppressTabBarContainerCurtains((UIViewController *)self);
    syncBottomProgressiveBlur((UIViewController *)self, sg_liveAppleBar ? sg_liveAppleBar.scrollCollapsed : NO);
}
- (void)setSelectedViewController:(UIViewController *)controller {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *bar = sg_stockBar;
        if (bar) syncBar(bar);
    });
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    UIView *bar = sg_stockBar;
    if (bar && bar.window) syncBar(bar);
    suppressTabBarContainerCurtains((UIViewController *)self);
    SGRAppleTabBar *apple = sg_liveAppleBar;
    BOOL collapsed = apple ? apple.scrollCollapsed : NO;
    syncBottomProgressiveBlur((UIViewController *)self, collapsed);
    if (apple && !apple.hidden && ![apple isMorphAnimating]) {
        [apple setNeedsLayout];
        [apple layoutIfNeeded];
        SGRNowPlayingBarFinishCoordinatedState(collapsed);
    }
}
// The message bar coming or going changes the view's safe area before Spotify lays the bar out for it,
// so the room follows in that same pass, and inside the message bar's animation.
- (void)viewSafeAreaInsetsDidChange {
    %orig;
    suppressTabBarContainerCurtains((UIViewController *)self);
    SGRAppleTabBar *apple = sg_liveAppleBar;
    BOOL collapsed = apple ? apple.scrollCollapsed : NO;
    syncBottomProgressiveBlur((UIViewController *)self, collapsed);
    makeRoom((UIViewController *)self);
    if (apple && !apple.hidden && ![apple isMorphAnimating]) {
        [apple setNeedsLayout];
        [apple layoutIfNeeded];
        SGRNowPlayingBarFinishCoordinatedState(collapsed);
    }
}
%end

// Re-apply bottom safe-area geometry cleanly after any modal/sheet dismissal so the floating Tab Bar
// never remains stuck flush against the bottom edge after a transient 0pt inset pass.
%hook UIViewController
- (void)dismissViewControllerAnimated:(BOOL)flag completion:(void (^)(void))completion {
    void (^wrapped)(void) = ^{
        if (completion) completion();
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *bar = sg_stockBar;
            if (!bar || !bar.window) return;
            syncBar(bar);
            SGRAppleTabBar *apple = sg_liveAppleBar;
            if (apple && !apple.hidden && ![apple isMorphAnimating]) {
                [apple setNeedsLayout];
                [apple layoutIfNeeded];
                [apple updateBottomBackdropForCollapsed:apple.scrollCollapsed];
                SGRNowPlayingBarFinishCoordinatedState(apple.scrollCollapsed);
            }
        });
    };
    %orig(flag, wrapped);
}
%end

// Permanently suppress Spotify's bottom TabBarGradientView & TabBarBlurView curtains so content
// scrolling behind the Clear Liquid Glass Tab Bar & Mini Player stays vivid instead of fading to #000000.
%group SGRTabBarGradientCurtainHook
%hook _TtC23NavigationUI_TabBarImpl18TabBarGradientView
- (void)didMoveToWindow {
    %orig;
    suppressTabBarCurtainView((UIView *)self);
}
- (void)layoutSubviews {
    %orig;
    suppressTabBarCurtainView((UIView *)self);
}
- (void)setHidden:(BOOL)hidden {
    (void)hidden;
    %orig(YES);
}
- (void)setAlpha:(CGFloat)alpha {
    (void)alpha;
    %orig(0.0);
}
%end
%end

%group SGRTabBarBlurCurtainHook
%hook _TtC23NavigationUI_TabBarImpl14TabBarBlurView
- (void)didMoveToWindow {
    %orig;
    suppressTabBarCurtainView((UIView *)self);
}
- (void)layoutSubviews {
    %orig;
    suppressTabBarCurtainView((UIView *)self);
}
- (void)setHidden:(BOOL)hidden {
    (void)hidden;
    %orig(YES);
}
- (void)setAlpha:(CGFloat)alpha {
    (void)alpha;
    %orig(0.0);
}
%end
%end

%group SGRNativeTabBarCurtainHook
%hook _TtC23NavigationUI_TabBarImpl21NativeTabBarContainer
- (void)viewDidLayoutSubviews {
    %orig;
    suppressTabBarContainerCurtains((UIViewController *)self);
    syncBottomProgressiveBlur((UIViewController *)self, sg_liveAppleBar ? sg_liveAppleBar.scrollCollapsed : NO);
}
%end
%end

// Collapse Spotify's bottom black LimitedExperienceIndicatorBar ("Slow connection", "Offline", etc.)
// to strictly 0.0pt Auto Layout height (deactivating barHeightConstraint and pinning height == 0 at
// UILayoutPriorityRequired) so RootViewController never shrinks MainUIContainer or leaves a black
// bottom strip, while observing its live UILabels & constraint via KVO to mirror the exact real text
// into Prism's floating Liquid Glass pill above the controls.
%group SGRLimitedIndicatorBarHook
%hook _TtC44LimitedExperienceIndicator_MessageBarRuntime29LimitedExperienceIndicatorBar
- (void)didMoveToWindow {
    %orig;
    suppressLimitedIndicatorBar((UIView *)self);
}
- (void)updateConstraints {
    %orig;
    suppressLimitedIndicatorBar((UIView *)self);
}
- (void)layoutSubviews {
    %orig;
    suppressLimitedIndicatorBar((UIView *)self);
}
- (void)safeAreaInsetsDidChange {
    %orig;
    suppressLimitedIndicatorBar((UIView *)self);
}
- (void)setFrame:(CGRect)frame {
    frame.size.height = 0.0;
    %orig(frame);
}
- (void)setBounds:(CGRect)bounds {
    bounds.size.height = 0.0;
    %orig(bounds);
}
- (void)setHidden:(BOOL)hidden {
    (void)hidden;
    %orig(NO);
}
- (void)setAlpha:(CGFloat)alpha {
    (void)alpha;
    %orig(0.0);
}
%end
%end

%group SGRMessageBarModelHook
%hook _TtC44LimitedExperienceIndicator_MessageBarRuntime15MessageBarModel
- (void)presentMessageBarItem:(id)item animated:(BOOL)animated {
    %orig;
    if (!item) return;
    if (!sg_activeMessageBarItems) sg_activeMessageBarItems = [NSMutableArray array];
    [sg_activeMessageBarItems removeObject:item];
    [sg_activeMessageBarItems addObject:item];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sg_limitedIndicatorBar) {
            suppressLimitedIndicatorBar(sg_limitedIndicatorBar);
        } else {
            reconcileLiveConnectionBannerState(nil, animated);
        }
    });
}
- (void)dismissMessageBarItem:(id)item animated:(BOOL)animated {
    %orig;
    if (item && sg_activeMessageBarItems) {
        [sg_activeMessageBarItems removeObject:item];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sg_limitedIndicatorBar) {
            suppressLimitedIndicatorBar(sg_limitedIndicatorBar);
        } else {
            reconcileLiveConnectionBannerState(nil, animated);
        }
    });
}
- (void)messageBarItemDidChange:(id)item {
    %orig;
    (void)item;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sg_limitedIndicatorBar) {
            suppressLimitedIndicatorBar(sg_limitedIndicatorBar);
        } else {
            reconcileLiveConnectionBannerState(nil, YES);
        }
    });
}
%end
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
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIApplicationDidEnterBackgroundNotification, UIApplicationDidBecomeActiveNotification]) {
        [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            UIView *bar = sg_stockBar;
            if (bar && bar.window && [note.name isEqualToString:UIApplicationDidBecomeActiveNotification]) {
                syncBar(bar);
            }
            UIViewController *container = bar ? containerOf(bar) : nil;
            SGRAppleTabBar *apple = sg_liveAppleBar;
            BOOL collapsed = apple ? apple.scrollCollapsed : NO;
            if (container) syncBottomProgressiveBlur(container, collapsed);
            if (apple && apple.window && !apple.hidden && ![apple isMorphAnimating]) {
                [apple setNeedsLayout];
                [apple layoutIfNeeded];
                SGRNowPlayingBarFinishCoordinatedState(collapsed);
            }
        }];
    }
    if (objc_getClass("_TtC23NavigationUI_TabBarImpl18TabBarGradientView")) {
        %init(SGRTabBarGradientCurtainHook);
    }
    if (objc_getClass("_TtC23NavigationUI_TabBarImpl14TabBarBlurView")) {
        %init(SGRTabBarBlurCurtainHook);
    }
    if (objc_getClass("_TtC23NavigationUI_TabBarImpl21NativeTabBarContainer")) {
        %init(SGRNativeTabBarCurtainHook);
    }
    if (objc_getClass("_TtC44LimitedExperienceIndicator_MessageBarRuntime29LimitedExperienceIndicatorBar")) {
        %init(SGRLimitedIndicatorBarHook);
    }
    if (objc_getClass("_TtC44LimitedExperienceIndicator_MessageBarRuntime15MessageBarModel")) {
        %init(SGRMessageBarModelHook);
    }
    SGRequireClasses(@[
        @"_TtC23NavigationUI_TabBarImpl10TabBarView",
        @"_TtC23NavigationUI_TabBarImpl21TabBarItemElementView",
        @"_TtC25CreateMenu_TabBarItemImpl24CreateMenuTabBarItemView",
        @"_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl",
    ]);
}

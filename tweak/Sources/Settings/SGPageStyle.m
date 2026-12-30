#import <objc/runtime.h>
#import "SGPageStyle.h"
#import "Core/SGCore.h"

static UIFont *sg_titleFont, *sg_subtitleFont;

UIColor *SGGrey(void) { return [UIColor colorWithWhite:0xB3 / 255.0 alpha:1]; }
UIFont *SGTitleFont(void) { return sg_titleFont ?: [UIFont systemFontOfSize:13 weight:UIFontWeightBold]; }
UIFont *SGSubtitleFont(void) { return sg_subtitleFont ?: [UIFont systemFontOfSize:11]; }

UIImageView *SGSymbolView(NSString *name, CGFloat size, UIImageSymbolWeight weight, CGFloat box) {
    UIImage *image = [UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:size weight:weight]];
    UIImageView *view = [[UIImageView alloc] initWithImage:image];
    view.tintColor = UIColor.whiteColor;
    view.contentMode = UIViewContentModeCenter;
    view.frame = CGRectMake(0, 0, box, box);
    return view;
}

// A grey note in a wrapper view, for the table header and footer.
UIView *SGNote(NSString *text) {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = SGSubtitleFont();
    label.textColor = SGGrey();
    label.numberOfLines = 0;
    UIView *wrapper = [UIView new];
    [wrapper addSubview:label];
    return wrapper;
}

// Header and footer views keep the height they are given, so size them to their text. Only the
// size is compared: the table moves the footer's origin itself, and reassigning on that would
// loop forever.
void SGFitNote(UITableView *table, UIView *wrapper, CGFloat top, CGFloat bottom) {
    UILabel *label = wrapper.subviews.firstObject;
    CGFloat inset = table.layoutMargins.left;
    CGFloat width = table.bounds.size.width - 2 * inset;
    CGFloat height = ceil([label sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height);
    label.frame = CGRectMake(inset, top, width, height);
    CGSize size = CGSizeMake(table.bounds.size.width, top + height + bottom);
    if (CGSizeEqualToSize(wrapper.bounds.size, size)) return;
    wrapper.frame = (CGRect){wrapper.frame.origin, size};
    if (wrapper == table.tableHeaderView) table.tableHeaderView = wrapper;
    else table.tableFooterView = wrapper;
}

static CGFloat topBarHeight(UITableView *table) {
    UIWindow *window = table.window;
    if (!window || !table.superview) return 0;
    UIViewController *vc = nil;
    for (UIResponder *r = table.nextResponder; r; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) {
            vc = (UIViewController *)r;
            break;
        }
    }
    UINavigationController *nav = vc.navigationController;
    if (!nav || nav.navigationBarHidden) return 0;
    UINavigationBar *bar = nav.navigationBar;
    if (!bar || !bar.window || bar.hidden || bar.alpha <= 0.01 || bar.bounds.size.height <= 0) return 0;
    CGFloat barMaxY = CGRectGetMaxY(SGFrameIn(bar, window));
    CGFloat tableMinY = CGRectGetMinY(SGFrameIn(table, window));
    return MAX(0, ceil(barMaxY - tableMinY - table.safeAreaInsets.top));
}

static __weak UIView *sg_cachedTabBar;
static __weak UIView *sg_cachedNPBar;
static __weak UIWindow *sg_cachedBarsWindow;

static CGFloat barsHeight(UIView *view) {
    UIWindow *window = view.window;
    if (!window) return 0;
    if (sg_cachedBarsWindow != window || (!sg_cachedTabBar && !sg_cachedNPBar)) {
        sg_cachedBarsWindow = window;
        sg_cachedTabBar = nil;
        sg_cachedNPBar = nil;
        SGForEachView(window, ^(UIView *v) {
            NSString *name = NSStringFromClass(v.class);
            if (!sg_cachedTabBar && [name isEqualToString:@"_TtC23NavigationUI_TabBarImpl10TabBarView"]) {
                sg_cachedTabBar = v;
            } else if (!sg_cachedNPBar && [name containsString:@"NowPlaying_BarPageImpl"]) {
                sg_cachedNPBar = v;
            }
        });
    }
    CGFloat top = window.bounds.size.height;
    for (UIView *v in @[sg_cachedTabBar ?: NSNull.null, sg_cachedNPBar ?: NSNull.null]) {
        if (![v isKindOfClass:UIView.class] || !v.window || v.hidden || v.alpha == 0 || v.bounds.size.height == 0) continue;
        top = MIN(top, SGFrameIn(v, window).origin.y);
    }
    return window.bounds.size.height - top;
}

void SGApplyTopScrollEdgeEffect(UIScrollView *scrollView) {
    if (!scrollView) return;
    if (@available(iOS 26.0, *)) {
        static char kTopEdgeAppliedKey;
        UIScrollEdgeEffect *top = scrollView.topEdgeEffect;
        UIScrollEdgeEffect *bottom = scrollView.bottomEdgeEffect;
        BOOL softBottom = SGRedesignedUI();
        UIScrollEdgeEffectStyle *soft = UIScrollEdgeEffectStyle.softStyle;
        id applied = objc_getAssociatedObject(scrollView, &kTopEdgeAppliedKey);
        if (applied && top.style == applied && !top.hidden &&
            (!softBottom || (!bottom.hidden && (bottom.style == soft || [bottom.style isEqual:soft])))) return;
        if (top.hidden) top.hidden = NO;
        if (top.style != soft && ![top.style isEqual:soft]) {
            top.style = soft;
        }
        if (softBottom) {
            if (bottom.hidden) bottom.hidden = NO;
            if (bottom.style != soft && ![bottom.style isEqual:soft]) {
                bottom.style = soft;
            }
        }
        objc_setAssociatedObject(scrollView, &kTopEdgeAppliedKey, top.style, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

// Spotify's SPNavigationBar (54pt Liquid Glass top bar) and the floating Now Playing + Tab bars are not
// always reflected in UIKit's safeAreaInsets on plain UITableViewController pages, so inset both ends cleanly.
void SGInsetForBars(UITableView *table) {
    SGApplyTopScrollEdgeEffect(table);
    CGFloat top = topBarHeight(table);
    CGFloat bottom = MAX(0, barsHeight(table) - table.safeAreaInsets.bottom);
    UIEdgeInsets current = table.contentInset;
    if (fabs(current.top - top) < 0.5 && fabs(current.bottom - bottom) < 0.5) return;

    CGFloat oldRestY = -(table.safeAreaInsets.top + current.top);
    BOOL wasAtTop = !table.isDragging && !table.isDecelerating && (table.contentOffset.y <= oldRestY + 2.0);

    UIEdgeInsets inset = current;
    inset.top = top;
    inset.bottom = bottom;
    table.contentInset = inset;
    table.verticalScrollIndicatorInsets = inset;

    if (wasAtTop && fabs(current.top - top) >= 0.5) {
        CGFloat newRestY = -table.adjustedContentInset.top;
        if (fabs(table.contentOffset.y - newRestY) > 0.5) {
            table.contentOffset = CGPointMake(table.contentOffset.x, newRestY);
        }
    }
}

// The pages follow the running look's black and accent colour, read here by their keys so the page
// framework depends on no layer: the native look's AMOLED switch and accent (Native/Appearance), or the
// redesign's accent (Redesigned/Kit/SGRAccent.h), which is always black.
static NSString *const kAmoledKey = @"spotifyglass.amoled";
static NSString *const kAccentKey = @"spotifyglass.accent";
static NSString *const kRedesignAccentKey = @"spotifyglass.redesign.accent";

static UIColor *lookAccent(void) {
    NSInteger rgb = SGInt(SGRedesignedUI() ? kRedesignAccentKey : kAccentKey, -1);
    if (rgb < 0 || rgb > 0xFFFFFF) return nil;
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0 green:((rgb >> 8) & 0xFF) / 255.0 blue:(rgb & 0xFF) / 255.0 alpha:1];
}

static BOOL lookBlack(void) {
    return SGRedesignedUI() || SGFlag(kAmoledKey, NO);
}

UIColor *SGGreen(void) { return lookAccent() ?: [UIColor colorWithRed:0x1E / 255.0 green:0xD7 / 255.0 blue:0x60 / 255.0 alpha:1]; }
UIColor *SGRed(void) { return [UIColor colorWithRed:0xF1 / 255.0 green:0x5E / 255.0 blue:0x6B / 255.0 alpha:1]; }
UIColor *SGPageBackground(void) { return lookBlack() ? UIColor.blackColor : [UIColor colorWithWhite:0x12 / 255.0 alpha:1]; }
// Spotify's own elevated grey on its dark grey; iOS's own card grey on the AMOLED black.
UIColor *SGCardBackground(void) { return [UIColor colorWithWhite:(lookBlack() ? 0x1C : 0x2A) / 255.0 alpha:1]; }

static UIColor *badgeRGB(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:1.0];
}

UIColor *SGBadgeColorForSymbol(NSString *symbol, NSString *title) {
    NSString *s = symbol ?: @"";
    NSString *t = title.lowercaseString ?: @"";

    // Explicit semantic matches by symbol / category name (Apple Settings palette)
    if ([s hasPrefix:@"play"] || [t containsString:@"player"] || [t containsString:@"now playing"]) return badgeRGB(0xFF2D55); // pink/red
    if ([s containsString:@"quote.bubble"] || [t containsString:@"lyric"]) return badgeRGB(0xFF9500); // amber/orange
    if ([s containsString:@"square.stack"] || [s containsString:@"opticaldisc"] || [t containsString:@"album"]) return badgeRGB(0x30D158); // green
    if ([s containsString:@"music.mic"] || [s containsString:@"person.crop"] || [t containsString:@"artist"]) return badgeRGB(0x32ADE6); // cyan
    if ([s containsString:@"music.note.list"] || [s containsString:@"list.bullet"] || [t containsString:@"playlist"] || [t containsString:@"queue"]) return badgeRGB(0xE6B800); // warm gold/yellow (high contrast with white glyph)
    if ([s containsString:@"antenna"] || [t containsString:@"podcast"]) return badgeRGB(0x0A84FF); // blue
    if ([s hasPrefix:@"house"] || [t containsString:@"home"]) return badgeRGB(0xAC8E68); // warm tan/brown
    if ([s containsString:@"magnifyingglass"] || [t containsString:@"search"]) return badgeRGB(0x636366); // slate gray
    if ([s containsString:@"books.vertical"] || [t containsString:@"library"]) return badgeRGB(0xFF6961); // coral
    if ([s hasPrefix:@"folder"] || [t containsString:@"local file"]) return badgeRGB(0x5856D6); // indigo
    if ([s containsString:@"battery"] || [s containsString:@"bolt"] || [t containsString:@"power"]) return badgeRGB(0x34C759); // green
    if ([s containsString:@"textformat"] || [t containsString:@"typography"] || [t containsString:@"font"]) return badgeRGB(0x5E5CE6); // indigo
    if ([s containsString:@"gauge"] || [s containsString:@"stethoscope"] || [t containsString:@"diagnostic"] || [t containsString:@"monitor"]) return badgeRGB(0x30B0C7); // teal
    if ([s containsString:@"externaldrive"] || [s containsString:@"internaldrive"] || [t containsString:@"storage"] || [t containsString:@"cache"]) return badgeRGB(0x636366); // slate
    if ([s containsString:@"exclamationmark.bubble"] || [s containsString:@"doc.text.magnifyingglass"] || [t containsString:@"crash"]) return badgeRGB(0xFF453A); // red
    if ([s containsString:@"globe"] || [t containsString:@"translation"]) return badgeRGB(0x0A84FF); // blue
    if ([s containsString:@"paintbrush"] || [s containsString:@"paintpalette"] || [s containsString:@"sparkles"] || [s containsString:@"app.badge"] || [s containsString:@"app.dashed"] || [t containsString:@"appearance"] || [t containsString:@"accent"] || [t containsString:@"icon"]) return badgeRGB(0xAF52DE); // purple
    if ([s containsString:@"waveform"] || [s containsString:@"slider.vertical"] || [s containsString:@"iphone.radiowaves"] || [t containsString:@"audio"] || [t containsString:@"haptic"] || [t containsString:@"vibration"]) return badgeRGB(0xBF5AF2); // pink-indigo
    if ([s containsString:@"arrow.up.arrow.down"] || [s containsString:@"square.and.arrow"] || [t containsString:@"backup"] || [t containsString:@"restore"] || [t containsString:@"export"] || [t containsString:@"import"]) return badgeRGB(0x30B0C7); // teal
    if ([s containsString:@"dock.rectangle"] || [t containsString:@"navbar"] || [t containsString:@"tab"]) return badgeRGB(0x0A84FF); // iOS blue
    if ([s containsString:@"platter"] || [s containsString:@"lock"] || [t containsString:@"live activity"]) return badgeRGB(0xFF375F); // rose-pink
    if ([s containsString:@"hand.raised"] || [t containsString:@"privacy"]) return badgeRGB(0x0A84FF); // privacy blue
    if ([s containsString:@"hand.tap"] || [t containsString:@"gesture"]) return badgeRGB(0x5E5CE6); // indigo
    if ([s containsString:@"testtube"] || [t containsString:@"labs"]) return badgeRGB(0x30D158); // emerald
    if ([s hasPrefix:@"flag"] || [t containsString:@"flag"]) return badgeRGB(0xFF9F0A); // orange
    if ([s containsString:@"info.circle"] || [t containsString:@"about"]) return badgeRGB(0x636366); // slate gray
    if ([s containsString:@"heart"] || [s containsString:@"cup"]) return badgeRGB(0xFF375F); // crimson
    return badgeRGB(0x5E5CE6); // clean indigo fallback
}

// Renders a 29x29pt continuous rounded-square badge (7pt corner radius) with subtle vertical depth
// and a crisp centered white SF Symbol, cached in memory.
UIImage *SGBadgeImage(NSString *symbol, UIColor *tint) {
    if (!symbol.length) return nil;
    UIColor *base = tint ?: SGBadgeColorForSymbol(symbol, nil);
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 128;
    });
    CGFloat r = 0, g = 0, b = 0, a = 1;
    [base getRed:&r green:&g blue:&b alpha:&a];
    NSString *key = [NSString stringWithFormat:@"%@|%.2f,%.2f,%.2f", symbol, r, g, b];
    UIImage *hit = [cache objectForKey:key];
    if (hit) return hit;

    CGSize size = CGSizeMake(29, 29);
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    UIImage *glyph = [[UIImage systemImageNamed:symbol withConfiguration:config]
                      imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIImage *tile = [[[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGRect rect = CGRectMake(0, 0, size.width, size.height);
        UIBezierPath *squircle = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:7.0];
        [squircle addClip];

        // Subtle iOS Settings vertical gradient: slightly brighter top highlight into rich saturated fill.
        UIColor *top = [UIColor colorWithRed:MIN(1, r + 0.08) green:MIN(1, g + 0.08) blue:MIN(1, b + 0.08) alpha:1];
        UIColor *bottom = [UIColor colorWithRed:MAX(0, r - 0.06) green:MAX(0, g - 0.06) blue:MAX(0, b - 0.06) alpha:1];
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        NSArray *colors = @[(id)top.CGColor, (id)bottom.CGColor];
        CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, NULL);
        CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(0, size.height), 0);
        CGGradientRelease(grad);
        CGColorSpaceRelease(cs);

        // Crisp 0.5pt inner top bevel rim.
        [[UIColor colorWithWhite:1 alpha:0.20] setStroke];
        UIBezierPath *rim = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(rect, 0.25, 0.25) cornerRadius:6.75];
        rim.lineWidth = 0.5;
        [rim stroke];

        if (glyph) {
            CGSize gs = glyph.size;
            CGFloat maxSide = 18.0;
            if (gs.width > maxSide || gs.height > maxSide) {
                CGFloat scale = maxSide / MAX(gs.width, gs.height);
                gs = CGSizeMake(gs.width * scale, gs.height * scale);
            }
            [glyph drawInRect:CGRectMake((size.width - gs.width) / 2.0, (size.height - gs.height) / 2.0, gs.width, gs.height)];
        }
    }];
    tile = [tile imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (tile) [cache setObject:tile forKey:key];
    return tile;
}

UIImage *SGTileImage(NSString *symbol) {
    return SGBadgeImage(symbol, SGBadgeColorForSymbol(symbol, nil));
}

const CGFloat SGSectionHeaderHeight = 38;
const CGFloat SGSectionGap = 20;

// Every page below draws Spotify's own list row: a 13pt white title over an 11pt grey subtitle,
// with an optional symbol in the leading slot.
void SGFillCell(UITableViewCell *cell, NSString *title, NSString *subtitle, UIColor *color, NSString *symbolName) {
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = title;
    content.secondaryText = subtitle;
    content.textProperties.font = SGTitleFont();
    content.textProperties.color = color ?: UIColor.whiteColor;
    content.secondaryTextProperties.font = SGSubtitleFont();
    content.secondaryTextProperties.color = SGGrey();
    content.textToSecondaryTextVerticalPadding = 0;
    content.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(10, 16, 10, 16);
    if (symbolName) {
        content.image = [UIImage systemImageNamed:symbolName withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightRegular]];
        content.imageProperties.tintColor = color ?: UIColor.whiteColor;
        content.imageToTextPadding = 14;
    }
    cell.contentConfiguration = content;
    cell.backgroundColor = SGCardBackground();
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
}

UIView *SGSectionHeader(UITableView *table, NSString *title) {
    UILabel *label = [UILabel new];
    label.text = title.uppercaseString;
    label.font = SGSubtitleFont();
    label.textColor = SGGrey();
    label.frame = CGRectMake(16, 20, table.bounds.size.width - 32, 14);
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, SGSectionHeaderHeight)];
    [header addSubview:label];
    return header;
}

static const CGFloat kFooterTop = 8, kFooterBottom = 4;

static CGFloat footerTextHeight(UITableView *table, NSString *text) {
    // An inset grouped table narrows its footers by its side margins, and the label wraps at that width.
    CGFloat inset = table.style == UITableViewStyleInsetGrouped ? table.layoutMargins.left + table.layoutMargins.right : 0;
    CGFloat width = MAX(table.bounds.size.width - inset - 32, 100);
    return ceil([text boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                   options:NSStringDrawingUsesLineFragmentOrigin
                                attributes:@{NSFontAttributeName: SGSubtitleFont()}
                                   context:nil].size.height);
}

UIView *SGSectionFooter(UITableView *table, NSString *text) {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = SGSubtitleFont();
    label.textColor = SGGrey();
    label.numberOfLines = 0;
    label.frame = CGRectMake(16, kFooterTop, table.bounds.size.width - 32, footerTextHeight(table, text));
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UIView *footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, SGSectionFooterHeight(table, text))];
    [footer addSubview:label];
    return footer;
}

CGFloat SGSectionFooterHeight(UITableView *table, NSString *text) {
    return kFooterTop + footerTextHeight(table, text) + kFooterBottom;
}

UITableViewCell *SGDequeueCell(UITableView *table, NSString *identifier) {
    return [table dequeueReusableCellWithIdentifier:identifier]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier];
}

static CGFloat brightness(UIColor *color) {
    CGFloat white = 0;
    [color getWhite:&white alpha:NULL];
    return white;
}

// Spotify's list labels carry its typeface: 13pt titles and 11pt grey subtitles.
void SGAdoptFonts(UIView *list, UIView *row) {
    if (sg_titleFont && sg_subtitleFont) return;
    SGForEachView(list, ^(UIView *v) {
        if (![v isKindOfClass:UILabel.class] || SGIsInside(v, row)) return;
        UILabel *label = (UILabel *)v;
        if (label.text.length < 2) return;
        CGFloat size = label.font.pointSize, white = brightness(label.textColor);
        if (size == 13 && !sg_titleFont) sg_titleFont = label.font;
        if (size == 11 && !sg_subtitleFont && white > 0.3 && white < 0.95) sg_subtitleFont = label.font;
    });
}

UIViewController *SGTopController(void) {
    UIViewController *top = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden) continue;
            if (!top || window.isKeyWindow) top = window.rootViewController;
        }
    }
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

NSString *const SGSiteURL = @"https://github.com/BongooHi/prism";
NSString *const SGRepoURL = @"https://github.com/BongooHi/prism";

void SGOpenURL(NSString *url) {
    NSURL *target = url ? [NSURL URLWithString:url] : nil;
    if (!target) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication.sharedApplication openURL:target options:@{} completionHandler:nil];
    });
}

@interface SGRestartBannerWrapper : UIView
@property (nonatomic, readonly) UIView *card;
@property (nonatomic, readonly) UIImageView *iconView;
@property (nonatomic, readonly) UILabel *titleLabel;
@property (nonatomic, readonly) UILabel *messageLabel;
@property (nonatomic, readonly) UIButton *restartButton;
@end

@implementation SGRestartBannerWrapper

- (instancetype)initWithMessage:(NSString *)message {
    if (!(self = [super initWithFrame:CGRectMake(0, 0, 320, 84)])) return nil;
    self.backgroundColor = UIColor.clearColor;

    _card = [UIView new];
    _card.backgroundColor = [UIColor colorWithRed:0.16 green:0.15 blue:0.12 alpha:1.0];
    _card.layer.cornerRadius = 14.0;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.layer.borderWidth = 0.5;
    _card.layer.borderColor = [UIColor colorWithRed:1.0 green:0.68 blue:0.18 alpha:0.32].CGColor;
    [self addSubview:_card];

    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    _iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.clockwise.circle.fill" withConfiguration:symCfg]];
    _iconView.tintColor = [UIColor colorWithRed:1.0 green:0.68 blue:0.18 alpha:1.0];
    _iconView.contentMode = UIViewContentModeCenter;
    [_card addSubview:_iconView];

    _titleLabel = [UILabel new];
    _titleLabel.text = @"Restart Required";
    _titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    [_card addSubview:_titleLabel];

    _messageLabel = [UILabel new];
    _messageLabel.text = message.length ? message : @"Restart Spotify to apply your changes.";
    _messageLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _messageLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    _messageLabel.numberOfLines = 0;
    [_card addSubview:_messageLabel];

    _restartButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_restartButton setTitle:@"Restart Now" forState:UIControlStateNormal];
    [_restartButton setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    _restartButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _restartButton.backgroundColor = SGGreen();
    _restartButton.layer.cornerRadius = 15.0;
    _restartButton.layer.cornerCurve = kCACornerCurveContinuous;
    [_restartButton addTarget:self action:@selector(restartTapped) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:_restartButton];
    return self;
}

- (void)restartTapped {
    SGRestartSpotify();
}

- (CGFloat)layoutForWidth:(CGFloat)width sideInset:(CGFloat)inset {
    CGFloat cardW = MAX(200.0, width - inset * 2.0);
    CGFloat padX = 14.0;
    CGFloat padY = 12.0;
    CGFloat iconSide = 24.0;
    CGFloat btnW = 96.0;
    CGFloat btnH = 30.0;
    CGFloat textX = padX + iconSide + 10.0;
    CGFloat textW = MAX(80.0, cardW - textX - btnW - 12.0 - padX);

    CGFloat titleH = ceil([_titleLabel sizeThatFits:CGSizeMake(textW, CGFLOAT_MAX)].height);
    CGFloat msgH = ceil([_messageLabel sizeThatFits:CGSizeMake(textW, CGFLOAT_MAX)].height);
    CGFloat textBlockH = titleH + 2.0 + msgH;
    CGFloat cardH = MAX(58.0, textBlockH + padY * 2.0);

    _card.frame = CGRectMake(inset, 12.0, cardW, cardH);
    _iconView.frame = CGRectMake(padX, round((cardH - iconSide) / 2.0), iconSide, iconSide);
    CGFloat textY = round((cardH - textBlockH) / 2.0);
    _titleLabel.frame = CGRectMake(textX, textY, textW, titleH);
    _messageLabel.frame = CGRectMake(textX, textY + titleH + 2.0, textW, msgH);
    _restartButton.frame = CGRectMake(cardW - padX - btnW, round((cardH - btnH) / 2.0), btnW, btnH);
    return cardH + 20.0;
}

@end

UIView *SGRestartRequiredBanner(NSString *message) {
    return [[SGRestartBannerWrapper alloc] initWithMessage:message];
}

void SGFitRestartBanner(UITableView *table, UIView *wrapper) {
    if (!table || ![wrapper isKindOfClass:SGRestartBannerWrapper.class]) return;
    CGFloat w = table.bounds.size.width;
    if (w < 100.0) return;
    CGFloat inset = MAX(16.0, table.layoutMargins.left);
    CGFloat h = [(SGRestartBannerWrapper *)wrapper layoutForWidth:w sideInset:inset];
    CGSize target = CGSizeMake(w, h);
    if (CGSizeEqualToSize(wrapper.bounds.size, target)) return;
    wrapper.frame = (CGRect){wrapper.frame.origin, target};
    if (wrapper == table.tableHeaderView) table.tableHeaderView = wrapper;
}

void SGPresentRestartRequiredSheet(UIViewController *presenter, NSString *title, NSString *message) {
    UIViewController *host = presenter ?: SGTopController();
    if (!host) return;
    NSString *sheetTitle = title.length ? title : @"Restart Required";
    NSString *sheetMsg = message.length ? message : @"Restart Spotify to apply your changes cleanly.";
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:sheetTitle
                                                                   message:sheetMsg
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [sheet addAction:[UIAlertAction actionWithTitle:@"Restart Now"
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        SGRestartSpotify();
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Later"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop && host.view) {
        pop.sourceView = host.view;
        pop.sourceRect = CGRectMake(CGRectGetMidX(host.view.bounds), CGRectGetMaxY(host.view.bounds) - 44.0, 1.0, 1.0);
        pop.permittedArrowDirections = 0;
    }
    [host presentViewController:sheet animated:YES completion:nil];
}

#import <QuartzCore/QuartzCore.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "PlayerLayout.h"

SGRArtworkLayoutMode SGRCurrentArtworkLayout(void) {
    NSInteger v = SGInt(SGRKeyArtworkLayout, SGRArtworkLayoutSmall);
    return (v >= 0 && v <= 2) ? (SGRArtworkLayoutMode)v : SGRArtworkLayoutSmall;
}

SGRArtworkDiscStyle SGRCurrentDiscStyle(void) {
    NSInteger v = SGInt(SGRKeyArtworkDiscStyle, SGRArtworkDiscSilver);
    return (v >= 0 && v <= 3) ? (SGRArtworkDiscStyle)v : SGRArtworkDiscSilver;
}

SGRAlbumHeaderStyle SGRCurrentAlbumHeaderStyle(void) {
    NSInteger v = SGInt(SGRKeyAlbumHeaderStyle, SGRAlbumHeaderClassic);
    return (v == SGRAlbumHeaderEditorial) ? SGRAlbumHeaderEditorial : SGRAlbumHeaderClassic;
}

BOOL SGRAnimatedCoversEnabled(void) {
    return SGFlag(SGRKeyAnimatedCovers, YES) && !SGPowerIsThrottled() && !SGAppIsBackgrounded();
}

NSString *SGRArtworkLayoutSummary(void) {
    switch (SGRCurrentArtworkLayout()) {
        case SGRArtworkLayoutFullScreen: return @"Full screen";
        case SGRArtworkLayoutWithCD: {
            NSArray<NSString *> *names = @[@"Silver CD", @"Vinyl", @"Gold CD", @"Clear CD"];
            return names[(NSUInteger)SGRCurrentDiscStyle()];
        }
        default: return @"Small";
    }
}

UIImage *SGRRenderDiscImage(SGRArtworkDiscStyle style, CGFloat diameter) {
    CGFloat d = MAX(64, round(diameter));
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 16;
    });
    NSString *key = [NSString stringWithFormat:@"%ld_%.0f", (long)style, d];
    UIImage *hit = [cache objectForKey:key];
    if (hit) return hit;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIImage *img = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(d, d) format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGRect rect = CGRectMake(0, 0, d, d);
        CGPoint center = CGPointMake(d / 2.0, d / 2.0);
        CGFloat outerR = d / 2.0 - 1.0;
        CGFloat innerR = d * 0.145;

        // Ring clip (excluding center spindle hole)
        UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(rect, 1, 1)];
        UIBezierPath *hole = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - innerR, center.y - innerR, innerR * 2, innerR * 2)];
        [ring appendPath:[hole bezierPathByReversingPath]];
        ring.usesEvenOddFillRule = YES;
        [ring addClip];

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        if (style == SGRArtworkDiscVinyl) {
            // Deep obsidian vinyl with concentric micro-grooves and a soft diagonal sheen
            [[UIColor colorWithWhite:0.08 alpha:1] setFill];
            CGContextFillRect(ctx, rect);
            for (CGFloat r = innerR * 2.1; r < outerR - 2; r += 2.6) {
                [[UIColor colorWithWhite:1 alpha:0.065] setStroke];
                UIBezierPath *groove = [UIBezierPath bezierPathWithArcCenter:center radius:r startAngle:0 endAngle:M_PI * 2 clockwise:YES];
                groove.lineWidth = 0.65;
                [groove stroke];
            }
            // Diagonal vinyl reflection wedges
            NSArray *sheenColors = @[(id)[UIColor colorWithWhite:1 alpha:0.0].CGColor,
                                     (id)[UIColor colorWithWhite:1 alpha:0.20].CGColor,
                                     (id)[UIColor colorWithWhite:1 alpha:0.0].CGColor];
            CGGradientRef sheen = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)sheenColors, NULL);
            CGContextDrawLinearGradient(ctx, sheen, CGPointMake(0, 0), CGPointMake(d, d), 0);
            CGGradientRelease(sheen);

            // Warm crimson center LP label
            CGFloat labelR = d * 0.31;
            [[UIColor colorWithRed:0.78 green:0.20 blue:0.28 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - labelR, center.y - labelR, labelR * 2, labelR * 2)] fill];
        } else if (style == SGRArtworkDiscGold) {
            NSArray *colors = @[(id)[UIColor colorWithRed:0.96 green:0.84 blue:0.54 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.78 green:0.60 blue:0.26 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.99 green:0.92 blue:0.72 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.72 green:0.54 blue:0.22 alpha:1].CGColor];
            CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, NULL);
            CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(d, d), 0);
            CGGradientRelease(grad);
        } else if (style == SGRArtworkDiscClear) {
            NSArray *colors = @[(id)[UIColor colorWithWhite:1 alpha:0.28].CGColor,
                                (id)[UIColor colorWithRed:0.72 green:0.88 blue:1 alpha:0.16].CGColor,
                                (id)[UIColor colorWithWhite:1 alpha:0.32].CGColor,
                                (id)[UIColor colorWithRed:0.88 green:0.78 blue:1 alpha:0.18].CGColor];
            CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, NULL);
            CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(d, d), 0);
            CGGradientRelease(grad);
        } else {
            // Classic brushed Silver optical CD with prismatic diffraction streaks
            NSArray *colors = @[(id)[UIColor colorWithRed:0.90 green:0.93 blue:0.98 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.68 green:0.74 blue:0.84 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.95 green:0.97 blue:1.00 alpha:1].CGColor,
                                (id)[UIColor colorWithRed:0.70 green:0.72 blue:0.82 alpha:1].CGColor];
            CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, NULL);
            CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(d, d), 0);
            CGGradientRelease(grad);

            // Subtle rainbow diffraction shimmer across silver surface
            NSArray *prism = @[(id)[UIColor colorWithRed:0.35 green:0.90 blue:1.0 alpha:0.0].CGColor,
                               (id)[UIColor colorWithRed:0.35 green:0.90 blue:1.0 alpha:0.26].CGColor,
                               (id)[UIColor colorWithRed:0.76 green:0.56 blue:1.0 alpha:0.24].CGColor,
                               (id)[UIColor colorWithRed:1.00 green:0.72 blue:0.45 alpha:0.22].CGColor,
                               (id)[UIColor colorWithRed:1.00 green:0.72 blue:0.45 alpha:0.0].CGColor];
            CGGradientRef pg = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)prism, NULL);
            CGContextDrawLinearGradient(ctx, pg, CGPointMake(d * 0.12, d * 0.85), CGPointMake(d * 0.88, d * 0.15), 0);
            CGGradientRelease(pg);
        }
        CGColorSpaceRelease(cs);

        // Transparent polycarbonate clamping ring & crisp outer specular rim
        CGFloat clampR = d * 0.25;
        [[UIColor colorWithWhite:1 alpha:style == SGRArtworkDiscVinyl ? 0.16 : 0.36] setStroke];
        UIBezierPath *clamp = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(center.x - clampR, center.y - clampR, clampR * 2, clampR * 2)];
        clamp.lineWidth = 1.0;
        [clamp stroke];

        [[UIColor colorWithWhite:1 alpha:0.42] setStroke];
        UIBezierPath *rim = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(rect, 1.5, 1.5)];
        rim.lineWidth = 1.0;
        [rim stroke];
    }];
    if (img) [cache setObject:img forKey:key];
    return img;
}

#pragma mark - Live Interactive Preview Header

@interface SGRArtworkLayoutPreviewView : UIView
- (void)refreshPreview;
@end

@implementation SGRArtworkLayoutPreviewView {
    UIView *_phoneCard;
    CAGradientLayer *_bgGrad;
    UIImageView *_discView;
    UIView *_sleeveView;
    CAGradientLayer *_sleeveGrad;
    UIImageView *_sleeveArt;
    UILabel *_headerTag;
    UILabel *_trackLabel;
    UILabel *_artistLabel;
    UIView *_scrubBar;
    UIView *_scrubFill;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:CGRectMake(0, 0, MAX(frame.size.width, 320), 232)])) return nil;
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
        (id)[UIColor colorWithRed:0.06 green:0.07 blue:0.12 alpha:1].CGColor,
    ];
    [_phoneCard.layer addSublayer:_bgGrad];

    _discView = [UIImageView new];
    _discView.contentMode = UIViewContentModeScaleAspectFit;
    [_phoneCard addSubview:_discView];

    _sleeveView = [UIView new];
    _sleeveView.layer.cornerRadius = 12;
    _sleeveView.layer.cornerCurve = kCACornerCurveContinuous;
    _sleeveView.clipsToBounds = YES;
    _sleeveGrad = [CAGradientLayer layer];
    _sleeveGrad.startPoint = CGPointMake(0, 0);
    _sleeveGrad.endPoint = CGPointMake(1, 1);
    _sleeveGrad.colors = @[
        (id)[UIColor colorWithRed:0.24 green:0.62 blue:0.96 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.54 green:0.30 blue:0.92 alpha:1].CGColor,
        (id)[UIColor colorWithRed:0.94 green:0.42 blue:0.64 alpha:1].CGColor,
    ];
    [_sleeveView.layer addSublayer:_sleeveGrad];

    _sleeveArt = [UIImageView new];
    _sleeveArt.contentMode = UIViewContentModeScaleAspectFill;
    _sleeveArt.clipsToBounds = YES;
    [_sleeveView addSubview:_sleeveArt];
    [_phoneCard addSubview:_sleeveView];

    _headerTag = [UILabel new];
    _headerTag.font = [UIFont systemFontOfSize:10 weight:UIFontWeightBold];
    _headerTag.textColor = [UIColor colorWithWhite:1 alpha:0.65];
    [_phoneCard addSubview:_headerTag];

    _trackLabel = [UILabel new];
    _trackLabel.text = @"Midnight Prism";
    _trackLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    _trackLabel.textColor = UIColor.whiteColor;
    [_phoneCard addSubview:_trackLabel];

    _artistLabel = [UILabel new];
    _artistLabel.text = @"Optical Sessions";
    _artistLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    _artistLabel.textColor = [UIColor colorWithWhite:1 alpha:0.65];
    [_phoneCard addSubview:_artistLabel];

    _scrubBar = [UIView new];
    _scrubBar.backgroundColor = [UIColor colorWithWhite:1 alpha:0.22];
    _scrubBar.layer.cornerRadius = 2;
    _scrubFill = [UIView new];
    _scrubFill.backgroundColor = UIColor.whiteColor;
    _scrubFill.layer.cornerRadius = 2;
    [_scrubBar addSubview:_scrubFill];
    [_phoneCard addSubview:_scrubBar];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(updateSpin) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(updateSpin) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(updateSpin) name:SGPowerThrottleDidChangeNotification object:nil];
    [self refreshPreview];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updateSpin];
}

- (void)refreshPreview {
    UIImage *liveArt = SGRNowPlayingArtwork(NULL, NULL);
    _sleeveArt.image = liveArt;
    _sleeveGrad.hidden = liveArt != nil;
    _discView.image = SGRRenderDiscImage(SGRCurrentDiscStyle(), 102);

    BOOL editorial = SGRCurrentAlbumHeaderStyle() == SGRAlbumHeaderEditorial;
    _headerTag.text = editorial ? @"EDITORIAL HEADER" : @"CLASSIC HEADER";
    _headerTag.textAlignment = editorial ? NSTextAlignmentLeft : NSTextAlignmentCenter;

    [self setNeedsLayout];
    [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        [self layoutIfNeeded];
    } completion:nil];
    [self updateSpin];
}

- (void)updateSpin {
    BOOL shouldSpin = self.window != nil
        && SGRCurrentArtworkLayout() == SGRArtworkLayoutWithCD
        && SGRAnimatedCoversEnabled()
        && !UIAccessibilityIsReduceMotionEnabled();
    if (!shouldSpin) {
        [_discView.layer removeAnimationForKey:@"prism.disc.spin"];
        return;
    }
    if (![_discView.layer animationForKey:@"prism.disc.spin"]) {
        CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        spin.fromValue = @0;
        spin.toValue = @(M_PI * 2.0);
        spin.duration = 9.0;
        spin.repeatCount = HUGE_VALF;
        spin.removedOnCompletion = NO;
        [_discView.layer addAnimation:spin forKey:@"prism.disc.spin"];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat cardW = MIN(w - 32, 340);
    CGFloat cardH = 206;
    _phoneCard.frame = CGRectMake(round((w - cardW) / 2.0), 14, cardW, cardH);

    CGRect cb = _phoneCard.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _bgGrad.frame = cb;
    [CATransaction commit];

    SGRArtworkLayoutMode mode = SGRCurrentArtworkLayout();
    BOOL editorial = SGRCurrentAlbumHeaderStyle() == SGRAlbumHeaderEditorial;
    _headerTag.frame = CGRectMake(16, 10, cb.size.width - 32, 14);

    if (mode == SGRArtworkLayoutFullScreen) {
        _discView.alpha = 0;
        _sleeveView.frame = CGRectMake(0, 0, cb.size.width, cb.size.height * 0.68);
        _sleeveView.layer.cornerRadius = 0;
    } else if (mode == SGRArtworkLayoutWithCD) {
        CGFloat side = 104;
        CGFloat sx = round((cb.size.width - (side + 42)) / 2.0);
        CGFloat sy = 28;
        _sleeveView.frame = CGRectMake(sx, sy, side, side);
        _sleeveView.layer.cornerRadius = 11;
        _discView.alpha = 1;
        _discView.bounds = CGRectMake(0, 0, side - 4, side - 4);
        _discView.center = CGPointMake(sx + side - 4 + (side - 4) * 0.24, sy + side / 2.0);
    } else {
        CGFloat side = 104;
        _discView.alpha = 0;
        _sleeveView.frame = CGRectMake(round((cb.size.width - side) / 2.0), 28, side, side);
        _sleeveView.layer.cornerRadius = 12;
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _sleeveGrad.frame = _sleeveView.bounds;
    [CATransaction commit];
    _sleeveArt.frame = _sleeveView.bounds;

    _trackLabel.textAlignment = editorial ? NSTextAlignmentLeft : NSTextAlignmentCenter;
    _artistLabel.textAlignment = editorial ? NSTextAlignmentLeft : NSTextAlignmentCenter;
    _trackLabel.frame = CGRectMake(16, cb.size.height - 58, cb.size.width - 32, 18);
    _artistLabel.frame = CGRectMake(16, cb.size.height - 40, cb.size.width - 32, 16);
    _scrubBar.frame = CGRectMake(16, cb.size.height - 18, cb.size.width - 32, 4);
    _scrubFill.frame = CGRectMake(0, 0, round(_scrubBar.bounds.size.width * 0.42), 4);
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
    self.title = @"Artwork & Layout";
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
        _preview.frame = CGRectMake(0, 0, w, 232);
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
    if (section == 0) return 3; // Small, Full screen, With CD
    if (section == 1) return 4; // Silver, Vinyl, Gold, Clear
    if (section == 2) return 2; // Classic, Editorial
    return 1;                   // Animated covers toggle
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    NSArray<NSString *> *titles = @[@"Now Playing Artwork Layout", @"CD Disc Style (With CD)", @"Album Header Style", @"Motion"];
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
        NSArray<NSString *> *names = @[@"Small", @"Full screen", @"With CD"];
        NSArray<NSString *> *subs = @[@"Framed square artwork with soft shadow", @"Edge-to-edge hero artwork dissolving into the player", @"Album sleeve with a spinning optical disc behind it"];
        NSArray<NSString *> *syms = @[@"square.inset.filled", @"rectangle.inset.filled", @"opticaldisc.fill"];
        SGFillCell(cell, names[(NSUInteger)path.row], subs[(NSUInteger)path.row], nil, nil);
        UIListContentConfiguration *c = (UIListContentConfiguration *)cell.contentConfiguration;
        c.image = SGBadgeImage(syms[(NSUInteger)path.row], SGBadgeColorForSymbol(syms[(NSUInteger)path.row], names[(NSUInteger)path.row]));
        cell.contentConfiguration = c;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (path.row == (NSInteger)SGRCurrentArtworkLayout()) {
            UIImageView *tick = SGSymbolView(@"checkmark", 13, UIImageSymbolWeightSemibold, 16);
            tick.tintColor = SGGreen();
            cell.accessoryView = tick;
        }
    } else if (path.section == 1) {
        NSArray<NSString *> *names = @[@"Silver", @"Vinyl", @"Gold", @"Clear"];
        NSArray<NSString *> *subs = @[@"Brushed metallic optical CD", @"Matte black LP with micro-grooves", @"Warm champagne gold collector's disc", @"Translucent Liquid Glass disc"];
        SGFillCell(cell, names[(NSUInteger)path.row], subs[(NSUInteger)path.row], nil, nil);
        UIListContentConfiguration *c = (UIListContentConfiguration *)cell.contentConfiguration;
        c.image = SGRRenderDiscImage((SGRArtworkDiscStyle)path.row, 29);
        cell.contentConfiguration = c;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (path.row == (NSInteger)SGRCurrentDiscStyle()) {
            UIImageView *tick = SGSymbolView(@"checkmark", 13, UIImageSymbolWeightSemibold, 16);
            tick.tintColor = SGGreen();
            cell.accessoryView = tick;
        }
    } else if (path.section == 2) {
        NSArray<NSString *> *names = @[@"Classic", @"Editorial"];
        NSArray<NSString *> *subs = @[@"Centered album artwork and balanced title", @"Full-bleed editorial header with leading typography"];
        SGFillCell(cell, names[(NSUInteger)path.row], subs[(NSUInteger)path.row], nil, nil);
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (path.row == (NSInteger)SGRCurrentAlbumHeaderStyle()) {
            UIImageView *tick = SGSymbolView(@"checkmark", 13, UIImageSymbolWeightSemibold, 16);
            tick.tintColor = SGGreen();
            cell.accessoryView = tick;
        }
    } else {
        SGFillCell(cell, @"Square animated album covers", @"Automatically paused under Auto Low-Power Throttle", nil, nil);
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
    if (path.section == 0) SGSetInt(SGRKeyArtworkLayout, path.row);
    else if (path.section == 1) SGSetInt(SGRKeyArtworkDiscStyle, path.row);
    else if (path.section == 2) SGSetInt(SGRKeyAlbumHeaderStyle, path.row);
    else return;
    [table reloadData];
    [_preview refreshPreview];
}

@end

UIViewController *SGRArtworkLayoutSettingsPage(void) {
    return [SGRArtworkLayoutPage new];
}

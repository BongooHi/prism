// Prism Welcome Screen: first-party obsidian & spectral glass onboarding sheet shown once on first
// launch after updating (gated by SGKeyWelcomeSeenV1) and replayable anytime from Diagnostics & About.
// Uses lightweight CALayer / CAGradientLayer animations only, stopped immediately on dismiss so
// zero GPU or CPU cost remains after closing.
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Shared/Haptics/Haptics.h"
#import "App/About/About.h"
#import "App/Donate/Donate.h"
#import "App/PrismHeroHeader.h"
#import "Onboarding.h"

static UIColor *hexColor(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:alpha];
}

#pragma mark - Glass Highlight Tile

@interface SGWelcomeTile : UIView
- (instancetype)initWithSymbol:(NSString *)symbol tint:(UIColor *)tint title:(NSString *)title;
@end

@implementation SGWelcomeTile {
    UIVisualEffectView *_glass;
}

- (instancetype)initWithSymbol:(NSString *)symbol tint:(UIColor *)tint title:(NSString *)title {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.clipsToBounds = YES;
    self.layer.cornerRadius = 18.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];

    _glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.userInteractionEnabled = NO;
    _glass.translatesAutoresizingMaskIntoConstraints = NO;
    SGShapeGlass(_glass, 18.0, NO);
    [self addSubview:_glass];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightMedium];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:cfg]];
    icon.tintColor = tint;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *label = [UILabel new];
    label.text = title;
    label.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    label.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 2;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.85;
    label.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[icon, label]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 7.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_glass.contentView addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [_glass.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_glass.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_glass.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_glass.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

        [icon.heightAnchor constraintEqualToConstant:24.0],
        [stack.centerXAnchor constraintEqualToAnchor:_glass.contentView.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:_glass.contentView.centerYAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:_glass.contentView.leadingAnchor constant:8.0],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:_glass.contentView.trailingAnchor constant:-8.0],
    ]];
    return self;
}

@end

#pragma mark - High-Contrast Pill CTA Button

@interface SGWelcomePillButton : UIControl
- (instancetype)initWithTitle:(NSString *)title;
@end

@implementation SGWelcomePillButton {
    UILabel *_titleLabel;
}

- (instancetype)initWithTitle:(NSString *)title {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = UIColor.whiteColor;
    self.layer.cornerRadius = 27.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.32f;
    self.layer.shadowRadius = 18.0;
    self.layer.shadowOffset = CGSizeMake(0, 8);
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityLabel = title;

    _titleLabel = [UILabel new];
    _titleLabel.text = title;
    _titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    _titleLabel.textColor = hexColor(0x06070B, 1.0);
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.userInteractionEnabled = NO;
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_titleLabel];

    [NSLayoutConstraint activateConstraints:@[
        [self.heightAnchor constraintEqualToConstant:54.0],
        [_titleLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.16
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.97, 0.97) : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.88 : 1.0;
    } completion:nil];
}

@end

#pragma mark - Welcome View Controller

@interface SGWelcomeController : UIViewController
@end

@implementation SGWelcomeController {
    CAGradientLayer *_obsidianBackdrop;
    UIView *_contentContainer;

    UIView *_emblemStage;
    CALayer *_auraHost;
    CAGradientLayer *_auraCool;
    CAGradientLayer *_auraWarm;
    UIVisualEffectView *_emblemGlass;
    UIImageView *_emblemMark;

    UILabel *_titleLabel;
    UILabel *_subtitleLabel;
    UIStackView *_highlightStrip;
    UIStackView *_tipRow;
    SGWelcomePillButton *_ctaButton;
    BOOL _dismissing;
    BOOL _hasAnimatedIn;
}

- (instancetype)init {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    return self;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self stopAuraAnimations];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = hexColor(0x06070B, 1.0);

    // Subtle deep obsidian radial ambience (pure CALayer, zero GPU shader overhead).
    _obsidianBackdrop = [CAGradientLayer layer];
    _obsidianBackdrop.type = kCAGradientLayerRadial;
    _obsidianBackdrop.startPoint = CGPointMake(0.5, 0.28);
    _obsidianBackdrop.endPoint = CGPointMake(1.15, 0.92);
    _obsidianBackdrop.colors = @[
        (id)hexColor(0x101322, 1.0).CGColor,
        (id)hexColor(0x080A11, 1.0).CGColor,
        (id)hexColor(0x050609, 1.0).CGColor,
    ];
    _obsidianBackdrop.locations = @[@0.0, @0.48, @1.0];
    [self.view.layer addSublayer:_obsidianBackdrop];

    _contentContainer = [UIView new];
    _contentContainer.translatesAutoresizingMaskIntoConstraints = NO;
    _contentContainer.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [self.view addSubview:_contentContainer];

    // 1. Spectral prism aura + sculpted glass emblem.
    _emblemStage = [UIView new];
    _emblemStage.translatesAutoresizingMaskIntoConstraints = NO;
    _emblemStage.clipsToBounds = NO;
    [_contentContainer addSubview:_emblemStage];

    _auraHost = [CALayer layer];
    _auraHost.allowsGroupOpacity = YES;
    Class caFilterCls = NSClassFromString(@"CAFilter");
    SEL filterSel = NSSelectorFromString(@"filterWithType:");
    if ([caFilterCls respondsToSelector:filterSel]) {
        id blur = ((id (*)(id, SEL, id))objc_msgSend)(caFilterCls, filterSel, @"gaussianBlur");
        if (blur) {
            [blur setValue:@28.0 forKey:@"inputRadius"];
            _auraHost.filters = @[blur];
        }
    }

    _auraCool = [CAGradientLayer layer];
    _auraCool.type = kCAGradientLayerRadial;
    _auraCool.startPoint = CGPointMake(0.5, 0.5);
    _auraCool.endPoint = CGPointMake(1.0, 1.0);
    _auraCool.colors = @[
        (id)hexColor(0x38BDF8, 0.34).CGColor,
        (id)hexColor(0x8B5CF6, 0.22).CGColor,
        (id)hexColor(0x38BDF8, 0.00).CGColor,
    ];
    _auraCool.locations = @[@0.0, @0.48, @1.0];
    [_auraHost addSublayer:_auraCool];

    _auraWarm = [CAGradientLayer layer];
    _auraWarm.type = kCAGradientLayerRadial;
    _auraWarm.startPoint = CGPointMake(0.5, 0.5);
    _auraWarm.endPoint = CGPointMake(1.0, 1.0);
    _auraWarm.colors = @[
        (id)hexColor(0xF472B6, 0.26).CGColor,
        (id)hexColor(0xFBBF24, 0.16).CGColor,
        (id)hexColor(0xF472B6, 0.00).CGColor,
    ];
    _auraWarm.locations = @[@0.0, @0.45, @1.0];
    [_auraHost addSublayer:_auraWarm];
    [_emblemStage.layer addSublayer:_auraHost];

    _emblemGlass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _emblemGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _emblemGlass.translatesAutoresizingMaskIntoConstraints = NO;
    _emblemGlass.clipsToBounds = YES;
    _emblemGlass.layer.cornerRadius = 28.0;
    _emblemGlass.layer.cornerCurve = kCACornerCurveContinuous;
    _emblemGlass.layer.borderWidth = 0.75;
    _emblemGlass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    _emblemGlass.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    SGShapeGlass(_emblemGlass, 28.0, NO);
    [_emblemStage addSubview:_emblemGlass];

    _emblemMark = [[UIImageView alloc] initWithImage:SGPrismEmblemImage(CGSizeMake(76.0, 50.0))];
    _emblemMark.contentMode = UIViewContentModeScaleAspectFit;
    _emblemMark.translatesAutoresizingMaskIntoConstraints = NO;
    [_emblemGlass.contentView addSubview:_emblemMark];

    // 2. Hero typography (inherits Prism's active App Font cleanly via systemFontOfSize:weight:).
    _titleLabel = [UILabel new];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.numberOfLines = 0;
    UIFont *heroFont = [UIFont systemFontOfSize:34.0 weight:UIFontWeightBold];
    _titleLabel.attributedText = [[NSAttributedString alloc] initWithString:@"Welcome to Prism" attributes:@{
        NSFontAttributeName: heroFont,
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSKernAttributeName: @(-0.4),
    }];
    [_contentContainer addSubview:_titleLabel];

    _subtitleLabel = [UILabel new];
    _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _subtitleLabel.text = @"Elevated listening for Spotify.";
    _subtitleLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightRegular];
    _subtitleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.60];
    _subtitleLabel.textAlignment = NSTextAlignmentCenter;
    _subtitleLabel.numberOfLines = 0;
    [_contentContainer addSubview:_subtitleLabel];

    // 3. Subtle 3-item glass highlight strip.
    SGWelcomeTile *tileArt = [[SGWelcomeTile alloc] initWithSymbol:@"sparkles.tv.fill"
                                                              tint:hexColor(0xC084FC, 1.0)
                                                             title:@"Animated\nArtwork"];
    SGWelcomeTile *tileLyrics = [[SGWelcomeTile alloc] initWithSymbol:@"quote.bubble.fill"
                                                                 tint:hexColor(0xFB923C, 1.0)
                                                                title:@"Kinetic\nLyrics"];
    SGWelcomeTile *tileHaptics = [[SGWelcomeTile alloc] initWithSymbol:@"iphone.radiowaves.left.and.right"
                                                                  tint:hexColor(0x38BDF8, 1.0)
                                                                 title:@"Music\nHaptics"];
    _highlightStrip = [[UIStackView alloc] initWithArrangedSubviews:@[tileArt, tileLyrics, tileHaptics]];
    _highlightStrip.axis = UILayoutConstraintAxisHorizontal;
    _highlightStrip.distribution = UIStackViewDistributionFillEqually;
    _highlightStrip.spacing = 10.0;
    _highlightStrip.translatesAutoresizingMaskIntoConstraints = NO;
    [_contentContainer addSubview:_highlightStrip];

    // 4. Clean tip + full-width high-contrast pill CTA.
    UIImageSymbolConfiguration *tipCfg = [UIImageSymbolConfiguration configurationWithPointSize:12.5 weight:UIImageSymbolWeightMedium];
    UIImageView *tipIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"house.fill" withConfiguration:tipCfg]];
    tipIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.50];
    tipIcon.contentMode = UIViewContentModeScaleAspectFit;

    UILabel *tipLabel = [UILabel new];
    tipLabel.text = @"Hold Home to open Prism Settings.";
    tipLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    tipLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.56];

    _tipRow = [[UIStackView alloc] initWithArrangedSubviews:@[tipIcon, tipLabel]];
    _tipRow.axis = UILayoutConstraintAxisHorizontal;
    _tipRow.alignment = UIStackViewAlignmentCenter;
    _tipRow.spacing = 6.0;
    _tipRow.translatesAutoresizingMaskIntoConstraints = NO;
    [_contentContainer addSubview:_tipRow];

    _ctaButton = [[SGWelcomePillButton alloc] initWithTitle:@"Start Listening"];
    [_ctaButton addTarget:self action:@selector(startListeningTapped) forControlEvents:UIControlEventTouchUpInside];
    [_contentContainer addSubview:_ctaButton];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutConstraint *stripCenterY = [_highlightStrip.centerYAnchor constraintEqualToAnchor:_contentContainer.centerYAnchor constant:42.0];
    stripCenterY.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [_contentContainer.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_contentContainer.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [_contentContainer.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_contentContainer.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [_emblemStage.centerXAnchor constraintEqualToAnchor:_contentContainer.centerXAnchor],
        [_emblemStage.topAnchor constraintGreaterThanOrEqualToAnchor:_contentContainer.topAnchor constant:36.0],
        [_emblemStage.widthAnchor constraintEqualToConstant:112.0],
        [_emblemStage.heightAnchor constraintEqualToConstant:112.0],

        [_emblemGlass.centerXAnchor constraintEqualToAnchor:_emblemStage.centerXAnchor],
        [_emblemGlass.centerYAnchor constraintEqualToAnchor:_emblemStage.centerYAnchor],
        [_emblemGlass.widthAnchor constraintEqualToConstant:98.0],
        [_emblemGlass.heightAnchor constraintEqualToConstant:98.0],

        [_emblemMark.centerXAnchor constraintEqualToAnchor:_emblemGlass.contentView.centerXAnchor],
        [_emblemMark.centerYAnchor constraintEqualToAnchor:_emblemGlass.contentView.centerYAnchor],
        [_emblemMark.widthAnchor constraintEqualToConstant:76.0],
        [_emblemMark.heightAnchor constraintEqualToConstant:50.0],

        [_titleLabel.topAnchor constraintEqualToAnchor:_emblemStage.bottomAnchor constant:26.0],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:_contentContainer.leadingAnchor constant:24.0],
        [_titleLabel.trailingAnchor constraintEqualToAnchor:_contentContainer.trailingAnchor constant:-24.0],

        [_subtitleLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:8.0],
        [_subtitleLabel.leadingAnchor constraintEqualToAnchor:_contentContainer.leadingAnchor constant:28.0],
        [_subtitleLabel.trailingAnchor constraintEqualToAnchor:_contentContainer.trailingAnchor constant:-28.0],

        [_highlightStrip.topAnchor constraintEqualToAnchor:_subtitleLabel.bottomAnchor constant:34.0],
        [_highlightStrip.leadingAnchor constraintEqualToAnchor:_contentContainer.leadingAnchor constant:24.0],
        [_highlightStrip.trailingAnchor constraintEqualToAnchor:_contentContainer.trailingAnchor constant:-24.0],
        [_highlightStrip.heightAnchor constraintEqualToConstant:88.0],
        stripCenterY,

        [_tipRow.centerXAnchor constraintEqualToAnchor:_contentContainer.centerXAnchor],
        [_tipRow.bottomAnchor constraintEqualToAnchor:_ctaButton.topAnchor constant:-18.0],
        [_tipRow.topAnchor constraintGreaterThanOrEqualToAnchor:_highlightStrip.bottomAnchor constant:28.0],

        [_ctaButton.leadingAnchor constraintEqualToAnchor:_contentContainer.leadingAnchor constant:24.0],
        [_ctaButton.trailingAnchor constraintEqualToAnchor:_contentContainer.trailingAnchor constant:-24.0],
        [_ctaButton.bottomAnchor constraintEqualToAnchor:_contentContainer.bottomAnchor constant:-16.0],
    ]];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(syncAuraMotion) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(syncAuraMotion) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(syncAuraMotion) name:UIAccessibilityReduceMotionStatusDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(syncAuraMotion) name:SGPowerThrottleDidChangeNotification object:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _obsidianBackdrop.frame = self.view.bounds;
    CGPoint center = CGPointMake(_emblemStage.bounds.size.width * 0.5, _emblemStage.bounds.size.height * 0.5);
    _auraHost.bounds = CGRectMake(0, 0, 280.0, 280.0);
    _auraHost.position = center;
    _auraCool.frame = CGRectMake(12.0, 18.0, 224.0, 224.0);
    _auraWarm.frame = CGRectMake(48.0, 44.0, 212.0, 212.0);
    [CATransaction commit];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!_hasAnimatedIn && !UIAccessibilityIsReduceMotionEnabled()) {
        _contentContainer.alpha = 0.0;
        _contentContainer.transform = CGAffineTransformMakeTranslation(0, 14.0);
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self syncAuraMotion];
    if (!_hasAnimatedIn) {
        _hasAnimatedIn = YES;
        if (!UIAccessibilityIsReduceMotionEnabled()) {
            [UIView animateWithDuration:0.46
                                  delay:0.02
                 usingSpringWithDamping:0.88
                  initialSpringVelocity:0.2
                                options:UIViewAnimationOptionCurveEaseOut
                             animations:^{
                self->_contentContainer.alpha = 1.0;
                self->_contentContainer.transform = CGAffineTransformIdentity;
            } completion:nil];
        } else {
            _contentContainer.alpha = 1.0;
            _contentContainer.transform = CGAffineTransformIdentity;
        }
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopAuraAnimations];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self stopAuraAnimations];
}

- (void)stopAuraAnimations {
    [_auraCool removeAllAnimations];
    [_auraWarm removeAllAnimations];
    [_auraHost removeAllAnimations];
}

- (void)syncAuraMotion {
    BOOL active = self.viewIfLoaded.window != nil
        && !_dismissing
        && !SGAppIsBackgrounded()
        && !UIAccessibilityIsReduceMotionEnabled()
        && !SGPowerIsThrottled();
    if (!active) {
        [self stopAuraAnimations];
        return;
    }

    if (![_auraCool animationForKey:@"prism.aura.breath"]) {
        CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        scale.fromValue = @0.94;
        scale.toValue = @1.08;
        scale.duration = 5.2;
        scale.autoreverses = YES;
        scale.repeatCount = HUGE_VALF;
        scale.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        scale.removedOnCompletion = NO;
        [_auraCool addAnimation:scale forKey:@"prism.aura.breath"];

        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @0.72;
        pulse.toValue = @1.0;
        pulse.duration = 6.4;
        pulse.autoreverses = YES;
        pulse.repeatCount = HUGE_VALF;
        pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        pulse.removedOnCompletion = NO;
        [_auraHost addAnimation:pulse forKey:@"prism.aura.opacity"];
    }
    if (![_auraWarm animationForKey:@"prism.aura.warm"]) {
        CABasicAnimation *scaleW = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        scaleW.fromValue = @1.06;
        scaleW.toValue = @0.92;
        scaleW.duration = 5.8;
        scaleW.autoreverses = YES;
        scaleW.repeatCount = HUGE_VALF;
        scaleW.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        scaleW.removedOnCompletion = NO;
        [_auraWarm addAnimation:scaleW forKey:@"prism.aura.warm"];
    }
}

- (void)startListeningTapped {
    if (_dismissing) return;
    _dismissing = YES;
    SGPlayFeedback(SGFeedbackPlay);
    [self stopAuraAnimations];

    BOOL firstTime = !SGFlag(SGKeyWelcomeSeenV1, NO);
    SGSetEnabled(SGKeyWelcomeSeenV1, YES);
    SGSetEnabled(SGKeyOnboardingSeen, YES);
    if (firstTime) {
        SGDonateAfterTour(NO);
    }

    [self dismissViewControllerAnimated:YES completion:^{
        SGShowSigningFixIfPending();
    }];
}

@end

#pragma mark - Entry Points

static __weak SGWelcomeController *sg_welcome;

BOOL SGOnboardingShowing(void) {
    return sg_welcome != nil;
}

static void showWelcomeWithTries(NSInteger triesLeft) {
    if (sg_welcome || triesLeft <= 0) return;
    UIViewController *top = SGTopController();
    // Presenting from an alert lands nowhere; wait briefly for it to clear (bounded retries).
    if (!top || [top isKindOfClass:UIAlertController.class]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            showWelcomeWithTries(triesLeft - 1);
        });
        return;
    }
    SGWelcomeController *welcome = [SGWelcomeController new];
    sg_welcome = welcome;
    [top presentViewController:welcome animated:YES completion:nil];
}

void SGShowWelcomeScreen(void) {
    showWelcomeWithTries(15);
}

void SGShowOnboarding(void) {
    SGShowWelcomeScreen();
}

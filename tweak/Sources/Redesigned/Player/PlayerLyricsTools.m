// Now Playing in-player Lyrics Source switcher sheet & undimmed live Liquid Glass Timing Offset tray.
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/Player/PlayerState.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Headers/SPTPlayer.h"
#import "Player.h"
#import "PlayerLyricsTools.h"

#pragma mark - Lyrics Source Switcher Sheet

@interface SGRLyricsSourceSheetController : UITableViewController
@end

@implementation SGRLyricsSourceSheetController {
    NSString *_trackID;
    NSArray<NSString *> *_enabledKeys;
    NSString *_overrideKey;
    NSString *_activeSourceKey;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.title = @"Lyrics Source";
    return self;
}

- (void)reloadTrackContext {
    _trackID = SGKaraokePlayingTrack();
    _enabledKeys = SGLyricsOrder() ?: @[];
    _overrideKey = _trackID.length ? SGLyricsProviderOverrideForTrack(_trackID) : nil;
    SGSpicyLyricDocument *doc = _trackID.length ? SGSpicyDocumentForTrack(_trackID) : nil;
    _activeSourceKey = _overrideKey.length ? _overrideKey : doc.sourceId;
    if (!_activeSourceKey.length && _trackID.length && SGKaraokeLinesForTrack(_trackID).count > 0) {
        NSString *credit = SGLyricsCreditFor(_trackID);
        if ([credit isEqualToString:@"Spotify"]) _activeSourceKey = @"spotify";
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self reloadTrackContext];
    self.tableView.backgroundColor = [UIColor colorWithWhite:0.06 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    SGApplyTopScrollEdgeEffect(self.tableView);

    __weak SGRLyricsSourceSheetController *weakSelf = self;
    UIAction *doneAction = [UIAction actionWithHandler:^(__unused UIAction *a) {
        [weakSelf dismissViewControllerAnimated:YES completion:nil];
    }];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone primaryAction:doneAction];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(handleStatusUpdate)
                                               name:SGLyricsStatusDidChangeNotification
                                             object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)handleStatusUpdate {
    [self reloadTrackContext];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) {
        return _overrideKey.length ? 2 : 1;
    }
    return (NSInteger)_enabledKeys.count + 1; // enabled custom sources + Native Spotify
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) {
        NSString *status = SGLyricsCurrentSourceSummary(_trackID);
        return [NSString stringWithFormat:@"Current Track · %@", status ?: @"None"];
    }
    return @"Switch Provider";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"Search All Sources clears any cached instrumental verdict for this track and sweeps every enabled provider.";
    }
    return @"Manual provider picks are remembered for this track across restarts.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *reuseID = indexPath.section == 0 ? @"actionCell" : @"providerCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuseID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuseID];
        cell.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1.0];
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.58];
        cell.tintColor = UIColor.whiteColor;
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Search All Sources";
            cell.detailTextLabel.text = @"Clear cache & sweep all enabled providers";
            cell.imageView.image = [UIImage systemImageNamed:@"magnifyingglass"];
            cell.imageView.tintColor = UIColor.whiteColor;
        } else {
            NSString *pinnedName = [_overrideKey isEqualToString:@"spotify"]
                ? @"Spotify (Native)"
                : (SGLyricsProviderFor(_overrideKey).name ?: _overrideKey);
            cell.textLabel.text = @"Reset to Auto";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"Currently pinned to %@", pinnedName];
            cell.imageView.image = [UIImage systemImageNamed:@"arrow.counterclockwise"];
            cell.imageView.tintColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.35 alpha:1.0];
        }
        return cell;
    }

    if (indexPath.row < (NSInteger)_enabledKeys.count) {
        NSString *key = _enabledKeys[(NSUInteger)indexPath.row];
        SGLyricsProvider *prov = SGLyricsProviderFor(key);
        cell.textLabel.text = prov.name ?: key;
        NSString *tierNote = (indexPath.row < 4) ? @"Tier 1" : @"Tier 2";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"#%ld · %@ · %@",
                                     (long)(indexPath.row + 1), prov.tierBadge ?: @"LRC", tierNote];
        cell.imageView.image = [UIImage systemImageNamed:@"text.quote"];
        cell.imageView.tintColor = [UIColor colorWithWhite:1.0 alpha:0.82];
        if ([_activeSourceKey isEqualToString:key] ||
            ([key isEqualToString:@"spicy"] && [_activeSourceKey isEqualToString:@"apple_music"])) {
            cell.accessoryType = UITableViewCellAccessoryCheckmark;
        }
    } else {
        cell.textLabel.text = @"Spotify (Native)";
        cell.detailTextLabel.text = @"Spotify's built-in lyrics catalog";
        cell.imageView.image = [UIImage systemImageNamed:@"music.note"];
        cell.imageView.tintColor = [UIColor colorWithWhite:1.0 alpha:0.82];
        if ([_activeSourceKey isEqualToString:@"spotify"]) {
            cell.accessoryType = UITableViewCellAccessoryCheckmark;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *tid = _trackID.length ? _trackID : SGKaraokePlayingTrack();
    if (!tid.length) {
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    SGPlayFeedback(SGFeedbackToggle);
    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            SGLyricsForceSearchAllSourcesForTrack(tid);
        } else {
            SGLyricsSwitchProviderForTrack(tid, nil);
        }
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }

    NSString *targetKey = (indexPath.row < (NSInteger)_enabledKeys.count)
        ? _enabledKeys[(NSUInteger)indexPath.row]
        : @"spotify";
    SGLyricsSwitchProviderForTrack(tid, targetKey);
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

void SGRPlayerPresentLyricsSourceSheet(void) {
    UIViewController *top = SGTopController();
    if (!top) return;
    SGRLyricsSourceSheetController *vc = [SGRLyricsSourceSheetController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.navigationBar.barStyle = UIBarStyleBlack;
    nav.navigationBar.tintColor = UIColor.whiteColor;
    UISheetPresentationController *sheet = nav.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[
            UISheetPresentationControllerDetent.mediumDetent,
            UISheetPresentationControllerDetent.largeDetent,
        ];
        sheet.prefersGrabberVisible = YES;
        sheet.prefersScrollingExpandsWhenScrolledToEdge = YES;
        sheet.preferredCornerRadius = 26.0;
    }
    [top presentViewController:nav animated:YES completion:nil];
}

#pragma mark - Live In-Player Liquid Glass Lyrics Timing Offset Tray

@interface SGRLyricsTimingTrayOverlay : UIView
- (void)presentAnimated;
- (void)dismissAnimated;
- (void)refreshReadout;
@end

static __weak SGRLyricsTimingTrayOverlay *sg_activeTimingTray;

@implementation SGRLyricsTimingTrayOverlay {
    UIView *_card;
    UIVisualEffectView *_glass;
    UISegmentedControl *_scopeSegment; // 0 = This Track, 1 = Global
    UIButton *_resetButton;
    UIButton *_closeButton;
    UILabel *_valueLabel;
    UILabel *_breakdownLabel;
    UIStackView *_nudgeStack;
    UILabel *_earlierHint;
    UILabel *_laterHint;
    NSTimer *_repeatTimer;
    NSInteger _repeatDelta;
    BOOL _dismissing;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.backgroundColor = UIColor.clearColor;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    _card = [[UIView alloc] initWithFrame:CGRectZero];
    _card.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _card.backgroundColor = UIColor.clearColor;
    _card.layer.shadowColor = UIColor.blackColor.CGColor;
    _card.layer.shadowOpacity = 0.42f;
    _card.layer.shadowRadius = 22.0;
    _card.layer.shadowOffset = CGSizeMake(0, 8);
    [self addSubview:_card];

    _glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.clipsToBounds = YES;
    SGShapeGlass(_glass, 26.0, NO);
    _glass.layer.borderWidth = 0.5;
    _glass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    [_card addSubview:_glass];

    UIView *content = _glass.contentView;

    _scopeSegment = [[UISegmentedControl alloc] initWithItems:@[@"This Track", @"Global"]];
    _scopeSegment.selectedSegmentIndex = 0;
    _scopeSegment.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _scopeSegment.selectedSegmentTintColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [_scopeSegment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.72],
        NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold],
    } forState:UIControlStateNormal];
    [_scopeSegment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold],
    } forState:UIControlStateSelected];
    [_scopeSegment addTarget:self action:@selector(scopeChanged:) forControlEvents:UIControlEventValueChanged];
    [content addSubview:_scopeSegment];

    _resetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_resetButton setTitle:@"Reset" forState:UIControlStateNormal];
    _resetButton.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    [_resetButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [_resetButton setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.35] forState:UIControlStateDisabled];
    _resetButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _resetButton.layer.cornerRadius = 14.0;
    _resetButton.layer.cornerCurve = kCACornerCurveContinuous;
    [_resetButton addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:_resetButton];

    _closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *xCfg = [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIFontWeightBold];
    [_closeButton setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:xCfg] forState:UIControlStateNormal];
    _closeButton.tintColor = [UIColor colorWithWhite:1.0 alpha:0.88];
    _closeButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _closeButton.layer.cornerRadius = 14.0;
    [_closeButton addTarget:self action:@selector(dismissAnimated) forControlEvents:UIControlEventTouchUpInside];
    [content addSubview:_closeButton];

    _valueLabel = [UILabel new];
    _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:28.0 weight:UIFontWeightBold];
    _valueLabel.textColor = UIColor.whiteColor;
    _valueLabel.textAlignment = NSTextAlignmentCenter;
    [content addSubview:_valueLabel];

    _breakdownLabel = [UILabel new];
    _breakdownLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightMedium];
    _breakdownLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.64];
    _breakdownLabel.textAlignment = NSTextAlignmentCenter;
    [content addSubview:_breakdownLabel];

    _nudgeStack = [UIStackView new];
    _nudgeStack.axis = UILayoutConstraintAxisHorizontal;
    _nudgeStack.distribution = UIStackViewDistributionFillEqually;
    _nudgeStack.spacing = 8.0;
    NSArray<NSNumber *> *deltas = @[@(-50), @(-10), @(10), @(50)];
    NSArray<NSString *> *titles = @[@"-50ms", @"-10ms", @"+10ms", @"+50ms"];
    for (NSUInteger i = 0; i < deltas.count; i++) {
        UIButton *btn = [self makeNudgeButtonWithTitle:titles[i] delta:deltas[i].integerValue];
        [_nudgeStack addArrangedSubview:btn];
    }
    [content addSubview:_nudgeStack];

    _earlierHint = [UILabel new];
    _earlierHint.text = @"← Earlier";
    _earlierHint.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    _earlierHint.textColor = [UIColor colorWithWhite:1.0 alpha:0.52];
    _earlierHint.textAlignment = NSTextAlignmentLeft;
    [content addSubview:_earlierHint];

    _laterHint = [UILabel new];
    _laterHint.text = @"Later →";
    _laterHint.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    _laterHint.textColor = [UIColor colorWithWhite:1.0 alpha:0.52];
    _laterHint.textAlignment = NSTextAlignmentRight;
    [content addSubview:_laterHint];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshReadout)
                                               name:SGLyricsTimingOffsetDidChangeNotification
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(refreshReadout)
                                               name:@"spotifyglass.spicy.playerStateDidChange"
                                             object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(stopRepeatTimer)
                                               name:UIApplicationDidEnterBackgroundNotification
                                             object:nil];

    [self refreshReadout];
    return self;
}

- (void)dealloc {
    [self stopRepeatTimer];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

// Pass all touches outside the compact floating tray straight through so the lyrics above
// remain completely undimmed, interactive, and scrollable while adjusting timing.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (_dismissing || self.hidden) return NO;
    return CGRectContainsPoint(_card.frame, point);
}

- (UIButton *)makeNudgeButtonWithTitle:(NSString *)title delta:(NSInteger)delta {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.tag = delta;
    [btn setTitle:title forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightSemibold];
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.75] forState:UIControlStateHighlighted];
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    btn.layer.cornerRadius = 14.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.layer.borderWidth = 0.5;
    btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    [btn addTarget:self action:@selector(nudgeTapped:) forControlEvents:UIControlEventTouchUpInside];
    [btn addTarget:self action:@selector(nudgeTouchDown:) forControlEvents:UIControlEventTouchDown];
    [btn addTarget:self action:@selector(nudgeTouchUp:) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchUpInside];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(nudgeLongPressed:)];
    lp.minimumPressDuration = 0.35;
    lp.allowableMovement = 20.0;
    [btn addGestureRecognizer:lp];
    return btn;
}

- (void)nudgeTouchDown:(UIButton *)btn {
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.25];
}

- (void)nudgeTouchUp:(UIButton *)btn {
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
}

- (void)stopRepeatTimer {
    if (_repeatTimer) {
        [_repeatTimer invalidate];
        _repeatTimer = nil;
    }
    _repeatDelta = 0;
}

- (void)nudgeLongPressed:(UILongPressGestureRecognizer *)gr {
    UIButton *btn = (UIButton *)gr.view;
    if (gr.state == UIGestureRecognizerStateBegan) {
        [self stopRepeatTimer];
        btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.25];
        _repeatDelta = btn.tag;
        [self applyDelta:_repeatDelta];
        _repeatTimer = [NSTimer timerWithTimeInterval:0.09 target:self selector:@selector(repeatTimerFired) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_repeatTimer forMode:NSRunLoopCommonModes];
    } else if (gr.state == UIGestureRecognizerStateEnded ||
               gr.state == UIGestureRecognizerStateCancelled ||
               gr.state == UIGestureRecognizerStateFailed) {
        btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
        [self stopRepeatTimer];
    }
}

- (void)repeatTimerFired {
    if (_dismissing || !self.window || _repeatDelta == 0) {
        [self stopRepeatTimer];
        return;
    }
    [self applyDelta:_repeatDelta];
}

- (void)nudgeTapped:(UIButton *)btn {
    [self applyDelta:btn.tag];
}

- (void)applyDelta:(NSInteger)delta {
    if (delta == 0) return;
    SGPlayFeedback(SGFeedbackDetent);
    if (_scopeSegment.selectedSegmentIndex == 0) {
        NSString *trackID = SGKaraokePlayingTrack();
        if (!trackID.length) return;
        NSInteger next = MAX(-5000, MIN(5000, SGLyricsTrackTimingOffsetMs(trackID) + delta));
        SGLyricsSetTrackTimingOffsetMs(trackID, next);
    } else {
        NSInteger next = MAX(-5000, MIN(5000, SGLyricsGlobalTimingOffsetMs() + delta));
        SGLyricsSetGlobalTimingOffsetMs(next);
    }
    [self refreshReadout];
}

- (void)resetTapped {
    SGPlayFeedback(SGFeedbackToggle);
    if (_scopeSegment.selectedSegmentIndex == 0) {
        NSString *trackID = SGKaraokePlayingTrack();
        if (trackID.length) SGLyricsSetTrackTimingOffsetMs(trackID, 0);
    } else {
        SGLyricsSetGlobalTimingOffsetMs(0);
    }
    [self refreshReadout];
}

- (void)scopeChanged:(UISegmentedControl *)seg {
    SGPlayFeedback(SGFeedbackTab);
    [self refreshReadout];
}

- (void)refreshReadout {
    NSString *trackID = SGKaraokePlayingTrack();
    NSInteger trackMs = trackID.length ? SGLyricsTrackTimingOffsetMs(trackID) : 0;
    NSInteger globalMs = SGLyricsGlobalTimingOffsetMs();
    NSInteger totalMs = SGLyricsEffectiveTimingOffsetMs(trackID);

    BOOL isTrackScope = (_scopeSegment.selectedSegmentIndex == 0);
    NSInteger shownMs = isTrackScope ? trackMs : globalMs;

    _valueLabel.text = SGLyricsFormatTimingOffsetMs(shownMs);
    _valueLabel.textColor = (shownMs == 0)
        ? UIColor.whiteColor
        : [UIColor colorWithRed:0.65 green:0.92 blue:1.0 alpha:1.0];

    _breakdownLabel.text = [NSString stringWithFormat:@"Total: %@ · Track %@ · Global %@",
                            SGLyricsFormatTimingOffsetMs(totalMs),
                            SGLyricsFormatTimingOffsetMs(trackMs),
                            SGLyricsFormatTimingOffsetMs(globalMs)];

    _resetButton.enabled = (shownMs != 0);
    _resetButton.alpha = (shownMs != 0) ? 1.0 : 0.45;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat safeBottom = self.safeAreaInsets.bottom;
    CGFloat cardW = MIN(w - 28.0, 420.0);
    CGFloat cardH = 192.0;
    CGFloat cardX = round((w - cardW) * 0.5);
    CGFloat cardY = h - safeBottom - 10.0 - cardH;

    _card.bounds = CGRectMake(0, 0, cardW, cardH);
    _card.center = CGPointMake(cardX + cardW * 0.5, cardY + cardH * 0.5);
    _glass.frame = _card.bounds;

    CGFloat pad = 16.0;
    CGFloat innerW = cardW - pad * 2.0;

    // Top row: [This Track | Global] ........ [Reset] [X]
    CGFloat closeSize = 28.0;
    CGFloat resetW = 54.0;
    _closeButton.frame = CGRectMake(cardW - pad - closeSize, 14.0, closeSize, closeSize);
    _resetButton.frame = CGRectMake(CGRectGetMinX(_closeButton.frame) - 8.0 - resetW, 14.0, resetW, closeSize);
    CGFloat segW = MIN(176.0, CGRectGetMinX(_resetButton.frame) - pad - 10.0);
    _scopeSegment.frame = CGRectMake(pad, 14.0, MAX(120.0, segW), closeSize);

    // Center readout
    _valueLabel.frame = CGRectMake(pad, 50.0, innerW, 34.0);
    _breakdownLabel.frame = CGRectMake(pad, 85.0, innerW, 18.0);

    // Bottom nudge buttons + Earlier/Later hints
    _nudgeStack.frame = CGRectMake(pad, 114.0, innerW, 42.0);
    CGFloat hintY = 162.0;
    _earlierHint.frame = CGRectMake(pad + 4.0, hintY, innerW * 0.5 - 4.0, 16.0);
    _laterHint.frame = CGRectMake(pad + innerW * 0.5, hintY, innerW * 0.5 - 4.0, 16.0);
}

- (void)presentAnimated {
    [self layoutIfNeeded];
    if (SGRReduceMotion()) {
        _card.transform = CGAffineTransformIdentity;
        return;
    }
    _card.transform = CGAffineTransformMakeTranslation(0, 48.0);
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.86 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.34 timingParameters:timing];
    [anim addAnimations:^{
        self->_card.transform = CGAffineTransformIdentity;
    }];
    [anim startAnimation];
}

- (void)dismissAnimated {
    if (_dismissing) return;
    _dismissing = YES;
    [self stopRepeatTimer];
    SGPlayFeedback(SGFeedbackTab);
    if (SGRReduceMotion()) {
        [self removeFromSuperview];
        return;
    }
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.92 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.22 timingParameters:timing];
    [anim addAnimations:^{
        self->_card.transform = CGAffineTransformMakeTranslation(0, 64.0);
        self->_card.alpha = 0.0;
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        [self removeFromSuperview];
    }];
    [anim startAnimation];
}

@end

void SGRPlayerDismissLyricsTimingTray(void) {
    if (sg_activeTimingTray) {
        [sg_activeTimingTray dismissAnimated];
        sg_activeTimingTray = nil;
    }
}

void SGRPlayerPresentLyricsTimingTray(void) {
    if (sg_activeTimingTray.superview) {
        [sg_activeTimingTray refreshReadout];
        [sg_activeTimingTray.superview bringSubviewToFront:sg_activeTimingTray];
        return;
    }
    // Open Lyrics automatically if not already showing so the user can watch live sync behind the tray.
    if (!SGRPlayerLyricsOpen()) {
        SGRPlayerToggleLyrics();
    }
    UIWindow *window = SGTopController().view.window;
    if (!window) {
        for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in scene.windows) {
                if (w.isKeyWindow) { window = w; break; }
            }
            if (window) break;
        }
    }
    if (!window) return;
    SGRLyricsTimingTrayOverlay *tray = [[SGRLyricsTimingTrayOverlay alloc] initWithFrame:window.bounds];
    [window addSubview:tray];
    sg_activeTimingTray = tray;
    SGPlayFeedback(SGFeedbackSheet);
    [tray presentAnimated];
}

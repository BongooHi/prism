#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/AudioEffects/AudioEffectsPage.h"
#import "Shared/Canvas/Canvas.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Player.h"
#import "PlayerLyricsTools.h"
#import "PlayerQueue.h"
#import "PlayerMenu.h"

static void fireNativeMore(UIView *nativeBtn) {
    if (!nativeBtn) return;
    if ([nativeBtn isKindOfClass:UIControl.class]) {
        [(UIControl *)nativeBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
        return;
    }
    SGForEachView(nativeBtn, ^(UIView *v) {
        if ([v isKindOfClass:UIControl.class]) {
            [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
    });
}

@interface SGRGlassMenuItem : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL highlightedTint;
@property (nonatomic) BOOL separatorAbove;
@property (nonatomic, copy) void (^action)(void);
@end

@implementation SGRGlassMenuItem
@end

@interface SGRGlassMenuRow : UIControl
@property (nonatomic, strong) SGRGlassMenuItem *item;
@end

@implementation SGRGlassMenuRow {
    UIImageView *_icon;
    UILabel *_title;
    UILabel *_detail;
    UIView *_sep;
}

- (instancetype)initWithItem:(SGRGlassMenuItem *)item {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _item = item;
    self.enabled = item.enabled;

    if (item.separatorAbove) {
        _sep = [UIView new];
        _sep.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
        _sep.userInteractionEnabled = NO;
        [self addSubview:_sep];
    }

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    _icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:item.symbol withConfiguration:cfg]];
    _icon.contentMode = UIViewContentModeCenter;
    _icon.tintColor = item.highlightedTint ? SGRAccent() : (item.enabled ? UIColor.whiteColor : SGRTertiary());
    _icon.userInteractionEnabled = NO;
    [self addSubview:_icon];

    _title = [UILabel new];
    _title.text = item.title;
    _title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _title.textColor = item.enabled ? UIColor.whiteColor : SGRTertiary();
    _title.userInteractionEnabled = NO;
    [self addSubview:_title];

    if (item.detail.length) {
        _detail = [UILabel new];
        _detail.text = item.detail;
        _detail.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
        _detail.textColor = item.highlightedTint ? SGRAccent() : SGRSecondary();
        _detail.textAlignment = NSTextAlignmentRight;
        _detail.userInteractionEnabled = NO;
        [self addSubview:_detail];
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? [UIColor colorWithWhite:1 alpha:0.12] : UIColor.clearColor;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (_sep) _sep.frame = CGRectMake(14, 0, b.size.width - 28, 0.5);
    _icon.frame = CGRectMake(14, round((b.size.height - 24) / 2.0), 24, 24);
    CGFloat detailW = 0;
    if (_detail) {
        [_detail sizeToFit];
        detailW = MIN(92, ceil(_detail.bounds.size.width));
        _detail.frame = CGRectMake(b.size.width - 14 - detailW, round((b.size.height - 18) / 2.0), detailW, 18);
    }
    CGFloat tx = 46;
    CGFloat tw = MAX(40, b.size.width - tx - 14 - (detailW > 0 ? detailW + 8 : 0));
    _title.frame = CGRectMake(tx, round((b.size.height - 20) / 2.0), tw, 20);
}

@end

@interface SGRGlassMenuOverlay : UIView
@property (nonatomic, weak) UIView *nativeMore;
@end

static __weak SGRGlassMenuOverlay *sg_activeMenu;

@implementation SGRGlassMenuOverlay {
    UIControl *_scrim;
    UIView *_panel;
    UIVisualEffectView *_glass;
    NSArray<SGRGlassMenuRow *> *_rows;
    CGRect _anchorFrame;
    BOOL _dismissing;
}

- (instancetype)initWithFrame:(CGRect)frame anchor:(CGRect)anchor items:(NSArray<SGRGlassMenuItem *> *)items {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _anchorFrame = anchor;

    _scrim = [[UIControl alloc] initWithFrame:self.bounds];
    _scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _scrim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.24];
    _scrim.alpha = 0;
    [_scrim addTarget:self action:@selector(dismiss) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_scrim];

    CGFloat panelW = MIN(264, frame.size.width - 32);
    CGFloat rowH = 46;
    CGFloat padV = 6;
    CGFloat panelH = padV * 2 + items.count * rowH;
    CGFloat rightEdge = MIN(frame.size.width - 14, CGRectGetMaxX(anchor));
    CGFloat x = MAX(14, rightEdge - panelW);
    BOOL openUpward = (CGRectGetMidY(anchor) > frame.size.height * 0.48);
    CGFloat y = openUpward ? (CGRectGetMinY(anchor) - panelH - 8) : (CGRectGetMaxY(anchor) + 8);
    y = MAX(56, MIN(frame.size.height - 32 - panelH, y));

    _panel = [[UIView alloc] initWithFrame:CGRectMake(x, y, panelW, panelH)];
    _panel.layer.shadowColor = UIColor.blackColor.CGColor;
    _panel.layer.shadowOpacity = 0.42f;
    _panel.layer.shadowRadius = 24;
    _panel.layer.shadowOffset = CGSizeMake(0, 12);
    _panel.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_panel.bounds cornerRadius:22].CGPath;

    _glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.frame = _panel.bounds;
    _glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    SGShapeGlass(_glass, 22, NO);
    [_panel addSubview:_glass];

    NSMutableArray<SGRGlassMenuRow *> *built = [NSMutableArray arrayWithCapacity:items.count];
    for (NSUInteger i = 0; i < items.count; i++) {
        SGRGlassMenuRow *row = [[SGRGlassMenuRow alloc] initWithItem:items[i]];
        row.frame = CGRectMake(0, padV + i * rowH, panelW, rowH);
        [row addTarget:self action:@selector(rowTapped:) forControlEvents:UIControlEventTouchUpInside];
        [_glass.contentView addSubview:row];
        [built addObject:row];
    }
    _rows = built;
    [self addSubview:_panel];

    // Anchor right at the ⋯ button corner (bottom-right when opening up, top-right when opening down).
    CGRect f = _panel.frame;
    _panel.layer.anchorPoint = CGPointMake(0.90, openUpward ? 0.96 : 0.04);
    _panel.frame = f;
    return self;
}

- (void)presentAnimated {
    if (SGRReduceMotion()) {
        _scrim.alpha = 1;
        _panel.alpha = 1;
        _panel.transform = CGAffineTransformIdentity;
        return;
    }
    _panel.alpha = 0;
    _panel.transform = CGAffineTransformMakeScale(0.22, 0.22);
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.80 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.38 timingParameters:timing];
    [anim addAnimations:^{
        self->_scrim.alpha = 1;
        self->_panel.alpha = 1;
        self->_panel.transform = CGAffineTransformIdentity;
    }];
    [anim startAnimation];
}

- (void)dismissWithCompletion:(void (^)(void))done {
    if (_dismissing) return;
    _dismissing = YES;
    if (SGRReduceMotion()) {
        [self removeFromSuperview];
        if (done) done();
        return;
    }
    UISpringTimingParameters *timing = [[UISpringTimingParameters alloc] initWithDampingRatio:0.92 initialVelocity:CGVectorMake(0, 0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.24 timingParameters:timing];
    [anim addAnimations:^{
        self->_scrim.alpha = 0;
        self->_panel.alpha = 0;
        self->_panel.transform = CGAffineTransformMakeScale(0.28, 0.28);
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        [self removeFromSuperview];
        if (done) done();
    }];
    [anim startAnimation];
}

- (void)dismiss {
    [self dismissWithCompletion:nil];
}

- (void)rowTapped:(SGRGlassMenuRow *)row {
    SGPlayFeedback(SGFeedbackToggle);
    void (^act)(void) = row.item.action;
    [self dismissWithCompletion:^{
        if (act) act();
    }];
}

@end

static void presentModalNav(UIViewController *vc, BOOL sheetDetents) {
    UIViewController *top = SGTopController();
    if (!top || !vc) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.navigationBar.barStyle = UIBarStyleBlack;
    nav.navigationBar.tintColor = UIColor.whiteColor;
    if (sheetDetents) {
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
    }
    __weak UINavigationController *weakNav = nav;
    UIAction *close = [UIAction actionWithHandler:^(__unused UIAction *a) {
        [weakNav dismissViewControllerAnimated:YES completion:nil];
    }];
    vc.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone primaryAction:close];
    [top presentViewController:nav animated:YES completion:nil];
}

static SGRGlassMenuItem *makeItem(NSString *title, NSString *detail, NSString *symbol, BOOL enabled, BOOL tint, BOOL sep, void (^action)(void)) {
    SGRGlassMenuItem *it = [SGRGlassMenuItem new];
    it.title = title;
    it.detail = detail;
    it.symbol = symbol;
    it.enabled = enabled;
    it.highlightedTint = tint;
    it.separatorAbove = sep;
    it.action = action;
    return it;
}

static void shareCurrentTrack(UIView *anchor) {
    SPTPlayerTrack *track = SGPlayerState().track;
    NSString *uri = track ? SGURIString(track.URI) : nil;
    NSArray<NSString *> *parts = [uri componentsSeparatedByString:@":"];
    NSURL *url = (parts.count >= 3 && [parts[1] isEqualToString:@"track"])
        ? [NSURL URLWithString:[NSString stringWithFormat:@"https://open.spotify.com/track/%@", parts[2]]]
        : nil;
    NSMutableArray *activityItems = [NSMutableArray array];
    if (track.trackTitle.length && track.artistName.length) {
        [activityItems addObject:[NSString stringWithFormat:@"%@ — %@", track.trackTitle, track.artistName]];
    }
    if (url) [activityItems addObject:url];
    if (!activityItems.count) return;
    UIViewController *top = SGTopController();
    if (!top) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:activityItems applicationActivities:nil];
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    if (vc.popoverPresentationController && anchor) {
        vc.popoverPresentationController.sourceView = anchor;
        vc.popoverPresentationController.sourceRect = anchor.bounds;
    }
    [top presentViewController:vc animated:YES completion:nil];
}

UIMenu *SGRPlayerBuildMoreMenu(UIView *anchorButton, UIView *nativeMoreButton) {
    __weak UIView *weakAnchor = anchorButton;
    __weak UIView *weakNative = nativeMoreButton;

    UIDeferredMenuElement *provider = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        BOOL lyricsOpen = SGRPlayerLyricsOpen();
        BOOL queueOpen = SGRPlayerQueueOpen();
        NSString *hapticsStatus = SGMusicHapticsMenuStatus();
        BOOL musicHapticsOn = ![hapticsStatus isEqualToString:@"Off"];
        BOOL sleepOn = SGRSleepTimerActive();
        NSString *dspSummary = SGDSPSummary();
        NSString *playingTrackID = SGKaraokePlayingTrack();
        NSString *lyricsSourceStatus = SGLyricsCurrentSourceSummary(playingTrackID);
        NSString *lyricsTimingStatus = SGLyricsTimingOffsetMenuSummary(playingTrackID);
        BOOL timingAdjusted = (SGLyricsEffectiveTimingOffsetMs(playingTrackID) != 0);

        // Top inline icon row (Chroma / Apple Music compact quick actions).
        UIAction *quickLyrics = [UIAction actionWithTitle:@"Lyrics"
                                                    image:[UIImage systemImageNamed:(lyricsOpen ? @"quote.bubble.fill" : @"quote.bubble")]
                                               identifier:nil
                                                  handler:^(__unused UIAction *a) {
            SGRPlayerToggleLyrics();
        }];
        UIAction *quickQueue = [UIAction actionWithTitle:@"Queue"
                                                   image:[UIImage systemImageNamed:@"list.bullet"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            SGRPlayerToggleQueue();
        }];
        UIAction *quickShare = [UIAction actionWithTitle:@"Share"
                                                   image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            shareCurrentTrack(weakAnchor);
        }];
        UIMenu *quickRow = [UIMenu menuWithTitle:@""
                                           image:nil
                                      identifier:nil
                                         options:UIMenuOptionsDisplayInline
                                        children:@[quickLyrics, quickQueue, quickShare]];
        if (@available(iOS 16.0, *)) {
            quickRow.preferredElementSize = UIMenuElementSizeSmall;
        }

        // Standard vertical Prism / track options.
        UIAction *audioRoute = [UIAction actionWithTitle:@"Audio Route & Quality"
                                                   image:[UIImage systemImageNamed:@"hifispeaker.fill"]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
            SGRPlayerPresentAudioRoutePopover();
        }];
        UIAction *dsp = [UIAction actionWithTitle:@"Audio Effects"
                                            image:[UIImage systemImageNamed:@"waveform"]
                                       identifier:nil
                                          handler:^(__unused UIAction *a) {
            presentModalNav(SGDSPSettingsPage(), NO);
        }];
        dsp.subtitle = dspSummary;

        UIAction *haptics = [UIAction actionWithTitle:@"Music Haptics"
                                                image:[UIImage systemImageNamed:@"iphone.radiowaves.left.and.right"]
                                           identifier:nil
                                              handler:^(__unused UIAction *a) {
            SGPlayFeedback(SGFeedbackSheet);
            presentModalNav(SGMusicHapticsSettingsPage(), YES);
        }];
        haptics.subtitle = hapticsStatus;
        haptics.state = musicHapticsOn ? UIMenuElementStateOn : UIMenuElementStateOff;

        UIAction *lyricsSource = [UIAction actionWithTitle:@"Lyrics Source"
                                                     image:[UIImage systemImageNamed:@"text.quote"]
                                                identifier:nil
                                                   handler:^(__unused UIAction *a) {
            SGPlayFeedback(SGFeedbackSheet);
            SGRPlayerPresentLyricsSourceSheet();
        }];
        lyricsSource.subtitle = lyricsSourceStatus;

        UIAction *lyricsTiming = [UIAction actionWithTitle:@"Lyrics Timing"
                                                     image:[UIImage systemImageNamed:@"timer"]
                                                identifier:nil
                                                   handler:^(__unused UIAction *a) {
            SGRPlayerPresentLyricsTimingTray();
        }];
        lyricsTiming.subtitle = lyricsTimingStatus;
        lyricsTiming.state = timingAdjusted ? UIMenuElementStateOn : UIMenuElementStateOff;

        UIAction *sleep = [UIAction actionWithTitle:@"Sleep Timer"
                                              image:[UIImage systemImageNamed:@"moon.fill"]
                                         identifier:nil
                                            handler:^(__unused UIAction *a) {
            SGRPlayerPresentSleepTimerPicker(weakAnchor);
        }];
        sleep.subtitle = sleepOn ? SGRSleepTimerSummary() : @"Off";
        sleep.state = sleepOn ? UIMenuElementStateOn : UIMenuElementStateOff;

        if (lyricsOpen) quickLyrics.state = UIMenuElementStateOn;
        if (queueOpen) quickQueue.state = UIMenuElementStateOn;

        // Native Spotify track options fallback section.
        UIAction *native = [UIAction actionWithTitle:@"Spotify Track Options"
                                               image:[UIImage systemImageNamed:@"ellipsis.circle"]
                                          identifier:nil
                                             handler:^(__unused UIAction *a) {
            fireNativeMore(weakNative);
        }];
        native.subtitle = @"Add to Playlist, Queue & more";
        UIMenu *fallbackSection = [UIMenu menuWithTitle:@""
                                                  image:nil
                                             identifier:nil
                                                options:UIMenuOptionsDisplayInline
                                               children:@[native]];

        // Optional Pin / Download Animated Artwork action when current track has a Canvas.
        NSMutableArray<UIMenuElement *> *menuItems = [NSMutableArray arrayWithArray:@[quickRow, lyricsSource, lyricsTiming, audioRoute, dsp, haptics, sleep]];
        SGCanvasManager *cm = [SGCanvasManager shared];
        if (SGCanvasEnabled() && cm.currentAsset) {
            BOOL pinned = [cm isCurrentAssetPinned];
            UIAction *pinArt = [UIAction actionWithTitle:(pinned ? @"Unpin Animated Artwork" : @"Pin Animated Artwork")
                                                   image:[UIImage systemImageNamed:(pinned ? @"pin.slash.fill" : @"pin.fill")]
                                              identifier:nil
                                                 handler:^(__unused UIAction *a) {
                SGPlayFeedback(SGFeedbackAdd);
                [[SGCanvasManager shared] togglePinCurrentAssetWithCompletion:nil];
            }];
            pinArt.subtitle = pinned ? @"Saved permanently" : @"Save offline (exempt from cache limit)";
            if (pinned) pinArt.state = UIMenuElementStateOn;
            [menuItems addObject:pinArt];
        }
        [menuItems addObject:fallbackSection];

        completion(menuItems);
    }];

    return [UIMenu menuWithChildren:@[provider]];
}

void SGRPlayerPresentGlassMenu(UIView *anchorButton, UIView *nativeMoreButton) {
    UIWindow *window = anchorButton.window;
    if (!window) {
        fireNativeMore(nativeMoreButton);
        return;
    }
    if (sg_activeMenu.superview) {
        [sg_activeMenu dismiss];
        return;
    }

    BOOL lyricsAvail = SGRPlayerLyricsAvailable() || SGRPlayerLyricsOpen();
    BOOL lyricsOpen = SGRPlayerLyricsOpen();
    NSString *hapticsStatus = SGMusicHapticsMenuStatus();
    BOOL musicHapticsOn = ![hapticsStatus isEqualToString:@"Off"];
    BOOL sleepOn = SGRSleepTimerActive();
    NSString *dspSummary = SGDSPSummary();
    NSString *playingTrackID = SGKaraokePlayingTrack();
    NSString *lyricsSourceStatus = SGLyricsCurrentSourceSummary(playingTrackID);
    NSString *lyricsTimingStatus = SGLyricsTimingOffsetMenuSummary(playingTrackID);
    BOOL timingAdjusted = (SGLyricsEffectiveTimingOffsetMs(playingTrackID) != 0);

    __weak UIView *weakAnchor = anchorButton;
    __weak UIView *weakNative = nativeMoreButton;

    // Strictly real, working Prism features currently implemented in this build (no dummy items).
    NSArray<SGRGlassMenuItem *> *items = @[
        makeItem(@"Lyrics", lyricsOpen ? @"On" : (lyricsAvail ? @"Off" : @"None"),
                 lyricsOpen ? @"quote.bubble.fill" : @"quote.bubble",
                 YES, lyricsOpen, NO, ^{
            SGRPlayerToggleLyrics();
        }),
        makeItem(@"Lyrics Source", lyricsSourceStatus, @"text.quote", YES, NO, NO, ^{
            SGRPlayerPresentLyricsSourceSheet();
        }),
        makeItem(@"Lyrics Timing", lyricsTimingStatus, @"timer", YES, timingAdjusted, NO, ^{
            SGRPlayerPresentLyricsTimingTray();
        }),
        makeItem(@"Continue Playing", SGRPlayerQueueOpen() ? @"On" : nil, @"list.bullet", YES, SGRPlayerQueueOpen(), NO, ^{
            SGRPlayerToggleQueue();
        }),
        makeItem(@"Audio Effects", dspSummary, @"waveform", YES, ![dspSummary isEqualToString:@"Off"], NO, ^{
            presentModalNav(SGDSPSettingsPage(), NO);
        }),
        makeItem(@"Music Haptics", hapticsStatus, @"iphone.radiowaves.left.and.right",
                 YES, musicHapticsOn, NO, ^{
            presentModalNav(SGMusicHapticsSettingsPage(), YES);
        }),
        makeItem(@"Sleep Timer", sleepOn ? SGRSleepTimerSummary() : @"Off", @"moon.fill",
                 YES, sleepOn, NO, ^{
            SGRPlayerPresentSleepTimerPicker(weakAnchor);
        }),
        makeItem(@"Audio Route & Quality", nil, @"hifispeaker.fill", YES, NO, NO, ^{
            SGRPlayerPresentAudioRoutePopover();
        }),
        makeItem(@"Spotify Track Options", nil, @"ellipsis.circle", YES, NO, YES, ^{
            fireNativeMore(weakNative);
        }),
    ];

    CGRect anchorRect = [anchorButton convertRect:anchorButton.bounds toView:window];
    SGRGlassMenuOverlay *overlay = [[SGRGlassMenuOverlay alloc] initWithFrame:window.bounds anchor:anchorRect items:items];
    overlay.nativeMore = nativeMoreButton;
    [window addSubview:overlay];
    sg_activeMenu = overlay;
    SGPlayFeedback(SGFeedbackToggle);
    [overlay presentAnimated];
}

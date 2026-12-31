// Understated matte Apple Music-style Audio Quality badge placed BELOW the scrub bar on Now Playing.
// Zero Liquid Glass on the badge itself; toggleable via SGRKeyAudioQualityPill. Tapping opens a
// compact audio route sheet inspecting AVAudioSession.sharedInstance.currentRoute.
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Player/PlayerState.h"
#import "Player.h"

#pragma mark - Quality & Route Introspection

static NSString *formatKHzFromHz(NSInteger hz) {
    if (hz <= 0) return nil;
    if ((hz % 1000) == 0) return [NSString stringWithFormat:@"%ld kHz", (long)(hz / 1000)];
    return [NSString stringWithFormat:@"%.1f kHz", hz / 1000.0];
}

static NSString *qualityLabelFromLevelString(NSString *levelStr, NSInteger sampleRateHz) {
    if (![levelStr isKindOfClass:NSString.class] || !levelStr.length) return nil;
    NSString *lower = levelStr.lowercaseString;
    if ([lower isEqualToString:@"hifi24"] || [lower isEqualToString:@"hifi_24"]) {
        NSString *khz = formatKHzFromHz(sampleRateHz);
        return khz ? [NSString stringWithFormat:@"Hi-Res Lossless · %@ FLAC", khz] : @"Hi-Res Lossless · FLAC";
    }
    if ([lower isEqualToString:@"hifi"]) {
        NSString *khz = formatKHzFromHz(sampleRateHz);
        return khz ? [NSString stringWithFormat:@"Lossless · %@ FLAC", khz] : @"Lossless · FLAC";
    }
    if ([lower isEqualToString:@"very_high"] || [lower isEqualToString:@"veryhigh"]) return @"Very High · 320 kbps OGG";
    if ([lower isEqualToString:@"high"]) return @"High · 160 kbps OGG";
    if ([lower isEqualToString:@"normal"]) return @"Normal · 96 kbps OGG";
    if ([lower isEqualToString:@"petrel"] || [lower isEqualToString:@"low"]) return @"Low · 24 kbps OGG";
    return nil;
}

static NSString *activeQualityString(void) {
    SPTPlayerState *state = SGPlayerState();

    // 1. Authoritative live SPTPlaybackQuality reported on the active SPTPlayerState.
    id pq = [state respondsToSelector:@selector(playbackQuality)]
        ? ((id (*)(id, SEL))objc_msgSend)(state, @selector(playbackQuality)) : nil;
    if (pq) {
        NSInteger streamHz = [pq respondsToSelector:@selector(playingSampleRateHz)]
            ? ((NSInteger (*)(id, SEL))objc_msgSend)(pq, @selector(playingSampleRateHz)) : 0;
        NSDictionary *pqDict = [pq respondsToSelector:@selector(serializedDictionary)]
            ? ((id (*)(id, SEL))objc_msgSend)(pq, @selector(serializedDictionary)) : nil;
        if (streamHz <= 0 && [pqDict[@"playing_sample_rate_hz"] respondsToSelector:@selector(integerValue)]) {
            streamHz = [pqDict[@"playing_sample_rate_hz"] integerValue];
        }

        NSString *levelStr = nil;
        if ([pq respondsToSelector:@selector(bitrateLevel)] && [pq respondsToSelector:@selector(bitrateLevelToString:)]) {
            NSUInteger lvl = ((NSUInteger (*)(id, SEL))objc_msgSend)(pq, @selector(bitrateLevel));
            levelStr = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(pq, @selector(bitrateLevelToString:), lvl);
        }
        if ((!levelStr.length || [levelStr.lowercaseString containsString:@"unknown"]) &&
            [pqDict[@"bitrate_level"] isKindOfClass:NSString.class]) {
            levelStr = pqDict[@"bitrate_level"];
        }

        NSString *resolved = qualityLabelFromLevelString(levelStr, streamHz);
        if (resolved) return resolved;

        // Check if file_origin is local_file / hifi_status active
        if ([pqDict[@"hifi_status"] isKindOfClass:NSString.class]) {
            NSString *hs = [pqDict[@"hifi_status"] lowercaseString];
            if ([hs containsString:@"hifi"] || [hs containsString:@"lossless"]) {
                NSString *khz = formatKHzFromHz(streamHz);
                return khz ? [NSString stringWithFormat:@"Lossless · %@ FLAC", khz] : @"Lossless · FLAC";
            }
        }
    }

    // 2. Track metadata inspection when playbackQuality is absent or unknown.
    NSDictionary *meta = [state.track respondsToSelector:@selector(metadata)] ? state.track.metadata : nil;
    if ([meta isKindOfClass:NSDictionary.class]) {
        id fmtObj = meta[@"audio_format"] ?: meta[@"codec"];
        NSString *format = [fmtObj isKindOfClass:NSString.class] ? (NSString *)fmtObj : @"";
        NSString *lower = format.lowercaseString;
        id losslessObj = meta[@"is_lossless"];
        BOOL isLossless = [losslessObj isKindOfClass:NSString.class] && [losslessObj isEqualToString:@"true"];
        if ([lower containsString:@"flac"] || [lower containsString:@"lossless"] || isLossless) {
            double sr = AVAudioSession.sharedInstance.sampleRate;
            NSString *khz = formatKHzFromHz((NSInteger)llround(sr));
            return (sr >= 44100 && khz) ? [NSString stringWithFormat:@"Lossless · %@ FLAC", khz] : @"Lossless · FLAC";
        }
        id brObj = meta[@"bitrate"];
        NSInteger bitrate = [brObj respondsToSelector:@selector(integerValue)] ? [brObj integerValue] : 0;
        if (bitrate >= 300) return @"Very High · 320 kbps OGG";
        if (bitrate >= 150) return @"High · 160 kbps OGG";
        if (bitrate >= 90) return @"Normal · 96 kbps OGG";
        if (bitrate > 0) return [NSString stringWithFormat:@"Low · %ld kbps OGG", (long)bitrate];
        id localObj = meta[@"is_local"];
        if ([localObj isKindOfClass:NSString.class] && [localObj isEqualToString:@"true"]) return @"Local File";
    }

    // 3. Explicit user streaming setting only if Spotify actually stored a tier (never fabricate 320 kbps).
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    id raw = [ud objectForKey:@"audio.play_bitrate_enumeration"]
          ?: [ud objectForKey:@"SPTAudioStreamingQuality"]
          ?: [ud objectForKey:@"com.spotify.streaming.quality"];
    if ([raw respondsToSelector:@selector(integerValue)]) {
        NSInteger tier = [raw integerValue];
        if (tier >= 5) return @"Lossless · FLAC";
        if (tier == 4) return @"Very High · 320 kbps OGG";
        if (tier == 3) return @"High · 160 kbps OGG";
        if (tier == 2) return @"Normal · 96 kbps OGG";
        if (tier == 1) return @"Low · 24 kbps OGG";
    }
    return state.track ? @"Active Stream" : @"Audio Output";
}

static NSString *symbolForPort(AVAudioSessionPortDescription *port) {
    if (!port) return @"airplayaudio";
    AVAudioSessionPort portType = port.portType;
    NSString *name = port.portName.lowercaseString ?: @"";
    if ([portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothLE] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothHFP]) {
        if ([name containsString:@"airpods max"]) return @"airpodsmax";
        if ([name containsString:@"airpods pro"]) return @"airpodspro";
        if ([name containsString:@"airpods"]) return @"airpods";
        if ([name containsString:@"beats"]) return @"beats.headphones";
        if ([name containsString:@"speaker"] || [name containsString:@"homepod"] || [name containsString:@"bose"] || [name containsString:@"jbl"] || [name containsString:@"sonos"]) {
            return @"hifispeaker.fill";
        }
        return @"headphones";
    }
    if ([portType isEqualToString:AVAudioSessionPortHeadphones]) return @"headphones";
    if ([portType isEqualToString:AVAudioSessionPortUSBAudio]) return @"cable.connector";
    if ([portType isEqualToString:AVAudioSessionPortAirPlay]) return @"airplayaudio";
    if ([portType isEqualToString:AVAudioSessionPortCarAudio]) return @"car.fill";
    if ([portType isEqualToString:AVAudioSessionPortHDMI]) return @"tv.fill";
    return @"waveform";
}

static NSString *transportLabelForPort(AVAudioSessionPortDescription *port) {
    AVAudioSessionPort type = port.portType;
    if ([type isEqualToString:AVAudioSessionPortBluetoothA2DP]) return @"Bluetooth · A2DP";
    if ([type isEqualToString:AVAudioSessionPortBluetoothLE]) return @"Bluetooth LE Audio";
    if ([type isEqualToString:AVAudioSessionPortBluetoothHFP]) return @"Bluetooth · HFP";
    if ([type isEqualToString:AVAudioSessionPortUSBAudio]) return @"USB Audio";
    if ([type isEqualToString:AVAudioSessionPortHeadphones]) return @"Wired Headphones";
    if ([type isEqualToString:AVAudioSessionPortAirPlay]) return @"AirPlay";
    if ([type isEqualToString:AVAudioSessionPortCarAudio]) return @"CarPlay";
    if ([type isEqualToString:AVAudioSessionPortBuiltInSpeaker]) return @"Built-in Speaker";
    if ([type isEqualToString:AVAudioSessionPortBuiltInReceiver]) return @"Built-in Receiver";
    return type ?: @"Audio Output";
}

#pragma mark - Compact Route Sheet (Liquid Glass)

static UIVisualEffect *audioRouteSheetEffect(void) {
    static Class glassClass;
    static BOOL hasStyle;
    static SEL setTintColor;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        glassClass = NSClassFromString(@"UIGlassEffect");
        hasStyle = [glassClass respondsToSelector:@selector(effectWithStyle:)];
        setTintColor = NSSelectorFromString(@"setTintColor:");
    });
    if (hasStyle) {
        // UIGlassEffectStyleRegular = 0 on iOS 26+; keep tintColor nil so vibrant artwork refracts cleanly.
        UIVisualEffect *effect = [glassClass effectWithStyle:0];
        if (effect && [effect respondsToSelector:setTintColor]) {
            ((void (*)(id, SEL, id))objc_msgSend)(effect, setTintColor, nil);
        }
        if (effect) return effect;
    }
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
}

static void applyRouteTextShadow(UILabel *label) {
    label.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.38].CGColor;
    label.layer.shadowOpacity = 1.0f;
    label.layer.shadowRadius = 2.0;
    label.layer.shadowOffset = CGSizeMake(0.0, 0.5);
}

@interface SGRAudioRoutePopover : UIViewController <SGPlayerStateObserver>
@end

@implementation SGRAudioRoutePopover {
    UIControl *_dimBackdrop;
    UIView *_cardContainer;
    UIVisualEffectView *_backdrop;
    UIView *_contrastScrim;
    UIView *_grabber;
    UIView *_iconBadge;
    UIView *_divider;
    UIImageView *_iconView;
    UILabel *_deviceLabel;
    UILabel *_transportLabel;
    UILabel *_qualityValue;
    UILabel *_sampleRateValue;
    UILabel *_channelsValue;
    UILabel *_latencyValue;
    BOOL _hasPresented;
    BOOL _isDismissing;
}

static const CGFloat kAudioRouteCardHeight = 258.0;

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    // Fully transparent root over Now Playing (UIModalPresentationOverFullScreen avoids
    // UISheetPresentationController's opaque UIDropShadowView backing behind Liquid Glass).
    self.view.backgroundColor = UIColor.clearColor;
    self.view.opaque = NO;

    _dimBackdrop = [[UIControl alloc] initWithFrame:self.view.bounds];
    _dimBackdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _dimBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.16];
    _dimBackdrop.alpha = 0.0;
    [_dimBackdrop addTarget:self action:@selector(dismissAnimated) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_dimBackdrop];

    _cardContainer = [UIView new];
    _cardContainer.backgroundColor = UIColor.clearColor;
    _cardContainer.opaque = NO;
    _cardContainer.clipsToBounds = NO;
    _cardContainer.layer.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.36].CGColor;
    _cardContainer.layer.shadowOpacity = 1.0f;
    _cardContainer.layer.shadowRadius = 22.0;
    _cardContainer.layer.shadowOffset = CGSizeMake(0.0, 10.0);
    [self.view addSubview:_cardContainer];

    _backdrop = [[UIVisualEffectView alloc] initWithEffect:audioRouteSheetEffect()];
    _backdrop.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _backdrop.backgroundColor = UIColor.clearColor;
    _backdrop.opaque = NO;
    _backdrop.contentView.backgroundColor = UIColor.clearColor;
    _backdrop.contentView.opaque = NO;
    _backdrop.layer.cornerRadius = 32.0;
    _backdrop.layer.cornerCurve = kCACornerCurveContinuous;
    _backdrop.layer.borderWidth = 0.5;
    _backdrop.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    _backdrop.clipsToBounds = YES;
    _backdrop.alpha = 1.0;
    [_cardContainer addSubview:_backdrop];

    // Whisper-light luminance veil (alpha 0.06) so colorful Fluid Artwork / Canvas refracts clearly
    // right through the Liquid Glass card while text shadows keep every label razor-sharp.
    _contrastScrim = [[UIView alloc] initWithFrame:CGRectZero];
    _contrastScrim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
    _contrastScrim.userInteractionEnabled = NO;
    [_backdrop.contentView addSubview:_contrastScrim];

    _grabber = [UIView new];
    _grabber.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.34];
    _grabber.layer.cornerRadius = 2.25;
    _grabber.layer.cornerCurve = kCACornerCurveContinuous;
    _grabber.userInteractionEnabled = NO;
    [_backdrop.contentView addSubview:_grabber];

    _iconBadge = [UIView new];
    _iconBadge.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    _iconBadge.layer.cornerRadius = 21.0;
    _iconBadge.layer.cornerCurve = kCACornerCurveContinuous;
    _iconBadge.layer.borderWidth = 0.5;
    _iconBadge.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    _iconBadge.userInteractionEnabled = NO;
    [_backdrop.contentView addSubview:_iconBadge];

    _iconView = [UIImageView new];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.tintColor = SGRAccent();
    [_iconBadge addSubview:_iconView];

    _deviceLabel = [UILabel new];
    _deviceLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    _deviceLabel.textColor = UIColor.whiteColor;
    applyRouteTextShadow(_deviceLabel);
    [_backdrop.contentView addSubview:_deviceLabel];

    _transportLabel = [UILabel new];
    _transportLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _transportLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.78];
    applyRouteTextShadow(_transportLabel);
    [_backdrop.contentView addSubview:_transportLabel];

    _divider = [UIView new];
    _divider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    _divider.userInteractionEnabled = NO;
    [_backdrop.contentView addSubview:_divider];

    _qualityValue = [self addSpecRow:@"Stream Tier" atY:102];
    _sampleRateValue = [self addSpecRow:@"Sample Rate" atY:136];
    _channelsValue = [self addSpecRow:@"Channels" atY:170];
    _latencyValue = [self addSpecRow:@"I/O Buffer" atY:204];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleCardPan:)];
    [_cardContainer addGestureRecognizer:pan];

    SGAddPlayerStateObserver(self);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshRoute)
                                               name:AVAudioSessionRouteChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshRoute)
                                               name:AVAudioSessionMediaServicesWereResetNotification object:nil];
    [self refreshRoute];
}

- (CGRect)settledCardFrame {
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    CGFloat inset = 12.0;
    CGFloat safeBottom = MAX(self.view.safeAreaInsets.bottom, 12.0);
    CGFloat cardW = MAX(240.0, w - inset * 2.0);
    CGFloat cardY = MAX(safeBottom, h - safeBottom - kAudioRouteCardHeight);
    return CGRectMake(round((w - cardW) * 0.5), round(cardY), round(cardW), kAudioRouteCardHeight);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_hasPresented) return;
    _hasPresented = YES;

    CGRect settled = [self settledCardFrame];
    CGFloat slideDist = self.view.bounds.size.height - settled.origin.y + 32.0;
    _cardContainer.frame = settled;
    [self layoutCardContentsForWidth:settled.size.width];
    _cardContainer.transform = CGAffineTransformMakeTranslation(0.0, slideDist);

    [UIView animateWithDuration:0.40
                          delay:0.0
         usingSpringWithDamping:0.86
          initialSpringVelocity:0.25
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_dimBackdrop.alpha = 1.0;
        self->_cardContainer.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)dismissAnimated {
    if (_isDismissing) return;
    _isDismissing = YES;
    CGRect settled = [self settledCardFrame];
    CGFloat slideDist = self.view.bounds.size.height - settled.origin.y + 36.0;
    [UIView animateWithDuration:0.24
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_dimBackdrop.alpha = 0.0;
        self->_cardContainer.transform = CGAffineTransformMakeTranslation(0.0, slideDist);
    } completion:^(__unused BOOL finished) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }];
}

- (void)handleCardPan:(UIPanGestureRecognizer *)gr {
    if (_isDismissing) return;
    CGPoint trans = [gr translationInView:self.view];
    CGPoint vel = [gr velocityInView:self.view];
    switch (gr.state) {
        case UIGestureRecognizerStateChanged: {
            CGFloat dy = trans.y >= 0 ? trans.y : -(sqrt(fabs(trans.y)) * 3.0);
            _cardContainer.transform = CGAffineTransformMakeTranslation(0.0, dy);
            CGFloat fade = MAX(0.0, MIN(1.0, 1.0 - (MAX(0.0, dy) / 220.0)));
            _dimBackdrop.alpha = fade;
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            if (trans.y > 60.0 || vel.y > 450.0) {
                [self dismissAnimated];
            } else {
                [UIView animateWithDuration:0.32
                                      delay:0.0
                     usingSpringWithDamping:0.86
                      initialSpringVelocity:0.2
                                    options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                                 animations:^{
                    self->_cardContainer.transform = CGAffineTransformIdentity;
                    self->_dimBackdrop.alpha = 1.0;
                } completion:nil];
            }
            break;
        }
        default:
            break;
    }
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    [self refreshRoute];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (UILabel *)addSpecRow:(NSString *)title atY:(CGFloat)y {
    UILabel *left = [[UILabel alloc] initWithFrame:CGRectMake(20, y, 130, 22)];
    left.text = title;
    left.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    left.textColor = [UIColor colorWithWhite:1.0 alpha:0.78];
    applyRouteTextShadow(left);
    [_backdrop.contentView addSubview:left];

    UILabel *right = [[UILabel alloc] initWithFrame:CGRectMake(150, y, 190, 22)];
    right.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold]);
    right.textColor = UIColor.whiteColor;
    right.textAlignment = NSTextAlignmentRight;
    right.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    applyRouteTextShadow(right);
    [_backdrop.contentView addSubview:right];
    return right;
}

- (void)refreshRoute {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshRoute]; });
        return;
    }
    AVAudioSession *session = AVAudioSession.sharedInstance;
    AVAudioSessionPortDescription *outPort = session.currentRoute.outputs.firstObject;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
    _iconView.image = [UIImage systemImageNamed:symbolForPort(outPort) withConfiguration:cfg];
    _deviceLabel.text = outPort.portName.length ? outPort.portName : @"iPhone Speaker";
    _transportLabel.text = transportLabelForPort(outPort);

    _qualityValue.text = activeQualityString();
    double sr = session.sampleRate;
    _sampleRateValue.text = sr > 0 ? [NSString stringWithFormat:@"%.1f kHz", sr / 1000.0] : @"Unavailable";
    NSInteger ch = session.outputNumberOfChannels;
    if (ch == 2) _channelsValue.text = @"Stereo · 2 ch";
    else if (ch == 1) _channelsValue.text = @"Mono · 1 ch";
    else if (ch > 0) _channelsValue.text = [NSString stringWithFormat:@"%ld ch", (long)ch];
    else _channelsValue.text = @"Unavailable";
    double bufMs = session.IOBufferDuration * 1000.0;
    _latencyValue.text = bufMs > 0 ? [NSString stringWithFormat:@"%.1f ms", bufMs] : @"Unavailable";
}

- (void)layoutCardContentsForWidth:(CGFloat)w {
    _backdrop.frame = _cardContainer.bounds;
    _contrastScrim.frame = _backdrop.contentView.bounds;
    _grabber.frame = CGRectMake(round((w - 36.0) * 0.5), 10.0, 36.0, 4.5);
    _iconBadge.frame = CGRectMake(20, 30, 42, 42);
    _iconView.frame = CGRectInset(_iconBadge.bounds, 8, 8);
    _deviceLabel.frame = CGRectMake(74, 30, MAX(80, w - 94), 22);
    _transportLabel.frame = CGRectMake(74, 52, MAX(80, w - 94), 18);
    _divider.frame = CGRectMake(20, 86, MAX(0, w - 40), 1.0 / UIScreen.mainScreen.scale);
    for (UILabel *val in @[_qualityValue, _sampleRateValue, _channelsValue, _latencyValue]) {
        CGRect f = val.frame;
        f.origin.x = 140;
        f.size.width = MAX(80, w - 160);
        val.frame = f;
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (_isDismissing) return;
    CGAffineTransform saved = _cardContainer.transform;
    BOOL hasT = !CGAffineTransformIsIdentity(saved);
    if (hasT) _cardContainer.transform = CGAffineTransformIdentity;
    CGRect settled = [self settledCardFrame];
    if (!CGRectEqualToRect(_cardContainer.frame, settled)) {
        _cardContainer.frame = settled;
    }
    [self layoutCardContentsForWidth:settled.size.width];
    if (hasT) _cardContainer.transform = saved;
}

@end

void SGRPlayerPresentAudioRoutePopover(void) {
    UIViewController *top = SGTopController();
    if (!top) return;
    SGRAudioRoutePopover *pop = [SGRAudioRoutePopover new];
    pop.modalPresentationStyle = UIModalPresentationOverFullScreen;
    pop.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [top presentViewController:pop animated:NO completion:nil];
}

#pragma mark - Flat Matte Audio Quality Badge (NO Liquid Glass, below scrub bar)

static void placeQualityPill(UIView *host, BOOL relayoutStack);

@interface SGRAudioQualityPill : UIControl <SGPlayerStateObserver>
@end

@implementation SGRAudioQualityPill {
    UIImageView *_glyph;
    UILabel *_label;
    NSString *_lastSymbol;
    NSString *_lastText;
    CGSize _cachedSize;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    // Pure bare text + tiny waveform glyph (no background pill, no Liquid Glass).
    self.backgroundColor = UIColor.clearColor;
    [self setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    _glyph = [UIImageView new];
    _glyph.contentMode = UIViewContentModeScaleAspectFit;
    _glyph.tintColor = [UIColor colorWithWhite:1 alpha:0.62];
    _glyph.userInteractionEnabled = NO;
    [self addSubview:_glyph];

    _label = [UILabel new];
    _label.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    _label.textColor = [UIColor colorWithWhite:1 alpha:0.66];
    _label.numberOfLines = 1;
    _label.lineBreakMode = NSLineBreakByClipping;
    _label.adjustsFontSizeToFitWidth = YES;
    _label.minimumScaleFactor = 0.85;
    _label.allowsDefaultTighteningForTruncation = NO;
    _label.userInteractionEnabled = NO;
    [_label setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self addSubview:_label];

    [self addTarget:self action:@selector(openPopover) forControlEvents:UIControlEventTouchUpInside];
    SGAddPlayerStateObserver(self);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refresh)
                                               name:AVAudioSessionRouteChangeNotification object:nil];
    [self refresh];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window && !self.hidden && !SGAppIsBackgrounded()) [self refresh];
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (self.window && !self.hidden && !SGAppIsBackgrounded()) [self refresh];
}

- (CGSize)measurePillSize {
    CGSize textSize = [_label sizeThatFits:CGSizeMake(CGFLOAT_MAX, 24.0)];
    // Generous horizontal slack (+6pt) so swizzled/custom fonts like Nunito never clip or truncate.
    CGFloat w = 8.0 + 10.0 + 4.0 + ceil(textSize.width) + 6.0 + 8.0;
    CGFloat h = MAX(19.0, ceil(_label.font.lineHeight) + 4.0);
    return CGSizeMake(w, h);
}

- (void)refresh {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
        return;
    }
    if (self.hidden || SGAppIsBackgrounded()) return;
    AVAudioSessionPortDescription *outPort = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    NSString *sym = symbolForPort(outPort);
    NSString *text = activeQualityString();
    BOOL changed = NO;
    if (![_lastSymbol isEqualToString:sym]) {
        _lastSymbol = [sym copy];
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:8.5 weight:UIImageSymbolWeightSemibold];
        _glyph.image = [UIImage systemImageNamed:sym withConfiguration:cfg];
        changed = YES;
    }
    if (![_lastText isEqualToString:text]) {
        _lastText = [text copy];
        _label.text = text;
        _cachedSize = [self measurePillSize];
        self.accessibilityLabel = [NSString stringWithFormat:@"Audio quality: %@. Tap for output route.", text];
        changed = YES;
    }
    if (changed) {
        [self invalidateIntrinsicContentSize];
        [self setNeedsLayout];
        // Immediately re-measure & resize pill.frame in the player host so switching from a short
        // placeholder ("Active Stream") to "Very High · 320 kbps OGG" never leaves a stale narrow frame.
        if (self.superview) {
            placeQualityPill(self.superview, NO);
        }
    }
}

- (CGSize)intrinsicContentSize {
    return [self intrinsicPillSize];
}

- (CGSize)intrinsicPillSize {
    _cachedSize = [self measurePillSize];
    return _cachedSize;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat labelMidY = CGRectGetMidY(self.bounds);
    CGRect glyphFrame = CGRectMake(8, round(labelMidY - 5.0), 10, 10);
    if (!CGRectEqualToRect(_glyph.frame, glyphFrame)) _glyph.frame = glyphFrame;
    CGFloat lh = ceil(_label.font.lineHeight);
    CGRect labelFrame = CGRectMake(22, round(labelMidY - lh * 0.5),
                                   MAX(0, self.bounds.size.width - 28), lh);
    if (!CGRectEqualToRect(_label.frame, labelFrame)) _label.frame = labelFrame;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.55 : 1.0;
}

- (void)openPopover {
    SGPlayFeedback(SGFeedbackToggle);
    SGRPlayerPresentAudioRoutePopover();
}

@end

static char kQualityPillKey, kWatchedBottomStackKey;
static __weak UIView *sg_durationUnitView;
static __weak UIView *sg_playerHostView;
static id sg_audioBadgeTransitionToken;

static void placeQualityPill(UIView *host, BOOL relayoutStack) {
    (void)relayoutStack;
    if (!host) return;
    if (SGRPlayerIsTransitioning() || !CATransform3DIsIdentity(host.layer.sublayerTransform)) return;
    SGRAudioQualityPill *pill = objc_getAssociatedObject(host, &kQualityPillKey);
    BOOL enabled = SGFlag(SGRKeyAudioQualityPill, YES);
    if (!enabled) {
        if (pill && !pill.hidden) pill.hidden = YES;
        return;
    }

    UIView *duration = sg_durationUnitView;
    if (!duration || !duration.window || ![duration isDescendantOfView:host]) return;

    // Watch only the specific enclosing UIStackView once instead of hooking UIStackView globally.
    for (UIView *v = duration.superview; v && v != host; v = v.superview) {
        if ([v isKindOfClass:UIStackView.class]) {
            if (!objc_getAssociatedObject(v, &kWatchedBottomStackKey)) {
                objc_setAssociatedObject(v, &kWatchedBottomStackKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                SGRObserveLayout(v, ^(__unused UIView *laid) {
                    UIView *h = sg_playerHostView;
                    if (h) placeQualityPill(h, NO);
                });
            }
            break;
        }
    }

    CGRect scrubRect = [duration convertRect:duration.bounds toView:host];
    if (CGRectIsEmpty(scrubRect) || duration.bounds.size.height < 20.0 || CGRectGetMinY(scrubRect) < host.bounds.size.height * 0.35) {
        if (pill && !pill.hidden) pill.hidden = YES;
        return;
    }

    if (!pill) {
        pill = [[SGRAudioQualityPill alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(host, &kQualityPillKey, pill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (pill.superview != host) [host addSubview:pill];
    if (pill.hidden) {
        pill.hidden = NO;
        [pill refresh];
    }

    CGSize sz = [pill intrinsicPillSize];
    CGFloat maxW = MAX(120.0, host.bounds.size.width - 36.0);
    CGFloat pillW = MIN(sz.width, maxW);
    CGFloat x = round((host.bounds.size.width - pillW) / 2.0);
    CGFloat y = round(CGRectGetMaxY(scrubRect) + 6.0);
    CGRect frame = CGRectMake(x, y, pillW, sz.height);
    if (!CGRectEqualToRect(pill.frame, frame)) pill.frame = frame;
}

static void scheduleQualityPillRelayout(void) {
    if (sg_playerHostView) placeQualityPill(sg_playerHostView, NO);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sg_playerHostView) placeQualityPill(sg_playerHostView, NO);
    });
}

%hook _TtC20NowPlaying_ModesImpl19DurationElementUnit
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    sg_durationUnitView = ((UIViewController *)self).viewIfLoaded;
    scheduleQualityPillRelayout();
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    sg_durationUnitView = ((UIViewController *)self).viewIfLoaded;
    scheduleQualityPillRelayout();
}

- (void)viewDidLayoutSubviews {
    %orig;
    sg_durationUnitView = ((UIViewController *)self).viewIfLoaded;
    if (sg_playerHostView) placeQualityPill(sg_playerHostView, NO);
}
%end

%hook _TtC19NowPlaying_ViewImpl24NowPlayingViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (host && host.bounds.size.height > 200) {
        sg_playerHostView = host;
        scheduleQualityPillRelayout();
    }
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (host && host.bounds.size.height > 200) {
        sg_playerHostView = host;
        scheduleQualityPillRelayout();
    }
}

- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (host && host.bounds.size.height > 200) {
        sg_playerHostView = host;
        placeQualityPill(host, NO);
    }
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    sg_audioBadgeTransitionToken = [NSObject new];
    SGRObservePlayerTransition(sg_audioBadgeTransitionToken, nil, ^(__unused id owner) {
        scheduleQualityPillRelayout();
    });
    SGRequireClasses(@[
        @"_TtC19NowPlaying_ViewImpl24NowPlayingViewController",
        @"_TtC20NowPlaying_ModesImpl19DurationElementUnit",
    ]);
}

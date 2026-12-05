// Subtle Liquid Glass Audio Quality & Route pill on Now Playing.
// Shows live stream tier/codec (e.g. "Very High · 320 kbps OGG" or "Lossless") and opens a compact
// route popover inspecting AVAudioSession.sharedInstance.currentRoute.
#import <AVFoundation/AVFoundation.h>
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Player/PlayerState.h"
#import "Player.h"

#pragma mark - Quality & Route Introspection

static NSString *activeQualityString(void) {
    SPTPlayerState *state = SGPlayerState();
    NSDictionary<NSString *, NSString *> *meta = [state.track respondsToSelector:@selector(metadata)] ? state.track.metadata : nil;
    NSString *format = meta[@"audio_format"] ?: meta[@"codec"] ?: @"";
    NSString *lower = format.lowercaseString;
    if ([lower containsString:@"flac"] || [lower containsString:@"lossless"] || [meta[@"is_lossless"] isEqualToString:@"true"]) {
        double sr = AVAudioSession.sharedInstance.sampleRate;
        if (sr >= 48000) return [NSString stringWithFormat:@"Lossless · %.0f kHz FLAC", sr / 1000.0];
        return @"Lossless · FLAC";
    }
    NSInteger bitrate = meta[@"bitrate"].integerValue;
    if (bitrate >= 300) return @"Very High · 320 kbps OGG";
    if (bitrate >= 150) return @"High · 160 kbps OGG";
    if (bitrate >= 90) return @"Normal · 96 kbps OGG";
    if (bitrate > 0) return [NSString stringWithFormat:@"Low · %ld kbps OGG", (long)bitrate];

    // Fall back to Spotify's persisted streaming bitrate quality tier in NSUserDefaults.
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    id raw = [ud objectForKey:@"audio.play_bitrate_enumeration"]
          ?: [ud objectForKey:@"SPTAudioStreamingQuality"]
          ?: [ud objectForKey:@"com.spotify.streaming.quality"];
    if ([raw respondsToSelector:@selector(integerValue)]) {
        NSInteger tier = [raw integerValue];
        if (tier >= 4) return @"Very High · 320 kbps OGG";
        if (tier == 3) return @"High · 160 kbps OGG";
        if (tier == 2) return @"Normal · 96 kbps OGG";
        if (tier == 1) return @"Low · 24 kbps OGG";
    }
    return @"Very High · 320 kbps OGG";
}

static NSString *symbolForPortType(AVAudioSessionPort portType) {
    if ([portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothLE] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothHFP]) return @"airpodspro";
    if ([portType isEqualToString:AVAudioSessionPortHeadphones]) return @"headphones";
    if ([portType isEqualToString:AVAudioSessionPortUSBAudio]) return @"cable.connector";
    if ([portType isEqualToString:AVAudioSessionPortAirPlay]) return @"airplayaudio";
    if ([portType isEqualToString:AVAudioSessionPortCarAudio]) return @"car.fill";
    if ([portType isEqualToString:AVAudioSessionPortHDMI]) return @"tv.fill";
    return @"hifispeaker.fill";
}

static NSString *transportLabelForPort(AVAudioSessionPortDescription *port) {
    AVAudioSessionPort type = port.portType;
    if ([type isEqualToString:AVAudioSessionPortBluetoothA2DP]) return @"Bluetooth · AAC / SBC";
    if ([type isEqualToString:AVAudioSessionPortBluetoothLE]) return @"Bluetooth LE Audio";
    if ([type isEqualToString:AVAudioSessionPortBluetoothHFP]) return @"Bluetooth Hands-Free";
    if ([type isEqualToString:AVAudioSessionPortUSBAudio]) return @"Wired USB DAC";
    if ([type isEqualToString:AVAudioSessionPortHeadphones]) return @"Wired 3.5mm / DAC";
    if ([type isEqualToString:AVAudioSessionPortAirPlay]) return @"AirPlay";
    if ([type isEqualToString:AVAudioSessionPortCarAudio]) return @"CarPlay Audio";
    if ([type isEqualToString:AVAudioSessionPortBuiltInSpeaker]) return @"Built-in Speaker";
    if ([type isEqualToString:AVAudioSessionPortBuiltInReceiver]) return @"Built-in Receiver";
    return type ?: @"Audio Output";
}

#pragma mark - Compact Route Popover

@interface SGRAudioRoutePopover : UIViewController
@end

@implementation SGRAudioRoutePopover {
    UIVisualEffectView *_glass;
    UIImageView *_iconView;
    UILabel *_deviceLabel;
    UILabel *_transportLabel;
    UILabel *_qualityValue;
    UILabel *_sampleRateValue;
    UILabel *_channelsValue;
    UILabel *_latencyValue;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = UIColor.clearColor;

    _glass = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.frame = self.view.bounds;
    _glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_glass];

    _iconView = [UIImageView new];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.tintColor = SGRAccent();
    [self.view addSubview:_iconView];

    _deviceLabel = [UILabel new];
    _deviceLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    _deviceLabel.textColor = UIColor.whiteColor;
    [self.view addSubview:_deviceLabel];

    _transportLabel = [UILabel new];
    _transportLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _transportLabel.textColor = SGRSecondary();
    [self.view addSubview:_transportLabel];

    _qualityValue = [self addSpecRow:@"Stream Tier" atY:92];
    _sampleRateValue = [self addSpecRow:@"Sample Rate" atY:126];
    _channelsValue = [self addSpecRow:@"Channels" atY:160];
    _latencyValue = [self addSpecRow:@"I/O Buffer" atY:194];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshRoute)
                                               name:AVAudioSessionRouteChangeNotification object:nil];
    [self refreshRoute];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (UILabel *)addSpecRow:(NSString *)title atY:(CGFloat)y {
    UILabel *left = [[UILabel alloc] initWithFrame:CGRectMake(20, y, 130, 22)];
    left.text = title;
    left.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    left.textColor = SGRSecondary();
    [self.view addSubview:left];

    UILabel *right = [[UILabel alloc] initWithFrame:CGRectMake(150, y, 190, 22)];
    right.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold]);
    right.textColor = UIColor.whiteColor;
    right.textAlignment = NSTextAlignmentRight;
    right.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:right];
    return right;
}

- (void)refreshRoute {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    AVAudioSessionPortDescription *outPort = session.currentRoute.outputs.firstObject;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIFontWeightSemibold];
    _iconView.image = [UIImage systemImageNamed:symbolForPortType(outPort.portType) withConfiguration:cfg];
    _deviceLabel.text = outPort.portName.length ? outPort.portName : @"iPhone Speaker";
    _transportLabel.text = transportLabelForPort(outPort);

    _qualityValue.text = activeQualityString();
    double sr = session.sampleRate;
    _sampleRateValue.text = sr > 0 ? [NSString stringWithFormat:@"%.1f kHz", sr / 1000.0] : @"48.0 kHz";
    NSInteger ch = MAX(1, session.outputNumberOfChannels);
    _channelsValue.text = ch == 2 ? @"Stereo · 2 ch" : [NSString stringWithFormat:@"%ld ch", (long)ch];
    double bufMs = session.IOBufferDuration * 1000.0;
    _latencyValue.text = bufMs > 0 ? [NSString stringWithFormat:@"%.1f ms", bufMs] : @"—";
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.view.bounds.size.width;
    _iconView.frame = CGRectMake(20, 26, 36, 36);
    _deviceLabel.frame = CGRectMake(68, 24, w - 88, 22);
    _transportLabel.frame = CGRectMake(68, 46, w - 88, 18);
    for (UILabel *val in @[_qualityValue, _sampleRateValue, _channelsValue, _latencyValue]) {
        CGRect f = val.frame;
        f.origin.x = 140;
        f.size.width = MAX(80, w - 160);
        val.frame = f;
    }
}

@end

#pragma mark - Liquid Glass Audio Quality Pill

@interface SGRAudioQualityPill : UIControl <SGPlayerStateObserver>
@end

@implementation SGRAudioQualityPill {
    UIVisualEffectView *_glass;
    UIImageView *_glyph;
    UILabel *_label;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.clipsToBounds = YES;
    self.layer.cornerRadius = 12;
    self.layer.cornerCurve = kCACornerCurveContinuous;

    _glass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    _glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _glass.userInteractionEnabled = NO;
    SGShapeGlass(_glass, 12, YES);
    [self addSubview:_glass];

    _glyph = [UIImageView new];
    _glyph.contentMode = UIViewContentModeScaleAspectFit;
    _glyph.tintColor = [UIColor colorWithWhite:1 alpha:0.86];
    _glyph.userInteractionEnabled = NO;
    [self addSubview:_glyph];

    _label = [UILabel new];
    _label.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    _label.textColor = [UIColor colorWithWhite:1 alpha:0.88];
    _label.userInteractionEnabled = NO;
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

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!SGAppIsBackgrounded()) [self refresh];
}

- (void)refresh {
    AVAudioSessionPortDescription *outPort = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:10.5 weight:UIFontWeightBold];
    _glyph.image = [UIImage systemImageNamed:symbolForPortType(outPort.portType) withConfiguration:cfg];
    _label.text = activeQualityString();
    [_label sizeToFit];
    self.accessibilityLabel = [NSString stringWithFormat:@"Audio quality: %@. Tap for output route.", _label.text];
    [self setNeedsLayout];
}

- (CGSize)intrinsicPillSize {
    [_label sizeToFit];
    return CGSizeMake(10 + 13 + 5 + ceil(_label.bounds.size.width) + 10, 24);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _glass.frame = self.bounds;
    _glyph.frame = CGRectMake(10, round((self.bounds.size.height - 13) / 2.0), 13, 13);
    _label.frame = CGRectMake(28, round((self.bounds.size.height - _label.bounds.size.height) / 2.0),
                              MAX(0, self.bounds.size.width - 38), _label.bounds.size.height);
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.65 : 1.0;
}

- (void)openPopover {
    SGPlayFeedback(SGFeedbackToggle);
    UIViewController *top = SGTopController();
    if (!top) return;
    SGRAudioRoutePopover *pop = [SGRAudioRoutePopover new];
    pop.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = pop.sheetPresentationController;
    if (sheet) {
        if (@available(iOS 16.0, *)) {
            UISheetPresentationControllerDetent *compact = [UISheetPresentationControllerDetent customDetentWithIdentifier:@"prism.route" resolver:^CGFloat(__unused id<UISheetPresentationControllerDetentResolutionContext> ctx) {
                return 244.0;
            }];
            sheet.detents = @[compact];
        } else {
            sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent];
        }
        sheet.prefersGrabberVisible = YES;
        sheet.preferredCornerRadius = 28;
    }
    [top presentViewController:pop animated:YES completion:nil];
}

@end

static char kQualityPillKey;

static void placeQualityPill(UIView *host) {
    if (!host || !SGFlag(SGRKeyAudioQualityPill, YES)) return;
    CGRect cover = SGRPlayerCoverFrameIn(host);
    if (CGRectIsNull(cover) || CGRectIsEmpty(cover)) return;

    SGRAudioQualityPill *pill = objc_getAssociatedObject(host, &kQualityPillKey);
    if (!pill) {
        pill = [[SGRAudioQualityPill alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(host, &kQualityPillKey, pill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (pill.superview != host) [host addSubview:pill];

    BOOL hide = SGRPlayerLyricsOpen();
    pill.hidden = hide;
    if (hide) return;

    CGSize sz = [pill intrinsicPillSize];
    CGFloat x = round((host.bounds.size.width - sz.width) / 2.0);
    CGFloat y = round(CGRectGetMaxY(cover) + 12.0);
    CGRect frame = CGRectMake(x, y, sz.width, sz.height);
    if (!CGRectEqualToRect(pill.frame, frame)) pill.frame = frame;
}

%hook _TtC19NowPlaying_ViewImpl24NowPlayingViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (host && host.bounds.size.height > 200) placeQualityPill(host);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    SGRequireClasses(@[@"_TtC19NowPlaying_ViewImpl24NowPlayingViewController"]);
}

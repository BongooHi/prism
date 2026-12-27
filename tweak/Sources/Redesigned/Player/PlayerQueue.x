#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/Canvas/Canvas.h"
#import "Shared/Canvas/SGCanvasQueueProxy.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Player/PlayerState.h"
#import "Player.h"
#import "PlayerQueue.h"

#pragma mark - Sleep Timer Manager

static NSTimer *sg_sleepTimer;
static NSTimeInterval sg_sleepEndsAt;
static BOOL sg_sleepEndOfTrack;
static NSString *sg_sleepTrackURI;
static NSString *const kSleepChangedNotification = @"SGRSleepTimerDidChangeNotification";

static void cancelSleepTimer(void) {
    [sg_sleepTimer invalidate];
    sg_sleepTimer = nil;
    sg_sleepEndsAt = 0;
    sg_sleepEndOfTrack = NO;
    sg_sleepTrackURI = nil;
    [NSNotificationCenter.defaultCenter postNotificationName:kSleepChangedNotification object:nil];
}

static void pauseForSleepTimer(void) {
    id<SPTPlayer> player = SGPlayer();
    if (player && [player respondsToSelector:@selector(pause:)]) {
        [player pause:nil];
    }
    cancelSleepTimer();
}

static void startSleepTimerMinutes(NSInteger minutes) {
    cancelSleepTimer();
    if (minutes <= 0) return;
    sg_sleepEndsAt = NSDate.date.timeIntervalSinceReferenceDate + minutes * 60.0;
    sg_sleepTimer = [NSTimer scheduledTimerWithTimeInterval:minutes * 60.0 repeats:NO block:^(__unused NSTimer *t) {
        pauseForSleepTimer();
    }];
    [NSNotificationCenter.defaultCenter postNotificationName:kSleepChangedNotification object:nil];
}

static void startSleepEndOfTrack(void) {
    cancelSleepTimer();
    sg_sleepEndOfTrack = YES;
    sg_sleepTrackURI = SGURIString(SGPlayerState().track.URI);
    [NSNotificationCenter.defaultCenter postNotificationName:kSleepChangedNotification object:nil];
}

BOOL SGRSleepTimerActive(void) {
    return sg_sleepTimer != nil || sg_sleepEndOfTrack;
}

NSString *SGRSleepTimerSummary(void) {
    if (sg_sleepEndOfTrack) return @"End of track";
    if (!sg_sleepTimer) return nil;
    NSInteger rem = (NSInteger)MAX(0, ceil(sg_sleepEndsAt - NSDate.date.timeIntervalSinceReferenceDate));
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(rem / 60), (long)(rem % 60)];
}

void SGRPlayerPresentSleepTimerPicker(UIView *sourceView) {
    UIViewController *top = SGTopController();
    if (!top) return;
    NSString *msg = SGRSleepTimerActive() ? [NSString stringWithFormat:@"Active: %@", SGRSleepTimerSummary()] : @"Pause playback automatically";
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Sleep Timer" message:msg preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *mins in @[@5, @15, @30, @45, @60]) {
        NSString *label = mins.integerValue == 60 ? @"1 hour" : [NSString stringWithFormat:@"%@ minutes", mins];
        [sheet addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            startSleepTimerMinutes(mins.integerValue);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"When Current Track Ends" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        startSleepEndOfTrack();
    }]];
    if (SGRSleepTimerActive()) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Turn Off Timer" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
            cancelSleepTimer();
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    if (sourceView) {
        sheet.popoverPresentationController.sourceView = sourceView;
        sheet.popoverPresentationController.sourceRect = sourceView.bounds;
    } else {
        sheet.popoverPresentationController.sourceView = top.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 0, 0);
    }
    [top presentViewController:sheet animated:YES completion:nil];
}

@interface SGRSleepTrackWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRSleepTrackWatcher
- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!sg_sleepEndOfTrack) return;
    NSString *uri = SGURIString(state.track.URI);
    if (sg_sleepTrackURI.length && uri.length && ![uri isEqualToString:sg_sleepTrackURI]) {
        pauseForSleepTimer();
    }
}
@end

static SGRSleepTrackWatcher *sg_sleepWatcher;

#pragma mark - Helpers

static NSURL *imageURLForTrack(SPTPlayerTrack *track) {
    NSDictionary *meta = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    NSString *raw = meta[@"image_small_url"] ?: meta[@"image_url"] ?: meta[@"image_large_url"];
    if (![raw isKindOfClass:NSString.class] || !raw.length) return nil;
    if ([raw hasPrefix:@"spotify:image:"]) {
        NSString *hash = [raw substringFromIndex:@"spotify:image:".length];
        return [NSURL URLWithString:[@"https://i.scdn.co/image/" stringByAppendingString:hash]];
    }
    return [NSURL URLWithString:raw];
}

static NSString *formatDurationSeconds(double seconds) {
    if (seconds <= 0 || isnan(seconds) || isinf(seconds)) return @"";
    NSInteger total = (NSInteger)llround(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

static NSString *durationForTrack(SPTPlayerTrack *track) {
    NSDictionary *meta = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    NSString *ms = meta[@"duration"];
    if ([ms isKindOfClass:NSString.class] && ms.doubleValue > 0) {
        return formatDurationSeconds(ms.doubleValue / 1000.0);
    }
    return @"";
}

static BOOL isGenericContextName(NSString *name) {
    if (!name.length) return YES;
    NSString *lower = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    return [lower isEqualToString:@"playlist"] || [lower isEqualToString:@"album"] ||
           [lower isEqualToString:@"artist"] || [lower isEqualToString:@"now playing"] ||
           [lower isEqualToString:@"queue"] || !lower.length;
}

static NSString *formatFromContext(NSString *raw) {
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return nil;
    NSString *lower = trimmed.lowercaseString;

    // Autoplay / recommendation contexts: display clean Apple Music-style labels, never "from Playing recommended tracks".
    if ([lower containsString:@"similar"]) return @"Similar songs";
    if ([lower containsString:@"recommended"] ||
        [lower containsString:@"autoplay"] ||
        [lower containsString:@"auto-play"] ||
        [lower containsString:@"smart shuffle"] ||
        [lower containsString:@"radio"] ||
        [lower containsString:@"based on"]) {
        return @"Autoplay";
    }

    // Strip redundant Spotify leading prefixes ("Playing from ", "Playing ", "from ") before formatting.
    if ([lower hasPrefix:@"playing from "]) {
        trimmed = [[trimmed substringFromIndex:13] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    } else if ([lower hasPrefix:@"playing "]) {
        trimmed = [[trimmed substringFromIndex:8] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    } else if ([lower hasPrefix:@"from "]) {
        trimmed = [[trimmed substringFromIndex:5] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if (!trimmed.length || isGenericContextName(trimmed)) return nil;
    return [@"from " stringByAppendingString:trimmed];
}

static NSString *contextSubtitleForState(SPTPlayerState *state) {
    NSDictionary *meta = [state.track respondsToSelector:@selector(metadata)] ? state.track.metadata : nil;
    NSString *uri = SGURIString(state.contextURI);

    if ([uri containsString:@":collection"]) return @"from Liked Songs";
    if ([uri containsString:@":station:"] || [uri containsString:@":radio:"] || [uri containsString:@"autoplay"]) {
        return @"Autoplay";
    }

    for (NSString *key in @[@"context_description", @"context_title", @"context_name"]) {
        NSString *val = meta[key];
        if ([val isKindOfClass:NSString.class] && !isGenericContextName(val)) {
            NSString *fmt = formatFromContext(val);
            if (fmt.length) return fmt;
        }
    }

    // Read Spotify's real playlist/album/artist name directly from the hidden native header unit.
    NSString *headerCtx = SGRPlayerNativeContextTitle();
    if (headerCtx.length && !isGenericContextName(headerCtx)) {
        NSString *fmt = formatFromContext(headerCtx);
        if (fmt.length) return fmt;
    }

    if ([uri containsString:@":album:"]) {
        NSString *album = meta[@"album_title"];
        return album.length ? (formatFromContext(album) ?: @"from Album") : @"from Album";
    }
    if ([uri containsString:@":artist:"]) {
        NSString *artist = state.track.artistName;
        return artist.length ? (formatFromContext(artist) ?: @"from Artist") : @"from Artist";
    }
    if ([uri containsString:@":playlist:"]) return @"from Playlist";
    return @"Up next";
}

static UIColor *vibrantAccentFromColor(UIColor *color) {
    if (!color) return [UIColor colorWithWhite:1 alpha:0.90];
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([color getHue:&h saturation:&s brightness:&b alpha:&a]) {
        if (s < 0.12) return [UIColor colorWithWhite:1 alpha:0.92];
        return [UIColor colorWithHue:h saturation:MIN(0.85, MAX(0.48, s * 1.25)) brightness:MIN(0.95, MAX(0.68, b * 1.35)) alpha:1.0];
    }
    return [UIColor colorWithWhite:1 alpha:0.90];
}

// Clamps Select/Done accent so it stays crisp and legible on bright/yellow/white album covers.
static UIColor *legibleSelectAccentFromColor(UIColor *color) {
    if (!color) return [UIColor colorWithWhite:0.96 alpha:0.96];
    CGFloat h = 0, s = 0, b = 0, a = 1;
    if ([color getHue:&h saturation:&s brightness:&b alpha:&a]) {
        if (s < 0.14) return [UIColor colorWithWhite:0.96 alpha:0.96];
        CGFloat sat = MIN(0.92, MAX(0.58, s * 1.25));
        CGFloat bri = MIN(0.92, MAX(0.70, b * 1.15));
        // Yellow/lime range washes out easily to pale cream/white on bright artwork; keep it rich.
        if (h >= 0.10 && h <= 0.36) {
            sat = MAX(sat, 0.78);
            bri = MIN(bri, 0.84);
        }
        return [UIColor colorWithHue:h saturation:sat brightness:bri alpha:1.0];
    }
    return [UIColor colorWithWhite:0.96 alpha:0.96];
}

static UIColor *pickPaletteAccent(SGRPalette *palette) {
    if (!palette) return [UIColor colorWithWhite:1 alpha:0.90];
    UIColor *best = nil;
    CGFloat bestScore = -1.0;
    for (UIColor *c in palette.flowColors) {
        CGFloat h = 0, s = 0, b = 0, a = 0;
        if ([c getHue:&h saturation:&s brightness:&b alpha:&a] && a > 0.5) {
            CGFloat score = s * 0.7 + b * 0.3;
            if (score > bestScore) { bestScore = score; best = c; }
        }
    }
    return vibrantAccentFromColor(best ?: palette.edgeColor);
}

static NSString *trackToken(SPTPlayerTrack *track);

static NSArray<NSString *> *buildUniqueTrackKeys(NSArray<SPTPlayerTrack *> *tracks) {
    NSMutableArray<NSString *> *keys = [NSMutableArray arrayWithCapacity:tracks.count];
    NSMutableDictionary<NSString *, NSNumber *> *seen = [NSMutableDictionary dictionaryWithCapacity:tracks.count];
    for (SPTPlayerTrack *t in tracks) {
        NSString *base = trackToken(t);
        NSNumber *cnt = seen[base];
        NSUInteger n = cnt ? cnt.unsignedIntegerValue : 0;
        seen[base] = @(n + 1);
        [keys addObject:[NSString stringWithFormat:@"%@#%lu", base, (unsigned long)n]];
    }
    return keys;
}

#pragma mark - Queue Track Cell

@interface SGRQueueTrackCell : UITableViewCell
@property (nonatomic, readonly) UIImageView *artView;
@property (nonatomic, readonly) AVPlayerLayer *canvasLayer;
@property (nonatomic, readonly) UILabel *titleLabel;
@property (nonatomic, readonly) UILabel *artistLabel;
@property (nonatomic, readonly) UILabel *durationLabel;
@property (nonatomic, readonly) UIImageView *reorderHandle;
@property (nonatomic, copy) NSString *representedKey;
@property (nonatomic, copy) NSString *proxyCellID;
@end

@implementation SGRQueueTrackCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.contentView.backgroundColor = UIColor.clearColor;
    UIView *sel = [UIView new];
    sel.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    self.selectedBackgroundView = sel;

    _artView = [UIImageView new];
    _artView.contentMode = UIViewContentModeScaleAspectFill;
    _artView.clipsToBounds = YES;
    _artView.layer.cornerRadius = 7;
    _artView.layer.cornerCurve = kCACornerCurveContinuous;
    _artView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];

    _canvasLayer = [AVPlayerLayer layer];
    _canvasLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    _canvasLayer.opacity = 0.0f;
    [_artView.layer addSublayer:_canvasLayer];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    _titleLabel.textColor = UIColor.whiteColor;

    _artistLabel = [UILabel new];
    _artistLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    _artistLabel.textColor = [UIColor colorWithWhite:1 alpha:0.68];

    _durationLabel = [UILabel new];
    _durationLabel.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular]);
    _durationLabel.textColor = [UIColor colorWithWhite:1 alpha:0.52];
    _durationLabel.textAlignment = NSTextAlignmentRight;

    _reorderHandle = [UIImageView new];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightMedium];
    _reorderHandle.image = [UIImage systemImageNamed:@"line.3.horizontal" withConfiguration:cfg];
    _reorderHandle.tintColor = [UIColor colorWithWhite:1 alpha:0.38];
    _reorderHandle.contentMode = UIViewContentModeCenter;
    _reorderHandle.userInteractionEnabled = NO;
    _reorderHandle.accessibilityLabel = @"Reorder";

    for (UIView *v in @[_artView, _titleLabel, _artistLabel, _durationLabel, _reorderHandle]) [self.contentView addSubview:v];
    self.showsReorderControl = NO;
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    if (self.proxyCellID.length) {
        [[SGCanvasQueueProxyManager shared] unbindCellID:self.proxyCellID];
        self.proxyCellID = nil;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _canvasLayer.opacity = 0.0f;
    _canvasLayer.player = nil;
    [CATransaction commit];
    self.representedKey = nil;
    self.alpha = 1.0;
    _artView.image = nil;
    _titleLabel.text = nil;
    _artistLabel.text = nil;
    _durationLabel.text = nil;
}

- (void)setEditing:(BOOL)editing animated:(BOOL)animated {
    [super setEditing:editing animated:animated];
    void (^apply)(void) = ^{
        self->_reorderHandle.alpha = editing ? 0.0 : 1.0;
    };
    if (animated) [UIView animateWithDuration:0.18 animations:apply];
    else apply();
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    CGFloat pad = 20;
    CGFloat artSide = 44;
    _artView.frame = CGRectMake(pad, round((b.size.height - artSide) / 2.0), artSide, artSide);
    SGCanvasLayoutSquareLayer(_canvasLayer, _artView, 7.0);

    CGFloat rightEdge = b.size.width - pad;
    CGFloat handleW = self.editing ? 0.0 : 22.0;
    CGFloat handleGap = self.editing ? 0.0 : 8.0;
    _reorderHandle.frame = CGRectMake(rightEdge - handleW, round((b.size.height - 26) / 2.0), handleW, 26);

    CGFloat durW = 40;
    CGFloat durRight = self.editing ? rightEdge : (CGRectGetMinX(_reorderHandle.frame) - handleGap);
    _durationLabel.frame = CGRectMake(durRight - durW, round((b.size.height - 18) / 2.0), durW, 18);

    CGFloat textX = CGRectGetMaxX(_artView.frame) + 12;
    CGFloat textW = MAX(40, CGRectGetMinX(_durationLabel.frame) - textX - 8);
    _titleLabel.frame = CGRectMake(textX, round(b.size.height / 2.0) - 19, textW, 20);
    _artistLabel.frame = CGRectMake(textX, round(b.size.height / 2.0) + 1, textW, 18);
}
@end

#pragma mark - Control Pill Button

@interface SGRQueuePillButton : UIButton
@property (nonatomic) BOOL pillActive;
@property (nonatomic, strong) UIColor *activeTint;
- (void)setPillActive:(BOOL)pillActive activeTint:(UIColor *)activeTint animated:(BOOL)animated;
- (void)refreshStyleAnimated:(BOOL)animated;
@end

@implementation SGRQueuePillButton {
    UIImageView *_iconView;
    UILabel *_badgeLabel;
    NSString *_symbolName;
}

- (instancetype)initWithSymbol:(NSString *)symbol label:(NSString *)a11y {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.accessibilityLabel = a11y;
    self.layer.cornerRadius = 19;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.clipsToBounds = YES;

    _iconView = [UIImageView new];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.userInteractionEnabled = NO;
    [self setSymbol:symbol];
    [self addSubview:_iconView];

    _badgeLabel = [UILabel new];
    _badgeLabel.font = SGRMonospacedDigitsFont([UIFont systemFontOfSize:9.5 weight:UIFontWeightSemibold]);
    _badgeLabel.textColor = UIColor.blackColor;
    _badgeLabel.textAlignment = NSTextAlignmentCenter;
    _badgeLabel.hidden = YES;
    [self addSubview:_badgeLabel];
    [self refreshStyle];
    return self;
}

- (void)setSymbol:(NSString *)symbol {
    if ([_symbolName isEqualToString:symbol]) return;
    _symbolName = [symbol copy];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    _iconView.image = [UIImage systemImageNamed:symbol withConfiguration:cfg];
}

- (void)setBadgeText:(NSString *)text {
    if ([_badgeLabel.text ?: @"" isEqualToString:text ?: @""] && _badgeLabel.hidden == (text.length == 0)) return;
    _badgeLabel.text = text;
    _badgeLabel.hidden = text.length == 0;
    [self setNeedsLayout];
}

- (void)setPillActive:(BOOL)pillActive {
    if (_pillActive == pillActive) return;
    _pillActive = pillActive;
    [self refreshStyleAnimated:NO];
}

- (void)setActiveTint:(UIColor *)activeTint {
    if (_activeTint == activeTint || [_activeTint isEqual:activeTint]) return;
    _activeTint = activeTint;
    [self refreshStyleAnimated:NO];
}

- (void)setPillActive:(BOOL)pillActive activeTint:(UIColor *)activeTint animated:(BOOL)animated {
    _pillActive = pillActive;
    _activeTint = activeTint;
    [self refreshStyleAnimated:animated];
}

- (void)refreshStyle {
    [self refreshStyleAnimated:NO];
}

- (void)refreshStyleAnimated:(BOOL)animated {
    UIColor *tint = _activeTint ?: UIColor.whiteColor;
    void (^apply)(void) = ^{
        if (self->_pillActive) {
            self.backgroundColor = tint;
            self->_iconView.tintColor = UIColor.blackColor;
            self->_badgeLabel.textColor = UIColor.blackColor;
        } else {
            self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
            self->_iconView.tintColor = [UIColor colorWithWhite:1 alpha:0.92];
            self->_badgeLabel.textColor = UIColor.whiteColor;
        }
    };
    if (animated && self.window && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.30
                              delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseInOut
                         animations:apply
                         completion:nil];
    } else {
        apply();
    }
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.65 : 1.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (!_badgeLabel.hidden) {
        _iconView.frame = CGRectMake(round((b.size.width - 18) / 2.0), 4, 18, 17);
        _badgeLabel.frame = CGRectMake(2, 22, b.size.width - 4, 12);
    } else {
        _iconView.frame = CGRectMake(round((b.size.width - 20) / 2.0), round((b.size.height - 20) / 2.0), 20, 20);
    }
}
@end

#pragma mark - Full Queue Collector (SPTEsperantoPlayer fetchState:futureCap: + fetchQueue: + queue observer)

static NSString *const kFullQueueUpdatedNotification = @"SGRFullQueueDidUpdateNotification";
static const NSUInteger kExpandedFutureCap = 200;
static NSHashTable *sg_allPlayers;
static __weak id sg_queueOwnerPlayer;
static NSString *sg_bestFutureTrackURI;
static NSArray<SPTPlayerTrack *> *sg_bestFutureTracks;

static NSString *trackToken(SPTPlayerTrack *track) {
    if (!track) return @"";
    NSString *uid = [track respondsToSelector:@selector(UID)] ? ((id (*)(id, SEL))objc_msgSend)(track, @selector(UID)) : nil;
    NSString *uri = [track respondsToSelector:@selector(URI)] ? SGURIString(track.URI) : nil;
    if ([uid isKindOfClass:NSString.class] && uid.length) {
        return [NSString stringWithFormat:@"%@|%@", uri ?: @"", uid];
    }
    return uri ?: @"";
}

static BOOL sameTrackList(NSArray<SPTPlayerTrack *> *a, NSArray<SPTPlayerTrack *> *b) {
    if (a.count != b.count) return NO;
    for (NSUInteger i = 0; i < a.count; i++) {
        if (![trackToken(a[i]) isEqualToString:trackToken(b[i])]) return NO;
    }
    return YES;
}

static NSArray<SPTPlayerTrack *> *extractTracksFromCollection(id raw) {
    if (![raw isKindOfClass:NSArray.class]) return @[];
    Class trackCls = objc_getClass("SPTPlayerTrack");
    NSMutableArray<SPTPlayerTrack *> *out = [NSMutableArray array];
    for (id obj in (NSArray *)raw) {
        if (trackCls && ![obj isKindOfClass:trackCls]) continue;
        if ([obj respondsToSelector:@selector(trackTitle)] && [obj respondsToSelector:@selector(URI)]) {
            [out addObject:obj];
        }
    }
    return out;
}

static BOOL ingestExpandedTracks(NSString *curURI, NSArray<SPTPlayerTrack *> *tracks, BOOL notify) {
    if (!curURI.length || !tracks) return NO;
    NSString *liveURI = SGURIString(SGPlayerState().track.URI);
    if (liveURI.length && ![curURI isEqualToString:liveURI]) return NO;
    BOOL trackChanged = ![curURI isEqualToString:sg_bestFutureTrackURI];
    // Authoritative queue snapshots (fetchQueue / queueDidChange) must be accepted even when tracks
    // are deleted (shrinking count), otherwise deleting from the queue reverts on the next event.
    if (trackChanged || !sameTrackList(tracks, sg_bestFutureTracks)) {
        sg_bestFutureTrackURI = [curURI copy];
        sg_bestFutureTracks = [tracks copy];
        if (notify) [NSNotificationCenter.defaultCenter postNotificationName:kFullQueueUpdatedNotification object:nil];
        return YES;
    }
    return NO;
}

static void pullExpandedQueueFromPlayers(void);

static BOOL ingestFullQueueState(id rawState, BOOL notify, BOOL allowPull) {
    if (!rawState || ![rawState isKindOfClass:objc_getClass("SPTPlayerState")]) return NO;
    SPTPlayerState *state = (SPTPlayerState *)rawState;
    SPTPlayerTrack *track = [state respondsToSelector:@selector(track)] ? state.track : nil;
    NSString *curURI = (track && [track respondsToSelector:@selector(URI)]) ? SGURIString(track.URI) : nil;
    if (!curURI.length) return NO;

    NSString *liveURI = SGURIString(SGPlayerState().track.URI);
    if (liveURI.length && ![curURI isEqualToString:liveURI]) return NO;

    NSArray<SPTPlayerTrack *> *future = [state respondsToSelector:@selector(future)]
        ? extractTracksFromCollection(state.future) : @[];
    BOOL trackChanged = ![curURI isEqualToString:sg_bestFutureTrackURI];
    if (trackChanged) {
        sg_bestFutureTrackURI = [curURI copy];
        sg_bestFutureTracks = [future copy];
        if (notify) [NSNotificationCenter.defaultCenter postNotificationName:kFullQueueUpdatedNotification object:nil];
        if (allowPull && future.count <= 2) pullExpandedQueueFromPlayers();
        return YES;
    }
    if ((!allowPull && !sameTrackList(future, sg_bestFutureTracks)) || future.count > sg_bestFutureTracks.count) {
        sg_bestFutureTracks = [future copy];
        if (notify) [NSNotificationCenter.defaultCenter postNotificationName:kFullQueueUpdatedNotification object:nil];
        return YES;
    }
    return NO;
}

static void pullExpandedQueueFromPlayers(void) {
    static BOOL sg_isPulling = NO;
    static CFTimeInterval sg_lastPullAt = 0;
    if (sg_isPulling || SGAppIsBackgrounded()) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - sg_lastPullAt < 0.35) return;
    sg_lastPullAt = now;
    sg_isPulling = YES;

    NSMutableArray *players = [NSMutableArray array];
    if (sg_allPlayers) [players addObjectsFromArray:sg_allPlayers.allObjects];
    id primary = SGPlayer();
    if (primary && ![players containsObject:primary]) [players addObject:primary];

    SEL fetchStateCapSel = @selector(fetchState:reverseCap:futureCap:on:);
    SEL fetchQueueSel = @selector(fetchQueue:on:);

    for (id player in players) {
        if ([player respondsToSelector:@selector(state)]) {
            ingestFullQueueState([(id<SPTPlayer>)player state], NO, NO);
        }
        // Request the full upcoming track window (futureCap=200) instead of Now Playing's 2-track cap.
        if ([player respondsToSelector:fetchStateCapSel]) {
            void (^onState)(NSError *, id) = ^(__unused NSError *error, id rawState) {
                if (ingestFullQueueState(rawState, NO, NO)) {
                    [NSNotificationCenter.defaultCenter postNotificationName:kFullQueueUpdatedNotification object:nil];
                }
            };
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger, dispatch_queue_t))objc_msgSend)(
                player, fetchStateCapSel, onState, 0, kExpandedFutureCap, dispatch_get_main_queue());
        }
        // Also query SPTEsperantoPlayer's full queue object (SPTPlayerQueueImplementation.nextTracks).
        if ([player respondsToSelector:fetchQueueSel]) {
            __weak id weakPlayer = player;
            void (^onQueue)(id) = ^(id queueObj) {
                if (!queueObj || ![queueObj respondsToSelector:@selector(nextTracks)]) return;
                id owner = weakPlayer;
                id qTrack = [queueObj respondsToSelector:@selector(track)]
                    ? ((id (*)(id, SEL))objc_msgSend)(queueObj, @selector(track)) : nil;
                NSString *curURI = ([qTrack respondsToSelector:@selector(URI)] ? SGURIString([qTrack URI]) : nil)
                    ?: SGURIString(SGPlayerState().track.URI);
                id rawNext = ((id (*)(id, SEL))objc_msgSend)(queueObj, @selector(nextTracks));
                NSArray<SPTPlayerTrack *> *next = extractTracksFromCollection(rawNext);
                if (owner && (next.count > 0 || !sg_queueOwnerPlayer)) sg_queueOwnerPlayer = owner;
                if (ingestExpandedTracks(curURI, next, NO)) {
                    [NSNotificationCenter.defaultCenter postNotificationName:kFullQueueUpdatedNotification object:nil];
                }
            };
            ((void (*)(id, SEL, id, dispatch_queue_t))objc_msgSend)(
                player, fetchQueueSel, onQueue, dispatch_get_main_queue());
        }
    }
    sg_isPulling = NO;
}

static NSUInteger findTrackIndexInList(NSArray<SPTPlayerTrack *> *list, SPTPlayerTrack *target) {
    if (!target || !list.count) return NSNotFound;
    NSString *wantUID = [target respondsToSelector:@selector(UID)] ? ((id (*)(id, SEL))objc_msgSend)(target, @selector(UID)) : nil;
    if ([wantUID isKindOfClass:NSString.class] && wantUID.length) {
        for (NSUInteger i = 0; i < list.count; i++) {
            NSString *u = [list[i] respondsToSelector:@selector(UID)] ? ((id (*)(id, SEL))objc_msgSend)(list[i], @selector(UID)) : nil;
            if ([u isKindOfClass:NSString.class] && [u isEqualToString:wantUID]) return i;
        }
    }
    NSString *wantURI = SGURIString(target.URI);
    if (wantURI.length) {
        for (NSUInteger i = 0; i < list.count; i++) {
            if ([SGURIString(list[i].URI) isEqualToString:wantURI]) return i;
        }
    }
    return NSNotFound;
}

static void applySetQueueWithTransform(NSArray<SPTPlayerTrack *> *(^transform)(NSArray<SPTPlayerTrack *> *liveNext)) {
    NSMutableArray *candidates = [NSMutableArray array];
    id owner = sg_queueOwnerPlayer;
    if (owner) [candidates addObject:owner];
    id primary = SGPlayer();
    if (primary && ![candidates containsObject:primary]) [candidates addObject:primary];
    if (sg_allPlayers) {
        for (id p in sg_allPlayers) {
            if (![candidates containsObject:p]) [candidates addObject:p];
        }
    }

    SEL fetchQueueSel = @selector(fetchQueue:on:);
    SEL setQueueSel = @selector(setQueue:options:loggingParams:);
    SEL setQueueOptSel = @selector(setQueue:options:);
    SEL logSel = @selector(loggingParamsWithTimestamp:);

    __block BOOL committed = NO;
    for (id player in candidates) {
        if (![player respondsToSelector:fetchQueueSel] ||
            (![player respondsToSelector:setQueueSel] && ![player respondsToSelector:setQueueOptSel])) {
            continue;
        }
        __weak id weakPlayer = player;
        void (^onQueue)(id) = ^(id queueObj) {
            id p = weakPlayer;
            if (committed || !p || !queueObj || ![queueObj respondsToSelector:@selector(nextTracks)]) return;
            id rawNext = ((id (*)(id, SEL))objc_msgSend)(queueObj, @selector(nextTracks));
            NSArray<SPTPlayerTrack *> *liveNext = extractTracksFromCollection(rawNext);
            NSArray<SPTPlayerTrack *> *mutated = transform(liveNext);
            if (!mutated || sameTrackList(mutated, liveNext)) return;

            committed = YES;
            sg_queueOwnerPlayer = p;
            id updatedQueue = [queueObj respondsToSelector:@selector(copyWithZone:)] ? [queueObj copy] : queueObj;
            if ([updatedQueue respondsToSelector:@selector(setNextTracks:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(updatedQueue, @selector(setNextTracks:), mutated);
            }
            if ([p respondsToSelector:setQueueSel]) {
                id params = [p respondsToSelector:logSel]
                    ? ((id (*)(id, SEL, id))objc_msgSend)(p, logSel, nil) : nil;
                ((id (*)(id, SEL, id, id, id))objc_msgSend)(p, setQueueSel, updatedQueue, nil, params);
            } else if ([p respondsToSelector:setQueueOptSel]) {
                ((id (*)(id, SEL, id, id))objc_msgSend)(p, setQueueOptSel, updatedQueue, nil);
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                pullExpandedQueueFromPlayers();
            });
        };
        ((void (*)(id, SEL, id, dispatch_queue_t))objc_msgSend)(player, fetchQueueSel, onQueue, dispatch_get_main_queue());
        if (owner && player == owner) break;
    }
}

static void commitQueueRemoveTracks(NSArray<SPTPlayerTrack *> *targets) {
    if (!targets.count) return;
    applySetQueueWithTransform(^NSArray<SPTPlayerTrack *> *(NSArray<SPTPlayerTrack *> *liveNext) {
        NSMutableArray<SPTPlayerTrack *> *updated = [liveNext mutableCopy];
        for (SPTPlayerTrack *target in targets) {
            NSUInteger idx = findTrackIndexInList(updated, target);
            if (idx != NSNotFound) [updated removeObjectAtIndex:idx];
        }
        return updated;
    });
}

static void commitQueueReorder(SPTPlayerTrack *moved, NSUInteger destIndex, SPTPlayerTrack *afterTrack) {
    if (!moved) return;
    applySetQueueWithTransform(^NSArray<SPTPlayerTrack *> *(NSArray<SPTPlayerTrack *> *liveNext) {
        NSMutableArray<SPTPlayerTrack *> *updated = [liveNext mutableCopy];
        NSUInteger fromIdx = findTrackIndexInList(updated, moved);
        if (fromIdx == NSNotFound) return liveNext;
        SPTPlayerTrack *item = updated[fromIdx];
        [updated removeObjectAtIndex:fromIdx];

        NSUInteger insertIdx = destIndex;
        if (afterTrack) {
            NSUInteger afterIdx = findTrackIndexInList(updated, afterTrack);
            if (afterIdx != NSNotFound) insertIdx = afterIdx + 1;
        } else if (destIndex == 0) {
            insertIdx = 0;
        }
        insertIdx = MIN(insertIdx, updated.count);
        [updated insertObject:item atIndex:insertIdx];
        return updated;
    });
}

@interface SGRQueueObserver : NSObject
@end

@implementation SGRQueueObserver
- (void)player:(id)player stateDidChange:(id)state {
    if (!state) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ingestFullQueueState(state, YES, YES);
    });
}

- (void)player:(id)player queueDidChange:(id)queueObj {
    if (!queueObj || ![queueObj respondsToSelector:@selector(nextTracks)]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        id qTrack = [queueObj respondsToSelector:@selector(track)]
            ? ((id (*)(id, SEL))objc_msgSend)(queueObj, @selector(track)) : nil;
        NSString *curURI = ([qTrack respondsToSelector:@selector(URI)] ? SGURIString([qTrack URI]) : nil)
            ?: SGURIString(SGPlayerState().track.URI);
        id rawNext = ((id (*)(id, SEL))objc_msgSend)(queueObj, @selector(nextTracks));
        NSArray<SPTPlayerTrack *> *next = extractTracksFromCollection(rawNext);
        if (player && (next.count > 0 || !sg_queueOwnerPlayer)) sg_queueOwnerPlayer = player;
        ingestExpandedTracks(curURI, next, YES);
    });
}
@end

static SGRQueueObserver *sg_queueObserver;

#pragma mark - Inline Queue View (Embedded Directly Inside Now Playing)

@interface SGRInlineQueueView () <UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate, SGPlayerStateObserver>
@end

@implementation SGRInlineQueueView {
    UIColor *_accentColor;
    UIColor *_selectAccentColor;
    SGRQueuePillButton *_shufflePill;
    SGRQueuePillButton *_repeatPill;
    SGRQueuePillButton *_sleepPill;
    UILabel *_queueTitle;
    UILabel *_queueSubtitle;
    UIButton *_selectButton;
    UIButton *_removeSelectedButton;
    UIView *_tableWrap;
    CAGradientLayer *_tableFadeMask;
    UITableView *_table;
    NSMutableArray<SPTPlayerTrack *> *_tracks;
    NSArray<SPTPlayerTrack *> *_pendingTracks;
    NSString *_activeTrackURI;
    NSUInteger _paletteGen;
    BOOL _selecting;
    NSTimer *_sleepTick;

    UILongPressGestureRecognizer *_reorderGesture;
    UIView *_dragSnapshot;
    NSIndexPath *_dragOriginPath;
    NSIndexPath *_dragCurrentPath;
    CGFloat _dragTouchOffsetY;
    CADisplayLink *_dragScrollLink;
    CGFloat _dragScrollVelocity;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.backgroundColor = UIColor.clearColor;
    _tracks = [NSMutableArray array];
    _accentColor = [UIColor colorWithWhite:1 alpha:0.90];
    _selectAccentColor = [UIColor colorWithWhite:0.96 alpha:0.96];

    _shufflePill = [[SGRQueuePillButton alloc] initWithSymbol:@"shuffle" label:@"Shuffle"];
    _repeatPill = [[SGRQueuePillButton alloc] initWithSymbol:@"repeat" label:@"Repeat"];
    _sleepPill = [[SGRQueuePillButton alloc] initWithSymbol:@"moon.fill" label:@"Sleep Timer"];
    [_shufflePill addTarget:self action:@selector(tapShuffle) forControlEvents:UIControlEventTouchUpInside];
    [_repeatPill addTarget:self action:@selector(tapRepeat) forControlEvents:UIControlEventTouchUpInside];
    [_sleepPill addTarget:self action:@selector(tapSleepTimer) forControlEvents:UIControlEventTouchUpInside];
    for (UIView *v in @[_shufflePill, _repeatPill, _sleepPill]) [self addSubview:v];

    // Chroma-style stacked two-line Queue header ("Continue playing" + "from <context name>").
    _queueTitle = [UILabel new];
    _queueTitle.text = @"Continue playing";
    _queueTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    _queueTitle.textColor = UIColor.whiteColor;
    [self addSubview:_queueTitle];

    _queueSubtitle = [UILabel new];
    _queueSubtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    _queueSubtitle.textColor = [UIColor colorWithWhite:1 alpha:0.65];
    [self addSubview:_queueSubtitle];

    _selectButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_selectButton setTitle:@"Select" forState:UIControlStateNormal];
    _selectButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    _selectButton.titleLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    _selectButton.titleLabel.layer.shadowOpacity = 0.35f;
    _selectButton.titleLabel.layer.shadowRadius = 2.0f;
    _selectButton.titleLabel.layer.shadowOffset = CGSizeMake(0, 1);
    [_selectButton setTitleColor:_selectAccentColor forState:UIControlStateNormal];
    [_selectButton addTarget:self action:@selector(toggleSelectMode) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_selectButton];

    _removeSelectedButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_removeSelectedButton setTitle:@"Remove" forState:UIControlStateNormal];
    _removeSelectedButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_removeSelectedButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _removeSelectedButton.backgroundColor = [UIColor colorWithRed:0.95 green:0.27 blue:0.35 alpha:0.90];
    _removeSelectedButton.layer.cornerRadius = 13;
    _removeSelectedButton.layer.cornerCurve = kCACornerCurveContinuous;
    _removeSelectedButton.hidden = YES;
    [_removeSelectedButton addTarget:self action:@selector(removeSelectedRows) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_removeSelectedButton];

    _tableWrap = [UIView new];
    _tableWrap.backgroundColor = UIColor.clearColor;
    _tableFadeMask = [CAGradientLayer layer];
    _tableFadeMask.colors = @[
        (id)UIColor.whiteColor.CGColor,
        (id)UIColor.whiteColor.CGColor,
        (id)UIColor.clearColor.CGColor,
    ];
    _tableFadeMask.locations = @[@0.0, @0.90, @1.0];
    _tableWrap.layer.mask = _tableFadeMask;
    [self addSubview:_tableWrap];

    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.backgroundColor = UIColor.clearColor;
    _table.separatorColor = [UIColor colorWithWhite:1 alpha:0.12];
    _table.separatorInset = UIEdgeInsetsMake(0, 76, 0, 20);
    _table.rowHeight = 58;
    _table.showsVerticalScrollIndicator = NO;
    _table.allowsMultipleSelectionDuringEditing = YES;
    _table.contentInset = UIEdgeInsetsMake(0, 0, 20, 0);
    _table.dataSource = self;
    _table.delegate = self;
    [_table registerClass:SGRQueueTrackCell.class forCellReuseIdentifier:@"track"];
    [_tableWrap addSubview:_table];

    _reorderGesture = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleReorderGesture:)];
    _reorderGesture.minimumPressDuration = 0.06;
    _reorderGesture.allowableMovement = 24.0;
    _reorderGesture.delegate = self;
    [_table addGestureRecognizer:_reorderGesture];

    SGAddPlayerStateObserver(self);
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(handleSleepChanged) name:kSleepChangedNotification object:nil];
    [nc addObserver:self selector:@selector(handleFullQueueUpdated) name:kFullQueueUpdatedNotification object:nil];
    [nc addObserver:self selector:@selector(updateSleepTicker) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(updateSleepTicker) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(updateSleepTicker) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(updateSleepTicker) name:UIApplicationDidBecomeActiveNotification object:nil];
    [self refreshNow];
    return self;
}

- (void)handleSleepChanged {
    [self refreshPills];
    [self updateSleepTicker];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [[SGCanvasQueueProxyManager shared] setQueueVisible:NO];
    [_sleepTick invalidate];
    _sleepTick = nil;
    [_dragScrollLink invalidate];
    _dragScrollLink = nil;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    BOOL visible = (self.window != nil);
    [[SGCanvasQueueProxyManager shared] setQueueVisible:visible];
    if (visible) {
        pullExpandedQueueFromPlayers();
        [self syncFromState:SGPlayerState()];
    }
    [self updateSleepTicker];
}

- (void)updateSleepTicker {
    BOOL shouldRun = self.window != nil && !SGAppIsBackgrounded()
        && UIApplication.sharedApplication.applicationState == UIApplicationStateActive
        && SGRSleepTimerActive() && !sg_sleepEndOfTrack;
    if (!shouldRun) {
        [_sleepTick invalidate];
        _sleepTick = nil;
        return;
    }
    if (_sleepTick.valid) return;
    __weak typeof(self) weakSelf = self;
    _sleepTick = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *t) {
        __strong typeof(self) strong = weakSelf;
        if (!strong || !strong.window || SGAppIsBackgrounded() || !SGRSleepTimerActive()) {
            [t invalidate];
            if (strong) strong->_sleepTick = nil;
            return;
        }
        [strong refreshPills];
    }];
    _sleepTick.tolerance = 0.2;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat pad = 20;

    // 3 real rounded pill controls (Shuffle, Repeat, Sleep Timer)
    CGFloat pillY = 2;
    CGFloat pillGap = 10;
    CGFloat pillW = floor((b.size.width - pad * 2 - pillGap * 2) / 3.0);
    CGFloat pillH = 38;
    NSArray<UIView *> *pills = @[_shufflePill, _repeatPill, _sleepPill];
    for (NSUInteger i = 0; i < pills.count; i++) {
        pills[i].frame = CGRectMake(pad + i * (pillW + pillGap), pillY, pillW, pillH);
    }

    // Stacked two-line header ("Continue playing" + "from <context>") with right-aligned Select.
    CGFloat qY = pillY + pillH + 12;
    CGFloat headerH = 38;
    CGFloat selW = 58;
    CGFloat btnY = qY + round((headerH - 26) / 2.0);
    _selectButton.frame = CGRectMake(b.size.width - pad - selW, btnY, selW, 26);
    _removeSelectedButton.frame = CGRectMake(CGRectGetMinX(_selectButton.frame) - 8 - 72, btnY, 72, 26);
    CGFloat qTextW = (_selecting ? CGRectGetMinX(_removeSelectedButton.frame) : CGRectGetMinX(_selectButton.frame)) - pad - 8;
    _queueTitle.frame = CGRectMake(pad, qY, MAX(80, qTextW), 21);
    _queueSubtitle.frame = CGRectMake(pad, qY + 21, MAX(80, qTextW), 17);

    CGFloat listY = qY + headerH + 6;
    _tableWrap.frame = CGRectMake(0, listY, b.size.width, MAX(40, b.size.height - listY));
    _table.frame = _tableWrap.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _tableFadeMask.frame = _tableWrap.bounds;
    [CATransaction commit];
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (SGAppIsBackgrounded()) return;
    dispatch_block_t run = ^{
        if (!self.window || SGAppIsBackgrounded()) return;
        ingestFullQueueState(state, NO, YES);
        [self syncFromState:state];
    };
    if (NSThread.isMainThread) run();
    else dispatch_async(dispatch_get_main_queue(), run);
}

- (void)handleFullQueueUpdated {
    if (SGAppIsBackgrounded()) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleFullQueueUpdated]; });
        return;
    }
    if (!self.window) return;
    [self syncFromState:SGPlayerState()];
}

- (void)refreshNow {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshNow]; });
        return;
    }
    if (!self.window || SGAppIsBackgrounded()) return;
    pullExpandedQueueFromPlayers();
    [self syncFromState:SGPlayerState()];
}

- (void)applyTracks:(NSArray<SPTPlayerTrack *> *)next animated:(BOOL)animated {
    if (!next) return;
    if (_dragSnapshot) {
        _pendingTracks = [next copy];
        return;
    }
    NSArray<NSString *> *oldKeys = buildUniqueTrackKeys(_tracks);
    NSArray<NSString *> *newKeys = buildUniqueTrackKeys(next);
    if ([oldKeys isEqualToArray:newKeys]) return;

    if (!animated || !self.window || SGRReduceMotion() || oldKeys.count == 0 || newKeys.count == 0) {
        _tracks = [next mutableCopy];
        [_table reloadData];
        return;
    }

    NSSet<NSString *> *oldSet = [NSSet setWithArray:oldKeys];
    NSSet<NSString *> *newSet = [NSSet setWithArray:newKeys];

    NSMutableArray<NSIndexPath *> *deletes = [NSMutableArray array];
    NSMutableArray<NSIndexPath *> *inserts = [NSMutableArray array];
    NSMutableArray<NSString *> *survivingOld = [NSMutableArray array];
    NSMutableArray<NSString *> *survivingNew = [NSMutableArray array];

    for (NSUInteger i = 0; i < oldKeys.count; i++) {
        NSString *k = oldKeys[i];
        if (![newSet containsObject:k]) [deletes addObject:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]];
        else [survivingOld addObject:k];
    }
    for (NSUInteger i = 0; i < newKeys.count; i++) {
        NSString *k = newKeys[i];
        if (![oldSet containsObject:k]) [inserts addObject:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]];
        else [survivingNew addObject:k];
    }

    // If nearly the entire list changed (e.g. jumped to a different album/playlist), fade cleanly.
    NSUInteger maxCount = MAX(oldKeys.count, newKeys.count);
    if (survivingNew.count * 4 < maxCount) {
        _tracks = [next mutableCopy];
        [_table reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationFade];
        return;
    }

    // When surviving rows keep their relative order (normal track skips, Play Next, removals),
    // delete+insert makes every surviving row glide upward/downward cleanly in performBatchUpdates.
    // When relative order changed (e.g., Shuffle toggled or remote reorder), fade the section smoothly
    // so UIKit never throws an inconsistent batch move exception.
    if (![survivingOld isEqualToArray:survivingNew] ||
        oldKeys.count - deletes.count + inserts.count != next.count) {
        _tracks = [next mutableCopy];
        [_table reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationFade];
        return;
    }

    _tracks = [next mutableCopy];
    @try {
        [_table performBatchUpdates:^{
            if (deletes.count) [self->_table deleteRowsAtIndexPaths:deletes withRowAnimation:UITableViewRowAnimationFade];
            if (inserts.count) [self->_table insertRowsAtIndexPaths:inserts withRowAnimation:UITableViewRowAnimationFade];
        } completion:nil];
    } @catch (__unused NSException *e) {
        [_table reloadData];
    }
}

- (void)syncFromState:(SPTPlayerState *)state {
    if (!state || !self.window || SGAppIsBackgrounded()) return;
    NSString *curURI = state.track ? SGURIString(state.track.URI) : nil;
    BOOL trackChanged = curURI.length && ![curURI isEqualToString:_activeTrackURI];
    if (trackChanged) {
        _activeTrackURI = [curURI copy];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(self) strong = weakSelf;
            SPTPlayerState *live = SGPlayerState();
            if (!strong || !strong.window || SGAppIsBackgrounded() || !live) return;
            NSString *refreshed = contextSubtitleForState(live);
            if (refreshed.length && ![strong->_queueSubtitle.text isEqualToString:refreshed]) {
                strong->_queueSubtitle.text = refreshed;
            }
        });
    }
    if (trackChanged || !_accentColor) {
        UIImage *art = SGRNowPlayingArtwork(NULL, NULL);
        if (art) {
            NSUInteger gen = ++_paletteGen;
            __weak typeof(self) weakSelf = self;
            SGRPaletteRequest req = {0};
            req.flow = YES;
            [SGRPalette paletteForImage:art identity:curURI request:req completion:^(SGRPalette *palette) {
                __strong typeof(self) strong = weakSelf;
                if (!strong || !palette || strong->_paletteGen != gen) return;
                strong->_accentColor = pickPaletteAccent(palette);
                strong->_selectAccentColor = legibleSelectAccentFromColor(strong->_accentColor);
                [strong refreshPillsAnimated:YES];
            }];
        }
    }

    NSString *nextSub = contextSubtitleForState(state);
    if (![_queueSubtitle.text ?: @"" isEqualToString:nextSub ?: @""]) {
        if (self.window && !SGRReduceMotion() && _queueSubtitle.text.length) {
            [UIView transitionWithView:_queueSubtitle duration:0.26 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
                self->_queueSubtitle.text = nextSub;
            } completion:nil];
        } else {
            _queueSubtitle.text = nextSub;
        }
    }

    NSArray<SPTPlayerTrack *> *stateFuture = extractTracksFromCollection([state respondsToSelector:@selector(future)] ? state.future : nil);
    BOOL haveExpanded = curURI.length && [curURI isEqualToString:sg_bestFutureTrackURI] && sg_bestFutureTracks != nil;
    NSArray<SPTPlayerTrack *> *source = haveExpanded ? sg_bestFutureTracks : stateFuture;

    // Never overwrite an expanded active queue (> 2 items) with a capped 2-item heartbeat.
    if (!trackChanged && !haveExpanded && _tracks.count > source.count && source.count <= 2) {
        [self refreshPillsAnimated:NO];
        return;
    }

    if (!sameTrackList(source, _tracks)) {
        [self applyTracks:source animated:YES];
    }
    [self refreshPillsAnimated:trackChanged];
}

- (void)refreshPills {
    [self refreshPillsAnimated:NO];
}

- (void)refreshPillsAnimated:(BOOL)animated {
    SPTPlayerState *state = SGPlayerState();
    SPTPlayerOptions *opts = [state respondsToSelector:@selector(options)] ? state.options : nil;
    BOOL shuffling = [opts respondsToSelector:@selector(shufflingContext)] && opts.shufflingContext;
    BOOL repCtx = [opts respondsToSelector:@selector(repeatingContext)] && opts.repeatingContext;
    BOOL repTrk = [opts respondsToSelector:@selector(repeatingTrack)] && opts.repeatingTrack;

    UIColor *selColor = _selectAccentColor ?: [UIColor colorWithWhite:0.96 alpha:0.96];
    [_shufflePill setPillActive:shuffling activeTint:_accentColor animated:animated];
    [_repeatPill setSymbol:repTrk ? @"repeat.1" : @"repeat"];
    [_repeatPill setPillActive:(repCtx || repTrk) activeTint:_accentColor animated:animated];
    [_sleepPill setPillActive:SGRSleepTimerActive() activeTint:_accentColor animated:animated];
    [_sleepPill setBadgeText:SGRSleepTimerActive() ? (sg_sleepEndOfTrack ? @"End" : SGRSleepTimerSummary()) : nil];
    if (animated && self.window && !SGRReduceMotion()) {
        [UIView transitionWithView:_selectButton duration:0.30 options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction animations:^{
            [self->_selectButton setTitleColor:selColor forState:UIControlStateNormal];
        } completion:nil];
    } else {
        [_selectButton setTitleColor:selColor forState:UIControlStateNormal];
    }
}

- (void)tapShuffle {
    SPTPlayerOptions *opts = SGPlayerState().options;
    BOOL on = !([opts respondsToSelector:@selector(shufflingContext)] && opts.shufflingContext);
    id<SPTPlayer> player = SGPlayer();
    if ([player respondsToSelector:@selector(setShufflingContext:)]) [player setShufflingContext:on];
    _shufflePill.pillActive = on;
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tapRepeat {
    SPTPlayerOptions *opts = SGPlayerState().options;
    BOOL repCtx = [opts respondsToSelector:@selector(repeatingContext)] && opts.repeatingContext;
    BOOL repTrk = [opts respondsToSelector:@selector(repeatingTrack)] && opts.repeatingTrack;
    id<SPTPlayer> player = SGPlayer();
    if (!repCtx && !repTrk) {
        if ([player respondsToSelector:@selector(setRepeatingContext:)]) [player setRepeatingContext:YES];
    } else if (repCtx && !repTrk) {
        if ([player respondsToSelector:@selector(setRepeatingTrack:)]) [player setRepeatingTrack:YES];
    } else {
        if ([player respondsToSelector:@selector(setRepeatingTrack:)]) [player setRepeatingTrack:NO];
        if ([player respondsToSelector:@selector(setRepeatingContext:)]) [player setRepeatingContext:NO];
    }
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)tapSleepTimer {
    SGPlayFeedback(SGFeedbackToggle);
    SGRPlayerPresentSleepTimerPicker(_sleepPill);
}

- (void)toggleSelectMode {
    _selecting = !_selecting;
    [_table setEditing:_selecting animated:YES];
    [_selectButton setTitle:_selecting ? @"Done" : @"Select" forState:UIControlStateNormal];
    _removeSelectedButton.hidden = !_selecting;
    [self setNeedsLayout];
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)removeSelectedRows {
    NSArray<NSIndexPath *> *paths = _table.indexPathsForSelectedRows;
    if (!paths.count) return;
    NSArray<NSIndexPath *> *sorted = [paths sortedArrayUsingComparator:^NSComparisonResult(NSIndexPath *a, NSIndexPath *b) {
        return [@(b.row) compare:@(a.row)];
    }];
    NSMutableArray<SPTPlayerTrack *> *removed = [NSMutableArray arrayWithCapacity:sorted.count];
    for (NSIndexPath *p in sorted) {
        if (p.row >= 0 && (NSUInteger)p.row < _tracks.count) {
            SPTPlayerTrack *t = _tracks[(NSUInteger)p.row];
            [removed addObject:t];
            [_tracks removeObjectAtIndex:(NSUInteger)p.row];
        }
    }
    if (!removed.count) return;
    sg_bestFutureTracks = [_tracks copy];
    [_table deleteRowsAtIndexPaths:sorted withRowAnimation:UITableViewRowAnimationAutomatic];
    commitQueueRemoveTracks(removed);
    SGPlayFeedback(SGFeedbackToggle);
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_tracks.count;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    SGRQueueTrackCell *cell = [table dequeueReusableCellWithIdentifier:@"track" forIndexPath:path];
    if (path.row < 0 || (NSUInteger)path.row >= _tracks.count) return cell;
    SPTPlayerTrack *track = _tracks[(NSUInteger)path.row];
    cell.titleLabel.text = track.trackTitle ?: @"Unknown Track";
    cell.artistLabel.text = track.artistName ?: @"";
    cell.durationLabel.text = durationForTrack(track);

    NSURL *url = imageURLForTrack(track);
    NSString *cacheKey = url.absoluteString;
    cell.representedKey = cacheKey;
    cell.artView.image = nil;

    NSString *cellID = [NSString stringWithFormat:@"%p_%ld", cell, (long)path.row];
    cell.proxyCellID = cellID;

    UIImage *initialCover = nil;
    if (cacheKey.length && url) {
        UIImage *cached = SGCacheReadObject(@"artwork-img", cacheKey);
        if ([cached isKindOfClass:UIImage.class]) {
            cell.artView.image = cached;
            initialCover = cached;
        } else if (!SGAppIsBackgrounded()) {
            __weak SGRQueueTrackCell *weakCell = cell;
            SGCacheFetchArtwork(url, ^(UIImage *img) {
                if (!img) return;
                if ([weakCell.representedKey isEqualToString:cacheKey]) {
                    weakCell.artView.image = img;
                    if (weakCell.proxyCellID.length) {
                        [[SGCanvasQueueProxyManager shared] updateStaticCover:img forCellID:weakCell.proxyCellID];
                    }
                }
            });
        }
    }

    if (SGCanvasQueueUpcomingEnabled() && self.window != nil) {
        [[SGCanvasQueueProxyManager shared] bindTrack:track
                                          staticCover:initialCover
                                              toLayer:cell.canvasLayer
                                            forCellID:cellID];
    } else {
        [[SGCanvasQueueProxyManager shared] unbindCellID:cellID];
    }
    return cell;
}

- (void)tableView:(UITableView *)table willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)path {
    (void)table;
    if (![cell isKindOfClass:SGRQueueTrackCell.class]) return;
    if (path.row < 0 || (NSUInteger)path.row >= _tracks.count) return;
    SGRQueueTrackCell *qc = (SGRQueueTrackCell *)cell;
    SPTPlayerTrack *track = _tracks[(NSUInteger)path.row];
    NSString *cellID = [NSString stringWithFormat:@"%p_%ld", qc, (long)path.row];
    qc.proxyCellID = cellID;
    if (SGCanvasQueueUpcomingEnabled() && self.window != nil) {
        [[SGCanvasQueueProxyManager shared] bindTrack:track
                                          staticCover:qc.artView.image
                                              toLayer:qc.canvasLayer
                                            forCellID:cellID];
    }
}

- (void)tableView:(UITableView *)table didEndDisplayingCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)path {
    (void)table;
    if ([cell isKindOfClass:SGRQueueTrackCell.class]) {
        SGRQueueTrackCell *qc = (SGRQueueTrackCell *)cell;
        NSString *expectedID = [NSString stringWithFormat:@"%p_%ld", qc, (long)path.row];
        if (qc.proxyCellID.length && [qc.proxyCellID isEqualToString:expectedID]) {
            [[SGCanvasQueueProxyManager shared] unbindCellID:qc.proxyCellID];
        }
    }
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    (void)scrollView;
    [[SGCanvasQueueProxyManager shared] setQueueScrolling:YES];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    (void)scrollView;
    if (!decelerate) {
        [[SGCanvasQueueProxyManager shared] setQueueScrolling:NO];
    }
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    (void)scrollView;
    [[SGCanvasQueueProxyManager shared] setQueueScrolling:NO];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    if (_selecting) return;
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.row < 0 || (NSUInteger)path.row >= _tracks.count) return;
    SPTPlayerTrack *track = _tracks[(NSUInteger)path.row];
    id<SPTPlayer> player = SGPlayer();
    if (player && track && [player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) {
        [player skipToNextTrackWithOptions:nil track:track];
    }
    SGPlayFeedback(SGFeedbackSkip);
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return path.row >= 0 && (NSUInteger)path.row < _tracks.count;
}

// Swipe Right -> Play Next (moves track to index 0 of upcoming queue)
- (UISwipeActionsConfiguration *)tableView:(UITableView *)table leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)path {
    if (_selecting || path.row < 0 || (NSUInteger)path.row >= _tracks.count) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *playNext = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"Play Next" handler:^(__unused UIContextualAction *action, __unused UIView *source, void (^done)(BOOL)) {
        __strong typeof(self) strong = weakSelf;
        if (!strong || path.row < 0 || (NSUInteger)path.row >= strong->_tracks.count) { done(NO); return; }
        SPTPlayerTrack *track = strong->_tracks[(NSUInteger)path.row];
        if (path.row > 0) {
            [strong->_tracks removeObjectAtIndex:(NSUInteger)path.row];
            [strong->_tracks insertObject:track atIndex:0];
            sg_bestFutureTracks = [strong->_tracks copy];
            [strong->_table moveRowAtIndexPath:path toIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
        }
        id player = SGPlayer();
        SEL playNextSel = @selector(playAsNextInQueue:options:loggingParams:);
        SEL logSel = @selector(loggingParamsWithTimestamp:);
        if (player && track && [player respondsToSelector:playNextSel]) {
            id params = [player respondsToSelector:logSel]
                ? ((id (*)(id, SEL, id))objc_msgSend)(player, logSel, nil) : nil;
            if (params) {
                ((id (*)(id, SEL, id, id, id))objc_msgSend)(player, playNextSel, @[track], nil, params);
            }
        }
        SGPlayFeedback(SGFeedbackToggle);
        done(YES);
    }];
    playNext.backgroundColor = _accentColor ?: [UIColor colorWithRed:0.18 green:0.48 blue:0.96 alpha:1.0];
    playNext.image = [UIImage systemImageNamed:@"text.line.first.and.arrowtriangle.forward"];
    UISwipeActionsConfiguration *cfg = [UISwipeActionsConfiguration configurationWithActions:@[playNext]];
    cfg.performsFirstActionWithFullSwipe = YES;
    return cfg;
}

// Swipe Left -> Remove from Queue
- (UISwipeActionsConfiguration *)tableView:(UITableView *)table trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)path {
    if (_selecting || path.row < 0 || (NSUInteger)path.row >= _tracks.count) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"Remove" handler:^(__unused UIContextualAction *action, __unused UIView *source, void (^done)(BOOL)) {
        __strong typeof(self) strong = weakSelf;
        if (!strong || path.row < 0 || (NSUInteger)path.row >= strong->_tracks.count) { done(NO); return; }
        SPTPlayerTrack *track = strong->_tracks[(NSUInteger)path.row];
        [strong->_tracks removeObjectAtIndex:(NSUInteger)path.row];
        sg_bestFutureTracks = [strong->_tracks copy];
        [strong->_table deleteRowsAtIndexPaths:@[path] withRowAnimation:UITableViewRowAnimationAutomatic];
        commitQueueRemoveTracks(@[track]);
        SGPlayFeedback(SGFeedbackToggle);
        done(YES);
    }];
    remove.image = [UIImage systemImageNamed:@"trash.fill"];
    UISwipeActionsConfiguration *cfg = [UISwipeActionsConfiguration configurationWithActions:@[remove]];
    cfg.performsFirstActionWithFullSwipe = YES;
    return cfg;
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return path.row >= 0 && (NSUInteger)path.row < _tracks.count;
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    if (from.row < 0 || to.row < 0 || (NSUInteger)from.row >= _tracks.count || (NSUInteger)to.row >= _tracks.count || from.row == to.row) return;
    SPTPlayerTrack *t = _tracks[(NSUInteger)from.row];
    [_tracks removeObjectAtIndex:(NSUInteger)from.row];
    [_tracks insertObject:t atIndex:(NSUInteger)to.row];
    SPTPlayerTrack *after = (to.row > 0 && (NSUInteger)(to.row - 1) < _tracks.count) ? _tracks[(NSUInteger)(to.row - 1)] : nil;
    sg_bestFutureTracks = [_tracks copy];
    commitQueueReorder(t, (NSUInteger)to.row, after);
}

#pragma mark - Handle-gated Drag-to-Reorder

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture != _reorderGesture) return YES;
    if (_selecting) return NO;
    CGPoint pt = [gesture locationInView:_table];
    NSIndexPath *path = [_table indexPathForRowAtPoint:pt];
    if (!path || path.row < 0 || (NSUInteger)path.row >= _tracks.count) return NO;
    UITableViewCell *cell = [_table cellForRowAtIndexPath:path];
    if (!cell) return NO;
    CGPoint inCell = [gesture locationInView:cell.contentView];
    // Restrict drag activation strictly to the trailing 3-bar grabber hit zone.
    return inCell.x >= cell.contentView.bounds.size.width - 54.0;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    if (gesture == _reorderGesture || other == _reorderGesture) return NO;
    return NO;
}

- (UIView *)snapshotForCell:(UITableViewCell *)cell {
    UIView *container = [[UIView alloc] initWithFrame:cell.frame];
    container.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.86];
    container.layer.cornerRadius = 12;
    container.layer.cornerCurve = kCACornerCurveContinuous;
    container.layer.shadowColor = UIColor.blackColor.CGColor;
    container.layer.shadowOpacity = 0.45f;
    container.layer.shadowRadius = 14.0f;
    container.layer.shadowOffset = CGSizeMake(0, 6);
    container.userInteractionEnabled = NO;

    UIView *snap = [cell snapshotViewAfterScreenUpdates:NO];
    if (snap) {
        snap.frame = container.bounds;
        snap.layer.cornerRadius = 12;
        snap.layer.cornerCurve = kCACornerCurveContinuous;
        snap.clipsToBounds = YES;
        [container addSubview:snap];
    }
    return container;
}

- (void)startDragAutoScroll {
    if (_dragScrollLink) return;
    _dragScrollLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(tickDragAutoScroll)];
    [_dragScrollLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopDragAutoScroll {
    [_dragScrollLink invalidate];
    _dragScrollLink = nil;
    _dragScrollVelocity = 0.0;
}

- (void)tickDragAutoScroll {
    if (!_dragSnapshot || fabs(_dragScrollVelocity) < 0.25) return;
    CGPoint off = _table.contentOffset;
    CGFloat minY = -_table.adjustedContentInset.top;
    CGFloat maxY = MAX(minY, _table.contentSize.height - _table.bounds.size.height + _table.adjustedContentInset.bottom);
    CGFloat nextY = MAX(minY, MIN(maxY, off.y + _dragScrollVelocity));
    if (fabs(nextY - off.y) < 0.1) return;
    off.y = nextY;
    _table.contentOffset = off;
    CGPoint loc = [_reorderGesture locationInView:_table];
    [self updateDragPosition:loc];
}

- (void)updateDragPosition:(CGPoint)loc {
    if (!_dragSnapshot || !_dragCurrentPath) return;
    CGFloat midY = loc.y - _dragTouchOffsetY;
    CGPoint center = _dragSnapshot.center;
    center.y = midY;
    _dragSnapshot.center = center;

    CGPoint probe = CGPointMake(CGRectGetMidX(_table.bounds), MAX(4.0, MIN(_table.contentSize.height - 4.0, midY)));
    NSIndexPath *hover = [_table indexPathForRowAtPoint:probe];
    if (hover && hover.row >= 0 && (NSUInteger)hover.row < _tracks.count && ![hover isEqual:_dragCurrentPath]) {
        SPTPlayerTrack *moved = _tracks[(NSUInteger)_dragCurrentPath.row];
        [_tracks removeObjectAtIndex:(NSUInteger)_dragCurrentPath.row];
        [_tracks insertObject:moved atIndex:(NSUInteger)hover.row];
        [_table moveRowAtIndexPath:_dragCurrentPath toIndexPath:hover];
        _dragCurrentPath = hover;
        UITableViewCell *movedCell = [_table cellForRowAtIndexPath:hover];
        if (movedCell) movedCell.alpha = 0.0;
        SGPlayFeedback(SGFeedbackToggle);
    }

    // Compute smooth edge auto-scroll velocity inside the visible table bounds.
    CGPoint inWrap = [_table convertPoint:loc toView:_tableWrap];
    CGFloat h = _tableWrap.bounds.size.height;
    CGFloat edge = 48.0;
    if (inWrap.y < edge) {
        _dragScrollVelocity = -((edge - MAX(0, inWrap.y)) / edge) * 9.0;
    } else if (inWrap.y > h - edge) {
        _dragScrollVelocity = ((MIN(h, inWrap.y) - (h - edge)) / edge) * 9.0;
    } else {
        _dragScrollVelocity = 0.0;
    }
}

- (void)handleReorderGesture:(UILongPressGestureRecognizer *)gesture {
    CGPoint loc = [gesture locationInView:_table];
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            NSIndexPath *path = [_table indexPathForRowAtPoint:loc];
            if (!path || path.row < 0 || (NSUInteger)path.row >= _tracks.count) return;
            UITableViewCell *cell = [_table cellForRowAtIndexPath:path];
            if (!cell) return;

            _dragOriginPath = path;
            _dragCurrentPath = path;
            _dragTouchOffsetY = loc.y - cell.center.y;
            _dragSnapshot = [self snapshotForCell:cell];
            [_table addSubview:_dragSnapshot];
            cell.alpha = 0.0;
            [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                self->_dragSnapshot.transform = CGAffineTransformMakeScale(1.03, 1.03);
            } completion:nil];
            [self startDragAutoScroll];
            SGPlayFeedback(SGFeedbackToggle);
            break;
        }
        case UIGestureRecognizerStateChanged: {
            [self updateDragPosition:loc];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            [self stopDragAutoScroll];
            NSIndexPath *origin = _dragOriginPath;
            NSIndexPath *dest = _dragCurrentPath;
            UIView *snap = _dragSnapshot;
            _dragOriginPath = nil;
            _dragCurrentPath = nil;
            _dragSnapshot = nil;

            UITableViewCell *destCell = dest ? [_table cellForRowAtIndexPath:dest] : nil;
            CGRect targetFrame = destCell ? destCell.frame : (dest ? [_table rectForRowAtIndexPath:dest] : snap.frame);

            [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                snap.transform = CGAffineTransformIdentity;
                snap.center = CGPointMake(CGRectGetMidX(targetFrame), CGRectGetMidY(targetFrame));
                snap.alpha = 0.92;
            } completion:^(__unused BOOL finished) {
                destCell.alpha = 1.0;
                [snap removeFromSuperview];
                // Ensure no cell stays stuck invisible if recycled mid-animation.
                for (UITableViewCell *vis in self->_table.visibleCells) vis.alpha = 1.0;
            }];

            if (origin && dest && origin.row != dest.row && dest.row >= 0 && (NSUInteger)dest.row < _tracks.count) {
                SPTPlayerTrack *moved = _tracks[(NSUInteger)dest.row];
                SPTPlayerTrack *after = (dest.row > 0 && (NSUInteger)(dest.row - 1) < _tracks.count) ? _tracks[(NSUInteger)(dest.row - 1)] : nil;
                sg_bestFutureTracks = [_tracks copy];
                commitQueueReorder(moved, (NSUInteger)dest.row, after);
            }
            if (gesture.state == UIGestureRecognizerStateEnded) {
                SGPlayFeedback(SGFeedbackRelease);
            }

            if (_pendingTracks) {
                NSArray<SPTPlayerTrack *> *queued = _pendingTracks;
                _pendingTracks = nil;
                [self applyTracks:queued animated:YES];
            }
            break;
        }
        default:
            break;
    }
}

@end

// Watch every SPTEsperantoPlayer instance so queue/connect players carrying the full upcoming future
// track list feed SGRInlineQueueView without calling any unverified selectors.
%hook SPTEsperantoPlayer
- (void)addPlayerObserver:(id)observer {
    %orig;
    if (!observer || observer == sg_queueObserver) return;
    __weak id weakPlayer = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        id player = weakPlayer;
        if (!player) return;
        if (!sg_allPlayers) sg_allPlayers = [NSHashTable weakObjectsHashTable];
        if ([sg_allPlayers containsObject:player]) return;
        [sg_allPlayers addObject:player];
        if (!sg_queueObserver) sg_queueObserver = [SGRQueueObserver new];
        [(id<SPTPlayer>)player addPlayerObserver:sg_queueObserver];
        if ([player respondsToSelector:@selector(addPlayerQueueObserver:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(player, @selector(addPlayerQueueObserver:), sg_queueObserver);
        }
        pullExpandedQueueFromPlayers();
    });
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    sg_sleepWatcher = [SGRSleepTrackWatcher new];
    SGAddPlayerStateObserver(sg_sleepWatcher);
    SGRequireClasses(@[@"SPTEsperantoPlayer", @"SPTPlayerState"]);
}

#import "Core/SGCore.h"
#import "SGRSpicyLyricsHost.h"
#import "LyricsText.h"
#import "MeaningSheet.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Lyrics/SGSpicyBridge.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/LyricsMeanings/Meanings.h"
#import "Shared/Player/PlayerEvents.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Haptics/Haptics.h"
#import "Redesigned/Kit/SGRTokens.h"

@protocol SGRSpicyLyricsHostDelegate <NSObject>
- (NSString *)spicyLyricsCurrentTrackID;
- (NSInteger)spicyLyricsCurrentPositionMs;
- (BOOL)spicyLyricsIsPaused;
- (SGSpicyLyricDocument *)spicyLyricsDocumentForTrackID:(NSString *)trackID;
- (NSString *)spicyLyricsAttributionForTrackID:(NSString *)trackID;
- (BOOL)spicyLyricsIsFetchingForTrackID:(NSString *)trackID;
- (BOOL)spicyLyricsDidExhaustForTrackID:(NSString *)trackID;
- (void)spicyLyricsRequestRefresh;
- (BOOL)spicyLyricsShouldShowAttribution;
- (BOOL)spicyLyricsShouldSimulateWords;
- (NSInteger)spicyLyricsRendererMode;
- (NSInteger)spicyLyricsSyncPriority;
- (NSInteger)spicyLyricsScrollSpeed;
- (double)spicyLyricsEffectStrength;
- (BOOL)spicyLyricsShouldShowInstrumentalDots;
- (BOOL)spicyLyricsShouldShowPronunciation;
- (BOOL)spicyLyricsShouldShowTranslation;
- (NSArray<NSNumber *> *)spicyLyricsTextOrder;
- (void)spicyLyricsTogglePronunciation;
- (void)spicyLyricsToggleTranslation;
- (BOOL)spicyLyricsIsPowerThrottled;
- (BOOL)spicyLyricsIsAppBackgrounded;
- (BOOL)spicyLyricsIsReduceMotionEnabled;
- (CFTimeInterval)spicyLyricsTransitionEndTime;
- (void)spicyLyricsDidTapSeekToMs:(NSInteger)ms;
- (void)spicyLyricsDidTriggerHaptic;
- (void)spicyLyricsDidLongPressLineAtIndex:(NSInteger)index lineText:(NSString *)lineText;
@end

@interface SGRSpicyLyricsHostCoordinator : NSObject <SGRSpicyLyricsHostDelegate, SGPlayerStateObserver>
+ (instancetype)shared;
@end

@implementation SGRSpicyLyricsHostCoordinator {
    NSString *_meaningsTrack;
    NSDictionary<NSNumber *, NSArray<SGLyricsMeaning *> *> *_meaningsByLine;
    BOOL _askingMeanings;
    NSString *_lastTrackURI;
    BOOL _lastPaused;
    NSInteger _lastPositionMs;
}

+ (instancetype)shared {
    static SGRSpicyLyricsHostCoordinator *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [SGRSpicyLyricsHostCoordinator new];
        SGAddPlayerStateObserver(instance);
    });
    return instance;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *uri = SGURIString(state.track.URI);
    BOOL paused = state ? state.isPaused : NO;
    NSInteger posMs = SGKaraokePositionMs();
    BOOL trackChanged = uri && ![uri isEqualToString:_lastTrackURI];
    BOOL pauseChanged = (paused != _lastPaused);
    BOOL jumped = labs(posMs - _lastPositionMs) > 600;
    _lastTrackURI = uri;
    _lastPaused = paused;
    _lastPositionMs = posMs;
    if (trackChanged || pauseChanged || jumped) {
        [NSNotificationCenter.defaultCenter postNotificationName:@"spotifyglass.spicy.playerStateDidChange" object:nil];
    }
}

- (NSString *)spicyLyricsCurrentTrackID {
    return SGKaraokePlayingTrack();
}

- (NSInteger)spicyLyricsCurrentPositionMs {
    return SGKaraokePositionMs();
}

- (BOOL)spicyLyricsIsPaused {
    SPTPlayerState *state = SGPlayerState();
    return state ? state.isPaused : NO;
}

- (SGSpicyLyricDocument *)spicyLyricsDocumentForTrackID:(NSString *)trackID {
    if (!trackID.length) return nil;
    SGSpicyLyricDocument *doc = SGSpicyDocumentForTrack(trackID);
    if (doc && ![trackID isEqualToString:_meaningsTrack]) {
        _meaningsTrack = [trackID copy];
        _meaningsByLine = nil;
        _askingMeanings = NO;
    }
    return doc;
}

- (NSString *)spicyLyricsAttributionForTrackID:(NSString *)trackID {
    return SGLyricsAttributionFor(trackID);
}

- (BOOL)spicyLyricsIsFetchingForTrackID:(NSString *)trackID {
    return SGLyricsIsFetchingForTrack(trackID);
}

- (BOOL)spicyLyricsDidExhaustForTrackID:(NSString *)trackID {
    return SGLyricsDidExhaustForTrack(trackID);
}

- (void)spicyLyricsRequestRefresh {
    SGKaraokeRefreshIfNeeded();
}

- (BOOL)spicyLyricsShouldShowAttribution {
    return SGEnabled(SGKeyLyricsCredit);
}

- (BOOL)spicyLyricsShouldSimulateWords {
    return SGFlag(SGKeyLyricsSimulateWords, NO);
}

- (NSInteger)spicyLyricsRendererMode {
    return SGLyricsPreferredRendererMode();
}

- (NSInteger)spicyLyricsSyncPriority {
    return SGLyricsPreferredSyncPriority();
}

- (NSInteger)spicyLyricsScrollSpeed {
    return SGLyricsPreferredScrollSpeed();
}

- (double)spicyLyricsEffectStrength {
    return SGLyricsEffectStrengthMultiplier();
}

- (BOOL)spicyLyricsShouldShowInstrumentalDots {
    return SGLyricsInstrumentalDotsEnabled();
}

- (BOOL)spicyLyricsShouldShowPronunciation {
    return SGFlag(SGRKeyLyricsPronunciation, NO);
}

- (BOOL)spicyLyricsShouldShowTranslation {
    return SGFlag(SGRKeyLyricsTranslation, NO);
}

- (NSArray<NSNumber *> *)spicyLyricsTextOrder {
    return SGRLyricsTextOrder();
}

- (void)spicyLyricsTogglePronunciation {
    BOOL on = SGFlag(SGRKeyLyricsPronunciation, NO);
    SGRSetLyricsTextShown(SGRLyricsTextPronunciation, !on);
}

- (void)spicyLyricsToggleTranslation {
    BOOL on = SGFlag(SGRKeyLyricsTranslation, NO);
    SGRSetLyricsTextShown(SGRLyricsTextTranslation, !on);
}

- (BOOL)spicyLyricsIsPowerThrottled {
    return SGPowerIsThrottled();
}

- (BOOL)spicyLyricsIsAppBackgrounded {
    return SGAppIsBackgrounded();
}

- (BOOL)spicyLyricsIsReduceMotionEnabled {
    return SGRReduceMotion();
}

- (CFTimeInterval)spicyLyricsTransitionEndTime {
    return SGPlayerTransitionEnds();
}

- (void)spicyLyricsDidTapSeekToMs:(NSInteger)ms {
    SGKaraokeSeek(ms);
}

- (void)spicyLyricsDidTriggerHaptic {
    SGPlayFeedback(SGFeedbackSkip);
}

- (void)spicyLyricsDidLongPressLineAtIndex:(NSInteger)index lineText:(NSString *)lineText {
    if (SGLyricsMeaningsShown() == SGLyricsMeaningsOff) return;
    NSString *trackID = SGKaraokePlayingTrack();
    if (!trackID.length) return;

    NSArray<SGLyricsMeaning *> *existing = [trackID isEqualToString:_meaningsTrack] ? _meaningsByLine[@(index)] : nil;
    if (existing.count) {
        SGPlayFeedback(SGFeedbackSkip);
        SGRShowMeanings(lineText, existing);
        return;
    }
    if (_askingMeanings) return;
    NSArray<SGKaraokeLine *> *lines = SGKaraokeLinesForTrack(trackID);
    if (!lines.count) return;
    _askingMeanings = YES;
    _meaningsTrack = [trackID copy];
    __weak SGRSpicyLyricsHostCoordinator *weakSelf = self;
    SGLyricsMeaningsFor(trackID, lines, ^(NSDictionary<NSNumber *, NSArray<SGLyricsMeaning *> *> *byLine) {
        SGRSpicyLyricsHostCoordinator *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_askingMeanings = NO;
        if (![trackID isEqualToString:strongSelf->_meaningsTrack]) return;
        strongSelf->_meaningsByLine = byLine;
        NSArray<SGLyricsMeaning *> *found = byLine[@(index)];
        if (found.count) {
            SGPlayFeedback(SGFeedbackSkip);
            SGRShowMeanings(lineText, found);
        }
    });
}

@end

SGRSpicyLyricsView *SGRCreateSpicyLyricsView(CGRect frame) {
    SGRSpicyLyricsView *view = [[SGRSpicyLyricsView alloc] initWithFrame:frame];
    view.hostDelegate = SGRSpicyLyricsHostCoordinator.shared;
    return view;
}

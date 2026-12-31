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
- (NSString *)spicyLyricsActiveLoadingProviderForTrackID:(NSString *)trackID;
- (BOOL)spicyLyricsShouldShowLoadingSource;
- (void)spicyLyricsRequestRefresh;
- (void)spicyLyricsForceSearchAllSourcesForTrackID:(NSString *)trackID;
- (void)spicyLyricsCancelFetchForTrackID:(NSString *)trackID;
- (BOOL)spicyLyricsShouldShowAttribution;
- (BOOL)spicyLyricsShouldSimulateWords;
- (BOOL)spicyLyricsShouldSimulateSyllables;
- (NSInteger)spicyLyricsRendererMode;
- (NSInteger)spicyLyricsSyncPriority;
- (NSInteger)spicyLyricsScrollSpeed;
- (double)spicyLyricsEffectStrength;
- (BOOL)spicyLyricsShouldShowInstrumentalDots;
- (double)spicyLyricsFontSizeScale;
- (NSInteger)spicyLyricsFontWeightIndex;
- (double)spicyLyricsLineSpacingScale;
- (double)spicyLyricsBlurIntensity;
- (NSInteger)spicyLyricsTextAlignmentIndex;
- (BOOL)spicyLyricsShouldShowPronunciation;
- (BOOL)spicyLyricsShouldShowTranslation;
- (NSArray<NSNumber *> *)spicyLyricsTextOrder;
- (void)spicyLyricsTogglePronunciation;
- (void)spicyLyricsToggleTranslation;
- (NSInteger)spicyLyricsTextDisplayMode;
- (void)spicyLyricsSetTextDisplayMode:(NSInteger)mode;
- (NSInteger)spicyLyricsTranslationSource;
- (void)spicyLyricsSetTranslationSource:(NSInteger)source;
- (NSInteger)spicyLyricsMeaningsLevel;
- (NSString *)spicyLyricsGeminiAPIKey;
- (NSString *)spicyLyricsTargetLanguageCode;
- (NSString *)spicyLyricsTargetLanguageName;
- (NSDictionary<NSString *, NSString *> *)spicyLyricsCachedTranslationsForTrackID:(NSString *)trackID langCode:(NSString *)langCode;
- (void)spicyLyricsSaveTranslations:(NSDictionary<NSString *, NSString *> *)translations forTrackID:(NSString *)trackID langCode:(NSString *)langCode;
- (void)spicyLyricsLoadMeaningsForTrackID:(NSString *)trackID completion:(void (^)(NSArray<NSNumber *> *indices))completion;
- (NSArray<NSString *> *)spicyLyricsMeaningFragmentsForLineAtIndex:(NSInteger)index;
- (BOOL)spicyLyricsOpenMeaningForLineAtIndex:(NSInteger)index lineText:(NSString *)lineText;
- (BOOL)spicyLyricsIsPowerThrottled;
- (BOOL)spicyLyricsIsAppBackgrounded;
- (BOOL)spicyLyricsIsReduceMotionEnabled;
- (CFTimeInterval)spicyLyricsTransitionEndTime;
- (void)spicyLyricsDidTapSeekToMs:(NSInteger)ms;
- (void)spicyLyricsDidTriggerHaptic;
- (void)spicyLyricsDidLongPressLineAtIndex:(NSInteger)index lineText:(NSString *)lineText;
- (void)spicyLyricsReportDisplayLinkActive:(BOOL)active;
- (void)spicyLyricsReportDisplayLinkTick;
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
    NSInteger raw = SGKaraokePositionMs();
    if (raw < 0) return raw;
    NSInteger offset = SGLyricsEffectiveTimingOffsetMs(SGKaraokePlayingTrack());
    return MAX(0, raw - offset);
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

- (NSString *)spicyLyricsActiveLoadingProviderForTrackID:(NSString *)trackID {
    return SGLyricsActiveLoadingProviderForTrack(trackID);
}

- (BOOL)spicyLyricsShouldShowLoadingSource {
    return SGLyricsShowLoadingSourceEnabled();
}

- (void)spicyLyricsRequestRefresh {
    SGKaraokeRefreshIfNeeded();
}

- (void)spicyLyricsForceSearchAllSourcesForTrackID:(NSString *)trackID {
    SGLyricsForceSearchAllSourcesForTrack(trackID);
}

- (void)spicyLyricsCancelFetchForTrackID:(NSString *)trackID {
    SGKaraokeCancelFetchForTrack(trackID);
}

- (BOOL)spicyLyricsShouldShowAttribution {
    return SGEnabled(SGKeyLyricsCredit);
}

- (BOOL)spicyLyricsShouldSimulateWords {
    return SGFlag(SGKeyLyricsSimulateWords, NO);
}

- (BOOL)spicyLyricsShouldSimulateSyllables {
    return SGFlag(SGKeyLyricsSimulateSyllables, NO);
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

- (double)spicyLyricsFontSizeScale {
    return SGLyricsFontSizeScale();
}

- (NSInteger)spicyLyricsFontWeightIndex {
    return SGLyricsFontWeightIndex();
}

- (double)spicyLyricsLineSpacingScale {
    return SGLyricsLineSpacingScale();
}

- (double)spicyLyricsBlurIntensity {
    return SGLyricsBlurIntensity();
}

- (NSInteger)spicyLyricsTextAlignmentIndex {
    return SGLyricsTextAlignmentIndex();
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
    SGPlayFeedback(SGFeedbackToggle);
}

- (void)spicyLyricsToggleTranslation {
    BOOL on = SGFlag(SGRKeyLyricsTranslation, NO);
    SGRSetLyricsTextShown(SGRLyricsTextTranslation, !on);
    SGPlayFeedback(SGFeedbackToggle);
}

- (NSInteger)spicyLyricsTextDisplayMode {
    NSInteger mode = SGLyricsGetTextDisplayMode();
    if (mode == SGLyricsTextDisplayOff) {
        BOOL p = SGFlag(SGRKeyLyricsPronunciation, NO);
        BOOL t = SGFlag(SGRKeyLyricsTranslation, NO);
        if (p && t) return SGLyricsTextDisplayBoth;
        if (p) return SGLyricsTextDisplayRomanization;
        if (t) return SGLyricsTextDisplayTranslation;
    }
    return mode;
}

- (void)spicyLyricsSetTextDisplayMode:(NSInteger)mode {
    SGLyricsTextDisplayMode clamped = (mode >= SGLyricsTextDisplayOff && mode <= SGLyricsTextDisplayBoth)
        ? (SGLyricsTextDisplayMode)mode : SGLyricsTextDisplayOff;
    BOOL showPron = (clamped == SGLyricsTextDisplayRomanization || clamped == SGLyricsTextDisplayBoth);
    BOOL showTrans = (clamped == SGLyricsTextDisplayTranslation || clamped == SGLyricsTextDisplayBoth);
    SGRSetLyricsTextShown(SGRLyricsTextPronunciation, showPron);
    SGRSetLyricsTextShown(SGRLyricsTextTranslation, showTrans);
    SGLyricsSetTextDisplayMode(clamped);
    SGPlayFeedback(SGFeedbackToggle);
}

- (NSInteger)spicyLyricsTranslationSource {
    NSInteger raw = SGInt(SGKeyLyricsTranslationSource, -1);
    if (raw >= SGLyricsTranslationSourceOff && raw <= SGLyricsTranslationSourceGemini) {
        return raw;
    }
    return SGFlag(SGRKeyLyricsTranslation, NO) ? SGLyricsTranslationSourceNative : SGLyricsTranslationSourceOff;
}

- (void)spicyLyricsSetTranslationSource:(NSInteger)source {
    SGLyricsTranslationSource clamped = (source >= SGLyricsTranslationSourceOff && source <= SGLyricsTranslationSourceGemini)
        ? (SGLyricsTranslationSource)source : SGLyricsTranslationSourceOff;
    SGSetInt(SGKeyLyricsTranslationSource, clamped);
    SGRSetLyricsTextShown(SGRLyricsTextTranslation, clamped != SGLyricsTranslationSourceOff);
    SGPlayFeedback(SGFeedbackToggle);
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SGLyricsChoreographyDidChangeNotification object:nil];
    });
}

- (NSInteger)spicyLyricsMeaningsLevel {
    return SGLyricsMeaningsShown();
}

- (NSString *)spicyLyricsGeminiAPIKey {
    return SGLyricsGeminiAPIKey();
}

- (NSString *)spicyLyricsTargetLanguageCode {
    return SGLyricsTargetLanguageCode();
}

- (NSString *)spicyLyricsTargetLanguageName {
    return SGLyricsTargetLanguageName();
}

- (NSDictionary<NSString *, NSString *> *)spicyLyricsCachedTranslationsForTrackID:(NSString *)trackID langCode:(NSString *)langCode {
    if (!trackID.length || !langCode.length) return nil;
    NSString *key = [NSString stringWithFormat:@"%@::%@", trackID, langCode];
    NSData *data = SGCacheReadData(@"gemini-trans", key, 30 * 24 * 60 * 60);
    if (!data.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

- (void)spicyLyricsSaveTranslations:(NSDictionary<NSString *, NSString *> *)translations forTrackID:(NSString *)trackID langCode:(NSString *)langCode {
    if (!trackID.length || !langCode.length || !translations.count) return;
    if (![NSJSONSerialization isValidJSONObject:translations]) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:translations options:0 error:nil];
    if (!data.length) return;
    NSString *key = [NSString stringWithFormat:@"%@::%@", trackID, langCode];
    SGCacheWriteData(@"gemini-trans", key, data);
}

- (void)spicyLyricsLoadMeaningsForTrackID:(NSString *)trackID completion:(void (^)(NSArray<NSNumber *> *indices))completion {
    if (!completion) return;
    if (SGLyricsMeaningsShown() == SGLyricsMeaningsOff || !trackID.length) {
        completion(@[]);
        return;
    }
    NSArray<SGKaraokeLine *> *lines = SGKaraokeLinesForTrack(trackID);
    if (!lines.count) {
        SGSpicyLyricDocument *doc = SGSpicyDocumentForTrack(trackID);
        if (doc) lines = SGKaraokeLinesFromSpicyDocument(doc);
    }
    if (!lines.count) {
        completion(@[]);
        return;
    }
    _meaningsTrack = [trackID copy];
    __weak SGRSpicyLyricsHostCoordinator *weakSelf = self;
    SGLyricsMeaningsFor(trackID, lines, ^(NSDictionary<NSNumber *, NSArray<SGLyricsMeaning *> *> *byLine) {
        SGRSpicyLyricsHostCoordinator *strongSelf = weakSelf;
        if (!strongSelf || ![trackID isEqualToString:strongSelf->_meaningsTrack]) return;
        strongSelf->_meaningsByLine = byLine;
        NSArray<NSNumber *> *sorted = [[byLine allKeys] sortedArrayUsingSelector:@selector(compare:)];
        completion(sorted ?: @[]);
    });
}

- (NSArray<NSString *> *)spicyLyricsMeaningFragmentsForLineAtIndex:(NSInteger)index {
    NSString *trackID = SGKaraokePlayingTrack();
    if (!trackID.length || ![trackID isEqualToString:_meaningsTrack]) return @[];
    NSArray<SGLyricsMeaning *> *list = _meaningsByLine[@(index)];
    if (!list.count) return @[];
    NSMutableArray<NSString *> *frags = [NSMutableArray arrayWithCapacity:list.count];
    for (SGLyricsMeaning *m in list) {
        if (m.fragment.length) [frags addObject:m.fragment];
    }
    return frags;
}

- (BOOL)spicyLyricsOpenMeaningForLineAtIndex:(NSInteger)index lineText:(NSString *)lineText {
    NSString *trackID = SGKaraokePlayingTrack();
    if (!trackID.length) return NO;
    NSArray<SGLyricsMeaning *> *existing = [trackID isEqualToString:_meaningsTrack] ? _meaningsByLine[@(index)] : nil;
    if (existing.count) {
        SGPlayFeedback(SGFeedbackSkip);
        SGRShowMeanings(lineText, existing);
        return YES;
    }
    [self spicyLyricsDidLongPressLineAtIndex:index lineText:lineText];
    return NO;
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
    NSInteger offset = SGLyricsEffectiveTimingOffsetMs(SGKaraokePlayingTrack());
    SGKaraokeSeek(MAX(0, ms + offset));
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
    if (!lines.count) {
        SGSpicyLyricDocument *doc = SGSpicyDocumentForTrack(trackID);
        if (doc) lines = SGKaraokeLinesFromSpicyDocument(doc);
    }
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

- (void)spicyLyricsReportDisplayLinkActive:(BOOL)active {
    static NSInteger activeCount = 0;
    activeCount = MAX(0, activeCount + (active ? 1 : -1));
    SGTelemetrySpicySetDisplayLink(activeCount > 0, (int32_t)activeCount);
}

- (void)spicyLyricsReportDisplayLinkTick {
    SGTelemetrySpicyFrameTicked();
}

@end

SGRSpicyLyricsView *SGRCreateSpicyLyricsView(CGRect frame) {
    SGRSpicyLyricsView *view = [[SGRSpicyLyricsView alloc] initWithFrame:frame];
    view.hostDelegate = SGRSpicyLyricsHostCoordinator.shared;
    return view;
}

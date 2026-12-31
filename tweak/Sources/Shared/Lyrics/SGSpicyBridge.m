#import "Core/SGCore.h"
#import "SGSpicyBridge.h"

static const NSUInteger kKeptDocuments = 60;
static NSMutableDictionary<NSString *, SGSpicyLyricDocument *> *sg_documents;

static NSMutableDictionary<NSString *, SGSpicyLyricDocument *> *documentStore(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sg_documents = [NSMutableDictionary dictionary];
    });
    return sg_documents;
}

__attribute__((constructor)) static void registerCacheClearObserver(void) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:SGCacheWillClearNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
        [SGSpicyLyricsCache.shared prepareForClear];
    }];
    [center addObserverForName:SGCacheDidClearNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
        [SGSpicyLyricsCache.shared clearAll];
        @synchronized (documentStore()) {
            [documentStore() removeAllObjects];
        }
    }];
}

static NSArray<SGKaraokeWord *> *karaokeWordsFromSyllables(NSArray<SGSpicySyllable *> *syllables) {
    if (!syllables.count) return nil;
    NSMutableArray<SGKaraokeWord *> *words = [NSMutableArray arrayWithCapacity:syllables.count];
    BOOL prevPart = NO;
    for (SGSpicySyllable *syl in syllables) {
        SGKaraokeWord *w = [SGKaraokeWord new];
        w.text = syl.text ?: @"";
        w.start = syl.startTimeMs;
        w.end = MAX(syl.startTimeMs, syl.endTimeMs);
        w.joined = syl.joinedToPrevious || prevPart;
        prevPart = syl.isPartOfWord;
        [words addObject:w];
    }
    return words;
}

static SGKaraokeLine *karaokeLineFromVocalGroup(SGSpicyVocalGroup *group, NSInteger syncType, BOOL oppositeAligned, NSString *agent) {
    NSArray<SGKaraokeWord *> *words = karaokeWordsFromSyllables(group.syllables);
    if (!words.count) return nil;
    SGKaraokeLine *line = [SGKaraokeLine new];
    line.words = words;
    line.start = group.startTimeMs;
    line.end = MAX(group.startTimeMs, group.endTimeMs);
    line.voice = agent;
    line.align = oppositeAligned ? SGKaraokeAlignTrailing : SGKaraokeAlignLeading;
    line.timing = (syncType == 0) ? SGKaraokeTimingWords : (syncType == 1 ? SGKaraokeTimingLine : SGKaraokeTimingNone);
    if (group.translation.length) line.translation = group.translation;
    if (group.romanizedSyllables.count) {
        NSArray<SGKaraokeWord *> *romWords = karaokeWordsFromSyllables(group.romanizedSyllables);
        if (romWords.count) {
            SGKaraokeLine *pron = [SGKaraokeLine new];
            pron.words = romWords;
            pron.start = line.start;
            pron.end = MAX(line.end, romWords.lastObject.end);
            pron.align = line.align;
            pron.timing = line.timing;
            line.pronunciation = pron;
        }
    } else if (group.romanizedPlain.length) {
        SGKaraokeLine *est = [SGKaraokeEstimatedLines(@[@(line.start), @(MAX(line.end, line.start))], @[group.romanizedPlain, @""]) firstObject];
        if (est) {
            est.align = line.align;
            line.pronunciation = est;
        }
    }
    return line;
}

NSArray<SGKaraokeLine *> *SGKaraokeLinesFromSpicyDocument(SGSpicyLyricDocument *document) {
    if (!document || !document.lines.count) return nil;
    NSMutableArray<SGKaraokeLine *> *out = [NSMutableArray arrayWithCapacity:document.lines.count];
    for (SGSpicyLyricLine *sLine in document.lines) {
        SGKaraokeLine *kLine = karaokeLineFromVocalGroup(sLine.lead, sLine.syncType, sLine.isOppositeAligned, sLine.agent);
        if (!kLine) continue;
        if (sLine.backgrounds.count == 1) {
            kLine.backing = karaokeLineFromVocalGroup(sLine.backgrounds.firstObject, sLine.syncType, sLine.isOppositeAligned, sLine.agent);
        } else if (sLine.backgrounds.count > 1) {
            // Flatten multiple bg groups for legacy SGKaraokeLine consumers while SGRSpicyLyricsView renders each distinctly
            NSMutableArray<SGSpicySyllable *> *combined = [NSMutableArray array];
            NSInteger bStart = NSIntegerMax, bEnd = 0;
            for (SGSpicyVocalGroup *bg in sLine.backgrounds) {
                for (NSUInteger idx = 0; idx < bg.syllables.count; idx++) {
                    SGSpicySyllable *orig = bg.syllables[idx];
                    if (idx == 0 && combined.count > 0 && orig.joinedToPrevious) {
                        orig = [[SGSpicySyllable alloc] initWithText:orig.text startTimeMs:orig.startTimeMs endTimeMs:orig.endTimeMs
                                                        isPartOfWord:orig.isPartOfWord joinedToPrevious:NO romanizedText:orig.romanizedText];
                    }
                    [combined addObject:orig];
                }
                bStart = MIN(bStart, bg.startTimeMs);
                bEnd = MAX(bEnd, bg.endTimeMs);
            }
            if (combined.count) {
                SGSpicyVocalGroup *mergedBg = [[SGSpicyVocalGroup alloc] initWithSyllables:combined
                                                                               startTimeMs:(bStart == NSIntegerMax ? kLine.start : bStart)
                                                                                 endTimeMs:MAX(bStart == NSIntegerMax ? 0 : bStart, bEnd)
                                                                              isBackground:YES
                                                                        romanizedSyllables:@[]
                                                                            romanizedPlain:nil
                                                                               translation:nil];
                kLine.backing = karaokeLineFromVocalGroup(mergedBg, sLine.syncType, sLine.isOppositeAligned, sLine.agent);
            }
        }
        [out addObject:kLine];
    }
    return out.count ? out : nil;
}

static NSArray<SGSpicySyllable *> *syllablesFromKaraokeWords(NSArray<SGKaraokeWord *> *words) {
    if (!words.count) return @[];
    NSMutableArray<SGSpicySyllable *> *out = [NSMutableArray arrayWithCapacity:words.count];
    for (NSUInteger i = 0; i < words.count; i++) {
        SGKaraokeWord *w = words[i];
        BOOL nextJoined = (i + 1 < words.count) ? words[i + 1].joined : NO;
        [out addObject:[[SGSpicySyllable alloc] initWithText:(w.text ?: @"")
                                                 startTimeMs:MAX(0, w.start)
                                                   endTimeMs:MAX(MAX(0, w.start), w.end)
                                                isPartOfWord:nextJoined
                                            joinedToPrevious:w.joined
                                               romanizedText:nil]];
    }
    return out;
}

SGSpicyLyricDocument *SGSpicyDocumentFromKaraokeLines(NSString *trackID, NSArray<SGKaraokeLine *> *lines,
                                                      NSString *sourceId, NSString *sourceName, NSString *mapperCredit) {
    if (!lines.count) return nil;
    NSString *trackURI = [SGSpicyLyricsCache canonicalTrackURI:trackID ?: @""];
    NSMutableArray<SGSpicyLyricLine *> *sLines = [NSMutableArray arrayWithCapacity:lines.count];
    NSInteger finest = 2;

    for (SGKaraokeLine *kLine in lines) {
        NSArray<SGSpicySyllable *> *syls = syllablesFromKaraokeWords(kLine.words);
        if (!syls.count) continue;
        NSInteger sync = (kLine.timing == SGKaraokeTimingWords) ? 0 : (kLine.timing == SGKaraokeTimingLine ? 1 : 2);
        if (sync < finest) finest = sync;

        NSArray<SGSpicySyllable *> *romSyls = kLine.pronunciation ? syllablesFromKaraokeWords(kLine.pronunciation.words) : @[];
        NSString *romPlain = kLine.pronunciation ? SGKaraokeLineText(kLine.pronunciation) : nil;

        SGSpicyVocalGroup *lead = [[SGSpicyVocalGroup alloc] initWithSyllables:syls
                                                                   startTimeMs:MAX(0, kLine.start)
                                                                     endTimeMs:MAX(MAX(0, kLine.start), kLine.end)
                                                                  isBackground:NO
                                                            romanizedSyllables:romSyls
                                                                romanizedPlain:romPlain
                                                                   translation:kLine.translation];

        NSMutableArray<SGSpicyVocalGroup *> *bgs = [NSMutableArray array];
        if (kLine.backing.words.count) {
            NSArray<SGSpicySyllable *> *bgSyls = syllablesFromKaraokeWords(kLine.backing.words);
            NSArray<SGSpicySyllable *> *bgRomSyls = kLine.backing.pronunciation ? syllablesFromKaraokeWords(kLine.backing.pronunciation.words) : @[];
            NSString *bgRomPlain = kLine.backing.pronunciation ? SGKaraokeLineText(kLine.backing.pronunciation) : nil;
            if (bgSyls.count) {
                [bgs addObject:[[SGSpicyVocalGroup alloc] initWithSyllables:bgSyls
                                                                startTimeMs:MAX(0, kLine.backing.start)
                                                                  endTimeMs:MAX(MAX(0, kLine.backing.start), kLine.backing.end)
                                                               isBackground:YES
                                                         romanizedSyllables:bgRomSyls
                                                             romanizedPlain:bgRomPlain
                                                                translation:nil]];
            }
        }

        BOOL opposite = (kLine.align == SGKaraokeAlignTrailing);
        [sLines addObject:[[SGSpicyLyricLine alloc] initWithStartTimeMs:lead.startTimeMs
                                                              endTimeMs:lead.endTimeMs
                                                               syncType:sync
                                                                  agent:kLine.voice
                                                      isOppositeAligned:opposite
                                                       isBackgroundLine:NO
                                                                   lead:lead
                                                            backgrounds:bgs]];
    }

    if (!sLines.count) return nil;
    return [[SGSpicyLyricDocument alloc] initWithTrackURI:trackURI
                                                 sourceId:(sourceId.length ? sourceId : @"spotify")
                                               sourceName:(sourceName.length ? sourceName : @"Spotify")
                                                 syncType:finest
                                                    lines:sLines
                                              songwriters:@[]
                                             mapperCredit:mapperCredit
                                           isInstrumental:NO
                                                     isrc:nil
                                                    title:nil
                                                   artist:nil
                                                    album:nil];
}

SGSpicyLyricDocument *SGSpicyDocumentForTrack(NSString *trackID) {
    if (!trackID.length) return nil;
    NSMutableDictionary *store = documentStore();
    @synchronized (store) {
        SGSpicyLyricDocument *doc = store[trackID];
        if (doc) return doc;
    }
    // Synthesize on demand from native Spotify karaoke lines if custom sources were off
    NSArray<SGKaraokeLine *> *fallbackLines = SGKaraokeLinesForTrack(trackID);
    if (!fallbackLines.count) return nil;
    SGSpicyLyricDocument *synthesized = SGSpicyDocumentFromKaraokeLines(trackID, fallbackLines, @"spotify", @"Spotify", nil);
    if (synthesized) SGSpicyKeepDocument(trackID, synthesized);
    return synthesized;
}

void SGSpicyKeepDocument(NSString *trackID, SGSpicyLyricDocument *document) {
    if (!trackID.length) return;
    NSMutableDictionary *store = documentStore();
    @synchronized (store) {
        if (!document) {
            [store removeObjectForKey:trackID];
            return;
        }
        if (store.count >= kKeptDocuments && !store[trackID]) {
            NSString *playing = SGKaraokePlayingTrack();
            SGSpicyLyricDocument *keptPlaying = playing.length ? store[playing] : nil;
            [store removeAllObjects];
            if (keptPlaying && playing.length) store[playing] = keptPlaying;
        }
        store[trackID] = document;
    }
}

void SGSpicyClearMemoryDocuments(void) {
    NSMutableDictionary *store = documentStore();
    @synchronized (store) {
        [store removeAllObjects];
    }
}

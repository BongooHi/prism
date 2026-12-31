// Objective-C <-> Swift bridge for the unified Spicy Lyrics model, parser, and SQLite cache.
// Keeps Shared/Lyrics and Shared/LyricsSources interoperable across both Native and Redesigned UI.
#import <Foundation/Foundation.h>
#import "Shared/Lyrics/Lyrics.h"

@class SGSpicySyllable, SGSpicyVocalGroup, SGSpicyLyricLine, SGSpicyLyricDocument;

// Forward declarations matching the @objc Swift classes in Shared/Lyrics/SGSpicyLyrics*.swift
// so Objective-C files can call them cleanly without fragile generated header ordering.
@interface SGSpicySyllable : NSObject
@property (nonatomic, readonly) NSString *text;
@property (nonatomic, readonly) NSInteger startTimeMs;
@property (nonatomic, readonly) NSInteger endTimeMs;
@property (nonatomic, readonly) BOOL isPartOfWord;
@property (nonatomic, readonly) BOOL joinedToPrevious;
@property (nonatomic, readonly) NSString *romanizedText;
@property (nonatomic, readonly) NSInteger durationMs;
@property (nonatomic, readonly) BOOL isSustained;
- (instancetype)initWithText:(NSString *)text startTimeMs:(NSInteger)startTimeMs endTimeMs:(NSInteger)endTimeMs
                isPartOfWord:(BOOL)isPartOfWord joinedToPrevious:(BOOL)joinedToPrevious romanizedText:(NSString *)romanizedText;
@end

@interface SGSpicyVocalGroup : NSObject
@property (nonatomic, readonly) NSArray<SGSpicySyllable *> *syllables;
@property (nonatomic, readonly) NSInteger startTimeMs;
@property (nonatomic, readonly) NSInteger endTimeMs;
@property (nonatomic, readonly) BOOL isBackground;
@property (nonatomic, readonly) NSArray<SGSpicySyllable *> *romanizedSyllables;
@property (nonatomic, readonly) NSString *romanizedPlain;
@property (nonatomic, readonly) NSString *translation;
@property (nonatomic, readonly) NSString *plainText;
- (instancetype)initWithSyllables:(NSArray<SGSpicySyllable *> *)syllables startTimeMs:(NSInteger)startTimeMs
                        endTimeMs:(NSInteger)endTimeMs isBackground:(BOOL)isBackground
               romanizedSyllables:(NSArray<SGSpicySyllable *> *)romanizedSyllables
                   romanizedPlain:(NSString *)romanizedPlain translation:(NSString *)translation;
@end

@interface SGSpicyLyricLine : NSObject
@property (nonatomic, readonly) NSInteger startTimeMs;
@property (nonatomic, readonly) NSInteger endTimeMs;
@property (nonatomic, readonly) NSInteger syncType;   // 0 = syllable, 1 = line, 2 = none
@property (nonatomic, readonly) NSString *agent;
@property (nonatomic, readonly) BOOL isOppositeAligned;
@property (nonatomic, readonly) BOOL isBackgroundLine;
@property (nonatomic, readonly) SGSpicyVocalGroup *lead;
@property (nonatomic, readonly) NSArray<SGSpicyVocalGroup *> *backgrounds;
@property (nonatomic, readonly) NSInteger sungEndTimeMs;
@property (nonatomic, readonly) NSString *translation;
@property (nonatomic, readonly) NSString *plainText;
- (instancetype)initWithStartTimeMs:(NSInteger)startTimeMs endTimeMs:(NSInteger)endTimeMs syncType:(NSInteger)syncType
                              agent:(NSString *)agent isOppositeAligned:(BOOL)isOppositeAligned
                   isBackgroundLine:(BOOL)isBackgroundLine lead:(SGSpicyVocalGroup *)lead
                        backgrounds:(NSArray<SGSpicyVocalGroup *> *)backgrounds;
@end

@interface SGSpicyLyricDocument : NSObject
@property (nonatomic, readonly) NSString *trackURI;
@property (nonatomic, readonly) NSString *sourceId;
@property (nonatomic, readonly) NSString *sourceName;
@property (nonatomic, readonly) NSInteger syncType;
@property (nonatomic, readonly) NSArray<SGSpicyLyricLine *> *lines;
@property (nonatomic, readonly) NSArray<NSString *> *songwriters;
@property (nonatomic, readonly) NSString *mapperCredit;
@property (nonatomic, readonly) BOOL isInstrumental;
@property (nonatomic, readonly) NSString *isrc;
@property (nonatomic, readonly) NSString *title;
@property (nonatomic, readonly) NSString *artist;
@property (nonatomic, readonly) NSString *album;
@property (nonatomic, readonly) BOOL hasPronunciation;
@property (nonatomic, readonly) BOOL hasTranslation;
@property (nonatomic, readonly) NSString *attributionFooterText;
- (instancetype)initWithTrackURI:(NSString *)trackURI sourceId:(NSString *)sourceId sourceName:(NSString *)sourceName
                        syncType:(NSInteger)syncType lines:(NSArray<SGSpicyLyricLine *> *)lines
                     songwriters:(NSArray<NSString *> *)songwriters mapperCredit:(NSString *)mapperCredit
                  isInstrumental:(BOOL)isInstrumental isrc:(NSString *)isrc title:(NSString *)title
                          artist:(NSString *)artist album:(NSString *)album;
+ (NSString *)formatAttributionWithSourceId:(NSString *)sourceId sourceName:(NSString *)sourceName
                               mapperCredit:(NSString *)mapperCredit songwriters:(NSArray<NSString *> *)songwriters;
@end

@interface SGSpicyLyricsParser : NSObject
+ (NSInteger)parseClockMs:(NSString *)raw;
+ (SGSpicyLyricDocument *)parseTTML:(NSString *)xml trackURI:(NSString *)trackURI sourceId:(NSString *)sourceId
                         sourceName:(NSString *)sourceName preferredTranslationLang:(NSString *)preferredTranslationLang;
+ (SGSpicyLyricDocument *)parseJSON:(NSData *)data trackURI:(NSString *)trackURI sourceId:(NSString *)sourceId
                         sourceName:(NSString *)sourceName preferredTranslationLang:(NSString *)preferredTranslationLang;
+ (SGSpicyLyricDocument *)parseLRC:(NSString *)lrc trackURI:(NSString *)trackURI sourceId:(NSString *)sourceId
                        sourceName:(NSString *)sourceName;
+ (SGSpicyLyricDocument *)parsePlain:(NSString *)plain trackURI:(NSString *)trackURI sourceId:(NSString *)sourceId
                          sourceName:(NSString *)sourceName;
+ (BOOL)isInstrumentalBoilerplateText:(NSString *)raw;
+ (BOOL)isBoilerplateDocument:(SGSpicyLyricDocument *)doc;
@end

@interface SGRegionalLyricsDecoder : NSObject
+ (SGSpicyLyricDocument *)decodeKRC:(NSString *)base64Content trackURI:(NSString *)trackURI;
+ (SGSpicyLyricDocument *)decodeQRC:(NSString *)hexOrPlainContent trackURI:(NSString *)trackURI translationBase64:(NSString *)translationBase64;
@end

@interface SGSpicyLyricsCache : NSObject
@property (class, nonatomic, readonly) SGSpicyLyricsCache *shared;
+ (NSString *)canonicalTrackID:(NSString *)trackOrURI;
+ (NSString *)canonicalTrackURI:(NSString *)trackOrURI;
- (SGSpicyLyricDocument *)loadWithTrackURI:(NSString *)rawTrack sourceId:(NSString *)sourceId expectedTag:(NSString *)expectedTag;
- (void)loadAsyncWithTrackURI:(NSString *)rawTrack sourceId:(NSString *)sourceId expectedTag:(NSString *)expectedTag
                   completion:(void (^)(SGSpicyLyricDocument *doc))completion;
- (void)save:(SGSpicyLyricDocument *)document sourceTag:(NSString *)sourceTag;
- (void)save:(SGSpicyLyricDocument *)document cacheSourceId:(NSString *)cacheSourceId sourceTag:(NSString *)sourceTag;
- (NSData *)readSlot:(NSInteger)slot forTrackURI:(NSString *)rawTrack;
- (void)writeSlot:(NSInteger)slot data:(NSData *)data metadata:(NSDictionary *)metadata forTrackURI:(NSString *)rawTrack;
- (BOOL)isCachedInstrumentalForTrackURI:(NSString *)rawTrack;
- (void)saveInstrumentalForTrackURI:(NSString *)rawTrack;
- (void)clearInstrumentalForTrackURI:(NSString *)rawTrack;
- (NSString *)providerOverrideForTrackURI:(NSString *)rawTrack;
- (void)setProviderOverride:(NSString *)providerKey forTrackURI:(NSString *)rawTrack;
- (NSInteger)timingOffsetMsForTrackURI:(NSString *)rawTrack;
- (void)setTimingOffsetMs:(NSInteger)offsetMs forTrackURI:(NSString *)rawTrack;
- (void)inspectTier1CacheAsyncWithTrackURI:(NSString *)rawTrack
                                 tier1Keys:(NSArray<NSString *> *)tier1Keys
                               expectedTag:(NSString *)expectedTag
                                  localTag:(NSString *)localTag
                            bypassNegative:(BOOL)bypassNegative
                                completion:(void (^)(NSString *overrideProvider,
                                                     BOOL cachedInstrumental,
                                                     NSInteger bestTier1Index,
                                                     SGSpicyLyricDocument *bestTier1Doc))completion;
- (unsigned long long)diskUsageBytes;
- (NSString *)formattedDiskUsage;
- (void)prepareForClear;
- (void)clearAll;
@end

// Conversions between SGSpicyLyricDocument and SGKaraokeLine array
NSArray<SGKaraokeLine *> *SGKaraokeLinesFromSpicyDocument(SGSpicyLyricDocument *document);
SGSpicyLyricDocument *SGSpicyDocumentFromKaraokeLines(NSString *trackID, NSArray<SGKaraokeLine *> *lines,
                                                      NSString *sourceId, NSString *sourceName, NSString *mapperCredit);

// Per-track active SGSpicyLyricDocument store for the Swift Spicy Lyrics renderer
SGSpicyLyricDocument *SGSpicyDocumentForTrack(NSString *trackID);
void SGSpicyKeepDocument(NSString *trackID, SGSpicyLyricDocument *document);
void SGSpicyClearMemoryDocuments(void);

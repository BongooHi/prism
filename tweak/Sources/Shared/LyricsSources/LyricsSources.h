// Where lyrics come from. Every source answers the same question — what are this track's lines, and
// how finely are they timed — and the chain asks them in the order the Lyrics page puts them in,
// keeping the best answer rather than the first: a source with only plain text does not shut out a
// later one that times every word.
//
// Default priority waterfall (falling back to Native Spotify when all custom sources are toggled off):
//   0. Local Custom TTML (Documents/Lyrics & Documents/Prism/Lyrics)
//   1. Unison
//   2. AMLL TTML DB
//   3. Spicy Lyrics (Apple Music) / BiniLyrics
//   4. Musixmatch
//   5. NetEase
//   6. LRCLIB
//   7. Native Spotify
#import <UIKit/UIKit.h>
#import "Shared/Lyrics/Lyrics.h"

@class SGSpicyLyricDocument;

// The sources in the order they are asked, as their keys. Empty array means all custom sources are
// toggled off and native Spotify lyrics are used untouched.
#define SGKeyLyricsProviders @"spotifyglass.lyricsProviders"
// Offers the lyrics card on tracks Spotify itself has no lyrics for.
#define SGKeyLyricsAllTracks @"spotifyglass.lyricsAllTracks"
// Names the source & mapper credit the shown lines came from, at the bottom of the lyrics scroll view.
#define SGKeyLyricsCredit @"spotifyglass.lyricsCredit"
// The language a line's translation is asked for in, as an index into SGLyricsTranslationLanguages;
// unset or 0 takes whatever translation the source has.
#define SGKeyLyricsTranslationLanguage @"spotifyglass.lyricsTranslationLanguage"
// Optional sanctioned Spicy Lyrics Developer API key (from developers.spicylyrics.org).
#define SGKeySpicyAPIKey @"spotifyglass.spicyApiKey"
// Selected preset for the grouped Sources UI (Balanced / Syllable Strict / Asian-Anime / Custom).
#define SGKeyLyricsPreset @"spotifyglass.lyricsPreset"

typedef NS_ENUM(NSInteger, SGLyricsTier) {
    SGLyricsTierPrimary = 0,    // Primary (Syllable / Word)
    SGLyricsTierRegional = 1,   // Extended / Regional (QQ Music, Kugou, NetEase)
    SGLyricsTierFallback = 2,   // Fallback (Line-by-Line)
};

typedef NS_ENUM(NSInteger, SGLyricsPreset) {
    SGLyricsPresetBalanced = 0,
    SGLyricsPresetSyllableStrict = 1,
    SGLyricsPresetAsianAnime = 2,
    SGLyricsPresetCustom = 3,
};

// What a source answers with, and what the chain merges several of into one.
@interface SGLyricsResult : NSObject
@property (nonatomic, copy) NSString *providerKey; // canonical provider id ("spicy", "amll", "unison", ...)
@property (nonatomic, copy) NSString *provider;    // display name of the source
@property (nonatomic, copy) NSString *mapperCredit; // community mapper login/name when present in metadata
@property (nonatomic) BOOL synced;                 // the lines have starts of their own
@property (nonatomic) BOOL wordTimed;              // the words/syllables inside them are timed, not estimated
// Every line as Spotify's lyrics page takes it: ♪ over a break and an empty last line where the
// singing ends. Starts are in milliseconds, all 0 when not synced.
@property (nonatomic, copy) NSArray<NSNumber *> *starts;
@property (nonatomic, copy) NSArray<NSString *> *texts;
@property (nonatomic, copy) NSArray<SGKaraokeLine *> *karaokeLines;
@property (nonatomic, strong) SGSpicyLyricDocument *spicyDocument;
// What the source learned about the track on the way, for the sources asked after it.
@property (nonatomic, copy) NSString *title, *artist, *album, *isrc;
@property (nonatomic) NSInteger seconds;
@property (nonatomic) BOOL instrumental;
@end

// What is known about the track when a source is asked. Only trackID is always there; the rest is
// filled in by the player, and by whichever source answered before.
@interface SGLyricsQuery : NSObject
@property (nonatomic, copy) NSString *trackID;   // Spotify's base62 id
@property (nonatomic, copy) NSString *title, *artist, *album, *isrc;
@property (nonatomic) NSInteger seconds;
@end

// The lines as Spotify's own page takes them, ♪ over a break and an empty line at the end.
void SGLyricsPageLines(NSArray<SGKaraokeLine *> *lines, NSArray<NSNumber *> **starts, NSArray<NSString *> **texts);
// Builds a complete SGLyricsResult (including page lines and karaoke lines) from a parsed SGSpicyLyricDocument.
SGLyricsResult *SGLyricsResultFromSpicyDocument(SGSpicyLyricDocument *document);

// Calls back on the main queue, nil when the source has nothing for the track.
typedef void (^SGLyricsAsk)(SGLyricsQuery *query, void (^done)(SGLyricsResult *result));

@interface SGLyricsProvider : NSObject
@property (nonatomic, copy) NSString *key;        // stored in the order, never shown
@property (nonatomic, copy) NSString *name;       // "Spicy Lyrics", what the settings row reads
@property (nonatomic, copy) NSString *detail;     // shown inside the tap-in provider detail view
@property (nonatomic) SGLyricsTier tier;
@property (nonatomic, copy) NSString *tierBadge;  // tiny pill label: "TTML", "SYL", "WRD", "LRC"
@property (nonatomic) BOOL needsName;
@property (nonatomic, copy) SGLyricsAsk ask;
@end

// Every source there is, in the canonical priority waterfall order.
NSArray<SGLyricsProvider *> *SGLyricsAllProviders(void);
NSArray<SGLyricsProvider *> *SGLyricsProvidersInTier(SGLyricsTier tier);
NSString *SGLyricsTierTitle(SGLyricsTier tier);
SGLyricsProvider *SGLyricsProviderFor(NSString *key);
// The keys in the user's order, the ones switched off left out. An empty list means the mod leaves
// Spotify's own lyrics alone (native Spotify fallback).
NSArray<NSString *> *SGLyricsOrder(void);
void SGLyricsSetOrder(NSArray<NSString *> *keys);
BOOL SGLyricsEnabled(void);   // any custom source at all is on
SGLyricsPreset SGLyricsCurrentPreset(void);
void SGLyricsSetPreset(SGLyricsPreset preset);
NSArray<NSString *> *SGLyricsOrderForPreset(SGLyricsPreset preset);
NSString *SGLyricsPresetName(SGLyricsPreset preset);

// Optional Spicy Lyrics Developer API key helpers.
NSString *SGSpicyDeveloperAPIKey(void);
void SGSetSpicyDeveloperAPIKey(NSString *key);

// Local Custom TTML directories & cache tag helper.
NSArray<NSString *> *SGLocalLyricsDirectories(void);
NSString *SGLocalLyricsCacheTagFor(SGLyricsQuery *query);

// Asks the sources in order and merges what they give, on the main queue. nil when none had lyrics.
void SGLyricsFetch(NSString *trackID, void (^done)(SGLyricsResult *result));
// NO once every source has said it has nothing for the track; safe from any thread.
BOOL SGLyricsMayHave(NSString *trackID);
// Starts the walk for a track before anyone has asked; safe from any thread.
void SGLyricsPrefetch(NSString *trackID);
// What Spotify's own metadata says of a track: 1 has lyrics, 0 has none, -1 not seen yet.
NSInteger SGLyricsSpotifyHas(NSString *trackID);
void SGLyricsNoteSpotifyHas(NSString *trackID, BOOL has);
// The remote-config values the lyrics feature forces while a source is on.
id SGLyricsForcedFlag(NSString *key);
extern NSString *const SGLyricsOwnRequestKey;

// Short provider name ("Spicy Lyrics", "AMLL TTML DB", ...) and full formatted footer attribution
// ("Synced via Spicy Lyrics (by Spikenow & contributors)", "Synced via AMLL TTML DB · Mapped by @...", etc.).
NSString *SGLyricsCreditFor(NSString *trackID);
void SGLyricsSetCredit(NSString *trackID, NSString *name);
NSString *SGLyricsAttributionFor(NSString *trackID);
void SGLyricsSetAttribution(NSString *trackID, NSString *attribution);

// Migrates legacy keys and upgrades pre-waterfall orders once at launch.
void SGLyricsMigrateLegacyKeys(void);

// Single shared URLSession for all lyrics providers (connection pooling & minimal cellular wakeups).
NSURLSession *SGLyricsSharedURLSession(void);
void SGLyricsRegisterTaskForTrack(NSString *trackID, NSURLSessionDataTask *task);
void SGLyricsUnregisterTaskForTrack(NSString *trackID, NSURLSessionDataTask *task);

// Shared HTTP helpers; each calls back on the main queue, with nil when it failed.
NSURL *SGLyricsURL(NSString *base, NSDictionary<NSString *, NSString *> *query);
void SGLyricsGetJSON(NSURL *url, NSDictionary<NSString *, NSString *> *headers, void (^done)(id root));
void SGLyricsGetJSONForTrack(NSString *trackID, NSURL *url, NSDictionary<NSString *, NSString *> *headers, BOOL silentFailure, void (^done)(id root, NSInteger statusCode));
void SGLyricsGetJSONWithResponseForTrack(NSString *trackID, NSURL *url, NSDictionary<NSString *, NSString *> *headers, BOOL silentFailure, void (^done)(id root, NSInteger statusCode, NSHTTPURLResponse *httpResponse));
// Calls `doneOffMain` directly on the background parse queue with raw HTTP NSData (zero main-thread hops or JSON re-serialization).
void SGLyricsGetDataForTrack(NSString *trackID, NSURL *url, NSDictionary<NSString *, NSString *> *headers, BOOL silentFailure, void (^doneOffMain)(NSData *body, NSInteger statusCode));
void SGLyricsGetText(NSURL *url, void (^done)(NSString *text));
void SGLyricsGetTextForTrack(NSString *trackID, NSURL *url, NSDictionary<NSString *, NSString *> *headers, BOOL silentFailure, void (^done)(NSString *text, NSInteger statusCode));
void SGLyricsPostJSON(NSURL *url, NSDictionary<NSString *, NSString *> *headers, id body, void (^done)(id root));
void SGLyricsRunOffMain(dispatch_block_t block);
void SGLyricsNoteReply(NSURLResponse *response, NSError *error);
BOOL SGLyricsReplyFailed(NSURLResponse *response, NSError *error);
BOOL SGLyricsResultIsBoilerplatePlaceholder(SGLyricsResult *result);

// NSNull-safe JSON extraction helpers (defend against -[NSNull doubleValue] / integerValue crashes).
double SGLyricsDouble(id value);
NSInteger SGLyricsInteger(id value);
BOOL SGLyricsBool(id value);
NSString *SGLyricsString(id value);

// Fetch lifecycle status & cache management for UI overlays and Mod Settings.
extern NSString *const SGLyricsStatusDidChangeNotification;
extern NSString *const SGLyricsISRCDidLearnNotification;
NSString *SGLyricsISRCForTrack(NSString *trackID);
BOOL SGLyricsIsFetchingForTrack(NSString *trackID);
BOOL SGLyricsDidExhaustForTrack(NSString *trackID);
NSString *SGLyricsActiveLoadingProviderForTrack(NSString *trackID);
NSString *SGLyricsProviderOverrideForTrack(NSString *trackID);
NSString *SGLyricsCurrentSourceSummary(NSString *trackID);
void SGLyricsForceSearchAllSourcesForTrack(NSString *trackID);
void SGLyricsSwitchProviderForTrack(NSString *trackID, NSString *providerKey);
void SGLyricsCancelFetchForTrack(NSString *trackID);
void SGLyricsCancelAllFetchesExcept(NSString *keepTrackID);
void SGLyricsNotifyStatusChange(void);
NSString *SGLyricsCacheFormattedSize(void);
void SGLyricsCacheClearAll(void);
// Invalidates in-memory kept non-syllable results when Sync Style Priority switches to
// Syllable > Word > Line and re-walks the active track if a richer source may exist.
void SGLyricsInvalidateNonSyllableTrackCache(void);

// Per-provider latency baseline + rolling EMA & live waterfall lookup speed estimator.
typedef NS_ENUM(NSInteger, SGLyricsLookupSpeedTier) {
    SGLyricsLookupSpeedInstant = 0,
    SGLyricsLookupSpeedFast = 1,
    SGLyricsLookupSpeedModerate = 2,
    SGLyricsLookupSpeedSlow = 3,
    SGLyricsLookupSpeedVerySlow = 4,
};

typedef struct {
    SGLyricsLookupSpeedTier tier;
    NSUInteger activeCount;
    double typicalSeconds;
    double maxFallbackSeconds;
    double scoreMs;
} SGLyricsLookupSpeedEstimate;

double SGLyricsEstimatedProviderLatencyMs(NSString *providerKey);
SGLyricsLookupSpeedEstimate SGLyricsEstimateLookupSpeed(NSArray<NSString *> *orderedKeys);
NSString *SGLyricsLookupSpeedTierLabel(SGLyricsLookupSpeedTier tier);
UIColor *SGLyricsLookupSpeedTierColor(SGLyricsLookupSpeedTier tier);

// SGTTML.m: parses TTML via the unified Swift SGSpicyLyricsParser.
NSArray<SGKaraokeLine *> *SGTTMLLines(NSString *xml);
SGSpicyLyricDocument *SGTTMLDocument(NSString *xml, NSString *trackID, NSString *sourceId, NSString *sourceName);

// Translation language preferences.
NSArray<NSString *> *SGLyricsTranslationLanguages(void);
NSArray<NSString *> *SGLyricsTranslationLanguageNames(void);
NSString *SGLyricsTranslationLanguage(void);

// The sources themselves, each in its own file.
extern SGLyricsAsk SGLocalTTMLAsk;
extern SGLyricsAsk SGUnisonAsk;
extern SGLyricsAsk SGAMLLAsk;
extern SGLyricsAsk SGSpicyLyricsAsk;
extern SGLyricsAsk SGLrcRedAsk;
extern SGLyricsAsk SGLyricsPlusAsk;
extern SGLyricsAsk SGLastWaveAsk;
extern SGLyricsAsk SGBiniLyricsAsk;
extern SGLyricsAsk SGBetterLyricsAsk;
extern SGLyricsAsk SGMusixmatchAsk;
extern SGLyricsAsk SGQQMusicAsk;
extern SGLyricsAsk SGKugouAsk;
extern SGLyricsAsk SGNetEaseAsk;
extern SGLyricsAsk SGLrcLibAsk;

UIViewController *SGLyricsSourcesPage(void);

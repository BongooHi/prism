// The lyrics engine: timed lines and the player's clock, for the redesign's Apple Music style lyrics
// (Redesigned/Lyrics/SGRKaraokeView.h) and the lock screen (Shared/LockScreenLyrics). Spotify only
// times whole lines, and so do many sources; every line says how finely it was really timed
// (SGKaraokeTiming), so a line timed by the line lights up whole unless the user asks for the words
// inside it to be estimated (KaraokeTiming.m) and swept. The lines are read from the color-lyrics
// response as it arrives, or handed over by Shared/LyricsSources, and the position from the player's
// state (KaraokeSource.x).
#import <UIKit/UIKit.h>

@class SGModRow, SGModSection;
// LyricsSettings.m: the Lyrics page's parts (App/Pages.m puts the page together): where lyrics come
// from, naming the source (read by the redesign's lyrics view only), the lock screen, which
// language a line's translation is taken in, of those the lyrics come with (the redesign's lyrics
// being where translations show), and whether lines timed only by the line are swept word by word.
SGModSection *SGLyricsSourcesSection(BOOL namingSource);
SGModSection *SGLyricsChoreographySection(void);
SGModSection *SGLyricsCustomizationSection(void);
SGModRow *SGLyricsRendererModeRow(void);
SGModRow *SGLyricsSyncPriorityRow(void);
SGModRow *SGLyricsScrollSpeedRow(void);
SGModRow *SGLyricsEffectStrengthRow(void);
SGModRow *SGLyricsInstrumentalDotsRow(void);
SGModRow *SGLockScreenLyricsRow(void);
SGModRow *SGLyricsTranslationLanguageRow(void);
SGModRow *SGLyricsWordTimingRow(void);
SGModRow *SGLyricsSyllableTimingRow(void);
SGModRow *SGLyricsGeminiAPIKeyRow(void);
SGModRow *SGLyricsTargetLanguageRow(void);
SGModRow *SGLyricsClearCacheRow(void);
SGModRow *SGLyricsClearMediaCacheRow(void);
SGModRow *SGLyricsTier1TimeoutRow(void);
SGModRow *SGLyricsFastInstrumentalRow(void);
SGModRow *SGLyricsPreferSyllableOverLineRow(void);

// Tier-1 Top-4 parallel race timeout (1.5s–6.0s, 0.5s step, default 2.5s), two-signal
// instrumental fast-path toggle (ON by default), and syllable-first Tier-2 upgrade toggle.
#define SGKeyLyricsTier1Timeout @"spotifyglass.lyricsTier1Timeout"
#define SGKeyLyricsFastInstrumental @"spotifyglass.lyricsFastInstrumental"
#define SGKeyLyricsPreferSyllableOverLine @"spotifyglass.lyricsPreferSyllableOverLine"
// Global lyrics timing sync offset in ms (-5000..+5000, default 0). Negative shifts lyrics earlier.
#define SGKeyLyricsGlobalTimingOffsetMs @"spotifyglass.lyricsGlobalTimingOffsetMs"

// Sweeps a line timed only by the line word by word, on the estimate of when each word is sung, as if
// the source had timed them. Off, such a line lights up whole as it starts. Off by default: the
// estimate is a guess dressed up as timing.
#define SGKeyLyricsSimulateWords @"spotifyglass.lyricsSimulateWords"

// Splits word-synced tracks that lack native syllable timing into syllables 100% locally using
// CoreFoundation hyphenation, CJK per-character splitting, and a vowel-cluster fallback.
#define SGKeyLyricsSimulateSyllables @"spotifyglass.lyricsSimulateSyllables"

// Spicy Lyrics & Standard (Word-by-Word) renderer & choreography settings (Mod Settings -> Player -> Lyrics).
#define SGKeyLyricsRendererMode @"spotifyglass.lyricsRendererMode"
#define SGKeyLyricsSyncPriority @"spotifyglass.lyricsSyncPriority"
#define SGKeyLyricsScrollSpeed @"spotifyglass.lyricsScrollSpeed"
#define SGKeyLyricsEffectStrength @"spotifyglass.lyricsEffectStrength.v2"
#define SGKeyLyricsInstrumentalDots @"spotifyglass.lyricsInstrumentalDots"

// Live-applying lyrics customization controls (Mod Settings -> Player -> Lyrics).
#define SGKeyLyricsFontSizeScale @"spotifyglass.lyricsFontSizeScale"
#define SGKeyLyricsFontWeight @"spotifyglass.lyricsFontWeight"
#define SGKeyLyricsLineSpacingScale @"spotifyglass.lyricsLineSpacingScale"
#define SGKeyLyricsBlurIntensity @"spotifyglass.lyricsBlurIntensity"
#define SGKeyLyricsTextAlignment @"spotifyglass.lyricsTextAlignment"

// Offline romanization & Gemini batched translation settings.
#define SGKeyLyricsGeminiAPIKey @"spotifyglass.lyricsGeminiApiKey"
#define SGKeyLyricsTargetLanguage @"spotifyglass.lyricsTargetLanguage"
#define SGKeyLyricsTextDisplayMode @"spotifyglass.lyricsTextDisplayMode"
#define SGKeyLyricsTranslationSource @"spotifyglass.lyricsTranslationSource"

typedef NS_ENUM(NSInteger, SGLyricsTextDisplayMode) {
    SGLyricsTextDisplayOff = 0,
    SGLyricsTextDisplayRomanization = 1,
    SGLyricsTextDisplayTranslation = 2,
    SGLyricsTextDisplayBoth = 3,
};

typedef NS_ENUM(NSInteger, SGLyricsTranslationSource) {
    SGLyricsTranslationSourceOff = 0,
    SGLyricsTranslationSourceNative = 1,
    SGLyricsTranslationSourceGemini = 2,
};

typedef NS_ENUM(NSInteger, SGLyricsRendererMode) {
    SGLyricsRendererSpicy = 0,      // 1:1 Spicy Lyrics Mobile renderer (default)
    SGLyricsRendererStandard = 1,   // Low-overhead Apple Music / Chroma word-by-word sweep (no eyecandy)
    SGLyricsRendererNormal = SGLyricsRendererStandard,
};

typedef NS_ENUM(NSInteger, SGLyricsSyncPriority) {
    SGLyricsSyncPrioritySyllable = 0,   // Syllable > Word > Line (default)
    SGLyricsSyncPriorityWord = 1,       // Word > Line (downgrades mid-word syllables to whole words)
    SGLyricsSyncPriorityLine = 2,       // Line Sync Only (downgrades syllable/word tracks to whole lines)
};

typedef NS_ENUM(NSInteger, SGLyricsScrollSpeed) {
    SGLyricsScrollSpeedSlowGraceful = 0,    // Slow & Graceful (~0.80s critically-damped glide, default)
    SGLyricsScrollSpeedBalanced = 1,        // Balanced (~0.55s glide)
    SGLyricsScrollSpeedSnappy = 2,          // Snappy (front-loaded cubic-bezier(0.4, 0, 0, 1))
};

typedef NS_ENUM(NSInteger, SGLyricsEffectStrength) {
    SGLyricsEffectStrengthOff = 0,          // 0.0x (pure sweep)
    SGLyricsEffectStrengthSubtle = 1,       // 1.0x (1:1 Spicy Lyrics Mobile reference, default)
    SGLyricsEffectStrengthSpicy = 2,        // 1.45x (amplified spring lift & glow)
    SGLyricsEffectStrengthExtra = 3,        // 2.0x (extra eyecandy)
};

// Posted on the main queue whenever any Spicy Lyrics renderer or choreography preference changes.
extern NSNotificationName const SGLyricsChoreographyDidChangeNotification;
// Posted on the main queue whenever global or per-track lyrics timing offset changes.
extern NSNotificationName const SGLyricsTimingOffsetDidChangeNotification;

double SGLyricsTier1TimeoutSeconds(void);
BOOL SGLyricsFastInstrumentalEnabled(void);
BOOL SGLyricsPreferSyllableOverLineEnabled(void);
NSInteger SGLyricsGlobalTimingOffsetMs(void);
void SGLyricsSetGlobalTimingOffsetMs(NSInteger offsetMs);
NSInteger SGLyricsTrackTimingOffsetMs(NSString *trackID);
void SGLyricsSetTrackTimingOffsetMs(NSString *trackID, NSInteger offsetMs);
NSInteger SGLyricsEffectiveTimingOffsetMs(NSString *trackID);
NSString *SGLyricsFormatTimingOffsetMs(NSInteger offsetMs);
NSString *SGLyricsTimingOffsetMenuSummary(NSString *trackID);

SGLyricsRendererMode SGLyricsPreferredRendererMode(void);
BOOL SGLyricsRendererIsSpicy(void);
SGLyricsSyncPriority SGLyricsPreferredSyncPriority(void);
SGLyricsScrollSpeed SGLyricsPreferredScrollSpeed(void);
SGLyricsEffectStrength SGLyricsPreferredEffectStrength(void);
double SGLyricsEffectStrengthMultiplier(void);
BOOL SGLyricsInstrumentalDotsEnabled(void);
double SGLyricsFontSizeScale(void);
NSInteger SGLyricsFontWeightIndex(void);
double SGLyricsLineSpacingScale(void);
double SGLyricsBlurIntensity(void);
NSInteger SGLyricsTextAlignmentIndex(void);
NSString *SGLyricsGeminiAPIKey(void);
void SGSetLyricsGeminiAPIKey(NSString *key);
NSString *SGLyricsTargetLanguageCode(void);
NSString *SGLyricsTargetLanguageName(void);
SGLyricsTextDisplayMode SGLyricsGetTextDisplayMode(void);
void SGLyricsSetTextDisplayMode(SGLyricsTextDisplayMode mode);

// How finely a line was timed by where it came from. The words of a line timed by the line are still
// there, each with an estimated time, for a page that wants to sweep them anyway; a line with no time
// at all has start and end 0. Ordered finest first, so a line built from timed words is the default.
typedef NS_ENUM(NSUInteger, SGKaraokeTiming) {
    SGKaraokeTimingWords = 0,   // every word or syllable timed by the source
    SGKaraokeTimingLine,        // the line's start (and maybe its end); the words estimated
    SGKaraokeTimingNone,        // plain text, nothing timed
};

// Which edge a line is laid against. Apple Music puts a duet's second voice against the far one, so
// the two sides of the song read apart; a track sung by one voice stays leading throughout.
typedef NS_ENUM(NSUInteger, SGKaraokeAlign) {
    SGKaraokeAlignLeading = 0,
    SGKaraokeAlignTrailing,
};

// Times in milliseconds from the start of the track.
@interface SGKaraokeWord : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic) NSInteger start, end;
// Set when nothing separates the word from the one before it, as between Japanese, Chinese or Korean
// syllables: the line lays it flush instead of leaving a space for a word break that is not there.
@property (nonatomic) BOOL joined;
@end

@interface SGKaraokeLine : NSObject
@property (nonatomic, copy) NSArray<SGKaraokeWord *> *words;
@property (nonatomic) NSInteger start, end;
// The voice singing the line, named as the source names it ("v1", "v2"), nil when it names none.
// SGKaraokeAlignVoices turns these into alignments; nothing else reads it.
@property (nonatomic, copy) NSString *voice;
@property (nonatomic) SGKaraokeAlign align;
// How finely the source timed it; the words of a line built here from timed words are timed.
@property (nonatomic) SGKaraokeTiming timing;
// The (oh, aye) sung under the line, smaller and dimmer, nil for nearly every line. Its words are
// timed like any other and it is lit by the same sweep, a beat behind the line it hangs off.
@property (nonatomic, strong) SGKaraokeLine *backing;
// How the line sounds, written in the Latin alphabet (Apple Music's pronunciation): its words sung
// at the times of the line's own, each starting with the word it spells, and the backing's under the
// backing. nil where the source has none, or where it reads the same as the line.
@property (nonatomic, strong) SGKaraokeLine *pronunciation;
// The line in another language, the backing's words with it; nil where the source has none.
@property (nonatomic, copy) NSString *translation;
@end

// The line as one string, a space between the words that are not joined.
NSString *SGKaraokeLineText(SGKaraokeLine *line);
// When the singing of a line is over: its own end, or its backing's when that runs on past it.
NSInteger SGKaraokeSungEnd(SGKaraokeLine *line);
// The one line a place with room for one names as the one being sung at `ms`. Two voices can sing
// over each other, and a line another voice comes in over keeps its place until it is sung out, so
// this is the earliest line still being sung; between lines, the last one begun; -1 before the first.
// The lock screen and the Live Activity show this one.
NSInteger SGKaraokeLeadLine(NSArray<SGKaraokeLine *> *lines, NSInteger ms);
// Whether the text is written in a script that does not space its words, so the pieces of a line
// are words in their own right rather than halves of one.
BOOL SGKaraokeUnspacedScript(NSString *text);
// Gives every line the alignment its voice earns: the voice heard first leads, the next one to be
// named trails, and any after that lead again. A track naming one voice or none is left alone.
void SGKaraokeAlignVoices(NSArray<SGKaraokeLine *> *lines);

// A color-lyrics body, protobuf or JSON, as lines: timed by the line where Spotify synced it, plain
// (SGKaraokeTimingNone) where it did not; nil for a body with no lines.
NSArray<SGKaraokeLine *> *SGKaraokeLinesFromBody(NSData *body);
// Lines timed only by their starts, the words inside them estimated; a ♪ or empty text is a break.
NSArray<SGKaraokeLine *> *SGKaraokeEstimatedLines(NSArray<NSNumber *> *starts, NSArray<NSString *> *texts);
// Lines with no time at all, for lyrics that come as plain text; a ♪ or empty text is dropped.
NSArray<SGKaraokeLine *> *SGKaraokeStaticLines(NSArray<NSString *> *texts);
// The finest timing any of the lines has; SGKaraokeTimingNone for none at all.
SGKaraokeTiming SGKaraokeLinesTiming(NSArray<SGKaraokeLine *> *lines);

NSArray<SGKaraokeLine *> *SGKaraokeLinesForTrack(NSString *trackID);   // nil until the lyrics came
void SGKaraokeKeepLines(NSString *trackID, NSArray<SGKaraokeLine *> *lines);
// Clears in-memory lines/request guards for one track so manual source switches or "Search All Sources" run cleanly.
void SGKaraokeResetTrackForRefetch(NSString *trackID);
// Fetches lyrics directly from Spotify spclient for one track (used by manual "Spotify" provider switch).
void SGKaraokeForceSpotifyForTrack(NSString *trackID);
// Asks spclient for a track's lyrics once, with the headers of Spotify's own requests, for when no
// page of Spotify's has asked for them, e.g. with the app in the background.
void SGKaraokeRequestLyrics(NSString *trackID);
// Asks Spotify's JSON lyrics for the track once, and keeps its lines only if they are more finely
// timed than the ones kept: the lyrics view was left with plain text, and Spotify may have it timed.
void SGKaraokeAskSpotifyForTiming(NSString *trackID);
NSString *SGKaraokePlayingTrack(void);   // the base62 id, nil before the player reported
NSInteger SGKaraokePositionMs(void);     // negative when unknown
void SGKaraokeSeek(NSInteger ms);
id SGKaraokePlayer(void);                // SPTEsperantoPlayer, nil before the app asked it for its state
// A track the player has reported, by its base62 id; nil for one it has not played this session.
@class SPTPlayerTrack;
SPTPlayerTrack *SGKaraokeTrackFor(NSString *trackID);
// Keeps a track seen elsewhere, so a source can name it before the player has reported it.
void SGKaraokeRememberTrack(SPTPlayerTrack *track);
// Clears in-memory kept karaoke lines, timing, and pending track state (used on cache clear).
void SGKaraokeClearMemoryCache(void);
// Re-triggers a lyrics fetch if the active playing track currently has no kept lyrics.
void SGKaraokeRefreshIfNeeded(void);
// Cancels any in-flight lyrics fetch for a track that is no longer playing.
void SGKaraokeCancelFetchForTrack(NSString *trackID);
// Returns YES if spclient color-lyrics fetch for trackID is currently in flight or exhausted empty.
BOOL SGKaraokeIsFetchingSpotify(NSString *trackID);
BOOL SGKaraokeDidExhaustSpotify(NSString *trackID);
// Snapshot of Spotify's captured spclient request headers (Authorization, client-token, etc.),
// nil until Spotify makes its first authenticated spclient call. Safe from any thread.
NSDictionary<NSString *, NSString *> *SGKaraokeSpclientHeaders(void);

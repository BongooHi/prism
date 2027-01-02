// Local SQLite listening history engine, playback tracker, and native Listening Stats screen.
// Runs identically under both Native and Redesigned UI with zero main-thread SQLite I/O.
#import <UIKit/UIKit.h>

// Posted on the main queue whenever listening stats change (new listen flushed, import, or reset).
extern NSNotificationName const SGListeningStatsDidChangeNotification;

typedef NS_ENUM(NSInteger, SGListeningStatsTimeframe) {
    SGListeningStatsTimeframeToday = 0,
    SGListeningStatsTimeframe7Days = 1,
    SGListeningStatsTimeframe30Days = 2,
    SGListeningStatsTimeframeAllTime = 3,
};

@interface SGListeningTrackStat : NSObject
@property (nonatomic, copy) NSString *trackURI;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *album;
@property (nonatomic, copy) NSString *artworkURL;
@property (nonatomic) NSUInteger playCount;
@property (nonatomic) int64_t totalListenedMs;
@end

@interface SGListeningArtistStat : NSObject
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *artworkURL;
@property (nonatomic) NSUInteger playCount;
@property (nonatomic) NSUInteger uniqueTrackCount;
@property (nonatomic) int64_t totalListenedMs;
@end

@interface SGListeningStatsSummary : NSObject
@property (nonatomic) SGListeningStatsTimeframe timeframe;
@property (nonatomic) int64_t totalListenedMs;
@property (nonatomic) NSUInteger tracksPlayed;
@property (nonatomic) NSUInteger uniqueTrackCount;
@property (nonatomic) NSUInteger completedCount;
@property (nonatomic) NSUInteger currentStreakDays;
@property (nonatomic, copy) NSString *topArtistName;
@property (nonatomic) NSUInteger topArtistPlays;
@property (nonatomic) int64_t topArtistListenedMs;
@property (nonatomic, copy) NSArray<SGListeningTrackStat *> *topTracks;
@property (nonatomic, copy) NSArray<SGListeningArtistStat *> *topArtists;
@end

// Native Prism Listening Stats controller conforming to SPTPageController.
UIViewController *SGListeningStatsPage(void);

// Lock-free in-memory cached summary label for Prism Settings row (zero SQLite I/O on main thread).
NSString *SGListeningStatsRowSummary(void);

// Formats a millisecond listening total concisely (e.g., "14h 22m", "42m", "< 1m", "0m").
NSString *SGListeningStatsFormatDurationMs(int64_t durationMs);

// Flushes the currently accumulating playback session into the async DB write queue.
void SGListeningStatsFlushActiveSession(void);
void SGListeningStatsFlushActiveSessionWithCompletion(void (^completion)(void));

// Resets the tracker's active session state after a user-initiated stats reset.
void SGListeningStatsResetTrackerSession(void);

// Async backup, export, import, and reset helpers (all DB work executes on a serial utility queue;
// completion callbacks are always invoked on the main queue).
void SGListeningStatsFetchBackupCount(void (^completion)(NSUInteger playCount, int64_t totalListenedMs));
void SGListeningStatsExportRecords(void (^completion)(NSArray<NSDictionary<NSString *, id> *> *records));
void SGListeningStatsImportRecords(NSArray<NSDictionary<NSString *, id> *> *records,
                                   BOOL overwrite,
                                   void (^completion)(NSUInteger importedCount, NSUInteger skippedCount));
void SGListeningStatsImportFromSQLiteFile(NSString *sqlitePath,
                                          BOOL overwrite,
                                          void (^completion)(NSUInteger importedCount, NSUInteger skippedCount));
void SGListeningStatsResetAll(void (^completion)(BOOL ok));

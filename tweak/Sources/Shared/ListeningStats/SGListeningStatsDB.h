// Internal SQLite3 WAL-mode listening stats store (Documents/Prism/Stats/prism_stats.sqlite).
// Strictly enforces all SQLite access on a single serial QOS_CLASS_UTILITY background queue.
#import <Foundation/Foundation.h>
#import "ListeningStats.h"

@interface SGListeningStatsRecord : NSObject <NSCopying>
@property (nonatomic, copy) NSString *sessionKey;
@property (nonatomic, copy) NSString *trackURI;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *album;
@property (nonatomic, copy) NSString *artworkURL;
@property (nonatomic) int64_t durationMs;
@property (nonatomic) int64_t listenedMs;
@property (nonatomic) BOOL completed;
@property (nonatomic) int64_t playedAt;   // Unix epoch seconds
@end

@interface SGListeningStatsDB : NSObject
@property (class, nonatomic, readonly) SGListeningStatsDB *shared;

+ (NSString *)databasePath;

// Opens the database asynchronously on the background queue and caches the total play count in RAM.
- (void)warmCacheAsync;

// Lock-free atomic read of cached all-time play count (safe on main thread, zero I/O).
- (NSUInteger)cachedTotalPlays;

// Enqueues a listen record upsert onto the serial background queue (coalesced by sessionKey).
- (void)enqueueRecord:(SGListeningStatsRecord *)record flushImmediately:(BOOL)flushNow;

// Flushes any buffered writes in a single SQLite transaction asynchronously.
- (void)flushPendingWritesWithCompletion:(void (^)(void))completion;

// Computes aggregate stats, streak, top tracks, and top artists off the main thread.
- (void)fetchSummaryForTimeframe:(SGListeningStatsTimeframe)timeframe
                      completion:(void (^)(SGListeningStatsSummary *summary))completion;

// Fetches total record count and total listened ms for backup inspection off the main thread.
- (void)fetchBackupStatsWithCompletion:(void (^)(NSUInteger playCount, int64_t totalListenedMs))completion;

// Exports every listen record as portable JSON-safe dictionaries off the main thread.
- (void)exportAllRecordsWithCompletion:(void (^)(NSArray<NSDictionary<NSString *, id> *> *records))completion;

// Imports listen records in Merge (deduplicated) or Overwrite mode inside a single transaction.
- (void)importRecords:(NSArray<NSDictionary<NSString *, id> *> *)records
            overwrite:(BOOL)overwrite
           completion:(void (^)(NSUInteger importedCount, NSUInteger skippedCount))completion;

// Reads listen records from a legacy SQLite backup file and imports them in Merge or Overwrite mode.
- (void)importRecordsFromSQLitePath:(NSString *)path
                          overwrite:(BOOL)overwrite
                         completion:(void (^)(NSUInteger importedCount, NSUInteger skippedCount))completion;

// Permanently clears all listen history asynchronously.
- (void)resetAllWithCompletion:(void (^)(BOOL ok))completion;
@end

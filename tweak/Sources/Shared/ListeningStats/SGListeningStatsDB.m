#import <sqlite3.h>
#import <stdatomic.h>
#import "Core/SGCore.h"
#import "SGListeningStatsDB.h"

NSNotificationName const SGListeningStatsDidChangeNotification = @"spotifyglass.listeningStats.didChange";

static const NSUInteger kBatchFlushThreshold = 8;
static const double kBatchFlushDelaySeconds = 2.5;
static const NSUInteger kTopListLimit = 15;

@implementation SGListeningTrackStat
@end

@implementation SGListeningArtistStat
@end

@implementation SGListeningStatsSummary
@end

@implementation SGListeningStatsRecord

- (id)copyWithZone:(NSZone *)zone {
    SGListeningStatsRecord *copy = [[SGListeningStatsRecord allocWithZone:zone] init];
    copy.sessionKey = self.sessionKey;
    copy.trackURI = self.trackURI;
    copy.title = self.title;
    copy.artist = self.artist;
    copy.album = self.album;
    copy.artworkURL = self.artworkURL;
    copy.durationMs = self.durationMs;
    copy.listenedMs = self.listenedMs;
    copy.completed = self.completed;
    copy.playedAt = self.playedAt;
    return copy;
}

@end

static NSString *safeString(id value) {
    if ([value isKindOfClass:NSString.class]) return (NSString *)value;
    return @"";
}

static int64_t safeInt64(id value) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value longLongValue];
    if ([value isKindOfClass:NSString.class]) return [(NSString *)value longLongValue];
    return 0;
}

static NSString *columnString(sqlite3_stmt *stmt, int index) {
    const unsigned char *raw = sqlite3_column_text(stmt, index);
    if (!raw) return @"";
    return [NSString stringWithUTF8String:(const char *)raw] ?: @"";
}

static void bindUTF8(sqlite3_stmt *stmt, int index, NSString *value) {
    const char *utf8 = value.length ? value.UTF8String : "";
    sqlite3_bind_text(stmt, index, utf8 ?: "", -1, SQLITE_TRANSIENT);
}

static int64_t minPlayedAtForTimeframe(SGListeningStatsTimeframe timeframe) {
    if (timeframe == SGListeningStatsTimeframeAllTime) return 0;
    NSCalendar *cal = NSCalendar.currentCalendar;
    NSDate *todayStart = [cal startOfDayForDate:NSDate.date];
    if (timeframe == SGListeningStatsTimeframeToday) {
        return (int64_t)floor(todayStart.timeIntervalSince1970);
    }
    NSInteger deltaDays = (timeframe == SGListeningStatsTimeframe7Days) ? -6 : -29;
    NSDate *cutoff = [cal dateByAddingUnit:NSCalendarUnitDay value:deltaDays toDate:todayStart options:0];
    return cutoff ? (int64_t)floor(cutoff.timeIntervalSince1970) : 0;
}

NSString *SGListeningStatsFormatDurationMs(int64_t durationMs) {
    if (durationMs <= 0) return @"0m";
    int64_t totalSeconds = durationMs / 1000;
    if (totalSeconds < 60) return @"< 1m";
    int64_t totalMinutes = (totalSeconds + 30) / 60;
    int64_t hours = totalMinutes / 60;
    int64_t minutes = totalMinutes % 60;
    if (hours > 0) {
        return [NSString stringWithFormat:@"%lldh %lldm", (long long)hours, (long long)minutes];
    }
    return [NSString stringWithFormat:@"%lldm", (long long)minutes];
}

@implementation SGListeningStatsDB {
    dispatch_queue_t _queue;
    sqlite3 *_db;
    NSMutableDictionary<NSString *, SGListeningStatsRecord *> *_pendingBySession;
    NSMutableArray<NSString *> *_pendingOrder;
    BOOL _flushScheduled;
    _Atomic NSUInteger _cachedTotalPlays;
}

+ (instancetype)shared {
    static SGListeningStatsDB *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[SGListeningStatsDB alloc] initPrivate];
    });
    return instance;
}

+ (NSString *)databasePath {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) docs = NSTemporaryDirectory();
    NSString *dir = [[docs stringByAppendingPathComponent:@"Prism"] stringByAppendingPathComponent:@"Stats"];
    return [dir stringByAppendingPathComponent:@"prism_stats.sqlite"];
}

- (instancetype)initPrivate {
    if (!(self = [super init])) return nil;
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    _queue = dispatch_queue_create("com.prism.listeningstats.db", attr);
    _pendingBySession = [NSMutableDictionary dictionary];
    _pendingOrder = [NSMutableArray array];
    atomic_init(&_cachedTotalPlays, 0);
    return self;
}

- (void)dealloc {
    if (_db) {
        sqlite3_close_v2(_db);
        _db = NULL;
    }
}

- (NSUInteger)cachedTotalPlays {
    return atomic_load_explicit(&_cachedTotalPlays, memory_order_relaxed);
}

- (void)warmCacheAsync {
    dispatch_async(_queue, ^{
        [self openDatabaseLocked];
    });
}

#pragma mark - SQLite Lifecycle (Queue-Only)

- (BOOL)execSQLiteLocked:(const char *)sql {
    if (!_db || !sql) return NO;
    char *err = NULL;
    int rc = sqlite3_exec(_db, sql, NULL, NULL, &err);
    if (rc != SQLITE_OK) {
        if (err) {
            SGLog(@"listening stats: sqlite exec error (%d): %s", rc, err);
            sqlite3_free(err);
        }
        return NO;
    }
    return YES;
}

- (void)refreshCachedCountLocked {
    if (!_db) return;
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, "SELECT COUNT(*) FROM listens;", -1, &stmt, NULL) == SQLITE_OK && stmt) {
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            int64_t count = sqlite3_column_int64(stmt, 0);
            atomic_store_explicit(&_cachedTotalPlays, (NSUInteger)MAX((int64_t)0, count), memory_order_relaxed);
        }
        sqlite3_finalize(stmt);
    }
}

- (BOOL)openDatabaseLocked {
    if (_db) return YES;
    NSString *path = [SGListeningStatsDB databasePath];
    NSString *dir = path.stringByDeletingLastPathComponent;
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    sqlite3 *handle = NULL;
    int flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX;
    int rc = sqlite3_open_v2(path.fileSystemRepresentation, &handle, flags, NULL);
    if (rc != SQLITE_OK || !handle) {
        if (handle) sqlite3_close_v2(handle);
        SGLog(@"listening stats: failed to open sqlite db (%d) at %@", rc, path);
        return NO;
    }

    _db = handle;
    sqlite3_busy_timeout(_db, 1500);
    [self execSQLiteLocked:"PRAGMA journal_mode=WAL;"];
    [self execSQLiteLocked:"PRAGMA synchronous=NORMAL;"];
    [self execSQLiteLocked:"PRAGMA temp_store=MEMORY;"];

    static const char *kCreateTableSQL =
        "CREATE TABLE IF NOT EXISTS listens ("
        "  id INTEGER PRIMARY KEY AUTOINCREMENT,"
        "  session_key TEXT UNIQUE,"
        "  track_uri TEXT NOT NULL,"
        "  title TEXT NOT NULL DEFAULT '',"
        "  artist TEXT NOT NULL DEFAULT '',"
        "  album TEXT NOT NULL DEFAULT '',"
        "  artwork_url TEXT NOT NULL DEFAULT '',"
        "  duration_ms INTEGER NOT NULL DEFAULT 0,"
        "  listened_ms INTEGER NOT NULL DEFAULT 0,"
        "  completed INTEGER NOT NULL DEFAULT 0,"
        "  played_at INTEGER NOT NULL"
        ");";
    [self execSQLiteLocked:kCreateTableSQL];
    [self execSQLiteLocked:"CREATE INDEX IF NOT EXISTS idx_listens_played_at ON listens(played_at);"];
    [self execSQLiteLocked:"CREATE INDEX IF NOT EXISTS idx_listens_track_uri ON listens(track_uri);"];
    [self execSQLiteLocked:"CREATE INDEX IF NOT EXISTS idx_listens_artist ON listens(artist);"];
    [self refreshCachedCountLocked];
    return YES;
}

- (void)postStatsChangedOnMain {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:SGListeningStatsDidChangeNotification object:nil];
    });
}

#pragma mark - Batched Async Writes

- (void)enqueueRecord:(SGListeningStatsRecord *)record flushImmediately:(BOOL)flushNow {
    if (!record || !record.trackURI.length || record.listenedMs <= 0 || record.playedAt <= 0) return;
    SGListeningStatsRecord *copy = [record copy];
    NSString *sessionKey = copy.sessionKey;
    if (!sessionKey.length) {
        copy.sessionKey = [NSString stringWithFormat:@"%@|%lld", copy.trackURI, (long long)copy.playedAt];
    }

    dispatch_async(_queue, ^{
        SGListeningStatsRecord *existing = self->_pendingBySession[copy.sessionKey];
        if (existing) {
            if (copy.title.length) existing.title = copy.title;
            if (copy.artist.length) existing.artist = copy.artist;
            if (copy.album.length) existing.album = copy.album;
            if (copy.artworkURL.length) existing.artworkURL = copy.artworkURL;
            existing.durationMs = MAX(existing.durationMs, copy.durationMs);
            existing.listenedMs = MAX(existing.listenedMs, copy.listenedMs);
            existing.completed = existing.completed || copy.completed;
        } else {
            self->_pendingBySession[copy.sessionKey] = copy;
            [self->_pendingOrder addObject:copy.sessionKey];
        }

        if (flushNow || self->_pendingOrder.count >= kBatchFlushThreshold) {
            [self flushPendingLocked];
            return;
        }

        if (!self->_flushScheduled) {
            self->_flushScheduled = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kBatchFlushDelaySeconds * NSEC_PER_SEC)),
                           self->_queue, ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s) return;
                s->_flushScheduled = NO;
                [s flushPendingLocked];
            });
        }
    });
}

- (BOOL)flushPendingLocked {
    if (!_pendingOrder.count) return NO;
    NSArray<NSString *> *keys = [_pendingOrder copy];
    NSDictionary<NSString *, SGListeningStatsRecord *> *records = [_pendingBySession copy];
    [_pendingOrder removeAllObjects];
    [_pendingBySession removeAllObjects];

    if (![self openDatabaseLocked]) return NO;

    if (![self execSQLiteLocked:"BEGIN IMMEDIATE TRANSACTION;"]) {
        // Re-queue if DB was momentarily busy.
        for (NSString *k in keys) {
            SGListeningStatsRecord *r = records[k];
            if (r && !_pendingBySession[k]) {
                _pendingBySession[k] = r;
                [_pendingOrder addObject:k];
            }
        }
        return NO;
    }

    static const char *kUpsertSQL =
        "INSERT INTO listens "
        "  (session_key, track_uri, title, artist, album, artwork_url, duration_ms, listened_ms, completed, played_at) "
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10) "
        "ON CONFLICT(session_key) DO UPDATE SET "
        "  title = CASE WHEN LENGTH(excluded.title) > 0 THEN excluded.title ELSE listens.title END, "
        "  artist = CASE WHEN LENGTH(excluded.artist) > 0 THEN excluded.artist ELSE listens.artist END, "
        "  album = CASE WHEN LENGTH(excluded.album) > 0 THEN excluded.album ELSE listens.album END, "
        "  artwork_url = CASE WHEN LENGTH(excluded.artwork_url) > 0 THEN excluded.artwork_url ELSE listens.artwork_url END, "
        "  duration_ms = MAX(listens.duration_ms, excluded.duration_ms), "
        "  listened_ms = MAX(listens.listened_ms, excluded.listened_ms), "
        "  completed = MAX(listens.completed, excluded.completed);";

    sqlite3_stmt *stmt = NULL;
    BOOL ok = (sqlite3_prepare_v2(_db, kUpsertSQL, -1, &stmt, NULL) == SQLITE_OK && stmt != NULL);
    NSUInteger written = 0;

    if (ok) {
        for (NSString *k in keys) {
            SGListeningStatsRecord *rec = records[k];
            if (!rec) continue;
            sqlite3_reset(stmt);
            sqlite3_clear_bindings(stmt);
            bindUTF8(stmt, 1, rec.sessionKey);
            bindUTF8(stmt, 2, rec.trackURI);
            bindUTF8(stmt, 3, rec.title ?: @"");
            bindUTF8(stmt, 4, rec.artist ?: @"");
            bindUTF8(stmt, 5, rec.album ?: @"");
            bindUTF8(stmt, 6, rec.artworkURL ?: @"");
            sqlite3_bind_int64(stmt, 7, MAX((int64_t)0, rec.durationMs));
            sqlite3_bind_int64(stmt, 8, MAX((int64_t)0, rec.listenedMs));
            sqlite3_bind_int(stmt, 9, rec.completed ? 1 : 0);
            sqlite3_bind_int64(stmt, 10, rec.playedAt);
            int stepRC = sqlite3_step(stmt);
            if (stepRC == SQLITE_DONE) {
                written++;
            } else {
                SGLog(@"listening stats: upsert step error (%d)", stepRC);
                ok = NO;
                break;
            }
        }
        sqlite3_finalize(stmt);
    }

    if (ok && [self execSQLiteLocked:"COMMIT;"]) {
        [self refreshCachedCountLocked];
        if (written > 0) [self postStatsChangedOnMain];
        return YES;
    }

    [self execSQLiteLocked:"ROLLBACK;"];
    return NO;
}

- (void)flushPendingWritesWithCompletion:(void (^)(void))completion {
    dispatch_async(_queue, ^{
        [self flushPendingLocked];
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
    });
}

#pragma mark - Analytics Queries (Queue-Only)

- (NSUInteger)computeCurrentStreakDaysLocked {
    if (!_db) return 0;
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, "SELECT played_at FROM listens ORDER BY played_at DESC;", -1, &stmt, NULL) != SQLITE_OK || !stmt) {
        return 0;
    }

    NSCalendar *cal = NSCalendar.currentCalendar;
    NSDate *todayStart = [cal startOfDayForDate:NSDate.date];
    NSDate *yesterdayStart = [cal dateByAddingUnit:NSCalendarUnitDay value:-1 toDate:todayStart options:0];

    NSUInteger streak = 0;
    NSDate *lastCountedDay = nil;
    NSDate *expectedPrevDay = nil;

    while (sqlite3_step(stmt) == SQLITE_ROW) {
        int64_t ts = sqlite3_column_int64(stmt, 0);
        if (ts <= 0) continue;
        NSDate *dayStart = [cal startOfDayForDate:[NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)ts]];
        if (!dayStart) continue;

        if (lastCountedDay && [cal isDate:dayStart inSameDayAsDate:lastCountedDay]) {
            continue;
        }

        if (streak == 0) {
            // Skip future timestamps if device clock was ever moved backward.
            if ([dayStart compare:todayStart] == NSOrderedDescending) continue;
            if ([cal isDate:dayStart inSameDayAsDate:todayStart] ||
                (yesterdayStart && [cal isDate:dayStart inSameDayAsDate:yesterdayStart])) {
                streak = 1;
                lastCountedDay = dayStart;
                expectedPrevDay = [cal dateByAddingUnit:NSCalendarUnitDay value:-1 toDate:dayStart options:0];
            } else {
                break;
            }
        } else {
            if (expectedPrevDay && [cal isDate:dayStart inSameDayAsDate:expectedPrevDay]) {
                streak++;
                lastCountedDay = dayStart;
                expectedPrevDay = [cal dateByAddingUnit:NSCalendarUnitDay value:-1 toDate:dayStart options:0];
            } else {
                break;
            }
        }
    }

    sqlite3_finalize(stmt);
    return streak;
}

- (void)fetchSummaryForTimeframe:(SGListeningStatsTimeframe)timeframe
                      completion:(void (^)(SGListeningStatsSummary *summary))completion {
    if (!completion) return;
    dispatch_async(_queue, ^{
        SGListeningStatsSummary *summary = [SGListeningStatsSummary new];
        summary.timeframe = timeframe;
        summary.topTracks = @[];
        summary.topArtists = @[];

        if ([self openDatabaseLocked]) {
            [self flushPendingLocked];
            int64_t cutoff = minPlayedAtForTimeframe(timeframe);

            // 1. Totals
            sqlite3_stmt *totStmt = NULL;
            const char *totSQL =
                "SELECT COALESCE(SUM(listened_ms), 0), COUNT(*), COALESCE(SUM(completed), 0), COUNT(DISTINCT track_uri) "
                "FROM listens WHERE played_at >= ?1;";
            if (sqlite3_prepare_v2(self->_db, totSQL, -1, &totStmt, NULL) == SQLITE_OK && totStmt) {
                sqlite3_bind_int64(totStmt, 1, cutoff);
                if (sqlite3_step(totStmt) == SQLITE_ROW) {
                    summary.totalListenedMs = MAX((int64_t)0, sqlite3_column_int64(totStmt, 0));
                    summary.tracksPlayed = (NSUInteger)MAX((int64_t)0, sqlite3_column_int64(totStmt, 1));
                    summary.completedCount = (NSUInteger)MAX((int64_t)0, sqlite3_column_int64(totStmt, 2));
                    summary.uniqueTrackCount = (NSUInteger)MAX((int64_t)0, sqlite3_column_int64(totStmt, 3));
                }
                sqlite3_finalize(totStmt);
            }

            // 2. Current consecutive listening day streak (all-time active streak)
            summary.currentStreakDays = [self computeCurrentStreakDaysLocked];

            // 3. Top Tracks
            NSMutableArray<SGListeningTrackStat *> *tracks = [NSMutableArray array];
            sqlite3_stmt *trkStmt = NULL;
            const char *trkSQL =
                "SELECT track_uri, "
                "       COALESCE(MAX(NULLIF(title, '')), ''), "
                "       COALESCE(MAX(NULLIF(artist, '')), ''), "
                "       COALESCE(MAX(NULLIF(album, '')), ''), "
                "       COALESCE(MAX(NULLIF(artwork_url, '')), ''), "
                "       COUNT(*) AS play_count, "
                "       COALESCE(SUM(listened_ms), 0) AS total_ms "
                "FROM listens "
                "WHERE played_at >= ?1 "
                "GROUP BY track_uri "
                "ORDER BY play_count DESC, total_ms DESC, MAX(played_at) DESC "
                "LIMIT ?2;";
            if (sqlite3_prepare_v2(self->_db, trkSQL, -1, &trkStmt, NULL) == SQLITE_OK && trkStmt) {
                sqlite3_bind_int64(trkStmt, 1, cutoff);
                sqlite3_bind_int(trkStmt, 2, (int)kTopListLimit);
                while (sqlite3_step(trkStmt) == SQLITE_ROW) {
                    SGListeningTrackStat *item = [SGListeningTrackStat new];
                    item.trackURI = columnString(trkStmt, 0);
                    item.title = columnString(trkStmt, 1);
                    item.artist = columnString(trkStmt, 2);
                    item.album = columnString(trkStmt, 3);
                    item.artworkURL = columnString(trkStmt, 4);
                    item.playCount = (NSUInteger)MAX((int64_t)0, sqlite3_column_int64(trkStmt, 5));
                    item.totalListenedMs = MAX((int64_t)0, sqlite3_column_int64(trkStmt, 6));
                    if (!item.title.length) item.title = @"Unknown Track";
                    if (!item.artist.length) item.artist = @"Unknown Artist";
                    [tracks addObject:item];
                }
                sqlite3_finalize(trkStmt);
            }
            summary.topTracks = tracks;

            // 4. Top Artists
            NSMutableArray<SGListeningArtistStat *> *artists = [NSMutableArray array];
            sqlite3_stmt *artStmt = NULL;
            const char *artSQL =
                "SELECT artist, "
                "       COALESCE(MAX(NULLIF(artwork_url, '')), ''), "
                "       COUNT(*) AS play_count, "
                "       COUNT(DISTINCT track_uri) AS unique_tracks, "
                "       COALESCE(SUM(listened_ms), 0) AS total_ms "
                "FROM listens "
                "WHERE played_at >= ?1 AND LENGTH(TRIM(artist)) > 0 "
                "GROUP BY artist "
                "ORDER BY play_count DESC, total_ms DESC, MAX(played_at) DESC "
                "LIMIT ?2;";
            if (sqlite3_prepare_v2(self->_db, artSQL, -1, &artStmt, NULL) == SQLITE_OK && artStmt) {
                sqlite3_bind_int64(artStmt, 1, cutoff);
                sqlite3_bind_int(artStmt, 2, (int)kTopListLimit);
                while (sqlite3_step(artStmt) == SQLITE_ROW) {
                    SGListeningArtistStat *item = [SGListeningArtistStat new];
                    item.artist = columnString(artStmt, 0);
                    item.artworkURL = columnString(artStmt, 1);
                    item.playCount = (NSUInteger)MAX((int64_t)0, sqlite3_column_int64(artStmt, 2));
                    item.uniqueTrackCount = (NSUInteger)MAX((int64_t)0, sqlite3_column_int64(artStmt, 3));
                    item.totalListenedMs = MAX((int64_t)0, sqlite3_column_int64(artStmt, 4));
                    [artists addObject:item];
                }
                sqlite3_finalize(artStmt);
            }
            summary.topArtists = artists;

            SGListeningArtistStat *top = artists.firstObject;
            if (top) {
                summary.topArtistName = top.artist;
                summary.topArtistPlays = top.playCount;
                summary.topArtistListenedMs = top.totalListenedMs;
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            completion(summary);
        });
    });
}

#pragma mark - Backup Export / Import / Reset

- (void)fetchBackupStatsWithCompletion:(void (^)(NSUInteger playCount, int64_t totalListenedMs))completion {
    if (!completion) return;
    dispatch_async(_queue, ^{
        NSUInteger count = 0;
        int64_t totalMs = 0;
        if ([self openDatabaseLocked]) {
            [self flushPendingLocked];
            sqlite3_stmt *stmt = NULL;
            if (sqlite3_prepare_v2(self->_db, "SELECT COUNT(*), COALESCE(SUM(listened_ms), 0) FROM listens;", -1, &stmt, NULL) == SQLITE_OK && stmt) {
                if (sqlite3_step(stmt) == SQLITE_ROW) {
                    count = (NSUInteger)MAX((int64_t)0, sqlite3_column_int64(stmt, 0));
                    totalMs = MAX((int64_t)0, sqlite3_column_int64(stmt, 1));
                }
                sqlite3_finalize(stmt);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(count, totalMs);
        });
    });
}

- (void)exportAllRecordsWithCompletion:(void (^)(NSArray<NSDictionary<NSString *, id> *> *records))completion {
    if (!completion) return;
    dispatch_async(_queue, ^{
        NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
        if ([self openDatabaseLocked]) {
            [self flushPendingLocked];
            sqlite3_stmt *stmt = NULL;
            const char *sql =
                "SELECT session_key, track_uri, title, artist, album, artwork_url, "
                "       duration_ms, listened_ms, completed, played_at "
                "FROM listens ORDER BY played_at ASC, id ASC;";
            if (sqlite3_prepare_v2(self->_db, sql, -1, &stmt, NULL) == SQLITE_OK && stmt) {
                while (sqlite3_step(stmt) == SQLITE_ROW) {
                    NSString *sessionKey = columnString(stmt, 0);
                    NSString *trackURI = columnString(stmt, 1);
                    if (!trackURI.length) continue;
                    NSMutableDictionary<NSString *, id> *row = [NSMutableDictionary dictionaryWithDictionary:@{
                        @"track_uri": trackURI,
                        @"title": columnString(stmt, 2),
                        @"artist": columnString(stmt, 3),
                        @"album": columnString(stmt, 4),
                        @"artwork_url": columnString(stmt, 5),
                        @"duration_ms": @(MAX((int64_t)0, sqlite3_column_int64(stmt, 6))),
                        @"listened_ms": @(MAX((int64_t)0, sqlite3_column_int64(stmt, 7))),
                        @"completed": @(sqlite3_column_int(stmt, 8) ? 1 : 0),
                        @"played_at": @(sqlite3_column_int64(stmt, 9)),
                    }];
                    if (sessionKey.length) row[@"session_key"] = sessionKey;
                    [out addObject:row];
                }
                sqlite3_finalize(stmt);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(out);
        });
    });
}

- (void)importRecordsLocked:(NSArray<NSDictionary<NSString *, id> *> *)records
                  overwrite:(BOOL)overwrite
                importedOut:(NSUInteger *)importedOut
                 skippedOut:(NSUInteger *)skippedOut {
    NSUInteger imported = 0, skipped = 0;
    if (![self openDatabaseLocked]) {
        if (importedOut) *importedOut = 0;
        if (skippedOut) *skippedOut = records.count;
        return;
    }

    if (overwrite) {
        [_pendingOrder removeAllObjects];
        [_pendingBySession removeAllObjects];
    } else {
        [self flushPendingLocked];
    }

    if (![self execSQLiteLocked:"BEGIN IMMEDIATE TRANSACTION;"]) {
        if (importedOut) *importedOut = 0;
        if (skippedOut) *skippedOut = records.count;
        return;
    }

    if (overwrite) {
        [self execSQLiteLocked:"DELETE FROM listens;"];
    }

    sqlite3_stmt *dupStmt = NULL;
    sqlite3_stmt *insStmt = NULL;
    const char *dupSQL =
        "SELECT 1 FROM listens WHERE session_key = ?1 "
        "   OR (track_uri = ?2 AND ABS(played_at - ?3) <= 2) LIMIT 1;";
    const char *insSQL =
        "INSERT OR IGNORE INTO listens "
        "  (session_key, track_uri, title, artist, album, artwork_url, duration_ms, listened_ms, completed, played_at) "
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);";

    BOOL ok = (sqlite3_prepare_v2(_db, insSQL, -1, &insStmt, NULL) == SQLITE_OK && insStmt != NULL);
    if (ok && !overwrite) {
        ok = (sqlite3_prepare_v2(_db, dupSQL, -1, &dupStmt, NULL) == SQLITE_OK && dupStmt != NULL);
    }

    if (ok) {
        NSUInteger idx = 0;
        for (id rawItem in records) {
            idx++;
            if (![rawItem isKindOfClass:NSDictionary.class]) {
                skipped++;
                continue;
            }
            NSDictionary *d = (NSDictionary *)rawItem;
            NSString *trackURI = safeString(d[@"track_uri"] ?: d[@"trackURI"]);
            int64_t playedAt = safeInt64(d[@"played_at"] ?: d[@"playedAt"]);
            int64_t listenedMs = safeInt64(d[@"listened_ms"] ?: d[@"listenedMs"]);
            int64_t durationMs = safeInt64(d[@"duration_ms"] ?: d[@"durationMs"]);
            if (!trackURI.length || playedAt <= 0 || listenedMs <= 0) {
                skipped++;
                continue;
            }

            NSString *sessionKey = safeString(d[@"session_key"] ?: d[@"sessionKey"]);
            if (!sessionKey.length) {
                sessionKey = [NSString stringWithFormat:@"imp|%@|%lld|%lu", trackURI, (long long)playedAt, (unsigned long)idx];
            }

            if (!overwrite && dupStmt) {
                sqlite3_reset(dupStmt);
                sqlite3_clear_bindings(dupStmt);
                bindUTF8(dupStmt, 1, sessionKey);
                bindUTF8(dupStmt, 2, trackURI);
                sqlite3_bind_int64(dupStmt, 3, playedAt);
                if (sqlite3_step(dupStmt) == SQLITE_ROW) {
                    skipped++;
                    continue;
                }
            }

            NSString *title = safeString(d[@"title"]);
            NSString *artist = safeString(d[@"artist"]);
            NSString *album = safeString(d[@"album"]);
            NSString *artworkURL = safeString(d[@"artwork_url"] ?: d[@"artworkURL"]);
            int completed = (safeInt64(d[@"completed"]) != 0) ? 1 : 0;

            sqlite3_reset(insStmt);
            sqlite3_clear_bindings(insStmt);
            bindUTF8(insStmt, 1, sessionKey);
            bindUTF8(insStmt, 2, trackURI);
            bindUTF8(insStmt, 3, title);
            bindUTF8(insStmt, 4, artist);
            bindUTF8(insStmt, 5, album);
            bindUTF8(insStmt, 6, artworkURL);
            sqlite3_bind_int64(insStmt, 7, MAX((int64_t)0, durationMs));
            sqlite3_bind_int64(insStmt, 8, MAX((int64_t)0, listenedMs));
            sqlite3_bind_int(insStmt, 9, completed);
            sqlite3_bind_int64(insStmt, 10, playedAt);

            if (sqlite3_step(insStmt) == SQLITE_DONE && sqlite3_changes(_db) > 0) {
                imported++;
            } else {
                skipped++;
            }
        }
    }

    if (dupStmt) sqlite3_finalize(dupStmt);
    if (insStmt) sqlite3_finalize(insStmt);

    if (ok && [self execSQLiteLocked:"COMMIT;"]) {
        [self refreshCachedCountLocked];
        [self postStatsChangedOnMain];
    } else {
        [self execSQLiteLocked:"ROLLBACK;"];
        imported = 0;
    }

    if (importedOut) *importedOut = imported;
    if (skippedOut) *skippedOut = skipped;
}

- (void)importRecords:(NSArray<NSDictionary<NSString *, id> *> *)records
            overwrite:(BOOL)overwrite
           completion:(void (^)(NSUInteger importedCount, NSUInteger skippedCount))completion {
    NSArray<NSDictionary<NSString *, id> *> *snapshot = [records isKindOfClass:NSArray.class] ? [records copy] : @[];
    dispatch_async(_queue, ^{
        NSUInteger imported = 0, skipped = 0;
        [self importRecordsLocked:snapshot overwrite:overwrite importedOut:&imported skippedOut:&skipped];
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(imported, skipped);
            });
        }
    });
}

- (void)importRecordsFromSQLitePath:(NSString *)path
                          overwrite:(BOOL)overwrite
                         completion:(void (^)(NSUInteger importedCount, NSUInteger skippedCount))completion {
    NSString *srcPath = [path copy];
    dispatch_async(_queue, ^{
        NSMutableArray<NSDictionary<NSString *, id> *> *extracted = [NSMutableArray array];
        if (srcPath.length) {
            sqlite3 *srcDB = NULL;
            if (sqlite3_open_v2(srcPath.fileSystemRepresentation, &srcDB, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK && srcDB) {
                sqlite3_stmt *stmt = NULL;
                const char *sql =
                    "SELECT track_uri, title, artist, album, artwork_url, "
                    "       duration_ms, listened_ms, completed, played_at "
                    "FROM listens ORDER BY played_at ASC;";
                if (sqlite3_prepare_v2(srcDB, sql, -1, &stmt, NULL) == SQLITE_OK && stmt) {
                    while (sqlite3_step(stmt) == SQLITE_ROW) {
                        NSString *uri = columnString(stmt, 0);
                        if (!uri.length) continue;
                        [extracted addObject:@{
                            @"track_uri": uri,
                            @"title": columnString(stmt, 1),
                            @"artist": columnString(stmt, 2),
                            @"album": columnString(stmt, 3),
                            @"artwork_url": columnString(stmt, 4),
                            @"duration_ms": @(MAX((int64_t)0, sqlite3_column_int64(stmt, 5))),
                            @"listened_ms": @(MAX((int64_t)0, sqlite3_column_int64(stmt, 6))),
                            @"completed": @(sqlite3_column_int(stmt, 7) ? 1 : 0),
                            @"played_at": @(sqlite3_column_int64(stmt, 8)),
                        }];
                    }
                    sqlite3_finalize(stmt);
                }
                sqlite3_close_v2(srcDB);
            }
        }
        NSUInteger imported = 0, skipped = 0;
        [self importRecordsLocked:extracted overwrite:overwrite importedOut:&imported skippedOut:&skipped];
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(imported, skipped);
            });
        }
    });
}

- (void)resetAllWithCompletion:(void (^)(BOOL ok))completion {
    dispatch_async(_queue, ^{
        [self->_pendingOrder removeAllObjects];
        [self->_pendingBySession removeAllObjects];
        BOOL ok = NO;
        if ([self openDatabaseLocked]) {
            ok = [self execSQLiteLocked:"DELETE FROM listens;"];
            if (ok) {
                [self execSQLiteLocked:"PRAGMA wal_checkpoint(TRUNCATE);"];
                atomic_store_explicit(&self->_cachedTotalPlays, (NSUInteger)0, memory_order_relaxed);
                [self postStatsChangedOnMain];
            }
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok);
            });
        }
    });
}

@end

#pragma mark - Public C Bridge Helpers

NSString *SGListeningStatsRowSummary(void) {
    NSUInteger total = [SGListeningStatsDB.shared cachedTotalPlays];
    if (total == 0) return nil;
    return [NSString stringWithFormat:@"%lu %@", (unsigned long)total, total == 1 ? @"play" : @"plays"];
}

void SGListeningStatsFetchBackupCount(void (^completion)(NSUInteger playCount, int64_t totalListenedMs)) {
    SGListeningStatsFlushActiveSessionWithCompletion(^{
        [SGListeningStatsDB.shared fetchBackupStatsWithCompletion:completion];
    });
}

void SGListeningStatsExportRecords(void (^completion)(NSArray<NSDictionary<NSString *, id> *> *records)) {
    SGListeningStatsFlushActiveSessionWithCompletion(^{
        [SGListeningStatsDB.shared exportAllRecordsWithCompletion:completion];
    });
}

void SGListeningStatsImportRecords(NSArray<NSDictionary<NSString *, id> *> *records,
                                   BOOL overwrite,
                                   void (^completion)(NSUInteger importedCount, NSUInteger skippedCount)) {
    if (overwrite) SGListeningStatsResetTrackerSession();
    [SGListeningStatsDB.shared importRecords:records overwrite:overwrite completion:completion];
}

void SGListeningStatsImportFromSQLiteFile(NSString *sqlitePath,
                                          BOOL overwrite,
                                          void (^completion)(NSUInteger importedCount, NSUInteger skippedCount)) {
    if (overwrite) SGListeningStatsResetTrackerSession();
    [SGListeningStatsDB.shared importRecordsFromSQLitePath:sqlitePath overwrite:overwrite completion:completion];
}

void SGListeningStatsResetAll(void (^completion)(BOOL ok)) {
    SGListeningStatsResetTrackerSession();
    [SGListeningStatsDB.shared resetAllWithCompletion:completion];
}

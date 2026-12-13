// SQLite3 + in-memory NSCache persistence for parsed SGSpicyLyricDocument records.
// Keyed by (track_uri, source_id) so replayed tracks load parsed syllable timings,
// duet alignments, background vocal groups, and mapper credits instantaneously.

import Foundation
import SQLite3
import os

private let sgSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

@objc(SGSpicyLyricsCache)
public final class SGSpicyLyricsCache: NSObject {
    @objc public static let shared = SGSpicyLyricsCache()

    private static let log = Logger(subsystem: "spotifyglass", category: "spicy-cache")
    private static let maxRows = 1500
    private static let defaultTTLSeconds: Int64 = 14 * 24 * 60 * 60

    private let memoryCache: NSCache<NSString, SGSpicyLyricDocument> = {
        let c = NSCache<NSString, SGSpicyLyricDocument>()
        c.countLimit = 128
        return c
    }()

    private let dbQueue = DispatchQueue(label: "com.prism.spicylyrics.sqlite", qos: .userInitiated)
    private var db: OpaquePointer?
    private var writesSincePrune = 0

    private override init() {
        super.init()
        dbQueue.sync {
            openDatabaseLocked()
        }
    }

    deinit {
        if let handle = db {
            sqlite3_close_v2(handle)
        }
    }

    private static func databaseURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = caches.appendingPathComponent("com.prism.cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("spicy_lyrics_v1.sqlite3", isDirectory: false)
    }

    private static func isDiskCacheEnabled() -> Bool {
        let defaults = UserDefaults.standard
        if let val = defaults.object(forKey: "spotifyglass.power.diskCache") as? NSNumber {
            return val.boolValue
        }
        return !defaults.bool(forKey: "spotifyglass.stock")
    }

    private static func memoryKey(trackURI: String, sourceId: String, sourceTag: String?) -> NSString {
        if let tag = sourceTag, !tag.isEmpty {
            return "\(trackURI)|\(sourceId)|\(tag)" as NSString
        }
        return "\(trackURI)|\(sourceId)" as NSString
    }

    @objc public static func canonicalTrackURI(_ trackOrURI: String) -> String {
        let trimmed = trackOrURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("spotify:track:") {
            return trimmed
        }
        return "spotify:track:\(trimmed)"
    }

    private func openDatabaseLocked() {
        guard db == nil else { return }
        let url = Self.databaseURL()
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            Self.log.error("[spotifyglass] spicy-cache: failed to open sqlite db (\(rc))")
            return
        }
        db = handle
        sqlite3_busy_timeout(handle, 1500)
        execLocked("PRAGMA journal_mode = WAL;")
        execLocked("PRAGMA synchronous = NORMAL;")
        execLocked("""
            CREATE TABLE IF NOT EXISTS lyric_cache (
                track_uri TEXT NOT NULL,
                source_id TEXT NOT NULL,
                sync_type INTEGER NOT NULL,
                mapper_credit TEXT,
                source_tag TEXT NOT NULL DEFAULT '',
                payload BLOB NOT NULL,
                updated_at INTEGER NOT NULL,
                PRIMARY KEY (track_uri, source_id)
            );
            """)
        execLocked("CREATE INDEX IF NOT EXISTS idx_lyric_cache_updated ON lyric_cache(updated_at);")
    }

    private func closeDatabaseLocked() {
        if let handle = db {
            sqlite3_close_v2(handle)
            db = nil
        }
    }

    private func execLocked(_ sql: String) {
        guard let handle = db else { return }
        sqlite3_exec(handle, sql, nil, nil, nil)
    }

    /// Synchronously loads a cached lyric document for (trackURI, sourceId), returning nil on miss/expiry.
    /// If `expectedTag` is non-nil (e.g., local file mtime + translation lang), a mismatched tag is treated as stale.
    @objc(loadWithTrackURI:sourceId:expectedTag:)
    public func load(trackURI rawTrack: String, sourceId: String, expectedTag: String?) -> SGSpicyLyricDocument? {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        guard !trackURI.isEmpty, !sourceId.isEmpty else { return nil }
        let tag = expectedTag ?? ""
        let mKey = Self.memoryKey(trackURI: trackURI, sourceId: sourceId, sourceTag: tag)
        if let hit = memoryCache.object(forKey: mKey) {
            return hit
        }
        guard Self.isDiskCacheEnabled() else { return nil }

        let nowSec = Int64(Date().timeIntervalSince1970)
        var blobData: Data?
        dbQueue.sync {
            openDatabaseLocked()
            guard let handle = db else { return }
            let sql = "SELECT payload, updated_at, source_tag FROM lyric_cache WHERE track_uri = ?1 AND source_id = ?2 LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }

            _ = trackURI.withCString { ptr in
                sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient)
            }
            _ = sourceId.withCString { ptr in
                sqlite3_bind_text(stmt, 2, ptr, -1, sgSQLiteTransient)
            }

            guard sqlite3_step(stmt) == SQLITE_ROW else { return }
            let updatedAt = sqlite3_column_int64(stmt, 1)
            if nowSec - updatedAt > Self.defaultTTLSeconds {
                return
            }
            let storedTag: String
            if let cTag = sqlite3_column_text(stmt, 2) {
                storedTag = String(cString: cTag)
            } else {
                storedTag = ""
            }
            if expectedTag != nil && storedTag != tag {
                return
            }
            let byteCount = Int(sqlite3_column_bytes(stmt, 0))
            if byteCount > 0, let bytes = sqlite3_column_blob(stmt, 0) {
                blobData = Data(bytes: bytes, count: byteCount)
            }
        }

        guard let payload = blobData else { return nil }
        guard let doc = try? JSONDecoder().decode(SGSpicyLyricDocument.self, from: payload) else {
            return nil
        }
        memoryCache.setObject(doc, forKey: mKey)
        return doc
    }

    /// Saves a parsed lyric document in memory immediately and persists asynchronously to SQLite.
    @objc(save:sourceTag:)
    public func save(_ document: SGSpicyLyricDocument, sourceTag: String?) {
        let trackURI = Self.canonicalTrackURI(document.trackURI)
        let sourceId = document.sourceId
        guard !trackURI.isEmpty, !sourceId.isEmpty else { return }
        let tag = sourceTag ?? ""
        let mKey = Self.memoryKey(trackURI: trackURI, sourceId: sourceId, sourceTag: tag)
        memoryCache.setObject(document, forKey: mKey)

        guard Self.isDiskCacheEnabled() else { return }
        guard let payload = try? JSONEncoder().encode(document) else { return }
        let syncTypeRaw = Int32(document.syncType.rawValue)
        let mapper = document.mapperCredit
        let nowSec = Int64(Date().timeIntervalSince1970)

        dbQueue.async { [weak self] in
            guard let self else { return }
            self.openDatabaseLocked()
            guard let handle = self.db else { return }
            let sql = """
                INSERT OR REPLACE INTO lyric_cache
                (track_uri, source_id, sync_type, mapper_credit, source_tag, payload, updated_at)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }

            _ = trackURI.withCString { ptr in
                sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient)
            }
            _ = sourceId.withCString { ptr in
                sqlite3_bind_text(stmt, 2, ptr, -1, sgSQLiteTransient)
            }
            sqlite3_bind_int(stmt, 3, syncTypeRaw)
            if let mapper, !mapper.isEmpty {
                _ = mapper.withCString { ptr in
                    sqlite3_bind_text(stmt, 4, ptr, -1, sgSQLiteTransient)
                }
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            _ = tag.withCString { ptr in
                sqlite3_bind_text(stmt, 5, ptr, -1, sgSQLiteTransient)
            }
            _ = payload.withUnsafeBytes { rawBuf in
                sqlite3_bind_blob(stmt, 6, rawBuf.baseAddress, Int32(payload.count), sgSQLiteTransient)
            }
            sqlite3_bind_int64(stmt, 7, nowSec)
            sqlite3_step(stmt)

            self.writesSincePrune += 1
            if self.writesSincePrune >= 32 {
                self.writesSincePrune = 0
                self.pruneIfNeededLocked()
            }
        }
    }

    private func pruneIfNeededLocked() {
        guard let handle = db else { return }
        let sql = """
            DELETE FROM lyric_cache
            WHERE rowid IN (
                SELECT rowid FROM lyric_cache
                ORDER BY updated_at DESC
                LIMIT -1 OFFSET \(Self.maxRows)
            );
            """
        sqlite3_exec(handle, sql, nil, nil, nil)
    }

    @objc public func prepareForClear() {
        memoryCache.removeAllObjects()
        dbQueue.sync {
            closeDatabaseLocked()
        }
    }

    @objc public func clearAll() {
        memoryCache.removeAllObjects()
        dbQueue.sync {
            closeDatabaseLocked()
            let base = Self.databaseURL()
            let fm = FileManager.default
            for suffix in ["", "-wal", "-shm"] {
                let p = URL(fileURLWithPath: base.path + suffix)
                try? fm.removeItem(at: p)
            }
            openDatabaseLocked()
        }
    }
}

// Extensible per-track disk cache (Documents/PrismCache/tracks/<trackId>/, schemaVersion: 1)
// paired with SQLite3 + in-memory NSCache for instant replay of parsed SGSpicyLyricDocument records.
//
// Each track directory holds a versioned manifest.json with namespaced payload slots:
//   - "lyrics": primary & per-source parsed syllable/line lyric files
//   - Forward-compatible optional slots preserved across reads/writes:
//       "sing" (vocal-stem metadata), "motionCover" (animated artwork assets),
//       "translations", and "annotations".
//
// Lightweight LRU eviction keeps Documents/PrismCache within budget.

import Foundation
import UIKit
import SQLite3
import os

private let sgSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

@_silgen_name("SGTelemetryLyricsSQLiteOp")
private func sgTelemetryLyricsSQLiteOp()

@objc public enum SGTrackCacheSlot: Int {
    case lyrics = 0
    case sing = 1
    case motionCover = 2
    case translations = 3
    case annotations = 4

    public var key: String {
        switch self {
        case .lyrics: return "lyrics"
        case .sing: return "sing"
        case .motionCover: return "motionCover"
        case .translations: return "translations"
        case .annotations: return "annotations"
        }
    }
}

@objc(SGSpicyLyricsCache)
public final class SGSpicyLyricsCache: NSObject {
    @objc public static let shared = SGSpicyLyricsCache()

    private static let log = Logger(subsystem: "spotifyglass", category: "spicy-cache")
    private static let schemaVersion = 1
    private static let maxSQLiteRows = 1500
    private static let maxTracksOnDisk = 500
    private static let maxDiskBytes: UInt64 = 64 * 1024 * 1024
    private static let pruneTargetBytes: UInt64 = 48 * 1024 * 1024
    private static let defaultTTLSeconds: Int64 = 14 * 24 * 60 * 60
    private static let accessTouchIntervalSec: Int64 = 300

    private let memoryCache: NSCache<NSString, SGSpicyLyricDocument> = {
        let c = NSCache<NSString, SGSpicyLyricDocument>()
        c.countLimit = 128
        c.totalCostLimit = 10 * 1024 * 1024
        return c
    }()

    private let ioQueue = DispatchQueue(label: "com.prism.spicylyrics.cache", qos: .utility)
    private var db: OpaquePointer?
    private var writesSincePrune = 0

    private struct TrackMetaState {
        var trackOffsets: [String: Int] = [:]
        var trackProviderOverrides: [String: String] = [:]
        var negativeInstrumentals: [String: Int64] = [:]
    }

    // Thread-safe fast RAM mirror for per-track preferences (timing offsets + provider overrides)
    // and confirmed 14-day instrumental negative cache so 60/120Hz display links and track changes
    // never block on SQLite I/O.
    private let metaState = OSAllocatedUnfairLock(initialState: TrackMetaState())

    private override init() {
        super.init()
        ioQueue.async { [weak self] in
            self?.openDatabaseLocked()
            self?.ensurePrismCacheRootLocked()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.memoryCache.removeAllObjects()
        }
    }

    deinit {
        if let handle = db {
            sqlite3_close_v2(handle)
        }
    }

    // MARK: - Paths & Settings

    private static func prismCacheRootURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return docs.appendingPathComponent("PrismCache", isDirectory: true)
    }

    private static func tracksRootURL() -> URL {
        prismCacheRootURL().appendingPathComponent("tracks", isDirectory: true)
    }

    private static func trackDirectoryURL(trackId: String) -> URL {
        tracksRootURL().appendingPathComponent(sanitizePathComponent(trackId), isDirectory: true)
    }

    private static func manifestURL(trackId: String) -> URL {
        trackDirectoryURL(trackId: trackId).appendingPathComponent("manifest.json", isDirectory: false)
    }

    private static func legacyDatabaseURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = caches.appendingPathComponent("com.prism.cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("spicy_lyrics_v1.sqlite3", isDirectory: false)
    }

    private static func lyricsHTTPCacheURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return caches
            .appendingPathComponent("com.prism.cache", isDirectory: true)
            .appendingPathComponent("lyrics-http", isDirectory: true)
    }

    private static func sanitizePathComponent(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean: String
        if trimmed.hasPrefix("spotify:track:") {
            clean = String(trimmed.dropFirst("spotify:track:".count))
        } else {
            clean = trimmed
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var out = ""
        out.reserveCapacity(clean.count)
        for scalar in clean.unicodeScalars {
            out.unicodeScalars.append(allowed.contains(scalar) ? scalar : Unicode.Scalar(95))
        }
        return out.isEmpty ? "unknown" : out
    }

    @objc public static func canonicalTrackID(_ trackOrURI: String) -> String {
        let trimmed = trackOrURI.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("spotify:track:") {
            return String(trimmed.dropFirst("spotify:track:".count))
        }
        return trimmed
    }

    @objc public static func canonicalTrackURI(_ trackOrURI: String) -> String {
        let tid = canonicalTrackID(trackOrURI)
        guard !tid.isEmpty else { return "" }
        return "spotify:track:\(tid)"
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

    private func ensurePrismCacheRootLocked() {
        let fm = FileManager.default
        let tracks = Self.tracksRootURL()
        if !fm.fileExists(atPath: tracks.path) {
            try? fm.createDirectory(at: tracks, withIntermediateDirectories: true)
        }
    }

    // MARK: - SQLite Secondary Index

    private func openDatabaseLocked() {
        guard db == nil else { return }
        let url = Self.legacyDatabaseURL()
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
        execLocked("""
            CREATE TABLE IF NOT EXISTS lyric_negative_cache (
                track_uri TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                updated_at INTEGER NOT NULL
            );
            """)
        execLocked("CREATE INDEX IF NOT EXISTS idx_lyric_negative_updated ON lyric_negative_cache(updated_at);")
        execLocked("""
            CREATE TABLE IF NOT EXISTS track_preferences (
                track_uri TEXT PRIMARY KEY,
                provider_override TEXT,
                timing_offset_ms INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL
            );
            """)
        // One-time purge of any vocal tracks falsely cached as instrumental before the Spotify 9.2.4
        // explicit has_lyrics & strict LRCLIB /api/get boolean fixes.
        let negMigrationKey = "spotifyglass.lyricsNegCacheV2Cleared"
        if !UserDefaults.standard.bool(forKey: negMigrationKey) {
            execLocked("DELETE FROM lyric_negative_cache;")
            UserDefaults.standard.set(true, forKey: negMigrationKey)
        }
        loadMetadataTablesLocked()
    }

    private func loadMetadataTablesLocked() {
        guard let handle = db else { return }
        let nowSec = Int64(Date().timeIntervalSince1970)
        var loadedOffsets: [String: Int] = [:]
        var loadedOverrides: [String: String] = [:]
        var loadedNegatives: [String: Int64] = [:]

        // Load per-track preferences (manual provider overrides + live timing offsets).
        let prefSQL = "SELECT track_uri, provider_override, timing_offset_ms FROM track_preferences;"
        var prefStmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, prefSQL, -1, &prefStmt, nil) == SQLITE_OK, let prefStmt {
            defer { sqlite3_finalize(prefStmt) }
            while sqlite3_step(prefStmt) == SQLITE_ROW {
                guard let cURI = sqlite3_column_text(prefStmt, 0) else { continue }
                let uri = String(cString: cURI)
                if let cProv = sqlite3_column_text(prefStmt, 1) {
                    let prov = String(cString: cProv)
                    if !prov.isEmpty { loadedOverrides[uri] = prov }
                }
                let off = Int(sqlite3_column_int(prefStmt, 2))
                if off != 0 { loadedOffsets[uri] = max(-5000, min(5000, off)) }
            }
        }

        // Load active (non-expired 14-day TTL) confirmed instrumental negative cache entries.
        let negSQL = "SELECT track_uri, updated_at FROM lyric_negative_cache WHERE kind = 'instrumental';"
        var negStmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, negSQL, -1, &negStmt, nil) == SQLITE_OK, let negStmt {
            defer { sqlite3_finalize(negStmt) }
            while sqlite3_step(negStmt) == SQLITE_ROW {
                guard let cURI = sqlite3_column_text(negStmt, 0) else { continue }
                let uri = String(cString: cURI)
                let updatedAt = sqlite3_column_int64(negStmt, 1)
                if nowSec - updatedAt <= Self.defaultTTLSeconds {
                    loadedNegatives[uri] = updatedAt
                }
            }
        }

        // Prune expired negative cache rows opportunistically.
        let expireCutoff = nowSec - Self.defaultTTLSeconds
        execLocked("DELETE FROM lyric_negative_cache WHERE updated_at < \(expireCutoff);")

        metaState.withLock { state in
            // Merge so any in-memory writes performed before DB finished opening win over stale disk rows.
            for (k, v) in loadedOffsets where state.trackOffsets[k] == nil {
                state.trackOffsets[k] = v
            }
            for (k, v) in loadedOverrides where state.trackProviderOverrides[k] == nil {
                state.trackProviderOverrides[k] = v
            }
            for (k, v) in loadedNegatives where state.negativeInstrumentals[k] == nil {
                state.negativeInstrumentals[k] = v
            }
        }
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

    // MARK: - Extensible Per-Track Manifest (schemaVersion: 1)

    private func readManifestLocked(trackId: String) -> [String: Any] {
        let url = Self.manifestURL(trackId: trackId)
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              let raw = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            let nowSec = Int64(Date().timeIntervalSince1970)
            return [
                "schemaVersion": Self.schemaVersion,
                "trackId": trackId,
                "trackURI": Self.canonicalTrackURI(trackId),
                "createdAt": nowSec,
                "lastAccessedAt": nowSec,
                "slots": [String: Any](),
            ]
        }
        // Forward-compatible: preserve unknown slots/fields and upgrade missing base keys cleanly
        var dict = raw
        if (dict["schemaVersion"] as? NSNumber)?.intValue == nil {
            dict["schemaVersion"] = Self.schemaVersion
        }
        if dict["trackId"] == nil { dict["trackId"] = trackId }
        if dict["trackURI"] == nil { dict["trackURI"] = Self.canonicalTrackURI(trackId) }
        if !(dict["slots"] is [String: Any]) { dict["slots"] = [String: Any]() }
        return dict
    }

    private func writeManifestLocked(_ manifest: [String: Any], trackId: String) {
        let dir = Self.trackDirectoryURL(trackId: trackId)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard JSONSerialization.isValidJSONObject(manifest),
              let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]) else {
            return
        }
        let url = Self.manifestURL(trackId: trackId)
        try? data.write(to: url, options: [.atomic])
    }

    private func loadFromTrackManifestLocked(
        trackId: String,
        cacheSourceId: String,
        expectedTag: String?,
        nowSec: Int64
    ) -> Data? {
        let mURL = Self.manifestURL(trackId: trackId)
        guard FileManager.default.fileExists(atPath: mURL.path) else { return nil }
        var manifest = readManifestLocked(trackId: trackId)
        let schemaVer = (manifest["schemaVersion"] as? NSNumber)?.intValue ?? Self.schemaVersion
        guard schemaVer <= Self.schemaVersion else { return nil }

        guard let slots = manifest["slots"] as? [String: Any],
              let lyricsSlot = slots[SGTrackCacheSlot.lyrics.key] as? [String: Any],
              let sources = lyricsSlot["sources"] as? [String: Any],
              let entry = sources[cacheSourceId] as? [String: Any],
              let fileName = entry["file"] as? String,
              !fileName.isEmpty else {
            return nil
        }

        let updatedAt = (entry["updatedAt"] as? NSNumber)?.int64Value ?? 0
        if updatedAt > 0 && (nowSec - updatedAt > Self.defaultTTLSeconds) {
            return nil
        }
        let storedTag = (entry["sourceTag"] as? String) ?? ""
        if let expectedTag, storedTag != expectedTag {
            return nil
        }

        let payloadURL = Self.trackDirectoryURL(trackId: trackId).appendingPathComponent(fileName, isDirectory: false)
        guard let payload = try? Data(contentsOf: payloadURL, options: [.mappedIfSafe]), !payload.isEmpty else {
            return nil
        }

        // Lightweight LRU touch (throttled so frequent reads don't churn disk)
        let lastAccess = (manifest["lastAccessedAt"] as? NSNumber)?.int64Value ?? 0
        if nowSec - lastAccess >= Self.accessTouchIntervalSec {
            manifest["lastAccessedAt"] = nowSec
            writeManifestLocked(manifest, trackId: trackId)
        }
        return payload
    }

    private func saveToTrackManifestLocked(
        trackId: String,
        document: SGSpicyLyricDocument,
        cacheSourceId: String,
        sourceTag: String,
        payload: Data,
        nowSec: Int64
    ) {
        let dir = Self.trackDirectoryURL(trackId: trackId)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let safeSource = Self.sanitizePathComponent(cacheSourceId)
        let fileName = "lyrics_\(safeSource).json"
        let payloadURL = dir.appendingPathComponent(fileName, isDirectory: false)
        guard (try? payload.write(to: payloadURL, options: [.atomic])) != nil else { return }

        var manifest = readManifestLocked(trackId: trackId)
        manifest["schemaVersion"] = Self.schemaVersion
        manifest["lastAccessedAt"] = nowSec

        var slots = (manifest["slots"] as? [String: Any]) ?? [:]
        var lyricsSlot = (slots[SGTrackCacheSlot.lyrics.key] as? [String: Any]) ?? [:]
        var sources = (lyricsSlot["sources"] as? [String: Any]) ?? [:]

        var entry: [String: Any] = [
            "sourceId": document.sourceId,
            "sourceName": document.sourceName,
            "sourceTag": sourceTag,
            "syncType": document.syncType.rawValue,
            "file": fileName,
            "bytes": payload.count,
            "updatedAt": nowSec,
        ]
        if let mapper = document.mapperCredit, !mapper.isEmpty {
            entry["mapperCredit"] = mapper
        }
        sources[cacheSourceId] = entry
        lyricsSlot["schemaVersion"] = Self.schemaVersion
        lyricsSlot["primarySourceId"] = cacheSourceId
        lyricsSlot["sources"] = sources
        slots[SGTrackCacheSlot.lyrics.key] = lyricsSlot
        manifest["slots"] = slots

        writeManifestLocked(manifest, trackId: trackId)
    }

    // MARK: - Generic Forward-Compatible Slot Accessors (sing, motionCover, translations, annotations)

    @objc(readSlot:forTrackURI:)
    public func readSlot(_ rawSlot: Int, forTrackURI rawTrack: String) -> Data? {
        guard let slot = SGTrackCacheSlot(rawValue: rawSlot) else { return nil }
        let trackId = Self.canonicalTrackID(rawTrack)
        guard !trackId.isEmpty, Self.isDiskCacheEnabled() else { return nil }
        var result: Data?
        ioQueue.sync {
            var manifest = readManifestLocked(trackId: trackId)
            guard let slots = manifest["slots"] as? [String: Any],
                  let slotMeta = slots[slot.key] as? [String: Any],
                  let fileName = slotMeta["file"] as? String,
                  !fileName.isEmpty else {
                return
            }
            let url = Self.trackDirectoryURL(trackId: trackId).appendingPathComponent(fileName, isDirectory: false)
            if let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), !data.isEmpty {
                result = data
                let nowSec = Int64(Date().timeIntervalSince1970)
                let lastAccess = (manifest["lastAccessedAt"] as? NSNumber)?.int64Value ?? 0
                if nowSec - lastAccess >= Self.accessTouchIntervalSec {
                    manifest["lastAccessedAt"] = nowSec
                    writeManifestLocked(manifest, trackId: trackId)
                }
            }
        }
        return result
    }

    @objc(writeSlot:data:metadata:forTrackURI:)
    public func writeSlot(_ rawSlot: Int, data: Data, metadata: [String: Any]?, forTrackURI rawTrack: String) {
        guard let slot = SGTrackCacheSlot(rawValue: rawSlot) else { return }
        let trackId = Self.canonicalTrackID(rawTrack)
        guard !trackId.isEmpty, !data.isEmpty, Self.isDiskCacheEnabled() else { return }
        let safeMeta = metadata
        ioQueue.async { [weak self] in
            guard let self else { return }
            let dir = Self.trackDirectoryURL(trackId: trackId)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileName = "\(slot.key).bin"
            let fileURL = dir.appendingPathComponent(fileName, isDirectory: false)
            guard (try? data.write(to: fileURL, options: [.atomic])) != nil else { return }

            let nowSec = Int64(Date().timeIntervalSince1970)
            var manifest = self.readManifestLocked(trackId: trackId)
            manifest["schemaVersion"] = Self.schemaVersion
            manifest["lastAccessedAt"] = nowSec
            var slots = (manifest["slots"] as? [String: Any]) ?? [:]
            var slotDict = safeMeta ?? [:]
            slotDict["schemaVersion"] = Self.schemaVersion
            slotDict["file"] = fileName
            slotDict["bytes"] = data.count
            slotDict["updatedAt"] = nowSec
            slots[slot.key] = slotDict
            manifest["slots"] = slots
            self.writeManifestLocked(manifest, trackId: trackId)

            self.writesSincePrune += 1
            if self.writesSincePrune >= 24 {
                self.writesSincePrune = 0
                self.pruneIfNeededLocked()
            }
        }
    }

    // MARK: - Public Lyrics Cache API

    /// Synchronously loads a cached lyric document for (trackURI, sourceId), returning nil on miss/expiry.
    @objc(loadWithTrackURI:sourceId:expectedTag:)
    public func load(trackURI rawTrack: String, sourceId: String, expectedTag: String?) -> SGSpicyLyricDocument? {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        let trackId = Self.canonicalTrackID(rawTrack)
        guard !trackURI.isEmpty, !trackId.isEmpty, !sourceId.isEmpty else { return nil }
        let tag = expectedTag ?? ""
        let mKey = Self.memoryKey(trackURI: trackURI, sourceId: sourceId, sourceTag: tag)
        if let hit = memoryCache.object(forKey: mKey) {
            return hit
        }
        guard Self.isDiskCacheEnabled() else { return nil }

        let nowSec = Int64(Date().timeIntervalSince1970)
        var blobData: Data?
        ioQueue.sync {
            // 1. Primary extensible per-track cache (Documents/PrismCache/tracks/<trackId>/)
            if let manifestBlob = loadFromTrackManifestLocked(
                trackId: trackId,
                cacheSourceId: sourceId,
                expectedTag: expectedTag,
                nowSec: nowSec
            ) {
                blobData = manifestBlob
                return
            }

            // 2. Fallback to SQLite secondary index
            openDatabaseLocked()
            guard let handle = db else { return }
            let sql = "SELECT payload, updated_at, source_tag FROM lyric_cache WHERE track_uri = ?1 AND source_id = ?2 LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            sgTelemetryLyricsSQLiteOp()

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
        memoryCache.setObject(doc, forKey: mKey, cost: payload.count)
        return doc
    }

    /// Non-blocking async cache lookup (checks RAM synchronously, runs disk/SQLite/JSONDecoder on ioQueue).
    @objc(loadAsyncWithTrackURI:sourceId:expectedTag:completion:)
    public func loadAsync(
        trackURI rawTrack: String,
        sourceId: String,
        expectedTag: String?,
        completion: @escaping (SGSpicyLyricDocument?) -> Void
    ) {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        let trackId = Self.canonicalTrackID(rawTrack)
        guard !trackURI.isEmpty, !trackId.isEmpty, !sourceId.isEmpty else {
            completion(nil)
            return
        }
        let tag = expectedTag ?? ""
        let mKey = Self.memoryKey(trackURI: trackURI, sourceId: sourceId, sourceTag: tag)
        if let hit = memoryCache.object(forKey: mKey) {
            completion(hit)
            return
        }
        guard Self.isDiskCacheEnabled() else {
            completion(nil)
            return
        }

        let nowSec = Int64(Date().timeIntervalSince1970)
        ioQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var blobData: Data?
            if let manifestBlob = self.loadFromTrackManifestLocked(
                trackId: trackId,
                cacheSourceId: sourceId,
                expectedTag: expectedTag,
                nowSec: nowSec
            ) {
                blobData = manifestBlob
            } else {
                self.openDatabaseLocked()
                if let handle = self.db {
                    let sql = "SELECT payload, updated_at, source_tag FROM lyric_cache WHERE track_uri = ?1 AND source_id = ?2 LIMIT 1;"
                    var stmt: OpaquePointer?
                    if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                        defer { sqlite3_finalize(stmt) }
                        _ = trackURI.withCString { ptr in sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient) }
                        _ = sourceId.withCString { ptr in sqlite3_bind_text(stmt, 2, ptr, -1, sgSQLiteTransient) }
                        if sqlite3_step(stmt) == SQLITE_ROW {
                            let updatedAt = sqlite3_column_int64(stmt, 1)
                            if nowSec - updatedAt <= Self.defaultTTLSeconds {
                                let storedTag: String = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                                if expectedTag == nil || storedTag == tag {
                                    let byteCount = Int(sqlite3_column_bytes(stmt, 0))
                                    if byteCount > 0, let bytes = sqlite3_column_blob(stmt, 0) {
                                        blobData = Data(bytes: bytes, count: byteCount)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let decoded: SGSpicyLyricDocument?
            if let payload = blobData,
               let doc = try? JSONDecoder().decode(SGSpicyLyricDocument.self, from: payload) {
                self.memoryCache.setObject(doc, forKey: mKey, cost: payload.count)
                decoded = doc
            } else {
                decoded = nil
            }
            DispatchQueue.main.async {
                completion(decoded)
            }
        }
    }

    @objc(save:sourceTag:)
    public func save(_ document: SGSpicyLyricDocument, sourceTag: String?) {
        save(document, cacheSourceId: document.sourceId, sourceTag: sourceTag)
    }

    /// Saves a parsed lyric document under `cacheSourceId` (e.g., provider key "spicy" even when doc.sourceId is "apple_music").
    @objc(save:cacheSourceId:sourceTag:)
    public func save(_ document: SGSpicyLyricDocument, cacheSourceId: String, sourceTag: String?) {
        let trackURI = Self.canonicalTrackURI(document.trackURI)
        let trackId = Self.canonicalTrackID(document.trackURI)
        let slotKey = cacheSourceId.isEmpty ? document.sourceId : cacheSourceId
        guard !trackURI.isEmpty, !trackId.isEmpty, !slotKey.isEmpty else { return }

        let tag = sourceTag ?? ""
        let mKey = Self.memoryKey(trackURI: trackURI, sourceId: slotKey, sourceTag: tag)
        memoryCache.setObject(document, forKey: mKey, cost: max(2048, document.lines.count * 256))

        guard Self.isDiskCacheEnabled() else { return }
        let syncTypeRaw = Int32(document.syncType.rawValue)
        let mapper = document.mapperCredit
        let nowSec = Int64(Date().timeIntervalSince1970)

        ioQueue.async { [weak self] in
            guard let self else { return }
            guard let payload = try? JSONEncoder().encode(document) else { return }
            self.saveToTrackManifestLocked(
                trackId: trackId,
                document: document,
                cacheSourceId: slotKey,
                sourceTag: tag,
                payload: payload,
                nowSec: nowSec
            )

            self.openDatabaseLocked()
            if let handle = self.db {
                let sql = """
                    INSERT OR REPLACE INTO lyric_cache
                    (track_uri, source_id, sync_type, mapper_credit, source_tag, payload, updated_at)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);
                    """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                    defer { sqlite3_finalize(stmt) }
                    _ = trackURI.withCString { ptr in sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient) }
                    _ = slotKey.withCString { ptr in sqlite3_bind_text(stmt, 2, ptr, -1, sgSQLiteTransient) }
                    sqlite3_bind_int(stmt, 3, syncTypeRaw)
                    if let mapper, !mapper.isEmpty {
                        _ = mapper.withCString { ptr in sqlite3_bind_text(stmt, 4, ptr, -1, sgSQLiteTransient) }
                    } else {
                        sqlite3_bind_null(stmt, 4)
                    }
                    _ = tag.withCString { ptr in sqlite3_bind_text(stmt, 5, ptr, -1, sgSQLiteTransient) }
                    _ = payload.withUnsafeBytes { rawBuf in
                        sqlite3_bind_blob(stmt, 6, rawBuf.baseAddress, Int32(payload.count), sgSQLiteTransient)
                    }
                    sqlite3_bind_int64(stmt, 7, nowSec)
                    sqlite3_step(stmt)
                    sgTelemetryLyricsSQLiteOp()
                }
            }

            self.writesSincePrune += 1
            if self.writesSincePrune >= 24 {
                self.writesSincePrune = 0
                self.pruneIfNeededLocked()
            }
        }
    }

    // MARK: - 14-Day Instrumental Negative Cache & Per-Track Preferences (Overrides + Timing Offsets)

    @objc(isCachedInstrumentalForTrackURI:)
    public func isCachedInstrumental(forTrackURI rawTrack: String) -> Bool {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        guard !trackURI.isEmpty else { return false }
        let nowSec = Int64(Date().timeIntervalSince1970)
        let ts = metaState.withLock { $0.negativeInstrumentals[trackURI] }
        if let ts {
            return (nowSec - ts) <= Self.defaultTTLSeconds
        }
        return false
    }

    @objc(saveInstrumentalForTrackURI:)
    public func saveInstrumental(forTrackURI rawTrack: String) {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        guard !trackURI.isEmpty else { return }
        let nowSec = Int64(Date().timeIntervalSince1970)
        metaState.withLock { $0.negativeInstrumentals[trackURI] = nowSec }

        guard Self.isDiskCacheEnabled() else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.openDatabaseLocked()
            guard let handle = self.db else { return }
            let sql = "INSERT OR REPLACE INTO lyric_negative_cache (track_uri, kind, updated_at) VALUES (?1, 'instrumental', ?2);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                _ = trackURI.withCString { ptr in sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient) }
                sqlite3_bind_int64(stmt, 2, nowSec)
                sqlite3_step(stmt)
                sgTelemetryLyricsSQLiteOp()
            }
        }
    }

    @objc(clearInstrumentalForTrackURI:)
    public func clearInstrumental(forTrackURI rawTrack: String) {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        guard !trackURI.isEmpty else { return }
        metaState.withLock { _ = $0.negativeInstrumentals.removeValue(forKey: trackURI) }

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.openDatabaseLocked()
            guard let handle = self.db else { return }
            let sql = "DELETE FROM lyric_negative_cache WHERE track_uri = ?1;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                _ = trackURI.withCString { ptr in sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient) }
                sqlite3_step(stmt)
                sgTelemetryLyricsSQLiteOp()
            }
        }
    }

    @objc(providerOverrideForTrackURI:)
    public func providerOverride(forTrackURI rawTrack: String) -> String? {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        guard !trackURI.isEmpty else { return nil }
        let prov = metaState.withLock { $0.trackProviderOverrides[trackURI] }
        return (prov?.isEmpty == false) ? prov : nil
    }

    @objc(setProviderOverride:forTrackURI:)
    public func setProviderOverride(_ providerKey: String?, forTrackURI rawTrack: String) {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        guard !trackURI.isEmpty else { return }
        let cleanProv = providerKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedProv = (cleanProv?.isEmpty == false) ? cleanProv : nil

        let currentOffset: Int = metaState.withLock { state in
            if let storedProv {
                state.trackProviderOverrides[trackURI] = storedProv
            } else {
                state.trackProviderOverrides.removeValue(forKey: trackURI)
            }
            return state.trackOffsets[trackURI] ?? 0
        }

        persistTrackPreferenceAsync(trackURI: trackURI, providerOverride: storedProv, timingOffsetMs: currentOffset)
    }

    @objc(timingOffsetMsForTrackURI:)
    public func timingOffsetMs(forTrackURI rawTrack: String) -> Int {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        guard !trackURI.isEmpty else { return 0 }
        return metaState.withLock { $0.trackOffsets[trackURI] ?? 0 }
    }

    @objc(setTimingOffsetMs:forTrackURI:)
    public func setTimingOffsetMs(_ offsetMs: Int, forTrackURI rawTrack: String) {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        guard !trackURI.isEmpty else { return }
        let clamped = max(-5000, min(5000, offsetMs))

        let currentProv: String? = metaState.withLock { state in
            if clamped == 0 {
                state.trackOffsets.removeValue(forKey: trackURI)
            } else {
                state.trackOffsets[trackURI] = clamped
            }
            return state.trackProviderOverrides[trackURI]
        }

        persistTrackPreferenceAsync(trackURI: trackURI, providerOverride: currentProv, timingOffsetMs: clamped)
    }

    private func persistTrackPreferenceAsync(trackURI: String, providerOverride: String?, timingOffsetMs: Int) {
        let nowSec = Int64(Date().timeIntervalSince1970)
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.openDatabaseLocked()
            guard let handle = self.db else { return }
            if providerOverride == nil && timingOffsetMs == 0 {
                let delSQL = "DELETE FROM track_preferences WHERE track_uri = ?1;"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(handle, delSQL, -1, &stmt, nil) == SQLITE_OK, let stmt {
                    defer { sqlite3_finalize(stmt) }
                    _ = trackURI.withCString { ptr in sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient) }
                    sqlite3_step(stmt)
                    sgTelemetryLyricsSQLiteOp()
                }
                return
            }
            let sql = """
                INSERT OR REPLACE INTO track_preferences
                (track_uri, provider_override, timing_offset_ms, updated_at)
                VALUES (?1, ?2, ?3, ?4);
                """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                _ = trackURI.withCString { ptr in sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient) }
                if let providerOverride, !providerOverride.isEmpty {
                    _ = providerOverride.withCString { ptr in sqlite3_bind_text(stmt, 2, ptr, -1, sgSQLiteTransient) }
                } else {
                    sqlite3_bind_null(stmt, 2)
                }
                sqlite3_bind_int(stmt, 3, Int32(timingOffsetMs))
                sqlite3_bind_int64(stmt, 4, nowSec)
                sqlite3_step(stmt)
                sgTelemetryLyricsSQLiteOp()
            }
        }
    }

    /// Single-hop async inspection of per-track override, 14-day instrumental negative cache, and
    /// Tier-1 cached documents (checked in strict #1..#4 priority order so a #1 cache hit avoids
    /// firing any network requests for #2..#4 or the instrumental probe).
    @objc(inspectTier1CacheAsyncWithTrackURI:tier1Keys:expectedTag:localTag:bypassNegative:completion:)
    public func inspectTier1CacheAsync(
        trackURI rawTrack: String,
        tier1Keys: [String],
        expectedTag: String?,
        localTag: String?,
        bypassNegative: Bool,
        completion: @escaping (String?, Bool, Int, SGSpicyLyricDocument?) -> Void
    ) {
        let trackURI = Self.canonicalTrackURI(rawTrack)
        let trackId = Self.canonicalTrackID(rawTrack)
        guard !trackURI.isEmpty, !trackId.isEmpty else {
            DispatchQueue.main.async { completion(nil, false, -1, nil) }
            return
        }
        let nowSec = Int64(Date().timeIntervalSince1970)
        ioQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil, false, -1, nil) }
                return
            }
            self.openDatabaseLocked()

            let (overrideProv, negTs): (String?, Int64?) = self.metaState.withLock { state in
                (state.trackProviderOverrides[trackURI], state.negativeInstrumentals[trackURI])
            }

            let isNegInstrumental = !bypassNegative && (negTs.map { (nowSec - $0) <= Self.defaultTTLSeconds } ?? false)
            if isNegInstrumental && (overrideProv == nil || overrideProv?.isEmpty == true) {
                DispatchQueue.main.async {
                    completion(nil, true, -1, nil)
                }
                return
            }

            var bestIndex = -1
            var bestDoc: SGSpicyLyricDocument? = nil

            if Self.isDiskCacheEnabled() {
                for (idx, sourceId) in tier1Keys.enumerated() {
                    let isLocal = (sourceId == "local")
                    let tagForKey = isLocal ? (localTag ?? "") : (expectedTag ?? "")
                    if isLocal && tagForKey.isEmpty { continue }

                    let mKey = Self.memoryKey(trackURI: trackURI, sourceId: sourceId, sourceTag: tagForKey)
                    if let hit = self.memoryCache.object(forKey: mKey),
                       !SGSpicyLyricsParser.isBoilerplateDocument(hit) {
                        bestIndex = idx
                        bestDoc = hit
                        break
                    }

                    var blobData = self.loadFromTrackManifestLocked(
                        trackId: trackId,
                        cacheSourceId: sourceId,
                        expectedTag: tagForKey,
                        nowSec: nowSec
                    )
                    if blobData == nil, let handle = self.db {
                        let sql = "SELECT payload, updated_at, source_tag FROM lyric_cache WHERE track_uri = ?1 AND source_id = ?2 LIMIT 1;"
                        var stmt: OpaquePointer?
                        if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                            defer { sqlite3_finalize(stmt) }
                            _ = trackURI.withCString { ptr in sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient) }
                            _ = sourceId.withCString { ptr in sqlite3_bind_text(stmt, 2, ptr, -1, sgSQLiteTransient) }
                            if sqlite3_step(stmt) == SQLITE_ROW {
                                let updatedAt = sqlite3_column_int64(stmt, 1)
                                if nowSec - updatedAt <= Self.defaultTTLSeconds {
                                    let storedTag: String = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                                    if storedTag == tagForKey {
                                        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
                                        if byteCount > 0, let bytes = sqlite3_column_blob(stmt, 0) {
                                            blobData = Data(bytes: bytes, count: byteCount)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if let payload = blobData,
                       let doc = try? JSONDecoder().decode(SGSpicyLyricDocument.self, from: payload),
                       !SGSpicyLyricsParser.isBoilerplateDocument(doc) {
                        self.memoryCache.setObject(doc, forKey: mKey, cost: payload.count)
                        bestIndex = idx
                        bestDoc = doc
                        break
                    }
                }
            }

            DispatchQueue.main.async {
                completion((overrideProv?.isEmpty == false) ? overrideProv : nil, isNegInstrumental, bestIndex, bestDoc)
            }
        }
    }

    // MARK: - Lightweight LRU & Size Management

    private static func directorySizeBytes(at url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in en {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += UInt64(max(0, vals.fileSize ?? 0))
        }
        return total
    }

    private func pruneIfNeededLocked() {
        // 1. Prune SQLite table count
        if let handle = db {
            let sql = """
                DELETE FROM lyric_cache
                WHERE rowid IN (
                    SELECT rowid FROM lyric_cache
                    ORDER BY updated_at DESC
                    LIMIT -1 OFFSET \(Self.maxSQLiteRows)
                );
                """
            sqlite3_exec(handle, sql, nil, nil, nil)
        }

        // 2. LRU prune Documents/PrismCache/tracks/ by lastAccessedAt + disk budget
        let fm = FileManager.default
        let tracksRoot = Self.tracksRootURL()
        guard let trackDirs = try? fm.contentsOfDirectory(
            at: tracksRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct TrackEntry {
            let url: URL
            let bytes: UInt64
            let lastAccessedAt: Int64
        }

        var entries: [TrackEntry] = []
        entries.reserveCapacity(trackDirs.count)
        var totalBytes: UInt64 = 0

        for dirURL in trackDirs {
            let isDir = (try? dirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let size = Self.directorySizeBytes(at: dirURL)
            totalBytes += size

            var accessed: Int64 = 0
            let manifestURL = dirURL.appendingPathComponent("manifest.json", isDirectory: false)
            if let data = try? Data(contentsOf: manifestURL, options: [.mappedIfSafe]),
               let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
               let num = obj["lastAccessedAt"] as? NSNumber {
                accessed = num.int64Value
            }
            if accessed <= 0 {
                let mtime = (try? dirURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                accessed = Int64(mtime.timeIntervalSince1970)
            }
            entries.append(TrackEntry(url: dirURL, bytes: size, lastAccessedAt: accessed))
        }

        guard entries.count > Self.maxTracksOnDisk || totalBytes > Self.maxDiskBytes else { return }

        // Oldest lastAccessedAt first
        entries.sort { $0.lastAccessedAt < $1.lastAccessedAt }
        var remainingCount = entries.count
        var remainingBytes = totalBytes

        for item in entries {
            if remainingCount <= Self.maxTracksOnDisk && remainingBytes <= Self.pruneTargetBytes {
                break
            }
            try? fm.removeItem(at: item.url)
            remainingCount -= 1
            remainingBytes = remainingBytes > item.bytes ? (remainingBytes - item.bytes) : 0
        }
    }

    @objc public func diskUsageBytes() -> UInt64 {
        var total: UInt64 = 0
        ioQueue.sync {
            let fm = FileManager.default
            total += Self.directorySizeBytes(at: Self.prismCacheRootURL())
            total += Self.directorySizeBytes(at: Self.lyricsHTTPCacheURL())
            let dbBase = Self.legacyDatabaseURL()
            for suffix in ["", "-wal", "-shm"] {
                let p = dbBase.path + suffix
                if let attrs = try? fm.attributesOfItem(atPath: p),
                   let size = attrs[.size] as? NSNumber {
                    total += size.uint64Value
                }
            }
        }
        return total
    }

    @objc public func formattedDiskUsage() -> String {
        let bytes = diskUsageBytes()
        if bytes == 0 { return "Empty" }
        return ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    @objc public func prepareForClear() {
        memoryCache.removeAllObjects()
        ioQueue.sync {
            closeDatabaseLocked()
        }
    }

    @objc public func clearAll() {
        memoryCache.removeAllObjects()
        let (preservedOffsets, preservedOverrides): ([String: Int], [String: String]) = metaState.withLock { state in
            state.negativeInstrumentals.removeAll()
            return (state.trackOffsets, state.trackProviderOverrides)
        }

        ioQueue.sync {
            closeDatabaseLocked()
            let fm = FileManager.default
            let base = Self.legacyDatabaseURL()
            for suffix in ["", "-wal", "-shm"] {
                let p = URL(fileURLWithPath: base.path + suffix)
                try? fm.removeItem(at: p)
            }
            try? fm.removeItem(at: Self.tracksRootURL())
            try? fm.removeItem(at: Self.lyricsHTTPCacheURL())
            ensurePrismCacheRootLocked()
            openDatabaseLocked()

            // Restore user's saved per-track timing offsets and manual provider overrides.
            if let handle = db {
                let nowSec = Int64(Date().timeIntervalSince1970)
                let allURIs = Set(preservedOffsets.keys).union(preservedOverrides.keys)
                let sql = """
                    INSERT OR REPLACE INTO track_preferences
                    (track_uri, provider_override, timing_offset_ms, updated_at)
                    VALUES (?1, ?2, ?3, ?4);
                    """
                for uri in allURIs {
                    let prov = preservedOverrides[uri]
                    let off = preservedOffsets[uri] ?? 0
                    if prov == nil && off == 0 { continue }
                    var stmt: OpaquePointer?
                    if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                        defer { sqlite3_finalize(stmt) }
                        _ = uri.withCString { ptr in sqlite3_bind_text(stmt, 1, ptr, -1, sgSQLiteTransient) }
                        if let prov, !prov.isEmpty {
                            _ = prov.withCString { ptr in sqlite3_bind_text(stmt, 2, ptr, -1, sgSQLiteTransient) }
                        } else {
                            sqlite3_bind_null(stmt, 2)
                        }
                        sqlite3_bind_int(stmt, 3, Int32(off))
                        sqlite3_bind_int64(stmt, 4, nowSec)
                        sqlite3_step(stmt)
                    }
                }
            }
        }
    }
}

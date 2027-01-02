import Foundation
import SQLite3

/// What this phone has put into Photos: one row per synced photo.
/// Rebuildable from the album itself (XMP tag in every file) after a reinstall.
struct SyncedRow: Equatable {
    var photoID: String
    var recipeHash: String
    /// The size that was asked for (what the server's set is compared with).
    var variant: String
    var assetID: String
    var bytes: Int
    var syncedAt: Date
    /// The like both libraries last agreed on; nil: never compared. Whichever side differs
    /// from it is the one that changed.
    var liked: Bool? = nil
}

final class SyncStore: @unchecked Sendable {
    static let shared: SyncStore = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return SyncStore(path: dir.appendingPathComponent("sync.sqlite").path)
    }()
    private var db: OpaquePointer?
    private let lock = NSLock()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) {
        sqlite3_open(path, &db)
        sqlite3_busy_timeout(db, 3000)
        let cols = "asset_id TEXT NOT NULL, bytes INTEGER NOT NULL DEFAULT 0, synced_at REAL NOT NULL"
        exec("""
        CREATE TABLE IF NOT EXISTS synced (
            photo_id TEXT PRIMARY KEY, recipe_hash TEXT NOT NULL, variant TEXT NOT NULL, \(cols));
        CREATE TABLE IF NOT EXISTS failures (photo_id TEXT PRIMARY KEY, count INTEGER NOT NULL, last_error TEXT, at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS intents (
            photo_id TEXT PRIMARY KEY, recipe_hash TEXT NOT NULL, variant TEXT NOT NULL, \(cols));
        CREATE TABLE IF NOT EXISTS trash (
            photo_id TEXT NOT NULL, recipe_hash TEXT NOT NULL, variant TEXT NOT NULL,
            asset_id TEXT PRIMARY KEY, bytes INTEGER NOT NULL DEFAULT 0, synced_at REAL NOT NULL,
            asked INTEGER NOT NULL DEFAULT 0);
        """)
        // Before 0.10 a lost connection counted against every photo left, and three strikes
        // was forever: those counts say nothing about the photos.
        var version = 0
        query("PRAGMA user_version", []) { version = Int(sqlite3_column_int($0, 0)) }
        if version < 1 { exec("DELETE FROM failures; PRAGMA user_version = 1;") }
        // 0.15: likes; and replaced copies whose deletion was turned down once stayed in Photos
        // next to the new version for good: those are offered once more.
        if version < 2 {
            for t in ["synced", "intents", "trash"] { exec("ALTER TABLE \(t) ADD COLUMN liked INTEGER") }
            exec("""
            UPDATE trash SET asked = 0 WHERE photo_id IN (SELECT photo_id FROM synced);
            PRAGMA user_version = 2;
            """)
        }
        exec("""
        CREATE TABLE IF NOT EXISTS foreign_assets (asset_id TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS declined (photo_id TEXT PRIMARY KEY, recipe_hash TEXT NOT NULL);
        """)
    }

    deinit { sqlite3_close(db) }

    // MARK: SQLite (call with the lock held, or from init)

    private func exec(_ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }

    private func query(_ sql: String, _ args: [Any], _ each: (OpaquePointer?) -> Void = { _ in }) {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        for (n, a) in args.enumerated() {
            let i = Int32(n + 1)
            switch a {
            case let v as String: sqlite3_bind_text(st, i, v, -1, transient)
            case let v as Int: sqlite3_bind_int64(st, i, Int64(v))
            case let v as Double: sqlite3_bind_double(st, i, v)
            default: sqlite3_bind_null(st, i)
            }
        }
        while sqlite3_step(st) == SQLITE_ROW { each(st) }
    }

    private func col(_ st: OpaquePointer?, _ i: Int32) -> String {
        sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
    }

    private static let cols = "photo_id, recipe_hash, variant, asset_id, bytes, synced_at, liked"

    private func rows(_ table: String, _ tail: String = "") -> [SyncedRow] {
        var out: [SyncedRow] = []
        query("SELECT \(Self.cols) FROM \(table) \(tail)", []) { st in
            out.append(SyncedRow(photoID: col(st, 0), recipeHash: col(st, 1), variant: col(st, 2), assetID: col(st, 3),
                                 bytes: Int(sqlite3_column_int64(st, 4)),
                                 syncedAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 5)),
                                 liked: sqlite3_column_type(st, 6) == SQLITE_NULL ? nil : sqlite3_column_int(st, 6) == 1))
        }
        return out
    }

    private func put(_ table: String, _ r: SyncedRow) {
        query("INSERT OR REPLACE INTO \(table)(\(Self.cols)) VALUES(?,?,?,?,?,?,?)",
              [r.photoID, r.recipeHash, r.variant, r.assetID, r.bytes, r.syncedAt.timeIntervalSince1970, r.liked.map { $0 ? 1 : 0 } as Any])
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private func transaction(_ body: () -> Void) {
        locked { exec("BEGIN IMMEDIATE"); body(); exec("COMMIT") }
    }

    // MARK: what is in Photos

    func all() -> [String: SyncedRow] {
        locked { Dictionary(rows("synced").map { ($0.photoID, $0) }, uniquingKeysWith: { a, _ in a }) }
    }

    /// Written while Photos is creating the asset, so a crash right after can't leave a
    /// copy nobody knows about (and a second one next time).
    func intend(_ r: SyncedRow) { locked { put("intents", r) } }
    func intents() -> [SyncedRow] { locked { rows("intents") } }
    func dropIntent(_ photoID: String) { locked { query("DELETE FROM intents WHERE photo_id = ?", [photoID]) } }

    /// The asset exists. Whatever the photo had before becomes an old copy to clear.
    func commit(_ r: SyncedRow) {
        transaction {
            for old in rows("synced") where old.photoID == r.photoID && old.assetID != r.assetID { put("trash", old) }
            put("synced", r)
            query("DELETE FROM trash WHERE asset_id = ?", [r.assetID])
            query("DELETE FROM intents WHERE photo_id = ?", [r.photoID])
            query("DELETE FROM failures WHERE photo_id = ?", [r.photoID])
            query("DELETE FROM declined WHERE photo_id = ?", [r.photoID])
        }
    }

    /// Both libraries have the same like now.
    func agree(_ liked: Bool, _ photoIDs: [String]) {
        transaction { for p in photoIDs { query("UPDATE synced SET liked = ? WHERE photo_id = ?", [liked ? 1 : 0, p]) } }
    }

    // MARK: photos in the album that aren't ours (no tag): looked at once

    func foreign() -> Set<String> {
        locked { var out = Set<String>(); query("SELECT asset_id FROM foreign_assets", []) { out.insert(col($0, 0)) }; return out }
    }
    func noteForeign(_ assetID: String) { locked { query("INSERT OR IGNORE INTO foreign_assets VALUES(?)", [assetID]) } }
    func forgetForeign() { locked { exec("DELETE FROM foreign_assets") } }

    // MARK: new versions the user didn't let replace the old one

    func declined() -> [String: String] {
        locked { var out: [String: String] = [:]; query("SELECT photo_id, recipe_hash FROM declined", []) { out[col($0, 0)] = col($0, 1) }; return out }
    }
    func decline(_ photoID: String, _ hash: String) { locked { query("INSERT OR REPLACE INTO declined VALUES(?,?)", [photoID, hash]) } }

    func remove(_ photoID: String) { locked { query("DELETE FROM synced WHERE photo_id = ?", [photoID]) } }

    func removeAll() { locked { exec("DELETE FROM synced; DELETE FROM failures; DELETE FROM intents; DELETE FROM trash; DELETE FROM foreign_assets; DELETE FROM declined;") } }

    // MARK: old copies waiting to be deleted (iOS asks the user, who may say no)

    func trash() -> [SyncedRow] { locked { rows("trash") } }
    func unaskedTrash() -> [SyncedRow] { locked { rows("trash", "WHERE asked = 0") } }

    /// A second copy of a photo that is in Photos already.
    func noteCopy(_ r: SyncedRow) { locked { put("trash", r) } }

    func moveToTrash(_ r: SyncedRow) {
        transaction { put("trash", r); query("DELETE FROM synced WHERE photo_id = ?", [r.photoID]) }
    }

    func markAsked(_ assetIDs: [String]) {
        transaction { for a in assetIDs { query("UPDATE trash SET asked = 1 WHERE asset_id = ?", [a]) } }
    }

    func forgetTrash(_ assetIDs: [String]) {
        transaction { for a in assetIDs { query("DELETE FROM trash WHERE asset_id = ?", [a]) } }
    }

    // MARK: failures

    func noteFailure(_ photoID: String, _ error: String) {
        locked {
            query("INSERT INTO failures(photo_id, count, last_error, at) VALUES(?,1,?,?) ON CONFLICT(photo_id) DO UPDATE SET count=count+1, last_error=excluded.last_error, at=excluded.at",
                  [photoID, error, Date().timeIntervalSince1970])
        }
    }

    func failures() -> [String: SyncFailure] {
        locked {
            var out: [String: SyncFailure] = [:]
            query("SELECT photo_id, count, last_error, at FROM failures", []) { st in
                let id = col(st, 0)
                out[id] = SyncFailure(id: id, name: id, error: col(st, 2), count: Int(sqlite3_column_int(st, 1)),
                                      at: Date(timeIntervalSince1970: sqlite3_column_double(st, 3)))
            }
            return out
        }
    }
}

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

    private static let cols = "photo_id, recipe_hash, variant, asset_id, bytes, synced_at"

    private func rows(_ table: String, _ tail: String = "") -> [SyncedRow] {
        var out: [SyncedRow] = []
        query("SELECT \(Self.cols) FROM \(table) \(tail)", []) { st in
            out.append(SyncedRow(photoID: col(st, 0), recipeHash: col(st, 1), variant: col(st, 2), assetID: col(st, 3),
                                 bytes: Int(sqlite3_column_int64(st, 4)),
                                 syncedAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 5))))
        }
        return out
    }

    private func put(_ table: String, _ r: SyncedRow) {
        query("INSERT OR REPLACE INTO \(table)(\(Self.cols)) VALUES(?,?,?,?,?,?)",
              [r.photoID, r.recipeHash, r.variant, r.assetID, r.bytes, r.syncedAt.timeIntervalSince1970])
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
        }
    }

    func remove(_ photoID: String) { locked { query("DELETE FROM synced WHERE photo_id = ?", [photoID]) } }

    func removeAll() { locked { exec("DELETE FROM synced; DELETE FROM failures; DELETE FROM intents; DELETE FROM trash;") } }

    // MARK: old copies waiting to be deleted (iOS asks the user, who may say no)

    func trash() -> [SyncedRow] { locked { rows("trash") } }
    func unaskedTrash() -> [SyncedRow] { locked { rows("trash", "WHERE asked = 0") } }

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

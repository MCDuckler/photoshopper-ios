import Foundation
import SQLite3

/// The library copy on disk. Only what changed is written. A file from another version is
/// thrown away: the server has it all.
final class LibraryDB: @unchecked Sendable {
    private static let version = 1
    private var db: OpaquePointer?
    private let lock = NSLock()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func standard() -> LibraryDB {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("library", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if os(iOS)
        var d = dir
        var v = URLResourceValues()
        v.isExcludedFromBackup = true      // it can always be fetched again
        try? d.setResourceValues(v)
        #endif
        return LibraryDB(path: dir.appendingPathComponent("library.sqlite").path)
    }

    init(path: String) {
        sqlite3_open(path, &db)
        sqlite3_busy_timeout(db, 3000)
        exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;")
        var have = 0
        query("PRAGMA user_version") { have = Int(sqlite3_column_int($0, 0)) }
        if have != Self.version {
            exec("DROP TABLE IF EXISTS photos; DROP TABLE IF EXISTS meta; DROP TABLE IF EXISTS members; PRAGMA user_version = \(Self.version);")
        }
        exec("""
        CREATE TABLE IF NOT EXISTS photos (
            id TEXT PRIMARY KEY, filename TEXT, w INTEGER, h INTEGER, capture_dt TEXT, rating INTEGER NOT NULL,
            has_edit INTEGER NOT NULL, edited_at REAL, camera TEXT, favorite INTEGER, hidden INTEGER, deleted_at REAL,
            film TEXT, lens TEXT, focal_mm REAL, fnumber REAL, exposure TEXT, iso INTEGER, caption TEXT, keywords TEXT, folder TEXT
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS members (album_id INTEGER PRIMARY KEY, ids TEXT NOT NULL);
        """)
    }

    deinit { sqlite3_close(db) }

    // MARK: SQLite (with the lock held, or from init)

    @discardableResult private func exec(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }

    private func query(_ sql: String, _ each: (OpaquePointer?) -> Void) {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        while sqlite3_step(st) == SQLITE_ROW { each(st) }
    }

    /// Runs `sql` once per row of values. False if any failed.
    private func run(_ sql: String, _ rows: [[Any?]]) -> Bool {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        for row in rows {
            sqlite3_reset(st)
            for (n, a) in row.enumerated() {
                let i = Int32(n + 1)
                switch a {
                case let v as String: sqlite3_bind_text(st, i, v, -1, transient)
                case let v as Bool: sqlite3_bind_int64(st, i, v ? 1 : 0)
                case let v as Int: sqlite3_bind_int64(st, i, Int64(v))
                case let v as Double: sqlite3_bind_double(st, i, v)
                default: sqlite3_bind_null(st, i)
                }
            }
            guard sqlite3_step(st) == SQLITE_DONE else { return false }
        }
        return true
    }

    // MARK: reading

    /// nil: there is none, or it wasn't finished.
    func load() -> (copy: LibraryCopy, savedAt: Double)? {
        lock.lock(); defer { lock.unlock() }
        var meta: [String: String] = [:]
        query("SELECT k, v FROM meta") { meta[Self.text($0, 0) ?? ""] = Self.text($0, 1) }
        guard let seq = meta["seq"].flatMap(Int.init), let saved = meta["saved_at"].flatMap(Double.init) else { return nil }
        var items: [PhotoItem] = []
        query("SELECT COUNT(*) FROM photos") { items.reserveCapacity(Int(sqlite3_column_int64($0, 0))) }
        // cameras, lenses and folders repeat thousands of times: one string each
        var known: [String: String] = [:]
        func same(_ s: String?) -> String? {
            guard let s else { return nil }
            if let k = known[s] { return k }
            known[s] = s
            return s
        }
        let json = JSONDecoder()
        query("""
              SELECT id, filename, w, h, capture_dt, rating, has_edit, edited_at, camera, favorite, hidden, deleted_at,
                     film, lens, focal_mm, fnumber, exposure, iso, caption, keywords, folder FROM photos
              """) { s in
            items.append(PhotoItem(
                id: Self.text(s, 0) ?? "", filename: Self.text(s, 1), w: Self.int(s, 2), h: Self.int(s, 3), capture_dt: Self.text(s, 4),
                rating: Self.int(s, 5) ?? 0, has_edit: Self.int(s, 6) == 1, edited_at: Self.real(s, 7), camera: same(Self.text(s, 8)),
                favorite: Self.int(s, 9).map { $0 == 1 }, hidden: Self.int(s, 10).map { $0 == 1 }, deleted_at: Self.real(s, 11),
                film: same(Self.text(s, 12)), lens: same(Self.text(s, 13)), focal_mm: Self.real(s, 14), fnumber: Self.real(s, 15),
                exposure: same(Self.text(s, 16)), iso: Self.int(s, 17), caption: Self.text(s, 18),
                keywords: Self.text(s, 19).flatMap { try? json.decode([String].self, from: Data($0.utf8)) },
                kind: "raw", folder: same(Self.text(s, 20))))
        }
        var c = LibraryCopy(items: items)
        c.seq = seq
        c.library = meta["library"].flatMap(Int.init) ?? 0
        c.root = meta["root"] ?? ""
        c.albums = meta["albums"].flatMap { try? json.decode([Album].self, from: Data($0.utf8)) } ?? []
        c.phone = Set((meta["phone"] ?? "").split(separator: ",").map(String.init))
        query("SELECT album_id, ids FROM members") { s in
            c.members[Int(sqlite3_column_int64(s, 0))] = (Self.text(s, 1) ?? "").split(separator: ",").map(String.init)
        }
        c.complete = true
        return (c, saved)
    }

    private static func text(_ s: OpaquePointer?, _ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }
    private static func int(_ s: OpaquePointer?, _ i: Int32) -> Int? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(s, i)) }
    private static func real(_ s: OpaquePointer?, _ i: Int32) -> Double? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : sqlite3_column_double(s, i) }

    // MARK: writing

    /// Brings the file to `copy`: all of it, or just the touched photos. All or nothing.
    @discardableResult
    func save(_ copy: LibraryCopy, _ touched: LibraryCopy.Touched?, savedAt: Double = Date().timeIntervalSince1970) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard copy.complete, exec("BEGIN IMMEDIATE") else { return false }
        var ok = true
        let photos: [PhotoItem]
        if let touched {
            photos = touched.saved.compactMap { copy[$0] }
            ok = run("DELETE FROM photos WHERE id = ?", touched.removed.map { [$0] })
        } else {
            photos = copy.items
            ok = exec("DELETE FROM photos")
        }
        let json = JSONEncoder()
        func text<T: Encodable>(_ v: T) -> String { (try? json.encode(v)).map { String(decoding: $0, as: UTF8.self) } ?? "[]" }
        ok = ok && run("INSERT OR REPLACE INTO photos VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", photos.map { p in
            [p.id, p.filename, p.w, p.h, p.capture_dt, p.rating, p.has_edit, p.edited_at, p.camera, p.favorite, p.hidden, p.deleted_at,
             p.film, p.lens, p.focal_mm, p.fnumber, p.exposure, p.iso, p.caption, (p.keywords ?? []).isEmpty ? nil : text(p.keywords), p.folder]
        })
        var meta = [["seq", String(copy.seq)], ["library", String(copy.library)], ["root", copy.root], ["saved_at", String(savedAt)]]
        if touched?.lists ?? true {
            ok = ok && exec("DELETE FROM members")
            ok = ok && run("INSERT INTO members VALUES(?,?)", copy.members.map { [$0.key, $0.value.joined(separator: ",")] })
            meta += [["albums", text(copy.albums)], ["phone", copy.phone.sorted().joined(separator: ",")]]
        }
        ok = ok && run("INSERT OR REPLACE INTO meta VALUES(?,?)", meta)
        if ok { ok = exec("COMMIT") }
        if !ok { exec("ROLLBACK") }
        return ok
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        exec("DELETE FROM photos; DELETE FROM members; DELETE FROM meta;")
    }
}

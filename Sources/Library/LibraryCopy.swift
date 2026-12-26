import Foundation

/// One row of the server's change log.
struct ChangeRow: Decodable {
    let seq: Int
    var ts: Double?
    let kind: String
    let photo_id: String?
    let album_id: Int?
    let payload: JSONValue?
    var origin: String?
}

struct ChangePage: Decodable { let items: [ChangeRow]; let head: Int; let more: Bool }

/// The RAW library's list as this phone holds it: every RAW (hidden, rejected and deleted ones
/// too, so each filter works without the server), the albums and who is in them. Plain data:
/// `LibraryStore` keeps it up to date, `LibraryDB` on disk.
struct LibraryCopy {
    /// Newest first.
    private(set) var items: [PhotoItem] = []
    private var at: [String: Int] = [:]
    /// The change log up to here is in.
    var seq = 0
    /// Which library this is a copy of (the server's id for it).
    var library = 0
    /// The camera folder on the computer.
    var root = ""
    var albums: [Album] = []
    /// Everyone in an album, JPEGs too, in the album's order.
    var members: [Int: [String]] = [:]
    /// Selected for this phone.
    var phone: Set<String> = []
    /// The whole list is here (not just the first pages of the first load).
    var complete = false
    /// Changes made on this phone that the server may not have told back yet.
    private var held: [String: Held] = [:]

    private struct Held { var rating: Int?; var favorite: Bool?; var hidden: Bool?; var ts: Double; var until: Double }

    init() {}

    /// `sorted`: they already are newest first.
    init(items: [PhotoItem], sorted: Bool = false) {
        self.items = sorted ? items : items.sorted(by: PhotoItem.newer)
        reindex()
    }

    private mutating func reindex() {
        at = Dictionary(minimumCapacity: items.count)
        for i in items.indices { at[items[i].id] = i }
    }

    subscript(id: String) -> PhotoItem? { at[id].map { items[$0] } }

    // MARK: changing

    /// What to write to disk after a change.
    struct Touched {
        var saved: Set<String> = []
        var removed: Set<String> = []
        /// The albums, their members or the phone's selection.
        var lists = false
        var isEmpty: Bool { saved.isEmpty && removed.isEmpty && !lists }
        static let lists = Touched(lists: true)
        mutating func add(_ o: Touched) {
            saved.formUnion(o.saved); removed.subtract(o.saved)
            removed.formUnion(o.removed); saved.subtract(o.removed)
            lists = lists || o.lists
        }
    }

    /// Changes fields that don't move a photo in time.
    @discardableResult
    mutating func change<S: Sequence>(_ ids: S, _ f: (inout PhotoItem) -> Void) -> Touched where S.Element == String {
        var t = Touched()
        for id in ids {
            guard let i = at[id] else { continue }
            f(&items[i])
            t.saved.insert(id)
        }
        return t
    }

    /// Rows from the server: new, changed, or no longer ours.
    @discardableResult
    mutating func put(_ rows: [PhotoItem], now: Double = Date().timeIntervalSince1970) -> Touched {
        var t = Touched()
        var fresh: [PhotoItem] = []
        var moved = false
        for row in rows {
            guard row.isOurs else {
                if at[row.id] != nil { t.removed.insert(row.id) }
                continue
            }
            var p = row.kept(root: root)
            hold(&p, now: now)
            t.saved.insert(p.id)
            if let i = at[p.id] {
                if items[i].capture_dt != p.capture_dt { moved = true }
                items[i] = p
            } else { fresh.append(p) }
        }
        if !t.removed.isEmpty { items.removeAll { t.removed.contains($0.id) } }
        if !fresh.isEmpty || moved {
            // a page of the first load goes at the end as it comes
            let inOrder = !moved && zip(fresh, fresh.dropFirst()).allSatisfy { PhotoItem.newer($0, $1) }
                && (items.last.map { l in fresh.first.map { PhotoItem.newer(l, $0) } ?? true } ?? true)
            let start = items.count
            items += fresh
            if inOrder && t.removed.isEmpty {
                for i in start..<items.count { at[items[i].id] = i }
                return t
            }
            items.sort(by: PhotoItem.newer)
        }
        if !fresh.isEmpty || moved || !t.removed.isEmpty { reindex() }
        return t
    }

    @discardableResult
    mutating func remove(_ ids: Set<String>) -> Touched {
        let have = ids.filter { at[$0] != nil }
        guard !have.isEmpty else { return Touched() }
        items.removeAll { have.contains($0.id) }
        reindex()
        return Touched(removed: have)
    }

    /// Where the camera folder lies: the server tells that only to its own computer, but it names
    /// the folders below it, and the photos come with their whole path. Until this is called
    /// (`root` is empty) their folders are whole paths.
    mutating func findRoot(_ names: [String]) {
        let known = Set(names)
        var dirs: [String: Int] = [:]
        for p in items { if let f = p.folder { dirs[f, default: 0] += 1 } }
        // every folder says which place would give it one of the names; the real one suits most
        var votes: [String: Int] = [:]
        for d in dirs.keys {
            for cut in d.indices where d[cut] == "/" && known.contains(String(d[d.index(after: cut)...])) {
                votes[String(d[..<cut]), default: 0] += 1
            }
        }
        if known.contains("") { for d in dirs.keys { votes[d, default: 0] += 1 } }
        guard let best = votes.max(by: { ($0.value, $1.key.count) < ($1.value, $0.key.count) })?.key else {
            root = "/"      // no folders to show
            for i in items.indices { items[i].folder = nil }
            return
        }
        root = "/" + best
        for i in items.indices {
            guard let f = items[i].folder else { continue }
            items[i].folder = f == best ? "" : f.hasPrefix(best + "/") ? String(f.dropFirst(best.count + 1)) : nil
        }
    }

    // MARK: this phone's own changes

    /// Changed here a moment ago: until the server has surely heard of it, what it sends is older.
    mutating func hold(_ ids: [String], rating: Int? = nil, favorite: Bool? = nil, hidden: Bool? = nil,
                       ts: Double, now: Double = Date().timeIntervalSince1970) {
        for id in ids where at[id] != nil || !complete {
            var h = held[id] ?? Held(ts: ts, until: 0)
            if let rating { h.rating = rating }
            if let favorite { h.favorite = favorite }
            if let hidden { h.hidden = hidden }
            h.ts = max(h.ts, ts)
            h.until = now + 60
            held[id] = h
        }
    }

    mutating func letGo(_ ids: [String]) { for id in ids { held[id] = nil } }

    private mutating func hold(_ p: inout PhotoItem, now: Double) {
        guard let h = held[p.id] else { return }
        guard h.until > now else { held[p.id] = nil; return }
        if let r = h.rating { p.rating = r }
        if let f = h.favorite { p.favorite = f }
        if let x = h.hidden { p.hidden = x }
    }

    // MARK: the change log

    struct Followup {
        /// Photos to fetch: new here, or changed in ways the row doesn't spell out.
        var fetch: Set<String> = []
        var touched = Touched()
        /// Albums whose members changed; the list of albums itself.
        var members: Set<Int> = []
        var albums = false
        var phone = false
    }

    /// Applies rows, oldest first (more than once does no harm). A photo that isn't here and isn't
    /// new is a JPEG or a video: none of this app's business. `own`: this phone's id in the log.
    mutating func apply(_ rows: [ChangeRow], own: String = "") -> Followup {
        var out = Followup()
        var gone: Set<String> = []
        for r in rows {
            switch r.kind {
            case "album_add", "album_remove", "album_order":
                if let a = r.album_id { out.members.insert(a) }
                out.albums = true
                continue
            case "album", "album_delete":
                out.albums = true
                continue
            case "sync_add", "sync_remove":
                out.phone = true
                continue
            default: break
            }
            guard let id = r.photo_id else { continue }
            switch r.kind {
            case "photo_add", "photo_back", "photo_update", "restore":
                gone.remove(id)
                out.fetch.insert(id)
            case "photo_missing", "photo_remove":
                out.fetch.remove(id)
                gone.insert(id)
            default:
                guard at[id] != nil else { continue }
                // what we changed ourselves is here already; someone else's newer change wins over it
                if let h = held[id], ["rating", "flag"].contains(r.kind) {
                    if r.origin == own || (r.ts ?? 0) <= h.ts { continue }
                    held[id] = nil
                }
                switch r.kind {
                case "rating":
                    if let v = r.payload?["rating"]?.double { out.touched.add(change([id]) { $0.rating = Int(v) }) }
                case "flag":
                    let f = r.payload?["favorite"]?.bool, h = r.payload?["hidden"]?.bool
                    out.touched.add(change([id]) { if let f { $0.favorite = f }; if let h { $0.hidden = h } })
                case "trash":
                    let t = r.payload?["deleted_at"]?.double ?? r.ts
                    out.touched.add(change([id]) { $0.deleted_at = t })
                case "edit", "edit_delete", "meta":
                    out.fetch.insert(id)
                default: break
                }
            }
        }
        out.touched.add(remove(gone))
        out.fetch.subtract(gone)
        return out
    }

    // MARK: albums

    /// Photos put into or taken out of an album here.
    mutating func file(_ album: Int, _ ids: [String], added: Bool) {
        var m = members[album] ?? []
        if added {
            var have = Set(m)
            m += ids.filter { have.insert($0).inserted }
        } else {
            let out = Set(ids)
            m.removeAll { out.contains($0) }
        }
        let by = m.count - (members[album]?.count ?? 0)
        members[album] = m
        if let i = albums.firstIndex(where: { $0.id == album }) { albums[i].count = max(0, albums[i].count + by) }
    }

    /// RAWs to see in each album.
    func albumCounts() -> [Int: Int] {
        members.mapValues { $0.reduce(0) { n, id in n + (at[id].map { shows(items[$0]) ? 1 : 0 } ?? 0) } }
    }

    /// Folders that hold RAWs, each with everything below it: what opening it shows.
    func folders() -> [Folder] {
        var own: [String: Int] = [:]
        for p in items where shows(p) { if let f = p.folder { own[f, default: 0] += 1 } }
        var all: [String: Int] = [:]
        for (f, n) in own {
            var path = f
            while true {
                all[path, default: 0] += n
                guard !path.isEmpty else { break }
                path = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
            }
        }
        return own.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { Folder(path: $0, count: all[$0] ?? 0) }
    }

    /// Seen without a filter: not hidden, deleted or rejected.
    private func shows(_ p: PhotoItem) -> Bool { p.rating >= 0 && p.deleted_at == nil && p.hidden != true }

    // MARK: asking

    /// The photos of a place, filtered, searched and in order.
    func list(_ scope: Scope, _ filter: RatingFilter = .any, _ sort: SortOrder = .newest, _ search: LibrarySearch = LibrarySearch()) -> [PhotoItem] {
        let words = search.isEmpty ? nil : search.matcher()
        let ok: (PhotoItem) -> Bool = { p in filter.admits(p.rating) && scope.admits(p) && (words?(p) ?? true) }
        let found: [PhotoItem]
        switch scope {
        case .album(let id, _):
            let m = members[id] ?? []
            // an order made by hand is the album's own; else by date like everywhere
            if albums.first(where: { $0.id == id })?.order_mode == "manual" {
                return m.compactMap { self[$0] }.filter(ok)
            }
            found = m.compactMap { at[$0] }.sorted().map { items[$0] }.filter(ok)
        case .phone:
            found = phone.compactMap { at[$0] }.sorted().map { items[$0] }.filter(ok)
        default:
            found = items.filter(ok)
        }
        switch sort {
        case .newest: return found
        case .oldest: return found.reversed()
        case .name:
            // the server compares without case; the lowered names are made once
            var named: [(name: String, photo: PhotoItem)] = found.map { p in (p.filename?.lowercased() ?? "", p) }
            named.sort { a, b in a.name == b.name ? a.photo.id < b.photo.id : a.name < b.name }
            return named.map(\.photo)
        }
    }

    /// Its order was made by hand, so months don't head it.
    func byHand(_ scope: Scope) -> Bool {
        guard case .album(let id, _) = scope else { return false }
        return albums.first { $0.id == id }?.order_mode == "manual"
    }
}

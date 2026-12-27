import XCTest

private func photo(_ id: String, _ dt: String?, rating: Int = 0, kind: String = "raw", pair: String? = nil, path: String? = nil, hidden: Bool = false) -> PhotoItem {
    PhotoItem(id: id, filename: id.uppercased() + ".ARW", w: 6000, h: 4000, capture_dt: dt, rating: rating, has_edit: false, edited_at: nil,
              camera: "ILCE-7M3", favorite: false, hidden: hidden, deleted_at: nil, film: nil, lens: "35mm", focal_mm: 35, fnumber: 1.8,
              exposure: "1/200", iso: 100, caption: nil, keywords: nil, kind: kind, pair_id: pair, path: path ?? "/lib/2026/day/\(id).arw")
}

private func row(_ seq: Int, _ kind: String, _ photo: String? = nil, album: Int? = nil, _ payload: [String: JSONValue] = [:], ts: Double = 0, origin: String? = nil) -> ChangeRow {
    ChangeRow(seq: seq, ts: ts, kind: kind, photo_id: photo, album_id: album, payload: .object(payload), origin: origin)
}

/// A server with a change log. Every write goes through `log`.
private final class FakeLibrary: LibraryRemote, @unchecked Sendable {
    var id = 7
    var all: [String: PhotoItem] = [:]
    var log: [ChangeRow] = []
    var albumRows: [Album] = []
    var inAlbum: [Int: [String]] = [:]
    var phone: Set<String> = []
    var online = true
    var calls: [String] = []
    var pageSize = 2
    var onPage: (() -> Void)?

    func add(_ p: PhotoItem) { all[p.id] = p; record("photo_add", p.id) }
    func record(_ kind: String, _ photo: String? = nil, album: Int? = nil, _ payload: [String: JSONValue] = [:], ts: Double = 1e12, origin: String? = nil) {
        log.append(row((log.last?.seq ?? 0) + 1, kind, photo, album: album, payload, ts: ts, origin: origin))
    }
    private let lock = NSLock()
    /// (albums and members are asked for side by side)
    private func line(_ c: String) throws { lock.lock(); calls.append(c); lock.unlock(); if !online { throw URLError(.notConnectedToInternet) } }

    func libraryID() async throws -> Int { try line("id"); return id }
    var root = "/lib"
    func folders() async throws -> [Folder] {
        try line("folders")
        var n: [String: Int] = [:]
        for p in all.values {
            guard let path = p.path, path.hasPrefix(root + "/") else { continue }
            n[path.dropFirst(root.count + 1).split(separator: "/").dropLast().joined(separator: "/"), default: 0] += 1
        }
        return n.map { Folder(path: $0.key, count: $0.value) }
    }
    func photos(query: String, cursor: String?) async throws -> PhotoPage {
        try line("photos")
        let deleted = query.contains("deleted=only")
        let list = all.values.filter { $0.kind == "raw" && ($0.deleted_at != nil) == deleted }.sorted(by: PhotoItem.newer)
        let from = cursor.flatMap(Int.init) ?? 0, to = min(list.count, from + pageSize)
        let page = PhotoPage(next_cursor: to < list.count ? String(to) : nil, items: Array(list[from..<to]))
        onPage?()
        return page
    }
    func items(_ ids: [String]) async throws -> [PhotoItem] { try line("items \(ids.count)"); return ids.compactMap { all[$0] } }
    func changes(since: Int, limit: Int) async throws -> ChangePage {
        try line("changes")
        let rows = log.filter { $0.seq > since }
        return ChangePage(items: Array(rows.prefix(limit)), head: log.last?.seq ?? 0, more: rows.count > limit)
    }
    func albums() async throws -> [Album] { try line("albums"); return albumRows.map { var a = $0; a.count = inAlbum[a.id]?.count ?? 0; return a } }
    func members(_ album: Int) async throws -> [String] { try line("members"); return inAlbum[album] ?? [] }
    func phoneIDs() async throws -> Set<String> { try line("phone"); return phone }
}

private func album(_ id: Int, _ name: String, _ mode: String = "date") -> Album { Album(id: id, name: name, count: 0, published: 0, order_mode: mode) }

@MainActor
final class LibraryCopyTests: XCTestCase {
    private func file() -> String { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite").path }

    private func server() -> FakeLibrary {
        let s = FakeLibrary()
        s.add(photo("a", "2026:06:14 10:00:00", rating: 3))
        s.add(photo("b", "2026:06:14 09:00:00"))
        s.add(photo("c", "2026:05:01 09:00:00", rating: -1))
        s.add(photo("d", "2025:01:01 09:00:00", path: "/lib/2025/trip/d.arw"))
        s.add(photo("e", nil, path: "/lib/e.arw", hidden: true))
        s.add(photo("j", "2026:06:14 09:00:00", kind: "image", path: "/lib/2025/web/j.jpg"))
        s.albumRows = [album(1, "Mixed"), album(2, "Only JPEG"), album(3, "Empty"), album(4, "By hand", "manual")]
        s.inAlbum = [1: ["d", "j", "c", "a"], 2: ["j"], 3: [], 4: ["d", "a", "b"]]
        return s
    }

    private func ids(_ s: LibraryStore, _ scope: Scope, _ f: RatingFilter = .any, _ o: SortOrder = .newest) -> [String] { s.copy.list(scope, f, o).map(\.id) }

    func testFirstLoadCountsOnlyRAW() async {
        let s = server(), store = LibraryStore(db: LibraryDB(path: file()))
        await store.sync(s)
        XCTAssertNil(store.error)
        XCTAssertEqual(store.state, .ready)
        XCTAssertEqual(ids(store, .all), ["a", "b", "d"])
        XCTAssertEqual(ids(store, .all, .rejected), ["c"])
        XCTAssertEqual(ids(store, .hidden), ["e"])
        XCTAssertEqual(ids(store, .all, .any, .oldest), ["d", "b", "a"])
        XCTAssertEqual(ids(store, .album(1, "")), ["a", "d"])
        XCTAssertEqual(ids(store, .album(4, "")), ["d", "a", "b"], "an order made by hand stays")
        // the album with only a JPEG is left out, the empty one is there to be filled
        XCTAssertEqual(store.albums.map(\.id), [1, 3, 4])
        XCTAssertEqual(store.count(store.albums[0]), 2)
        let tree = store.copy.folderTree()
        XCTAssertEqual(tree.children(of: "").map(\.path), ["2026", "2025"])
        XCTAssertEqual(tree.children(of: "2025").map { [$0.name, "\($0.count)", "\($0.own)"] }, [["trip", "1", "1"]])
        XCTAssertEqual(tree["2026"].map { [$0.count, $0.own] }, [2, 0])
        XCTAssertEqual(tree[""]?.count, 3)
        XCTAssertEqual(tree.search("RIP").map(\.path), ["2025/trip"])
        XCTAssertEqual(ids(store, .folder("2025")), ["d"])
        XCTAssertEqual(ids(store, .folder("202")), [])
    }

    func testFindsTheCameraFolder() async {
        func folders(_ root: String, _ paths: [String]) async -> [String] {
            let s = FakeLibrary()
            s.root = root
            for (i, p) in paths.enumerated() { s.add(photo("p\(i)", nil, path: p)) }
            let store = LibraryStore(db: LibraryDB(path: file()))
            await store.sync(s)
            XCTAssertEqual(store.copy.root, root)
            // what comes later is filed the same way
            s.add(photo("later", nil, path: root + "/new/x.arw"))
            await store.sync(s)
            XCTAssertEqual(store.copy["later"]?.folder, "new")
            return (0..<paths.count).map { store.copy["p\($0)"]?.folder ?? "-" }
        }
        var got = await folders("/home/me/Pictures", ["/home/me/Pictures/a/b/1.arw", "/home/me/Pictures/b/1.arw", "/home/me/Pictures/1.arw", "/mnt/disk/b/1.arw"])
        XCTAssertEqual(got, ["a/b", "b", "", "-"], "another disk's photos have no folder here")
        got = await folders("/home/me/Pictures", ["/home/me/Pictures/1.arw", "/home/me/Pictures/2.arw"])
        XCTAssertEqual(got, ["", ""])
        got = await folders("/p", ["/p/2026/x/1.arw"])
        XCTAssertEqual(got, ["2026/x"])
    }

    func testOpensFromDiskWithoutAServerAndThenOnlyAsksForChanges() async {
        let s = server(), path = file()
        let first = LibraryStore(db: LibraryDB(path: path))
        await first.sync(s)
        await first.written()

        s.online = false
        let store = LibraryStore(db: LibraryDB(path: path))
        await store.sync(s)
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.state, .ready)
        XCTAssertEqual(ids(store, .all), ["a", "b", "d"])
        XCTAssertEqual(store.count(store.albums[0]), 2)
        XCTAssertEqual(store.copy["a"], first.copy["a"])

        s.online = true
        s.calls = []
        s.all["b"]?.rating = 5
        s.record("rating", "b", ["rating": .number(5)])
        s.record("rating", "j", ["rating": .number(5)])      // a JPEG: not ours
        s.add(photo("n", "2026:07:01 09:00:00"))
        s.all["d"] = nil
        s.record("photo_remove", "d")
        s.inAlbum[2] = ["j", "n"]
        s.record("album_add", "n", album: 2)
        await store.sync(s)
        XCTAssertNil(store.error)
        XCTAssertEqual(ids(store, .all), ["n", "a", "b"])
        XCTAssertEqual(store.copy["b"]?.rating, 5)
        XCTAssertEqual(store.albums.map(\.id), [1, 2, 3, 4], "it holds a RAW now")
        XCTAssertFalse(s.calls.contains("photos"), "no full list again: \(s.calls)")
        XCTAssertTrue(s.calls.contains("items 1"))

        await store.written()
        let again = LibraryDB(path: path).load()!.copy
        XCTAssertEqual(again.items, store.copy.items)
        XCTAssertEqual(again.seq, store.copy.seq)
        XCTAssertEqual(again.members, store.copy.members)
    }

    func testChangesDuringTheFirstLoadAreNotLost() async {
        let s = server(), store = LibraryStore(db: LibraryDB(path: file()))
        var once = false
        s.onPage = { [s] in
            guard !once else { return }
            once = true
            s.all["a"]?.rating = 1
            s.record("rating", "a", ["rating": .number(1)])
            s.add(photo("z", "2027:01:01 00:00:00"))
        }
        await store.sync(s)
        XCTAssertEqual(ids(store, .all).first, "z")
        XCTAssertEqual(store.copy["a"]?.rating, 1)
    }

    func testOwnRatingIsNotUndoneByOlderNews() async {
        let s = server(), store = LibraryStore(db: LibraryDB(path: file()))
        store.own = "me"
        await store.sync(s)
        store.rate(["a"], 3)
        store.rate(["a"], 5)
        // the server has only told back the first of the two
        s.all["a"]?.rating = 3
        s.record("rating", "a", ["rating": .number(3)], origin: "me")
        s.record("photo_update", "a")
        await store.sync(s)
        XCTAssertEqual(store.copy["a"]?.rating, 5)
        // made elsewhere, later: that wins
        s.all["a"]?.rating = 1
        s.record("rating", "a", ["rating": .number(1)], ts: 2e12, origin: "desk")
        await store.sync(s)
        XCTAssertEqual(store.copy["a"]?.rating, 1)
    }

    func testRatingWaitingToBeSentSurvivesARestart() async {
        let s = server(), path = file()
        let first = LibraryStore(db: LibraryDB(path: path))
        await first.sync(s)
        await first.written()
        let store = LibraryStore(db: LibraryDB(path: path))
        store.unsent = { [(["b"], 4, Date().timeIntervalSince1970)] }
        s.record("photo_update", "b")
        await store.sync(s)
        XCTAssertEqual(store.copy["b"]?.rating, 4)
    }

    func testTrashAndAlbumsHereAtOnce() async {
        let s = server(), store = LibraryStore(db: LibraryDB(path: file()))
        await store.sync(s)
        store.deleted(["a"], at: 5)
        XCTAssertEqual(ids(store, .deleted), ["a"])
        XCTAssertEqual(store.count(store.copy.albums[0]), 1)
        store.file(3, ["b", "b"], added: true)
        XCTAssertEqual(ids(store, .album(3, "")), ["b"])
        store.file(3, ["b"], added: false)
        XCTAssertEqual(store.copy.albums[2].count, 0)
    }

    func testAnotherLibraryStartsOver() async {
        let s = server(), path = file()
        let store = LibraryStore(db: LibraryDB(path: path))
        await store.sync(s)
        let other = FakeLibrary()
        other.id = 8
        other.add(photo("x", "2026:06:14 10:00:00"))
        await store.sync(other, verify: true)
        XCTAssertEqual(ids(store, .all), ["x"])
        XCTAssertTrue(store.albums.isEmpty)
    }

    func testALogPutBackStartsOver() async {
        let s = server(), store = LibraryStore(db: LibraryDB(path: file()))
        await store.sync(s)
        s.log = [row(1, "photo_add", "a")]       // the library was restored from a backup
        s.all = ["a": s.all["a"]!]
        await store.sync(s)
        XCTAssertNil(store.error)
        XCTAssertEqual(ids(store, .all), ["a"])
        XCTAssertEqual(store.copy.seq, 1)
        XCTAssertEqual(store.state, .ready)
    }

    func testAlbumCards() async {
        let s = server()
        s.albumRows[0].cover_id = "d"
        s.albumRows[2].pinned = true
        s.albumRows.append(Album(id: 5, name: "Old", count: 0, published: 0, cover_id: "j"))
        s.inAlbum[5] = ["d", "j"]
        let store = LibraryStore(db: LibraryDB(path: file()))
        await store.sync(s)
        let cards = store.copy.albumCards()
        XCTAssertEqual(cards.map(\.album.name), ["Mixed", "Empty", "By hand", "Old"], "without the one that holds only a JPEG")
        XCTAssertEqual(cards.map(\.count), [2, 0, 3, 1])
        XCTAssertEqual(cards.map { $0.cover?.id }, ["d", nil, "d", "d"], "a JPEG is no cover here")
        let shelves = AlbumShelf.shelves(cards)
        XCTAssertEqual(shelves.map(\.title), ["Pinned", "2026", "2025"])
        XCTAssertEqual(shelves[1].cards.map(\.album.name), ["By hand", "Mixed"], "same newest photo: by name")
        XCTAssertEqual(AlbumShelf.shelves(cards, search: " mix ").map(\.title), ["2026"])
        XCTAssertEqual(AlbumShelf.shelves(cards.filter { $0.album.pinned != true } + [AlbumCard(album: album(9, "New"), count: 0, cover: nil, latest: nil)]).last?.title, "Empty")
    }

    func testDaysToSort() async {
        let s = server(), store = LibraryStore(db: LibraryDB(path: file()))
        await store.sync(s)
        // a (★3) and b on 14 June, c rejected on its own day, d unrated, e hidden
        var days = store.copy.sortDays()
        XCTAssertEqual(days.map(\.key), ["2026:06:14", "2025:01:01"])
        XCTAssertEqual(days.map { [$0.left, $0.total] }, [[1, 2], [1, 1]])
        XCTAssertEqual(days.map(\.cover.id), ["b", "d"])
        XCTAssertEqual(days[0].album, "By hand")
        XCTAssertEqual(days[0].done, 0.5)
        store.rate(["b"], -1)
        days = store.copy.sortDays()
        XCTAssertEqual(days.map(\.key), ["2025:01:01"])
    }

    func testSearchAndFilters() async {
        let s = server(), store = LibraryStore(db: LibraryDB(path: file()))
        await store.sync(s)
        XCTAssertEqual(store.copy.list(.all, .any, .newest, LibrarySearch(text: "b.arw 35MM")).map(\.id), ["b"])
        XCTAssertEqual(store.copy.list(.all, .three).map(\.id), ["a"])
        XCTAssertEqual(store.copy.list(.all, .unrated, .name).map(\.id), ["b", "d"])
    }
}

final class PeriodTests: XCTestCase {
    private let list = [photo("a", "2026:06:14 10:00:00"), photo("b", "2026:06:14 09:00:00", rating: 4), photo("c", "2026:06:02 09:00:00", rating: 4),
                        photo("d", "2025:06:30 09:00:00"), photo("e", "2025:03:01 09:00:00"), photo("f", nil)]

    func testRuns() {
        XCTAssertEqual(Period.of(list, Period.day).map(\.key), ["2026:06:14", "2026:06:02", "2025:06:30", "2025:03:01", ""])
        let months = Period.of(list, Period.month)
        XCTAssertEqual(months.map(\.count), [3, 1, 1, 1])
        XCTAssertEqual(months[0].cover.id, "b", "the best rated, the first of equals")
        XCTAssertEqual(Period.of(list, Period.year).map(\.key), ["2026", "2025", ""])
        // in any other order every month still comes up once
        XCTAssertEqual(Period.of([list[0], list[3], list[1]], Period.month).map(\.count), [2, 1])
    }

    func testNames() {
        let now = ISO8601DateFormatter().date(from: "2026-12-27T12:00:00Z")!
        XCTAssertEqual(Period.name("2026:06:14", now: now), "Sunday, 14 June")
        XCTAssertEqual(Period.name("2014:01:01", now: now), "Wednesday, 1 January 2014")
        XCTAssertEqual(Period.name("2025:06", now: now), "June 2025")
        XCTAssertEqual(Period.name("2025", now: now), "2025")
        XCTAssertEqual(Period.name("", now: now), "Undated")
        XCTAssertEqual(Period.name("2025:00:00", now: now), "2025")
    }

    func testSearch() {
        let m = Period.of(list, Period.month)
        func find(_ s: String) -> [String] { Period.search(s, months: m).map(\.key) }
        XCTAssertEqual(find("june"), ["2026:06", "2025:06"])
        XCTAssertEqual(find("Jun 2025"), ["2025:06"])
        XCTAssertEqual(find("2025 mar"), ["2025:03"])
        XCTAssertEqual(find("ma"), [])
        XCTAssertEqual(find("mars"), [])
        XCTAssertEqual(find("3 june"), [])
        XCTAssertEqual(find("2025 2026"), [])
        XCTAssertEqual(Period.search("2026", months: m), [Period(key: "2026", count: 3, cover: list[1])])
    }
}

final class GridLayoutTests: XCTestCase {
    func testJumpsAndYears() {
        let keys = [("2026:06:14", 300), ("2026:05:01", 300), ("2025:12:31", 5), ("2024:01:01", 400), ("", 3)]
        let g = GridLayout(aspects: Array(repeating: 1.5, count: 1008), keys: keys, width: 375, target: 120, lead: 100)
        XCTAssertEqual(g.sections[0].top, 100)
        XCTAssertEqual(g.section(for: "2026:06"), 0)
        XCTAssertEqual(g.section(for: "2026:05"), 1)
        XCTAssertEqual(g.section(for: "2025"), 2)
        XCTAssertEqual(g.section(for: "2025:07"), 3, "no photo then: the next older one")
        XCTAssertEqual(g.section(for: "2020"), 4)
        let up = GridLayout(aspects: Array(repeating: 1.5, count: 9), keys: [("2024:01:01", 3), ("2026:01:01", 6)], width: 375, target: 120)
        XCTAssertEqual(up.section(for: "2025"), 1)
        let y = g.years(track: 500, scroll: g.height - 600)
        XCTAssertEqual(y.map(\.year), ["2026", "2025"], "2024 begins too close below 2025")
        XCTAssertTrue(y.allSatisfy { $0.y >= 0 && $0.y <= 500 })
        XCTAssertEqual(GridLayout(aspects: [], keys: [], width: 375, target: 120, lead: 80).height, 80)
        XCTAssertNil(GridLayout(aspects: [], keys: [], width: 375, target: 120).section(for: "2026"))
    }

    func testRowsFillTheWidthInOrder() {
        let a: [CGFloat] = (0..<500).map { [1.5, 0.67, 1.5, 1.78, 1, 8, 0][$0 % 7] }
        let g = GridLayout(aspects: a, keys: [("2026:06", 200), ("2026:05", 1), ("2026:04", 299)], width: 375, target: 120)
        XCTAssertEqual(g.count, 500)
        XCTAssertEqual(g.sections.map(\.items), [0..<200, 200..<201, 201..<500])
        var end = 0
        for r in g.rows {
            XCTAssertEqual(r.items.lowerBound, end); end = r.items.upperBound
            let last = g.frame(end - 1)
            XCTAssertLessThanOrEqual(last.maxX, 363.01)
            XCTAssertGreaterThan(last.width, 0)
            for i in r.items.dropFirst() { XCTAssertEqual(g.frame(i).minX, g.frame(i - 1).maxX + 6, accuracy: 0.01) }
        }
        // every full row ends at the right edge
        for s in g.sections { for r in g.rows[s.rows].dropLast() { XCTAssertEqual(g.frame(r.items.upperBound - 1).maxX, 363, accuracy: 0.01) } }
    }

    func testFindsPlaces() {
        let g = GridLayout(aspects: Array(repeating: 1.5, count: 1000), keys: [("a", 400), ("b", 600)], width: 375, target: 120)
        let f = g.frame(777)
        XCTAssertEqual(g.item(at: CGPoint(x: f.midX, y: f.midY)), 777)
        XCTAssertNil(g.item(at: CGPoint(x: 1, y: f.midY)))
        XCTAssertEqual(g.section(of: 399), 0)
        XCTAssertEqual(g.section(of: 400), 1)
        let r = g.rows(from: f.minY + 1, to: f.minY + 2)
        XCTAssertEqual(r.count, 1)
        XCTAssertTrue(g.rows[r.lowerBound].items.contains(777))
        XCTAssertEqual(g.sections(from: 0, to: g.height).count, 2)
        XCTAssertEqual(GridLayout(aspects: [], keys: [], width: 375, target: 120).height, 0)
    }
}

import Foundation
import Combine

/// What the copy needs from the server.
protocol LibraryRemote: Sendable {
    /// Which library it serves (0: it doesn't say).
    func libraryID() async throws -> Int
    /// The library's folders, named from the camera folder.
    func folders() async throws -> [Folder]
    func photos(query: String, cursor: String?) async throws -> PhotoPage
    func items(_ ids: [String]) async throws -> [PhotoItem]
    func changes(since: Int, limit: Int) async throws -> ChangePage
    func albums() async throws -> [Album]
    func members(_ album: Int) async throws -> [String]
    func phoneIDs() async throws -> Set<String>
}

/// Holds the library copy: opens it from disk at once, then brings it up to date with what
/// changed on the server since. Everything that lists photos reads from here, so it works
/// without a connection and filters without asking anyone.
@MainActor
final class LibraryStore: ObservableObject {
    enum State: Equatable {
        case closed
        /// The first load: this many photos so far.
        case loading(Int)
        case ready
    }

    @Published private(set) var state = State.closed
    /// Why the last update failed; nil after one that worked.
    @Published private(set) var error: String?
    @Published private(set) var syncedAt: Date?
    /// The copy changed: lists rebuild.
    let changed = PassthroughSubject<Void, Never>()
    private(set) var copy = LibraryCopy()
    /// RAWs to see per album.
    private(set) var counts: [Int: Int] = [:]
    /// … and per person.
    private(set) var personCounts: [Int: Int] = [:]
    private var people = PeopleIndex()

    /// Set by the app: what this phone calls itself, and its changes not sent yet.
    var own = ""
    var unsent: () -> [(ids: [String], rating: Int, ts: Double)] = { [] }
    var unsentFlags: () -> [(ids: [String], favorite: Bool?, hidden: Bool?, ts: Double)] = { [] }

    private let db: LibraryDB
    private var opening: Task<Void, Never>?
    private var running: Task<Void, Never>?
    private var again = false
    /// Ask the server which library it is before trusting its change log.
    private var verify = true
    private var writes: Task<Void, Never>?

    /// The server keeps its change log for 90 days: an older copy can't catch up.
    private static let tooOld: Double = 80 * 86400

    init(db: LibraryDB) { self.db = db }

    // MARK: reading

    func count(_ a: Album) -> Int? { copy.complete ? counts[a.id] ?? 0 : nil }

    func count(_ p: Person) -> Int? { copy.complete ? personCounts[p.id] ?? 0 : nil }

    func setPeople(_ p: PeopleIndex) {
        people = p
        tell()
    }

    /// Albums worth listing here: those with RAWs, and empty ones (to fill).
    var albums: [Album] { copy.complete ? copy.albums.filter { (counts[$0.id] ?? 0) > 0 || $0.count == 0 } : copy.albums }

    // MARK: opening

    /// The copy from disk. Quick, and only the first call does it.
    func open() async {
        if let opening { return await opening.value }
        let t = Task { [db] in
            let got = await Task.detached(priority: .userInitiated) { db.load() }.value
            guard let got else { return }
            if Date().timeIntervalSince1970 - got.savedAt < Self.tooOld {
                self.copy = got.copy
                self.syncedAt = Date(timeIntervalSince1970: got.savedAt)
                self.holdUnsent()
                self.state = .ready
                self.tell()
            }
        }
        opening = t
        await t.value
    }

    private func tell() {
        copy.people = people        // the copy may be a new one
        counts = copy.albumCounts()
        personCounts = copy.peopleCounts()
        changed.send(())
    }

    // MARK: keeping up

    /// Brings the copy up to date. Calls during a run end after one more round.
    /// `verify`: the server may be another one than last time (a launch, a new route).
    func sync(_ remote: LibraryRemote, verify: Bool = false) async {
        if verify { self.verify = true }
        if let running {
            again = true
            return await running.value
        }
        let t = Task {
            await self.open()
            repeat {
                self.again = false
                do {
                    try await self.round(remote)
                    self.error = nil
                } catch is CancellationError {
                } catch { self.error = error.localizedDescription }
            } while self.again
            self.running = nil
        }
        running = t
        await t.value
    }

    private func round(_ remote: LibraryRemote) async throws {
        if verify || !copy.complete {
            let id = try await remote.libraryID()
            if copy.complete && id != copy.library { copy = LibraryCopy(); state = .loading(0); tell() }
            verify = false
            if !copy.complete { try await load(remote, id: id) }
        }
        try await catchUp(remote)
    }

    /// The whole list. The first pages show as they come.
    private func load(_ remote: LibraryRemote, id: Int) async throws {
        if state != .ready { state = .loading(copy.items.count) }
        let show = state != .ready
        var new = LibraryCopy()
        new.library = id
        // first where the log stands, then the list: what changes meanwhile is caught up after
        new.seq = try await remote.changes(since: 1 << 52, limit: 1).head
        async let albums = remote.albums()
        async let phone = remote.phoneIDs()
        async let folders = remote.folders()
        for part in ["kinds=raw&hidden=include&include_rejected=true", "kinds=raw&hidden=include&include_rejected=true&deleted=only"] {
            var cursor: String?
            repeat {
                let page = try await remote.photos(query: part, cursor: cursor)
                holdUnsent(&new)
                new.put(page.items)
                cursor = page.next_cursor
                if show {
                    // marks made on photos already here, while the rest still loads
                    for (id, r) in early { new.change([id]) { $0.rating = r } }
                    copy = new
                    state = .loading(new.items.count)
                    tell()
                }
            } while cursor != nil
        }
        new.findRoot(try await folders.map(\.path))
        new.albums = try await albums
        new.phone = try await phone
        try await loadMembers(remote, new.albums.map(\.id)) { new.members[$0] = $1 }
        for (id, r) in early { new.change([id]) { $0.rating = r } }
        early = [:]
        new.complete = true
        copy = new
        state = .ready
        syncedAt = Date()
        tell()
        save(nil)
    }

    /// Ratings made here during the first load.
    private var early: [String: Int] = [:]

    private func loadMembers(_ remote: LibraryRemote, _ ids: [Int], _ got: (Int, [String]) -> Void) async throws {
        for start in stride(from: 0, to: ids.count, by: 6) {
            try await withThrowingTaskGroup(of: (Int, [String]).self) { g in
                for id in ids[start..<min(ids.count, start + 6)] {
                    g.addTask { (id, try await remote.members(id)) }
                }
                for try await (id, m) in g { got(id, m) }
            }
        }
    }

    private func catchUp(_ remote: LibraryRemote) async throws {
        var more = true
        while more {
            let page = try await remote.changes(since: copy.seq, limit: 2000)
            if page.head < copy.seq {       // the server's log was put back: start over
                copy.complete = false
                again = true
                return
            }
            holdUnsent()
            let f = copy.apply(page.items, own: own)
            var touched = f.touched
            if !f.touched.isEmpty { tell() }
            if !f.fetch.isEmpty {
                let ids = Array(f.fetch).sorted()
                for start in stride(from: 0, to: ids.count, by: 500) {
                    let part = Array(ids[start..<min(ids.count, start + 500)])
                    let rows = try await remote.items(part)
                    holdUnsent()
                    var t = copy.put(rows)
                    // asked for but not there: gone meanwhile
                    t.add(copy.remove(Set(part).subtracting(rows.map(\.id))))
                    touched.add(t)
                }
            }
            if f.phone { copy.phone = try await remote.phoneIDs() }
            if f.albums { try await loadAlbumList(remote, also: f.members) }
            touched.lists = f.phone || f.albums
            let news = !touched.isEmpty
            // not `head`: that may count a change made after these rows were read
            copy.seq = max(copy.seq, page.items.last?.seq ?? 0)
            syncedAt = Date()
            if news { tell() }
            save(touched)
            more = page.more
        }
    }

    /// The albums, and the members of those that changed.
    private func loadAlbumList(_ remote: LibraryRemote, also: Set<Int> = []) async throws {
        let list = try await remote.albums()
        let old = Dictionary(copy.albums.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let stale = list.filter { a in
            also.contains(a.id) || copy.members[a.id]?.count != a.count || old[a.id]?.order_mode != a.order_mode
        }
        var got: [Int: [String]] = [:]
        try await loadMembers(remote, stale.map(\.id)) { got[$0] = $1 }
        copy.albums = list
        let there = Set(list.map(\.id))
        copy.members = copy.members.merging(got) { $1 }.filter { there.contains($0.key) }
    }

    /// Just the albums (a screen about them opens).
    func refreshAlbums(_ remote: LibraryRemote) async {
        await open()
        guard copy.complete, (try? await loadAlbumList(remote)) != nil else { return }
        tell()
        save(.lists)
    }

    private func holdUnsent() { holdUnsent(&copy) }
    private func holdUnsent(_ c: inout LibraryCopy) {
        for u in unsent() { c.hold(u.ids, rating: u.rating, ts: u.ts) }
        for u in unsentFlags() { c.hold(u.ids, favorite: u.favorite, hidden: u.hidden, ts: u.ts) }
    }

    /// Written off the main thread, one after the other, the newest state last.
    private func save(_ touched: LibraryCopy.Touched?) {
        guard copy.complete else { return }
        let c = copy, before = writes
        writes = Task.detached(priority: .utility) { [db] in
            await before?.value
            db.save(c, touched)
        }
    }

    func written() async { await writes?.value }

    // MARK: changes made on this phone

    private func mine(_ t: LibraryCopy.Touched) {
        tell()
        save(t)
    }

    func rate(_ ids: [String], _ rating: Int, ts: Double = Date().timeIntervalSince1970) {
        copy.hold(ids, rating: rating, ts: ts)
        if !copy.complete { for id in ids { early[id] = rating } }
        mine(copy.change(ids) { $0.rating = rating })
    }

    func flag(_ ids: [String], favorite: Bool?, hidden: Bool?) {
        copy.hold(ids, favorite: favorite, hidden: hidden, ts: Date().timeIntervalSince1970)
        mine(copy.change(ids) { if let favorite { $0.favorite = favorite }; if let hidden { $0.hidden = hidden } })
    }

    func edited(_ id: String, _ has: Bool, _ at: Double) {
        mine(copy.change([id]) { $0.has_edit = has; $0.edited_at = has ? at : nil })
    }

    func deleted(_ ids: [String], at: Double?) { mine(copy.change(ids) { $0.deleted_at = at }) }

    func forget(_ ids: [String]) { mine(copy.remove(Set(ids))) }

    /// The server sent these photos as they are now.
    func put(_ rows: [PhotoItem]) { mine(copy.put(rows)) }

    /// The server didn't take a change made here (something newer was there): its word counts.
    func ask(_ ids: [String], _ remote: LibraryRemote) async {
        copy.letGo(ids)
        for start in stride(from: 0, to: ids.count, by: 500) {
            guard let rows = try? await remote.items(Array(ids[start..<min(ids.count, start + 500)])) else { return }
            put(rows)
        }
    }

    func file(_ album: Int, _ ids: [String], added: Bool) {
        copy.file(album, ids, added: added)
        mine(.lists)
    }

    func setPhone(_ ids: [String], on: Bool) {
        if on { copy.phone.formUnion(ids) } else { copy.phone.subtract(ids) }
        mine(.lists)
    }

    func addAlbum(_ a: Album) {
        guard !copy.albums.contains(where: { $0.id == a.id }) else { return }
        copy.albums.append(a)
        copy.members[a.id] = []
        mine(.lists)
    }

    func setOrder(_ album: Int, _ mode: String?, members: [String]) {
        guard let i = copy.albums.firstIndex(where: { $0.id == album }) else { return }
        guard copy.albums[i].order_mode != mode || copy.members[album] != members else { return }
        copy.albums[i].order_mode = mode
        copy.albums[i].count = members.count
        copy.members[album] = members
        mine(.lists)
    }
}

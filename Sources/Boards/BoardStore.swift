import Foundation
import Combine

/// What to open: a free board, an album's own board, or a feed (kept as a board).
enum BoardTarget: Hashable, Identifiable {
    case board(Int, String)
    case album(Int, String)
    case feed(Int, String)

    var id: String { key }
    /// Names the board's files and settings on this phone.
    var key: String {
        switch self {
        case .board(let id, _): return "b\(id)"
        case .album(let id, _): return "a\(id)"
        case .feed(let id, _): return "f\(id)"
        }
    }
    var title: String {
        switch self { case .board(_, let n), .album(_, let n), .feed(_, let n): return n }
    }
}

extension BoardInfo {
    var target: BoardTarget { album_id.map { .album($0, name) } ?? .board(id, name) }
}

struct BoardOpsResult: Decodable {
    struct Problem: Decodable { let id: String?; let error: String? }
    let applied: [String]
    let stale: [String]
    let errors: [Problem]
}

/// An album's order as the server keeps it.
struct AlbumOrder: Decodable { let order_mode: String?; let members: [String] }

extension API {
    private func body(_ o: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8) }

    func boards() async throws -> [BoardInfo] {
        struct R: Decodable { let items: [BoardInfo] }
        let (d, _) = try await send(request("/api/boards"))
        return try JSONDecoder().decode(R.self, from: d).items
    }

    /// The board's JSON (kept as data too: the cache and the items' write times come from it).
    func boardData(_ t: BoardTarget) async throws -> Data {
        switch t {
        case .board(let id, _), .feed(let id, _): return try await send(request("/api/boards/\(id)", timeout: 30)).0
        case .album(let id, _): return try await send(request("/api/albums/\(id)/board", timeout: 30)).0
        }
    }

    func createBoard(_ name: String) async throws -> BoardDoc {
        let (d, _) = try await send(request("/api/boards", method: "POST", body: body(["name": name])))
        return try JSONDecoder().decode(BoardDoc.self, from: d)
    }

    func patchBoard(_ id: Int, name: String? = nil, bg: String? = nil) async throws {
        var o: [String: Any] = [:]
        if let name { o["name"] = name }
        if let bg { o["bg"] = bg }
        _ = try await send(request("/api/boards/\(id)", method: "PATCH", body: body(o)))
    }

    func deleteBoard(_ id: Int) async throws {
        _ = try await send(request("/api/boards/\(id)", method: "DELETE"))
    }

    func boardOps(_ id: Int, _ writes: [BoardWrite]) async throws -> BoardOpsResult {
        let b = JSONValue.object(["ops": .array(writes.map(\.op))]).data
        let (d, _) = try await send(request("/api/boards/\(id)/ops", method: "POST", body: b, timeout: 60))
        return try JSONDecoder().decode(BoardOpsResult.self, from: d)
    }

    func albumOrder(_ id: Int) async throws -> AlbumOrder {
        let (d, _) = try await send(request("/api/albums/\(id)", timeout: 30))
        return try JSONDecoder().decode(AlbumOrder.self, from: d)
    }

    func setAlbumOrder(_ id: Int, _ photos: [String]) async throws -> AlbumOrder {
        let (d, _) = try await send(request("/api/albums/\(id)/order", method: "PUT", body: body(["photo_ids": photos]), timeout: 40))
        return try JSONDecoder().decode(AlbumOrder.self, from: d)
    }

    func setAlbumOrderMode(_ id: Int, _ mode: String) async throws -> AlbumOrder {
        let (d, _) = try await send(request("/api/albums/\(id)/order_mode", method: "PUT", body: body(["mode": mode]), timeout: 40))
        return try JSONDecoder().decode(AlbumOrder.self, from: d)
    }

    /// The board (or one frame of it) as one picture.
    func exportBoard(_ id: Int, format: String, frame: String?, dark: Bool) async throws -> Data {
        var q = "format=\(format)&theme=\(dark ? "dark" : "light")"
        if let frame { q += "&frame=\(frame)" }
        return try await send(request("/api/boards/\(id)/export?\(q)", timeout: 240)).0
    }
}

/// Board writes on their way to the server: applied on screen first, kept on disk, sent
/// when the server is reachable (like `Outbox`, but per board and per item).
@MainActor
final class BoardOutbox: ObservableObject {
    static let shared = BoardOutbox()

    struct Answer { let board: Int; let stale: [String]; let problem: String? }

    @Published private(set) var pending = 0
    /// Boards whose writes were refused or overtaken: whoever shows them reloads.
    let answers = PassthroughSubject<Answer, Never>()

    private var queue: BoardQueue
    private var flushing = false
    private var later: Task<Void, Never>?

    private static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("board-outbox.json")
    }

    private init() {
        queue = (try? JSONDecoder().decode(BoardQueue.self, from: Data(contentsOf: Self.url))) ?? BoardQueue()
        pending = queue.count
    }

    func writes(_ board: Int) -> [BoardWrite] { queue.boards[board] ?? [] }

    func add(_ board: Int, _ w: [BoardWrite]) {
        guard !w.isEmpty else { return }
        queue.add(board, w)
        save()
        // moves come in bursts: one request for all of them
        later?.cancel()
        later = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !Task.isCancelled { await self?.flush() }
        }
    }

    func drop(_ board: Int) {
        queue.boards[board] = nil
        save()
    }

    func flush() async {
        guard !flushing, pending > 0, let api = AppModel.shared.api else { return }
        flushing = true
        defer { flushing = false }
        for board in queue.boards.keys.sorted() {
            while let all = queue.boards[board], !all.isEmpty {
                let batch = Array(all.prefix(2000))
                do {
                    let r = try await api.boardOps(board, batch)
                    queue.sent(board, batch)
                    save()
                    if !r.stale.isEmpty || !r.errors.isEmpty {
                        answers.send(Answer(board: board, stale: r.stale, problem: r.errors.first?.error))
                    }
                } catch APIError.status(let code, let msg) where [400, 404, 413, 422].contains(code) {
                    // gone, or never going to be taken: don't block the other boards
                    drop(board)
                    answers.send(Answer(board: board, stale: [], problem: code == 404 ? "This board was deleted" : "Not saved: \(msg.prefix(120))"))
                } catch {
                    return      // unreachable: the next heartbeat tries again
                }
            }
        }
    }

    private func save() {
        pending = queue.count
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(queue).write(to: Self.url, options: .atomic)
    }
}

/// The boards list, shared by the Boards tab and the "Add to Board" sheet.
@MainActor
final class BoardStore: ObservableObject {
    static let shared = BoardStore()

    @Published private(set) var boards: [BoardInfo] = []
    @Published private(set) var loaded = false
    @Published var error: String?
    private var bag: Set<AnyCancellable> = []

    var free: [BoardInfo] { boards.filter { $0.album_id == nil } }
    var ofAlbums: [BoardInfo] { boards.filter { $0.album_id != nil } }

    private init() {
        LiveEvents.shared.batches.sink { [weak self] b in
            guard b.boardList else { return }
            Task { await self?.load(AppModel.shared.api) }
        }.store(in: &bag)
    }

    func load(_ api: API?) async {
        guard let api else { return }
        do {
            boards = try await api.boards()
            loaded = true
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private var freshName: String {
        let taken = Set(boards.map { $0.name.lowercased() })
        var n = 1
        while true {
            let name = n == 1 ? "Untitled Board" : "Untitled Board \(n)"
            if !taken.contains(name.lowercased()) { return name }
            n += 1
        }
    }

    func create(_ name: String = "", api: API?) async throws -> BoardDoc {
        guard let api else { throw APIError.status(0, "Not connected") }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = try await api.createBoard(n.isEmpty ? freshName : n)
        boards.insert(BoardInfo(id: b.id, name: b.name, album_id: nil, updated_at: Date().timeIntervalSince1970, photos: 0, cover_id: nil), at: 0)
        return b
    }

    func rename(_ b: BoardInfo, _ name: String, api: API?) async {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, !n.isEmpty else { return }
        do {
            try await api.patchBoard(b.id, name: n)
            if let i = boards.firstIndex(where: { $0.id == b.id }) { boards[i].name = n }
        } catch { self.error = error.localizedDescription }
    }

    func delete(_ b: BoardInfo, api: API?) async {
        guard let api else { return }
        do {
            try await api.deleteBoard(b.id)
            BoardOutbox.shared.drop(b.id)
            boards.removeAll { $0.id == b.id }
        } catch { self.error = error.localizedDescription }
    }

    /// Puts photos on a free board (nil = a new one), below what's there. Says what happened.
    func add(_ photos: [String], to board: BoardInfo?, api: API?) async throws -> String {
        guard let api else { throw APIError.status(0, "Not connected") }
        // writes still waiting here would be missing from the server's copy
        await BoardOutbox.shared.flush()
        let doc: BoardDoc
        if let board { doc = try JSONDecoder().decode(BoardDoc.self, from: await api.boardData(.board(board.id, board.name))) }
        else { doc = try await create(api: api) }
        let items = BoardItems(doc.items)
        let on = items.photoIDs
        let new = photos.filter { !on.contains($0) }
        guard !new.isEmpty else { return "Already on \(doc.name)" }
        let facts = Dictionary((try await api.items(new)).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let list = new.map { BoardAspect(id: $0, aspect: facts[$0]?.aspect ?? 1.5) }
        let placed = BoardLayout.arrange(list, origin: items.freeSpot, width: BoardLayout.naturalWidth(list.count, edge: BoardMetrics.photoEdge, ratio: 1.8),
                                         edge: BoardMetrics.photoEdge, .grid)
        var z = items.topZ
        let ts = Date().timeIntervalSince1970
        let writes = placed.map { p -> BoardWrite in
            z += 1
            let it = BoardItem.photo(p.id, rect: p.rect, z: z)
            return BoardWrite(id: it.id, item: it, ts: ts)
        }
        for start in stride(from: 0, to: writes.count, by: 2000) {
            _ = try await api.boardOps(doc.id, Array(writes[start..<min(writes.count, start + 2000)]))
        }
        await load(api)
        return "\(new.count) added to \(doc.name)"
    }
}

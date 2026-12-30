import Foundation
import Combine

extension API {
    func feeds() async throws -> [BoardInfo] {
        struct R: Decodable { let items: [BoardInfo] }
        let (d, _) = try await send(request("/api/boards?kind=feed"))
        // a server that knows no feeds answers with its boards
        return try JSONDecoder().decode(R.self, from: d).items.filter { $0.kind == "feed" }
    }

    func createFeed(_ name: String) async throws -> BoardDoc {
        let b = JSONValue.object(["name": .string(name), "kind": "feed"]).data
        let (d, _) = try await send(request("/api/boards", method: "POST", body: b))
        let doc = try JSONDecoder().decode(BoardDoc.self, from: d)
        guard doc.kind == "feed" else {
            try? await deleteBoard(doc.id)
            throw APIError.status(0, "The computer's Photoshopper is older than this app and has no feeds yet")
        }
        return doc
    }
}

/// The feeds list, shared by the Albums tab and the "Add to Instagram Feed" sheet.
@MainActor
final class FeedStore: ObservableObject {
    static let shared = FeedStore()

    @Published private(set) var feeds: [BoardInfo] = []
    @Published private(set) var loaded = false
    @Published var error: String?
    private var bag: Set<AnyCancellable> = []

    private init() {
        LiveEvents.shared.batches.sink { [weak self] b in
            guard b.boardList else { return }
            Task { await self?.load(AppModel.shared.api) }
        }.store(in: &bag)
    }

    func load(_ api: API?) async {
        guard let api else { return }
        do {
            feeds = try await api.feeds()
            loaded = true
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private var freshName: String {
        let taken = Set(feeds.map { $0.name.lowercased() })
        return (1...).lazy.map { $0 == 1 ? "my feed" : "my feed \($0)" }.first { !taken.contains($0) } ?? "my feed"
    }

    func create(_ name: String = "", api: API?) async throws -> BoardDoc {
        guard let api else { throw APIError.status(0, "Not connected") }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = try await api.createFeed(n.isEmpty ? freshName : n)
        feeds.insert(BoardInfo(id: b.id, name: b.name, updated_at: Date().timeIntervalSince1970, photos: 0, kind: "feed", posts: 0), at: 0)
        return b
    }

    func rename(_ b: BoardInfo, _ name: String, api: API?) async {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, !n.isEmpty else { return }
        do {
            try await api.patchBoard(b.id, name: n)
            if let i = feeds.firstIndex(where: { $0.id == b.id }) { feeds[i].name = n }
        } catch { self.error = error.localizedDescription }
    }

    func delete(_ b: BoardInfo, api: API?) async {
        guard let api else { return }
        do {
            try await api.deleteBoard(b.id)
            BoardOutbox.shared.drop(b.id)
            feeds.removeAll { $0.id == b.id }
        } catch { self.error = error.localizedDescription }
    }

    /// Puts photos in a feed (nil = a new one); they wait there to be placed. Says what happened.
    func add(_ photos: [String], to feed: BoardInfo?, api: API?) async throws -> String {
        guard let api else { throw APIError.status(0, "Not connected") }
        // writes still waiting here would be missing from the server's copy
        await BoardOutbox.shared.flush()
        let doc: BoardDoc
        if let feed { doc = try JSONDecoder().decode(BoardDoc.self, from: await api.boardData(.feed(feed.id, feed.name))) }
        else { doc = try await create(api: api) }
        var items = BoardItems(doc.items)
        let ts = Date().timeIntervalSince1970
        let writes = items.feedAdd(photos).map { BoardWrite(id: $0, item: items[$0], ts: ts) }
        guard !writes.isEmpty else { return "Already in \(doc.name)" }
        for start in stride(from: 0, to: writes.count, by: 2000) {
            _ = try await api.boardOps(doc.id, Array(writes[start..<min(writes.count, start + 2000)]))
        }
        await load(api)
        return "\(writes.count) added to \(doc.name)"
    }
}

/// What a feed's screen does with the open board.
extension BoardSession {
    private func shows(_ photo: String) -> Bool { photos[photo].map { $0.deleted_at == nil } ?? false }

    var feedPosts: [FeedPost] { items.feedPosts(shows) }
    var feedTray: [FeedShot] { items.feedTray(shows) }

    /// Runs a change that may touch any item as one undoable step.
    func feedChange(_ body: (inout BoardItems) -> Void) {
        var new = items
        body(&new)
        let after = new
        let ids = Set(items.all.map(\.id)).union(after.all.map(\.id)).filter { items[$0] != after[$0] }
        guard !ids.isEmpty else { return }
        change(ids) { m in for id in ids { m[id] = after[id] } }
        sel = sel.filter { items[$0] != nil }
    }

    func feedShape(_ r: FeedRatio, _ posts: Set<String>) {
        feedChange { m in for id in posts where m[id]?.kind == .frame { m[id]?.data["ratio"] = .string(r.rawValue) } }
    }

    /// An album's RAW photos into the tray.
    func feedAdd(album: Int) async {
        guard let api else { return }
        do {
            let ids = try await api.albumOrder(album).members
            try await loadPhotos(ids.filter { photos[$0] == nil })
            let have = items.photoIDs
            let new = ids.filter { !have.contains($0) && photos[$0].map { $0.isOurs && $0.deleted_at == nil } ?? false }
            guard !new.isEmpty else { toast = "No RAW photos there that aren't here yet"; return }
            feedChange { $0.feedAdd(new) }
        } catch { toast = error.localizedDescription }
    }
}

import Foundation
import Combine
import LocalAuthentication

/// What the library should do about a burst of changes.
struct LiveBatch {
    var ids: Set<String> = []
    var reload = false
    var albums: Set<Int> = []
    /// Boards whose items changed; boards that were deleted; the list of boards needs a look.
    var boards: Set<Int> = []
    var boardsGone: Set<Int> = []
    var boardList = false
    /// The feed skipped changes: whatever is open has to reload.
    var resync = false
    /// Albums whose order changed (by hand, or back to dates).
    var reordered: Set<Int> = []
    /// Photos were put on (or taken off) the phone from somewhere else.
    var phone = false
    /// Edited, and liked (or no longer), somewhere else.
    var edited: Set<String> = []
    var flagged: Set<String> = []
}

/// The server's live feed (SSE). Change rows are batched (½ s); the library then reads the
/// change log itself (`LibraryStore`), boards and the phone sync take what is theirs. Resumes
/// with Last-Event-ID after a drop or a home ↔ remote switch.
@MainActor
final class LiveEvents: ObservableObject {
    static let shared = LiveEvents()

    let batches = PassthroughSubject<LiveBatch, Never>()
    @Published private(set) var connected = false
    private var task: Task<Void, Never>?
    private var lastSeq: Int?
    private var pending = LiveBatch()
    private var flushTask: Task<Void, Never>?

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 45     // the server pings every 15 s
        c.timeoutIntervalForResource = 24 * 3600
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
        connected = false
    }

    private func run() async {
        var backoff: UInt64 = 2
        while !Task.isCancelled {
            guard let api = AppModel.shared.api, AppModel.shared.route != .offline else {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }
            var r = api.request("/api/events?exclude_origin=\(ClientID.value)", timeout: 45)
            r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            if let s = lastSeq { r.setValue(String(s), forHTTPHeaderField: "Last-Event-ID") }
            do {
                let (bytes, resp) = try await Self.session.bytes(for: r)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                connected = true
                backoff = 2
                var event = "message"
                // `lines` drops blank lines, so an event ends at its `data:` line (the server
                // always sends id/event first).
                for try await line in bytes.lines {
                    if line.hasPrefix("event:") {
                        event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    } else if line.hasPrefix("data:") {
                        handle(event, Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8))
                        event = "message"
                    }
                }
            } catch {
                if Task.isCancelled { break }
            }
            connected = false
            try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
            backoff = min(backoff * 2, 60)
        }
    }

    private func handle(_ event: String, _ data: Data) {
        switch event {
        case "hello":
            struct Hello: Decodable { let head: Int }
            guard let h = try? JSONDecoder().decode(Hello.self, from: data) else { return }
            if lastSeq == nil { lastSeq = h.head }
            // connected (again): the library may have moved on meanwhile
            if h.head != LibraryStore.shared.copy.seq { Task { await LibraryStore.shared.sync(verify: true) } }
            PeopleStore.shared.heard()
        case "people":
            PeopleStore.shared.heard()
        case "change":
            guard let c = try? JSONDecoder().decode(ChangeRow.self, from: data) else { return }
            lastSeq = max(lastSeq ?? 0, c.seq)
            switch c.kind {
            case "photo_add", "restore": pending.reload = true
            case "sync_add", "sync_remove": pending.phone = true
            case "edit", "edit_delete": if let id = c.photo_id { pending.edited.insert(id) }
            case "flag": if let id = c.photo_id { pending.flagged.insert(id) }
            case "album_add", "album_remove": if let a = c.album_id { pending.albums.insert(a) }
            case "album_order": if let a = c.album_id { pending.albums.insert(a); pending.reordered.insert(a) }
            case "board", "board_items", "board_delete":
                pending.boardList = true
                if let b = c.payload?["board_id"]?.double.map({ Int($0) }) {
                    if c.kind == "board_delete" { pending.boardsGone.insert(b) } else { pending.boards.insert(b) }
                }
            default: break
            }
            if let id = c.photo_id { pending.ids.insert(id) }
            schedule()
        case "resync":
            pending.reload = true
            pending.resync = true
            pending.boardList = true
            schedule()
        default:
            break   // scan / thumb / job: nothing the list shows
        }
    }

    private func schedule() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self else { return }
            let b = self.pending
            self.pending = LiveBatch()
            self.flushTask = nil
            self.batches.send(b)
        }
    }
}

struct TrashRefused: Error { let published: [String] }

extension API {
    private func body(_ o: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8) }

    func setFlags(_ ids: [String], favorite: Bool? = nil, hidden: Bool? = nil) async throws {
        var o: [String: Any] = ["photo_ids": ids]
        if let favorite { o["favorite"] = favorite }
        if let hidden { o["hidden"] = hidden }
        _ = try await send(request("/api/photos/flags", method: "POST", body: body(o)))
    }

    /// Recently Deleted. Photos in a published gallery come back as `TrashRefused`
    /// unless `force`.
    func trash(_ ids: [String], force: Bool = false) async throws {
        do {
            _ = try await send(request("/api/photos/trash", method: "POST", body: body(["photo_ids": ids, "force": force]), timeout: 60))
        } catch APIError.stale(let msg) {   // 409
            struct D: Decodable { struct Inner: Decodable { let photo_ids: [String] }; let detail: Inner }
            let pub = (try? JSONDecoder().decode(D.self, from: Data(msg.utf8)))?.detail.photo_ids ?? []
            throw TrashRefused(published: pub)
        }
    }

    func restore(_ ids: [String]) async throws {
        _ = try await send(request("/api/photos/restore", method: "POST", body: body(["photo_ids": ids]), timeout: 60))
    }

    func deleteNow(_ ids: [String]) async throws {
        _ = try await send(request("/api/photos/delete_now", method: "POST", body: body(["photo_ids": ids]), timeout: 60))
    }

    func items(_ ids: [String]) async throws -> [PhotoItem] {
        struct R: Decodable { let items: [PhotoItem] }
        var out: [PhotoItem] = []
        for start in stride(from: 0, to: ids.count, by: 500) {
            let part = ids[start..<min(ids.count, start + 500)].joined(separator: ",")
            let (d, _) = try await send(request("/api/photos/items?ids=\(part)", timeout: 30))
            out += try JSONDecoder().decode(R.self, from: d).items
        }
        return out
    }

    func setMeta(_ ids: [String], caption: String? = nil, add: [String] = [], remove: [String] = []) async throws {
        var o: [String: Any] = ["photo_ids": ids, "add_keywords": add, "remove_keywords": remove]
        if let caption { o["caption"] = caption }
        _ = try await send(request("/api/photos/meta", method: "POST", body: body(o)))
    }

    func keywords() async throws -> [String] {
        struct K: Decodable { let keyword: String? ; let name: String? }
        struct R: Decodable { let items: [K] }
        let (d, _) = try await send(request("/api/keywords"))
        return try JSONDecoder().decode(R.self, from: d).items.compactMap { $0.keyword ?? $0.name }
    }
}

/// Face ID / passcode before the Hidden album, like Photos.
enum Unlock {
    @MainActor static func hidden() async -> Bool {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else { return true }
        return (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Show hidden photos")) ?? false
    }
}

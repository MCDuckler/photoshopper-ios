import Foundation
import Combine

extension LibraryStore {
    /// The app's library: this phone's own changes go in as they are made.
    static let shared: LibraryStore = {
        let s = LibraryStore(db: .standard())
        s.own = ClientID.value
        s.unsent = { Outbox.shared.unsentRatings }
        s.follow()
        return s
    }()

    private func follow() {
        Outbox.shared.changes.sink { [weak self] c in
            guard let self else { return }
            switch c {
            case .rating(let ids, let r): self.rate(ids, r)
            case .edited(let id, let has, let at): self.edited(id, has, at)
            case .album(let a, let ids, let added): self.file(a, ids, added: added)
            }
        }.store(in: &Self.bag)
        // the live feed only rings: what changed is read from the log, so nothing is missed
        LiveEvents.shared.batches.sink { [weak self] _ in Task { await self?.sync() } }.store(in: &Self.bag)
    }

    private static var bag: Set<AnyCancellable> = []

    /// Up to date with the server the app is on. `verify`: it may be another one than before.
    func sync(verify: Bool = false) async {
        guard let api = AppModel.shared.api else { return await open() }
        await sync(api, verify: verify)
    }
}

extension API: LibraryRemote {
    func libraryID() async throws -> Int { try await health(timeout: 10).library ?? 0 }

    func cameraRoot() async throws -> String {
        struct R: Decodable { let camera_root: String }
        let (d, _) = try await send(request("/api/library/roots"))
        return try JSONDecoder().decode(R.self, from: d).camera_root
    }

    func changes(since: Int, limit: Int) async throws -> ChangePage {
        let (d, _) = try await send(request("/api/changes?since=\(since)&limit=\(limit)", timeout: 30))
        return try JSONDecoder().decode(ChangePage.self, from: d)
    }

    func members(_ album: Int) async throws -> [String] { try await albumOrder(album).members }
}

import Foundation

/// The server, as a sync run needs it (a protocol so the tests can cut the line).
protocol SyncRemote: Sendable {
    func syncSet() async throws -> SyncSet
    func prepare() async
    /// Fetches the rendered JPEG into `staging`, reporting (received, expected) bytes.
    func fetch(_ item: SyncItem, into staging: Staging, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> StagedExport
    /// Looks for a working route again (home ↔ remote). False: no server.
    func reconnect() async -> Bool
}

/// The Photos library, as a sync run needs it.
protocol PhotoSink: Sendable {
    func authorize() async -> Bool
    func albumID(named name: String) async throws -> String
    /// `willCreate` gets the new asset's id just before Photos commits it.
    func add(_ file: URL, created: Date?, filename: String, toAlbum albumID: String, willCreate: @escaping @Sendable (String) -> Void) async throws -> String
    func existing(_ ids: Set<String>) async -> Set<String>
    func delete(_ ids: [String]) async -> Bool
    func rescan(albumID: String, into store: SyncStore, progress: @escaping (Int, Int) -> Void) async -> Int
}

struct SyncOptions {
    /// Try failed photos now instead of waiting for their next turn.
    var force = false
    /// Offer deletions the user already declined once more.
    var askAgain = false
    /// iOS only shows its delete confirmation over an app that is on screen.
    var mayDelete: @Sendable () async -> Bool = { true }
    var deadline: Date?
}

enum SyncEvent {
    case progress(SyncProgress)
    case log(LogLevel, String)
    case saved(String)
}

enum LogLevel: String, Codable { case info, added, replaced, removed, error }

struct SyncResult {
    var counts: SyncCounts?
    var outcome = SyncOutcome()
    var failures: [SyncFailure] = []
    var inPhotos: Set<String> = []
    /// Not fetched yet; what a background transfer can carry on with.
    var left: [SyncItem] = []
}

/// One pass: fetch the selected set, add what is new, replace what was re-edited,
/// take out what was deselected. Idempotent: a photo counts as synced only once Photos
/// has it, so an interrupted run continues where it stopped.
struct SyncEngine: Sendable {
    let remote: SyncRemote
    let store: SyncStore
    let photos: PhotoSink
    let staging: Staging
    let albumName: String
    /// Seconds before each retry of a lost connection.
    var delays: [Double] = [2, 5, 15]

    private enum Stop: Error { case offline, blocked(String), cancelled }

    func run(_ opt: SyncOptions, on event: @escaping @Sendable (SyncEvent) -> Void) async -> SyncResult {
        var res = SyncResult()
        var set: SyncSet?
        var plan = SyncPlan()
        var left: [SyncItem] = []
        var stop: SyncOutcome?
        do {
            guard await photos.authorize() else {
                throw Stop.blocked("Needs full access to Photos: iOS Settings › Apps › Photoshopper3000 › Photos › Full Access.")
            }
            event(.progress(SyncProgress()))
            let s = try await retrying(SyncProgress(), event) { try await remote.syncSet() }
            set = s
            await remote.prepare()   // renders the rest ahead of us
            let album = try await openAlbum()
            await settleIntents()
            if store.all().isEmpty, store.trash().isEmpty, !s.items.isEmpty {
                // Fresh install (or new phone): recognise what the album already has.
                let n = await photos.rescan(albumID: album, into: store) { i, total in
                    event(.progress(SyncProgress(phase: .scanning, index: i, total: total)))
                }
                if n > 0 { event(.log(.info, "Recognised \(n) photos already in the album")) }
            }

            let have = store.all(), trash = store.trash()
            // Assets the user deleted in Photos count as missing, so they come back.
            let alive = await photos.existing(Set(have.values.map(\.assetID) + trash.map(\.assetID)))
            store.forgetTrash(trash.map(\.assetID).filter { !alive.contains($0) })
            plan = SyncPlan.make(items: s.items, have: have, trash: trash, alive: alive,
                                 failures: store.failures(), force: opt.force)
            for r in plan.restore { store.commit(r) }
            for r in plan.dropped {
                if alive.contains(r.assetID) { store.moveToTrash(r) } else { store.remove(r.photoID) }
            }
            staging.keepOnly(s.items)
            left = plan.todo
            try await transfer(plan.todo, album: album, have: have, alive: alive, deadline: opt.deadline, left: &left, event)
        } catch Stop.offline {
            stop = SyncOutcome(kind: .offline, message: "The server can't be reached.")
        } catch Stop.blocked(let m) {
            stop = SyncOutcome(kind: .blocked, message: m)
        } catch Stop.cancelled {
            stop = SyncOutcome(kind: .interrupted, message: "Stopped before it was finished.")
        } catch {
            switch SyncTrouble.of(error) {
            case .cancelled: stop = SyncOutcome(kind: .interrupted, message: "Stopped before it was finished.")
            case .blocked(let m): stop = SyncOutcome(kind: .blocked, message: m)
            default: stop = SyncOutcome(kind: .incomplete, message: error.localizedDescription)
            }
        }
        if let stop, stop.kind != .interrupted { event(.log(.error, stop.message)) }
        guard let set else { res.outcome = stop ?? SyncOutcome(); return res }

        if !Task.isCancelled { await tidy(opt, event) }

        // Count what Photos really has, not what we think we added.
        let after = store.all(), failures = store.failures()
        let alive = await photos.existing(Set(after.values.map(\.assetID)))
        var c = SyncCounts(selected: set.items.count)
        for i in set.items {
            if let r = after[i.id], alive.contains(r.assetID), SyncPlan.satisfied(r, i) || !i.available {
                c.inPhotos += 1
                res.inPhotos.insert(i.id)
            } else if !i.available {
                c.unavailable += 1
            } else if var f = failures[i.id] {
                c.failed += 1
                f.name = i.name
                res.failures.append(f)
            } else {
                c.waiting += 1
            }
        }
        res.counts = c
        res.left = left
        res.outcome = stop ?? (c.waiting + c.failed == 0
            ? SyncOutcome(kind: .upToDate)
            : SyncOutcome(kind: .incomplete, message: c.waiting > 0 ? "Not everything is on the phone yet." : "Some photos failed and will be tried again."))
        return res
    }

    /// Puts files a background transfer brought in into Photos; no server needed.
    func importStaged(on event: @escaping @Sendable (SyncEvent) -> Void) async {
        let files = staging.all()
        guard !files.isEmpty, await photos.authorize(), let album = try? await photos.albumID(named: albumName) else { return }
        await settleIntents()
        let have = store.all()
        let alive = await photos.existing(Set(have.values.map(\.assetID)))
        for (n, f) in files.enumerated() {
            if Task.isCancelled { return }
            if let r = have[f.item.id], alive.contains(r.assetID), SyncPlan.satisfied(r, f.item) { staging.remove(f.item); continue }
            event(.progress(SyncProgress(phase: .saving, index: n + 1, total: files.count, name: f.item.name, photoID: f.item.id)))
            do { try await save(f, album: album, replaces: have[f.item.id].map { alive.contains($0.assetID) } ?? false, event) } catch {
                if case .photo = SyncTrouble.of(error) { continue }   // the next full run reports it
                return
            }
        }
    }

    // MARK: steps

    private func openAlbum() async throws -> String {
        do { return try await photos.albumID(named: albumName) } catch {
            throw Stop.blocked("The album “\(albumName)” could not be opened: \(error.localizedDescription)")
        }
    }

    /// Assets created right before a crash: adopt them instead of adding them twice.
    private func settleIntents() async {
        let open = store.intents()
        guard !open.isEmpty else { return }
        let alive = await photos.existing(Set(open.map(\.assetID)))
        for r in open { if alive.contains(r.assetID) { store.commit(r) } else { store.dropIntent(r.photoID) } }
    }

    private func transfer(_ todo: [SyncItem], album: String, have: [String: SyncedRow], alive: Set<String>, deadline: Date?,
                          left: inout [SyncItem], _ event: @escaping @Sendable (SyncEvent) -> Void) async throws {
        var lineFailures = 0
        for (n, item) in todo.enumerated() {
            if Task.isCancelled { throw Stop.cancelled }
            if let deadline, Date() > deadline { return }
            let start = SyncProgress(phase: item.rendered ? .downloading : .rendering, index: n + 1, total: todo.count,
                                     name: item.name, photoID: item.id)
            do {
                let file: StagedExport
                if let ready = staging.get(item) { file = ready } else {
                    event(.progress(start))
                    file = try await retrying(start, event) {
                        try await remote.fetch(item, into: staging) { got, expected in
                            var p = start
                            p.phase = .downloading
                            p.got = got
                            p.expected = expected
                            event(.progress(p))
                        }
                    }
                }
                var p = start
                p.phase = .saving
                event(.progress(p))
                try await save(file, album: album, replaces: have[item.id].map { alive.contains($0.assetID) } ?? false, event)
                lineFailures = 0
            } catch let s as Stop {
                throw s
            } catch {
                switch SyncTrouble.of(error) {
                case .cancelled: throw Stop.cancelled
                case .blocked(let m): throw Stop.blocked(m)
                case .stale: break   // edited again meanwhile: stays waiting, the next run has the new edit
                case .network:
                    // The server answers, yet this photo keeps breaking off.
                    lineFailures += 1
                    if lineFailures >= 3 { throw Stop.offline }
                    fail(item, "The transfer kept breaking off.", event)
                case .photo(let m):
                    staging.remove(item)
                    fail(item, m, event)
                }
            }
            left.removeAll { $0.id == item.id }
        }
    }

    private func fail(_ item: SyncItem, _ message: String, _ event: (SyncEvent) -> Void) {
        store.noteFailure(item.id, message)
        event(.log(.error, "\(item.name): \(message)"))
    }

    private func save(_ f: StagedExport, album: String, replaces: Bool, _ event: (SyncEvent) -> Void) async throws {
        // `variant` is what was asked for: a server that can only make a web copy right now
        // would otherwise have us fetch and add the same photo on every sync.
        let row = SyncedRow(photoID: f.item.id, recipeHash: f.recipeHash, variant: f.item.variant, assetID: "",
                            bytes: f.bytes, syncedAt: Date())
        let store = self.store
        let id = try await photos.add(staging.file(f.item), created: f.item.captureDate, filename: f.item.name, toAlbum: album) { new in
            var r = row
            r.assetID = new
            store.intend(r)
        }
        var r = row
        r.assetID = id
        store.commit(r)
        staging.remove(f.item)
        event(.saved(f.item.id))
        event(.log(replaces ? .replaced : .added, replaces ? "Replaced \(f.item.name) (re-edited)" : "Added \(f.item.name)"))
    }

    /// Old versions and deselected photos: one system confirmation for all of them.
    private func tidy(_ opt: SyncOptions, _ event: (SyncEvent) -> Void) async {
        let rows = opt.askAgain ? store.trash() : store.unaskedTrash()
        guard !rows.isEmpty, await opt.mayDelete() else { return }
        let alive = await photos.existing(Set(rows.map(\.assetID)))
        store.forgetTrash(rows.map(\.assetID).filter { !alive.contains($0) })
        let ids = rows.map(\.assetID).filter { alive.contains($0) }
        guard !ids.isEmpty else { return }
        event(.progress(SyncProgress(phase: .tidying, index: ids.count, total: ids.count)))
        let what = "\(ids.count) old or deselected cop\(ids.count == 1 ? "y" : "ies")"
        if await photos.delete(ids) {
            store.forgetTrash(ids)
            event(.log(.removed, "Removed \(what)"))
        } else {
            store.markAsked(ids)
            event(.log(.info, "Kept \(what) (deletion not confirmed)"))
        }
    }

    /// Rides out a lost connection. Throws `Stop.offline` once the server stays away.
    private func retrying<T>(_ at: SyncProgress, _ event: (SyncEvent) -> Void, _ work: () async throws -> T) async throws -> T {
        var tries = 0
        while true {
            do { return try await work() } catch {
                guard SyncTrouble.of(error) == .network else { throw error }
                if Task.isCancelled { throw Stop.cancelled }
                guard tries < delays.count else {
                    if await remote.reconnect() { throw error }
                    throw Stop.offline
                }
                var p = at
                p.phase = .retrying(tries + 1)
                event(.progress(p))
                do { try await Task.sleep(nanoseconds: UInt64(delays[tries] * 1e9)) } catch { throw Stop.cancelled }
                tries += 1
                _ = await remote.reconnect()
            }
        }
    }
}

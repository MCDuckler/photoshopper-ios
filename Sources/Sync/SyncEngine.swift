import Foundation

/// The server, as a sync run needs it (a protocol so the tests can cut the line).
protocol SyncRemote: Sendable {
    func syncSet() async throws -> SyncSet
    func prepare() async
    /// Fetches the rendered JPEG into `staging`, reporting (received, expected) bytes.
    func fetch(_ item: SyncItem, into staging: Staging, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> StagedExport
    /// Likes or unlikes photos in the library.
    func like(_ ids: [String], _ on: Bool) async throws
    /// Looks for a working route again (home ↔ remote). False: no server.
    func reconnect() async -> Bool
}

/// What a photo in Photos says about where it came from.
enum TagRead: Equatable {
    case tag(XMPTag)
    /// Not one of ours.
    case none
    /// Couldn't be read now (its file is still in iCloud, and there is no connection).
    case unreadable
}

/// A photo in Photos that this phone's record doesn't know.
struct FoundAsset: Equatable {
    let id: String
    /// The name it was added under.
    let filename: String
    /// Edited in Photos: somebody's own work, not a spare copy.
    let adjusted: Bool
}

/// A new version, and the copy it takes the place of.
struct Replacement: Sendable {
    let file: URL
    let created: Date?
    let filename: String
    let photoID: String
    let old: String
}

/// The Photos library, as a sync run needs it.
protocol PhotoSink: Sendable {
    func authorize() async -> Bool
    func albumID(named name: String) async throws -> String
    /// `willCreate` gets the new asset's id just before Photos commits it.
    func add(_ file: URL, created: Date?, filename: String, liked: Bool, toAlbum albumID: String, willCreate: @escaping @Sendable (String) -> Void) async throws -> String
    /// Which of these exist, and whether they are liked.
    func look(_ ids: Set<String>) async -> [String: Bool]
    /// Puts new versions in the place of old copies and deletes `also`, all in one step with one
    /// question from iOS: either all of it happens or none. New versions take over the likes and
    /// albums of the old. Returns the new ids by photo, or nil if the user said no.
    func swap(_ new: [Replacement], deleting also: [String], album: String, willCreate: @escaping @Sendable (_ photo: String, _ asset: String) -> Void) async throws -> [String: String]?
    func like(_ ids: [String], _ on: Bool) async throws
    /// `spare` is about to go: what it has (its like, its albums) goes to `kept`.
    func merge(_ spare: String, into kept: String) async
    /// Everything in the album (and in others of that name) except `known`.
    func unknown(inAlbum id: String, named name: String, except known: Set<String>) async -> [FoundAsset]
    /// Photos of that moment, anywhere in the library.
    func taken(_ at: Date, except known: Set<String>) async -> [FoundAsset]
    func tag(_ id: String) async -> TagRead
}

extension PhotoSink {
    func existing(_ ids: Set<String>) async -> Set<String> { ids.isEmpty ? [] : Set(await look(ids).keys) }
}

struct SyncOptions {
    /// Try failed photos now instead of waiting for their next turn.
    var force = false
    /// Offer deletions the user already declined once more.
    var askAgain = false
    /// Look for copies of every photo in the whole library, not just in the album.
    var deep = false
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
    /// The search `deep` asks for went all the way through.
    var searched = false
}

/// One pass: fetch the selected set, bring the likes together, add what is new, replace what
/// was re-edited, take out what was deselected. Idempotent: a photo counts as synced only once
/// Photos has it, so an interrupted run continues where it stopped.
///
/// A photo never stands in Photos twice: before anything is added, the album is checked for
/// copies the record doesn't know, and a new version goes in only together with the old one's
/// deletion.
struct SyncEngine: Sendable {
    let remote: SyncRemote
    let store: SyncStore
    let photos: PhotoSink
    let staging: Staging
    let albumName: String
    /// Seconds before each retry of a lost connection.
    var delays: [Double] = [2, 5, 15]
    /// New versions are swapped in at once, so they wait on disk: at most this much of them.
    var swapBytes = 1_500_000_000

    private enum Stop: Error { case offline, blocked(String), cancelled, time }

    func run(_ opt: SyncOptions, on event: @escaping @Sendable (SyncEvent) -> Void) async -> SyncResult {
        var res = SyncResult()
        var set: SyncSet?
        var left: [SyncItem] = []
        var stop: SyncOutcome?
        var unsure: Set<String> = [], asked = false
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
            // Copies the record doesn't know: a reinstall, a new or restored phone, another device.
            try await adopt(await photos.unknown(inAlbum: album, named: albumName, except: known()), s.items, opt.deadline, unsure: &unsure, event)

            var plan = await makePlan(s.items, opt, unsure)
            let search = opt.deep ? s.items : plan.todo
            if try await searchLibrary(for: search, opt.deadline, unsure: &unsure, event) { plan = await makePlan(s.items, opt, unsure) }
            res.searched = opt.deep
            for r in plan.restore { store.commit(r) }
            let alive = await photos.existing(Set(plan.dropped.map(\.assetID)))
            for r in plan.dropped {
                if alive.contains(r.assetID) { store.moveToTrash(r) } else { store.remove(r.photoID) }
            }
            try await shareLikes(s.items, event)

            staging.keepOnly(s.items)
            left = plan.todo
            try await transfer(plan.todo, album: album, opt, left: &left, asked: &asked, event)
        } catch Stop.offline {
            stop = SyncOutcome(kind: .offline, message: "The server can't be reached.")
        } catch Stop.blocked(let m) {
            stop = SyncOutcome(kind: .blocked, message: m)
        } catch Stop.cancelled {
            stop = SyncOutcome(kind: .interrupted, message: "Stopped before it was finished.")
        } catch Stop.time {
            // the next run goes on from here
        } catch {
            switch SyncTrouble.of(error) {
            case .cancelled: stop = SyncOutcome(kind: .interrupted, message: "Stopped before it was finished.")
            case .blocked(let m): stop = SyncOutcome(kind: .blocked, message: m)
            default: stop = SyncOutcome(kind: .incomplete, message: error.localizedDescription)
            }
        }
        if let stop, stop.kind != .interrupted { event(.log(.error, stop.message)) }
        guard let set else { res.outcome = stop ?? SyncOutcome(); return res }

        if !Task.isCancelled, !asked { await tidy(opt, event) }

        // Count what Photos really has, not what we think we added.
        let after = store.all(), failures = store.failures(), declined = store.declined()
        let there = await photos.existing(Set(after.values.map(\.assetID)))
        let mayDelete = await opt.mayDelete()
        var c = SyncCounts(selected: set.items.count)
        for i in set.items {
            let row = after[i.id].flatMap { there.contains($0.assetID) ? $0 : nil }
            if let row {
                // an older look is still the photo
                res.inPhotos.insert(i.id)
                if SyncPlan.satisfied(row, i) || !i.available { c.inPhotos += 1; continue }
            }
            if !i.available {
                c.unavailable += 1
            } else if var f = failures[i.id] {
                c.failed += 1
                f.name = i.name
                res.failures.append(f)
            } else if row != nil, !mayDelete || declined[i.id] == i.recipe_hash {
                c.inPhotos += 1
                c.outdated = (c.outdated ?? 0) + 1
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

    /// Puts files a background transfer brought in into Photos; no server needed. New versions
    /// of photos that are there stay on disk: replacing needs the app on screen.
    func importStaged(on event: @escaping @Sendable (SyncEvent) -> Void) async {
        let files = staging.all()
        guard !files.isEmpty, await photos.authorize(), let album = try? await photos.albumID(named: albumName) else { return }
        await settleIntents()
        let have = store.all()
        let alive = await photos.existing(Set(have.values.map(\.assetID)))
        for (n, f) in files.enumerated() {
            if Task.isCancelled { return }
            if let r = have[f.item.id], alive.contains(r.assetID) {
                if SyncPlan.satisfied(r, f.item) { staging.remove(f.item) }
                continue
            }
            event(.progress(SyncProgress(phase: .saving, index: n + 1, total: files.count, name: f.item.name, photoID: f.item.id)))
            do { try await add(f, album: album, event) } catch {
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

    private func makePlan(_ items: [SyncItem], _ opt: SyncOptions, _ unsure: Set<String>) async -> SyncPlan {
        let have = store.all(), trash = store.trash()
        // Assets the user deleted in Photos count as missing, so they come back.
        let alive = await photos.existing(Set(have.values.map(\.assetID) + trash.map(\.assetID)))
        store.forgetTrash(trash.map(\.assetID).filter { !alive.contains($0) })
        return SyncPlan.make(items: items, have: have, trash: trash, alive: alive, failures: store.failures(),
                             declined: opt.askAgain ? [:] : store.declined(), unsure: unsure, force: opt.force)
    }

    // MARK: copies the record doesn't know

    private func known() -> Set<String> {
        Set(store.all().values.map(\.assetID) + store.trash().map(\.assetID) + store.intents().map(\.assetID)).union(store.foreign())
    }

    /// Reads who these are and takes them into the record. One that can't be read now may well be
    /// a photo we are about to add: that photo waits (`unsure`). True: something to plan anew for.
    @discardableResult
    private func adopt(_ found: [FoundAsset], _ items: [SyncItem], _ deadline: Date?, quiet: Bool = false,
                       unsure: inout Set<String>, _ event: @escaping @Sendable (SyncEvent) -> Void) async throws -> Bool {
        guard !found.isEmpty else { return false }
        let wanted = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var rows = store.all()
        var alive = await photos.existing(Set(rows.values.map(\.assetID)))
        var recognised = 0, spare = 0, unreadable: Set<String> = [], misses = 0
        for (n, a) in found.enumerated() {
            if Task.isCancelled { throw Stop.cancelled }
            if let deadline, Date() > deadline { throw Stop.time }
            if !quiet { event(.progress(SyncProgress(phase: .scanning, index: n + 1, total: found.count))) }
            // several in a row: no connection to iCloud, the rest won't do better
            let read = misses < 5 ? await photos.tag(a.id) : .unreadable
            if Task.isCancelled { throw Stop.cancelled }
            switch read {
            case .none: store.noteForeign(a.id); misses = 0
            case .unreadable: unreadable.insert(a.filename); misses += 1
            case .tag(let t):
                misses = 0
                let new = SyncedRow(photoID: t.id, recipeHash: t.hash, variant: t.variant, assetID: a.id, bytes: 0, syncedAt: Date())
                guard let old = rows[t.id], alive.contains(old.assetID) else {
                    store.commit(new)
                    rows[t.id] = new
                    alive.insert(a.id)
                    recognised += 1
                    continue
                }
                guard !a.adjusted else { store.noteForeign(a.id); continue }
                // Twice in Photos: the one with the current look stays.
                let better = wanted[t.id].map { SyncPlan.satisfied(new, $0) && !SyncPlan.satisfied(old, $0) } ?? false
                if better {
                    await photos.merge(old.assetID, into: a.id)
                    store.commit(new)          // the old one becomes the spare
                    rows[t.id] = new
                    alive.insert(a.id)
                } else {
                    await photos.merge(a.id, into: old.assetID)
                    store.noteCopy(new)
                }
                spare += 1
            }
        }
        if recognised > 0 { event(.log(.info, "Recognised \(recognised) photo\(recognised == 1 ? "" : "s") already in Photos")) }
        if spare > 0 { event(.log(.info, "Found \(spare) duplicate\(spare == 1 ? "" : "s") in Photos")) }
        if !unreadable.isEmpty {
            for i in items where unreadable.contains(i.exportName) && !(rows[i.id].map { alive.contains($0.assetID) } ?? false) {
                unsure.insert(i.id)
                if let f = store.failures()[i.id], f.nextTry > Date() { continue }
                fail(i, "Photos has a picture of this name that iCloud hasn't delivered yet, so it may be there already.", event)
            }
        }
        return recognised + spare > 0 || !unreadable.isEmpty
    }

    /// Copies outside the album: taken out of it, or in one that was renamed.
    private func searchLibrary(for items: [SyncItem], _ deadline: Date?, unsure: inout Set<String>,
                               _ event: @escaping @Sendable (SyncEvent) -> Void) async throws -> Bool {
        var known = self.known(), found: [FoundAsset] = []
        for (n, i) in items.enumerated() {
            if Task.isCancelled { throw Stop.cancelled }
            if let deadline, Date() > deadline { throw Stop.time }
            guard let at = i.captureDate else { continue }
            if n % 20 == 0, items.count > 40 { event(.progress(SyncProgress(phase: .scanning, index: n + 1, total: items.count))) }
            for a in await photos.taken(at, except: known) where a.filename == i.exportName {
                known.insert(a.id)
                found.append(a)
            }
        }
        return try await adopt(found, items, deadline, quiet: found.count < 5, unsure: &unsure, event)
    }

    // MARK: likes

    /// Likes set on either side since the last run go to the other. There is nothing to argue
    /// about: a like is on or off, so if both sides changed they changed to the same.
    private func shareLikes(_ items: [SyncItem], _ event: @escaping @Sendable (SyncEvent) -> Void) async throws {
        let rows = store.all()
        let here = await photos.look(Set(rows.values.map(\.assetID)))
        var toServer: [Bool: [String]] = [:], toPhotos: [Bool: [SyncedRow]] = [:], same: [Bool: [String]] = [:]
        for i in items {
            guard let there = i.favorite, let row = rows[i.id], let mine = here[row.assetID] else { continue }
            // never compared: a like on either side is one that was meant
            let want = row.liked.map { mine != $0 ? mine : there } ?? (mine || there)
            if there != want { toServer[want, default: []].append(i.id) }
            else if mine != want { toPhotos[want, default: []].append(row) }
            else if row.liked != want { same[want, default: []].append(i.id) }
        }
        for (on, ids) in same { store.agree(on, ids) }
        do {
            for (on, ids) in toServer {
                try await retrying(SyncProgress(), event) { try await remote.like(ids, on) }
                store.agree(on, ids)
                event(.log(.info, "\(on ? "Liked" : "Unliked") \(ids.count) in the library, as in Photos"))
            }
            for (on, rows) in toPhotos {
                try await photos.like(rows.map(\.assetID), on)
                store.agree(on, rows.map(\.photoID))
                event(.log(.info, "\(on ? "Liked" : "Unliked") \(rows.count) in Photos, as in the library"))
            }
        } catch let s as Stop { throw s } catch {
            switch SyncTrouble.of(error) {
            case .cancelled: throw Stop.cancelled
            case .blocked(let m): throw Stop.blocked(m)
            case .network: throw Stop.offline
            // likes don't hold up the photos: the next run tries again
            case .stale, .photo: event(.log(.error, "Likes: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: photos

    private func transfer(_ todo: [SyncItem], album: String, _ opt: SyncOptions,
                          left: inout [SyncItem], asked: inout Bool, _ event: @escaping @Sendable (SyncEvent) -> Void) async throws {
        let have = store.all()
        let alive = await photos.existing(Set(have.values.map(\.assetID)))
        func old(_ i: SyncItem) -> SyncedRow? { have[i.id].flatMap { alive.contains($0.assetID) ? $0 : nil } }
        // New photos first: they need nobody's yes.
        let todo = todo.filter { old($0) == nil } + todo.filter { old($0) != nil }
        var ready: [(file: StagedExport, old: SyncedRow)] = []
        var lineFailures = 0
        var trouble: Error?
        for (n, item) in todo.enumerated() {
            if Task.isCancelled { throw Stop.cancelled }
            if let deadline = opt.deadline, Date() > deadline { break }
            let start = SyncProgress(phase: item.rendered ? .downloading : .rendering, index: n + 1, total: todo.count,
                                     name: item.name, photoID: item.id)
            do {
                let file: StagedExport
                if let got = staging.get(item) { file = got } else {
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
                if let old = old(item) {
                    ready.append((file, old))
                    if ready.reduce(0, { $0 + $1.file.bytes }) > swapBytes {
                        let r = await swap(ready, album: album, opt, event)
                        ready = []
                        guard r == .done else { asked = r == .declined; left.removeAll { $0.id == item.id }; return }
                    }
                } else {
                    var p = start
                    p.phase = .saving
                    event(.progress(p))
                    try await add(file, album: album, event)
                }
                lineFailures = 0
            } catch {
                if let s = error as? Stop { trouble = s; break }
                switch SyncTrouble.of(error) {
                case .cancelled: throw Stop.cancelled
                case .blocked(let m): trouble = Stop.blocked(m)
                case .stale: break   // edited again meanwhile: stays waiting, the next run has the new edit
                case .network:
                    // The server answers, yet this photo keeps breaking off.
                    lineFailures += 1
                    if lineFailures >= 3 { trouble = Stop.offline } else { fail(item, "The transfer kept breaking off.", event) }
                case .photo(let m):
                    staging.remove(item)
                    fail(item, m, event)
                }
                if trouble != nil { break }
            }
            left.removeAll { $0.id == item.id }
        }
        // What is here already goes in, even if the line is dead by now.
        if !ready.isEmpty { asked = await swap(ready, album: album, opt, event) == .declined }
        if let trouble { throw trouble }
    }

    private func fail(_ item: SyncItem, _ message: String, _ event: (SyncEvent) -> Void) {
        store.noteFailure(item.id, message)
        event(.log(.error, "\(item.name): \(message)"))
    }

    /// `variant` is what was asked for: a server that can only make a web copy right now
    /// would otherwise have us fetch and add the same photo on every sync.
    private func row(_ f: StagedExport, asset: String = "", liked: Bool?) -> SyncedRow {
        SyncedRow(photoID: f.item.id, recipeHash: f.recipeHash, variant: f.item.variant, assetID: asset,
                  bytes: f.bytes, syncedAt: Date(), liked: liked)
    }

    /// A photo that isn't in Photos yet.
    private func add(_ f: StagedExport, album: String, _ event: (SyncEvent) -> Void) async throws {
        let store = self.store, like = f.item.favorite
        let blank = row(f, liked: like)
        let id = try await photos.add(staging.file(f.item), created: f.item.captureDate, filename: f.item.name, liked: like ?? false, toAlbum: album) { new in
            var r = blank
            r.assetID = new
            store.intend(r)
        }
        store.commit(row(f, asset: id, liked: like))
        staging.remove(f.item)
        event(.saved(f.item.id))
        event(.log(.added, "Added \(f.item.name)"))
    }

    private enum Swapped { case done, declined, later }

    /// New versions for old copies, together with whatever else waits to be deleted: one question.
    /// Off screen iOS can't ask, so they stay on disk.
    private func swap(_ ready: [(file: StagedExport, old: SyncedRow)], album: String, _ opt: SyncOptions,
                      _ event: @escaping @Sendable (SyncEvent) -> Void) async -> Swapped {
        guard !Task.isCancelled, await opt.mayDelete() else { return .later }
        event(.progress(SyncProgress(phase: .tidying, index: ready.count, total: ready.count)))
        let trash = await spares(opt)
        let rows = Dictionary(ready.map { ($0.file.item.id, row($0.file, liked: $0.old.liked)) }, uniquingKeysWith: { a, _ in a })
        let store = self.store
        do {
            let new = try await photos.swap(ready.map {
                Replacement(file: staging.file($0.file.item), created: $0.file.item.captureDate, filename: $0.file.item.name,
                            photoID: $0.file.item.id, old: $0.old.assetID)
            }, deleting: trash, album: album) { photo, asset in
                guard var r = rows[photo] else { return }
                r.assetID = asset
                store.intend(r)
            }
            guard let new else {
                for r in ready {
                    store.dropIntent(r.file.item.id)
                    store.decline(r.file.item.id, r.file.item.recipe_hash)
                }
                store.markAsked(trash)
                event(.log(.info, "Kept the old version of \(ready.count) photo\(ready.count == 1 ? "" : "s") (not confirmed)"))
                return .declined
            }
            for r in ready {
                guard let id = new[r.file.item.id] else { continue }
                store.commit(row(r.file, asset: id, liked: r.old.liked))
                staging.remove(r.file.item)
                event(.saved(r.file.item.id))
                event(.log(.replaced, "Replaced \(r.file.item.name) (re-edited)"))
            }
            store.forgetTrash(ready.map(\.old.assetID) + trash)
            if !trash.isEmpty { event(.log(.removed, "Removed \(Self.copies(trash.count))")) }
            return .done
        } catch {
            for r in ready { store.dropIntent(r.file.item.id) }
            guard case .photo(let m) = SyncTrouble.of(error) else {
                event(.log(.error, "Replacing: \(error.localizedDescription)"))
                return .later
            }
            // One that Photos won't take spoils the lot: find it.
            if ready.count > 1 {
                let half = ready.count / 2
                let first = await swap(Array(ready[..<half]), album: album, opt, event)
                guard first == .done else { return first }
                return await swap(Array(ready[half...]), album: album, opt, event)
            }
            staging.remove(ready[0].file.item)
            fail(ready[0].file.item, m, event)
            return .done
        }
    }

    private static func copies(_ n: Int) -> String { "\(n) old or deselected cop\(n == 1 ? "y" : "ies")" }

    /// Copies to delete that are still there and that the user hasn't said no to.
    private func spares(_ opt: SyncOptions) async -> [String] {
        let rows = opt.askAgain ? store.trash() : store.unaskedTrash()
        guard !rows.isEmpty else { return [] }
        let alive = await photos.existing(Set(rows.map(\.assetID)))
        store.forgetTrash(rows.map(\.assetID).filter { !alive.contains($0) })
        return rows.map(\.assetID).filter { alive.contains($0) }
    }

    /// Duplicates and deselected photos: one system confirmation for all of them.
    private func tidy(_ opt: SyncOptions, _ event: (SyncEvent) -> Void) async {
        guard await opt.mayDelete() else { return }
        let ids = await spares(opt)
        guard !ids.isEmpty else { return }
        event(.progress(SyncProgress(phase: .tidying, index: ids.count, total: ids.count)))
        do {
            if try await photos.swap([], deleting: ids, album: "", willCreate: { _, _ in }) != nil {
                store.forgetTrash(ids)
                event(.log(.removed, "Removed \(Self.copies(ids.count))"))
            } else {
                store.markAsked(ids)
                event(.log(.info, "Kept \(Self.copies(ids.count)) (deletion not confirmed)"))
            }
        } catch {
            event(.log(.error, "Deleting \(Self.copies(ids.count)): \(error.localizedDescription)"))   // tried again next time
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

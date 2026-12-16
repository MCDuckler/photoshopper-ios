import Foundation
import UIKit

enum ImportItemState: String, Codable {
    case waiting      // not copied off the card yet
    case staging      // copying into the app
    case staged       // in the app, waiting to upload
    case uploading
    case done, duplicate, skipped, failed

    var terminal: Bool { [.done, .duplicate, .skipped, .failed].contains(self) }
}

struct ImportItem: Codable, Identifiable, Hashable {
    let fid: String
    let name: String
    let size: Int64
    let fp: String
    let candidateID: String
    var state: ImportItemState
    var sha256: String?
    var sent: Int64 = 0
    var photoID: String?
    var error: String?
    var id: String { fid }
}

enum ImportBatchState: String, Codable { case running, paused, finished, cancelled }

struct ImportBatch: Codable, Identifiable {
    let id: String              // the server's import session
    var label: String?
    var folder: String?
    var albumName: String?
    let created: Date
    let sourceID: String
    let sourceTitle: String
    var cellular: Bool
    var state: ImportBatchState
    var items: [ImportItem]
    var error: String?
    var cleared: Int?
    var closed = false

    private var counted: [ImportItem] { items.filter { $0.state != .duplicate && $0.state != .skipped } }
    var totalBytes: Int64 { counted.reduce(0) { $0 + $1.size } }
    var sentBytes: Int64 { counted.reduce(0) { $0 + ($1.state == .done ? $1.size : $1.sent) } }
    var progress: Double { totalBytes > 0 ? Double(sentBytes) / Double(totalBytes) : 1 }
    func count(_ s: ImportItemState) -> Int { items.filter { $0.state == s }.count }
    var allTerminal: Bool { items.allSatisfy { $0.state.terminal } }
    /// Not copied off the card yet: the card has to stay (or come back).
    var unstaged: Int { items.filter { $0.state == .waiting || $0.state == .staging }.count }
}

extension Notification.Name { static let p3kImported = Notification.Name("p3kImported") }

/// Imports from the phone/iPad: copies each selected ARW off its source into the app
/// ("staging", with a full sha256), then uploads it in 8 MB chunks on a background
/// URLSession, so a batch keeps going with the screen off or the app closed. Every
/// chunk is resumable: the server says where to continue (409 + `received`). Batches
/// and their state live on disk; on launch the app picks up where it left off.
@MainActor
final class ImportEngine: ObservableObject {
    static let shared = ImportEngine()

    @Published private(set) var batches: [ImportBatch] = []
    @Published var notice: String?

    let transport = UploadTransport()
    private var sources: [String: ImportSource] = [:]
    private var candidates: [String: [String: ImportCandidate]] = [:]
    private var staging: Task<Void, Never>?
    private var inFlight: Set<String> = []          // "batch|fid"
    private var reattached = false

    static let chunk: Int64 = 8 << 20
    /// Copied-but-not-uploaded bytes allowed on the phone at once.
    static var stagingBudget: Int64 { Int64(Settings.importStagingGB) << 30 }
    static let filesInFlight = 2

    private init() {
        load()
        transport.onFinish = { [weak self] desc, status, data, error in
            Task { @MainActor in self?.finished(desc, status: status, data: data, error: error) }
        }
        Task { await reattach() }
    }

    var running: [ImportBatch] { batches.filter { $0.state == .running } }
    var active: Bool { !running.isEmpty }
    var progress: Double {
        let r = running
        let total = r.reduce(Int64(0)) { $0 + $1.totalBytes }
        return total > 0 ? Double(r.reduce(Int64(0)) { $0 + $1.sentBytes }) / Double(total) : 0
    }

    func batch(_ id: String) -> ImportBatch? { batches.first { $0.id == id } }
    func hasSource(_ b: ImportBatch) -> Bool { sources[b.sourceID] != nil }
    func source(_ b: ImportBatch) -> ImportSource? { sources[b.sourceID] }

    // MARK: start

    /// Remember a source and what it holds (also re-attaches a card to unfinished batches).
    func register(_ s: ImportSource, _ cs: [ImportCandidate]) {
        sources[s.sourceID] = s
        var map = candidates[s.sourceID] ?? [:]
        for c in cs { map[c.id] = c }
        candidates[s.sourceID] = map
        // A batch from an earlier launch waiting for this card: match by fingerprint.
        let byFP = Dictionary(cs.compactMap { c in c.fp.map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
        for bi in batches.indices where batches[bi].sourceID == s.sourceID || batches[bi].unstaged > 0 {
            var touched = false
            for ii in batches[bi].items.indices where batches[bi].items[ii].state == .waiting {
                if map[batches[bi].items[ii].candidateID] == nil, let c = byFP[batches[bi].items[ii].fp] {
                    map[batches[bi].items[ii].candidateID] = c
                    touched = true
                }
            }
            if touched { candidates[s.sourceID] = map; sources[batches[bi].sourceID] = s }
        }
        pump()
    }

    func begin(source: ImportSource, candidates cs: [ImportCandidate], label: String?, folder: String?,
               albumID: Int?, newAlbum: String?, cellular: Bool) async throws -> String {
        guard let api = AppModel.shared.api else { throw ImportSourceError.failed("No server set up") }
        register(source, cs)
        let view = try await api.importCreate(cs, label: label, folder: folder, albumID: albumID, newAlbum: newAlbum)
        let byFP = Dictionary(cs.compactMap { c in c.fp.map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
        var items: [ImportItem] = []
        for f in view.files {
            let state: ImportItemState
            switch f.status {
            case "pending": state = .waiting
            case "done": state = .done
            case "duplicate": state = .duplicate
            case "skipped": state = .skipped
            default: state = .failed
            }
            items.append(ImportItem(fid: f.fid, name: f.name, size: f.size, fp: f.fp, candidateID: byFP[f.fp]?.id ?? "",
                                    state: state, sent: f.received ?? 0, photoID: f.photo_id, error: f.error))
        }
        let b = ImportBatch(id: view.id, label: label, folder: view.folder, albumName: view.album_name, created: Date(),
                            sourceID: source.sourceID, sourceTitle: source.title, cellular: cellular,
                            state: .running, items: items)
        batches.removeAll { $0.id == b.id }
        batches.insert(b, at: 0)
        save()
        pump()
        return b.id
    }

    // MARK: the loop

    private func pump() {
        if staging == nil, let next = nextToStage() {
            let (bid, fid) = next
            staging = Task { [weak self] in
                await self?.stage(bid, fid)
                self?.staging = nil
                self?.pump()
            }
        }
        for b in running {
            for it in b.items where it.state == .staged || it.state == .uploading {
                let key = "\(b.id)|\(it.fid)"
                guard !inFlight.contains(key) else { continue }
                guard inFlight.count < Self.filesInFlight else { break }
                sendChunk(b.id, it.fid)
            }
        }
        for b in running where b.allTerminal && !b.closed { Task { await finish(b.id) } }
    }

    private var stagedPending: Int64 {
        running.flatMap(\.items).filter { $0.state == .staged || $0.state == .uploading || $0.state == .staging }
            .reduce(0) { $0 + ($1.size - $1.sent) }
    }

    private func nextToStage() -> (String, String)? {
        guard stagedPending < Self.stagingBudget else { return nil }
        for b in running.reversed() where sources[b.sourceID] != nil {
            if let it = b.items.first(where: { $0.state == .waiting && candidates[b.sourceID]?[$0.candidateID] != nil }) {
                return (b.id, it.fid)
            }
        }
        return nil
    }

    private func update(_ bid: String, _ fid: String, _ f: (inout ImportItem) -> Void) {
        guard let bi = batches.firstIndex(where: { $0.id == bid }),
              let ii = batches[bi].items.firstIndex(where: { $0.fid == fid }) else { return }
        f(&batches[bi].items[ii])
    }

    private func item(_ bid: String, _ fid: String) -> ImportItem? { batch(bid)?.items.first { $0.fid == fid } }

    private func stage(_ bid: String, _ fid: String) async {
        guard let b = batch(bid), let it = item(bid, fid), let src = sources[b.sourceID],
              let cand = candidates[b.sourceID]?[it.candidateID] else { return }
        update(bid, fid) { $0.state = .staging; $0.error = nil }
        let dest = Self.stagingFile(bid, fid)
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let sha = try await src.stage(cand, to: dest)
            let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64) ?? -1
            if size != it.size {
                update(bid, fid) { $0.state = .failed; $0.error = "Copy is \(size) bytes, expected \(it.size)" }
                try? FileManager.default.removeItem(at: dest)
            } else {
                update(bid, fid) { $0.state = .staged; $0.sha256 = sha }
            }
        } catch ImportSourceError.gone(let t) {
            sources[b.sourceID] = nil
            update(bid, fid) { $0.state = .waiting; $0.error = "Reconnect \(t) to continue" }
        } catch {
            update(bid, fid) { $0.state = .failed; $0.error = error.localizedDescription }
        }
        save()
    }

    private func sendChunk(_ bid: String, _ fid: String, earliest: Date? = nil) {
        guard let b = batch(bid), let it = item(bid, fid), let api = AppModel.shared.api else { return }
        let file = Self.stagingFile(bid, fid)
        let len = min(Self.chunk, it.size - it.sent)
        let chunkURL = Self.chunkDir.appendingPathComponent("\(bid)-\(fid)-\(it.sent).part")
        do {
            if !FileManager.default.fileExists(atPath: chunkURL.path) {
                let fh = try FileHandle(forReadingFrom: file)
                defer { try? fh.close() }
                try fh.seek(toOffset: UInt64(it.sent))
                let data = try fh.read(upToCount: Int(max(len, 0))) ?? Data()
                try FileManager.default.createDirectory(at: Self.chunkDir, withIntermediateDirectories: true)
                try data.write(to: chunkURL)
            }
        } catch {
            // The staged copy is gone (storage cleared): copy it again from the card.
            update(bid, fid) { $0.state = .waiting; $0.sent = 0; $0.error = nil }
            save()
            return
        }
        let r = api.importChunkRequest(bid, fid, offset: it.sent, cellular: b.cellular)
        inFlight.insert("\(bid)|\(fid)")
        update(bid, fid) { $0.state = .uploading }
        transport.upload(r, file: chunkURL, description: "\(bid)|\(fid)|\(it.sent)|\(chunkURL.lastPathComponent)", earliest: earliest)
    }

    private func finished(_ desc: String, status: Int, data: Data, error: Error?) {
        let p = desc.split(separator: "|").map(String.init)
        guard p.count == 4 else { return }
        let (bid, fid, offset) = (p[0], p[1], Int64(p[2]) ?? 0)
        let chunkURL = Self.chunkDir.appendingPathComponent(p[3])
        inFlight.remove("\(bid)|\(fid)")
        guard let b = batch(bid), b.state == .running, item(bid, fid) != nil else {
            try? FileManager.default.removeItem(at: chunkURL)
            return
        }
        func retryLater(_ why: String) {
            update(bid, fid) { $0.error = why }
            inFlight.insert("\(bid)|\(fid)")
            if let api = AppModel.shared.api {
                transport.upload(api.importChunkRequest(bid, fid, offset: offset, cellular: b.cellular), file: chunkURL,
                                 description: desc, earliest: Date().addingTimeInterval(15))
            }
        }
        if let error {
            if (error as? URLError)?.code == .cancelled { try? FileManager.default.removeItem(at: chunkURL); return }
            retryLater("Waiting for the server…")
            save()
            return
        }
        try? FileManager.default.removeItem(at: chunkURL)
        switch status {
        case 200..<300:
            if let v = try? JSONDecoder().decode(ImportFileView.self, from: data) { apply(bid, v) }
        case 409:
            let c = try? JSONDecoder().decode(ImportConflict.self, from: data)
            if let r = c?.received { update(bid, fid) { $0.sent = r; $0.state = .staged; $0.error = nil } }
            else { update(bid, fid) { $0.state = .failed; $0.error = c?.detail ?? "Import closed on the server" } }
        case 404:
            update(bid, fid) { $0.state = .failed; $0.error = "No longer on the server" }
        case 507:
            setState(bid, .paused, error: "The server's disk is full")
        case 400, 413, 422:
            let msg = (try? JSONDecoder().decode(ImportConflict.self, from: data))?.detail ?? "HTTP \(status)"
            update(bid, fid) { $0.state = .failed; $0.error = msg }
        case 401, 403:
            setState(bid, .paused, error: "Not signed in to the server (device token?)")
        default:
            update(bid, fid) { $0.state = .staged; $0.error = "Server busy (HTTP \(status)), retrying" }
            save()
            sendChunk(bid, fid, earliest: Date().addingTimeInterval(20))
            return
        }
        save()
        pump()
    }

    private func apply(_ bid: String, _ v: ImportFileView) {
        update(bid, v.fid) { it in
            it.error = v.error
            switch v.status {
            case "pending": it.sent = v.received ?? it.sent; it.state = .staged
            case "done": it.state = .done; it.photoID = v.photo_id; it.sent = it.size
            case "duplicate": it.state = .duplicate
            case "skipped": it.state = .skipped
            default: it.state = .failed
            }
        }
        if let it = item(bid, v.fid), it.state.terminal {
            try? FileManager.default.removeItem(at: Self.stagingFile(bid, v.fid))
        }
    }

    private func setState(_ bid: String, _ s: ImportBatchState, error: String? = nil) {
        guard let bi = batches.firstIndex(where: { $0.id == bid }) else { return }
        batches[bi].state = s
        batches[bi].error = error
        if let error { notice = error }
        save()
    }

    private func finish(_ bid: String) async {
        guard let bi = batches.firstIndex(where: { $0.id == bid }), !batches[bi].closed else { return }
        batches[bi].closed = true
        if let api = AppModel.shared.api { try? await api.importClose(bid) }
        setState(bid, .finished)
        try? FileManager.default.removeItem(at: Self.stagingRoot.appendingPathComponent(bid))
        NotificationCenter.default.post(name: .p3kImported, object: bid)
        let b = batch(bid)
        notice = "Imported \(b?.count(.done) ?? 0) photo\(b?.count(.done) == 1 ? "" : "s")"
    }

    // MARK: user actions

    func pause(_ bid: String) {
        transport.cancel(prefix: bid + "|")
        setState(bid, .paused)
    }

    func resume(_ bid: String) {
        setState(bid, .running)
        Task { await reconcile(bid) ; pump() }
    }

    func cancel(_ bid: String) async {
        transport.cancel(prefix: bid + "|")
        if let api = AppModel.shared.api { try? await api.importClose(bid) }
        if let bi = batches.firstIndex(where: { $0.id == bid }) { batches[bi].closed = true }
        setState(bid, .cancelled)
        try? FileManager.default.removeItem(at: Self.stagingRoot.appendingPathComponent(bid))
    }

    func remove(_ bid: String) {
        batches.removeAll { $0.id == bid && $0.state != .running }
        save()
    }

    func retryFailed(_ bid: String) async {
        guard let api = AppModel.shared.api, let b = batch(bid) else { return }
        for it in b.items where it.state == .failed {
            guard let v = try? await api.importRetry(bid, it.fid) else { continue }
            let staged = FileManager.default.fileExists(atPath: Self.stagingFile(bid, it.fid).path)
            update(bid, it.fid) { $0.sent = v.received ?? 0; $0.state = staged ? .staged : .waiting; $0.error = nil }
        }
        if let bi = batches.firstIndex(where: { $0.id == bid }) { batches[bi].closed = false }
        setState(bid, .running)
        pump()
    }

    /// Delete from the card what the server confirms it holds byte for byte (fingerprint,
    /// size and full sha256). Duplicates that were never copied are hashed on the card first.
    func clearCard(_ bid: String, progress: @escaping @MainActor (String) -> Void) async throws -> (deleted: Int, kept: Int) {
        guard let api = AppModel.shared.api, let b = batch(bid), let src = sources[b.sourceID] else {
            throw ImportSourceError.failed("Connect the card first")
        }
        let wanted = b.items.filter { $0.state == .done || $0.state == .duplicate }
        var hashed: [(ImportItem, String, ImportCandidate)] = []
        for (i, it) in wanted.enumerated() {
            guard let cand = candidates[b.sourceID]?[it.candidateID] else { continue }
            progress("Checking \(i + 1) of \(wanted.count)…")
            let sha: String
            if let s = it.sha256 { sha = s } else { sha = try await src.sha256(cand) }
            hashed.append((it, sha, cand))
        }
        progress("Asking the server…")
        let res = try await api.importVerify(hashed.map { (fp: $0.0.fp, size: $0.0.size, sha256: $0.1) })
        let ok = Set(res.items.filter(\.verified).map(\.fp))
        let del = hashed.filter { ok.contains($0.0.fp) }.map(\.2)
        progress("Deleting \(del.count) from the card…")
        let n = try await src.delete(del)
        if let bi = batches.firstIndex(where: { $0.id == bid }) { batches[bi].cleared = n }
        save()
        return (n, wanted.count - n)
    }

    // MARK: relaunch

    /// After a relaunch: what is still uploading in the background session, and what the
    /// server already has.
    private func reattach() async {
        let live = await transport.descriptions()
        for d in live {
            let p = d.split(separator: "|")
            if p.count == 4 { inFlight.insert("\(p[0])|\(p[1])") }
        }
        reattached = true
        for b in running { await reconcile(b.id) }
        pump()
    }

    private func reconcile(_ bid: String) async {
        guard let api = AppModel.shared.api, let view = try? await api.importSession(bid) else { return }
        for f in view.files {
            guard let it = item(bid, f.fid) else { continue }
            if inFlight.contains("\(bid)|\(f.fid)") { continue }
            if f.status == "pending" {
                let staged = FileManager.default.fileExists(atPath: Self.stagingFile(bid, f.fid).path)
                update(bid, f.fid) { $0.sent = f.received ?? 0; $0.state = staged ? .staged : .waiting }
            } else if !it.state.terminal || it.state == .failed {
                apply(bid, f)
            }
        }
        save()
    }

    // MARK: storage

    static var stagingRoot: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ImportStaging")
        if !FileManager.default.fileExists(atPath: u.path) {
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            var v = URLResourceValues()
            v.isExcludedFromBackup = true
            var m = u
            try? m.setResourceValues(v)
        }
        return u
    }

    static func stagingFile(_ bid: String, _ fid: String) -> URL {
        stagingRoot.appendingPathComponent(bid).appendingPathComponent("\(fid).ARW")
    }

    static var chunkDir: URL { stagingRoot.appendingPathComponent("chunks") }

    private static var stateURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("imports.json")
    }

    private func load() {
        guard let d = try? Data(contentsOf: Self.stateURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        batches = (try? dec.decode([ImportBatch].self, from: d)) ?? []
        for bi in batches.indices {
            for ii in batches[bi].items.indices where batches[bi].items[ii].state == .staging {
                batches[bi].items[ii].state = .waiting
            }
        }
    }

    private func save() {
        // Finished batches older than a week drop off the list.
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        batches.removeAll { $0.state != .running && $0.state != .paused && $0.created < cutoff }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try? enc.encode(batches).write(to: Self.stateURL, options: .atomic)
    }
}

/// The background URLSession for chunk uploads. iOS keeps it going while the app is
/// suspended and relaunches the app to report results.
final class UploadTransport: NSObject, URLSessionDataDelegate {
    static let identifier = "dance.duckduck.p3k.import"
    var onFinish: (@Sendable (String, Int, Data, Error?) -> Void)?
    /// From `application(_:handleEventsForBackgroundURLSession:)`, called once the
    /// session has delivered everything.
    var backgroundCompletion: (() -> Void)?
    private var buffers: [Int: Data] = [:]
    private let lock = NSLock()

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        c.httpMaximumConnectionsPerHost = 4
        c.timeoutIntervalForResource = 7 * 86400
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    func upload(_ r: URLRequest, file: URL, description: String, earliest: Date? = nil) {
        let t = session.uploadTask(with: r, fromFile: file)
        t.taskDescription = description
        if let earliest { t.earliestBeginDate = earliest }
        t.resume()
    }

    func descriptions() async -> [String] {
        await session.allTasks.compactMap(\.taskDescription)
    }

    func cancel(prefix: String) {
        session.getAllTasks { tasks in
            for t in tasks where t.taskDescription?.hasPrefix(prefix) == true { t.cancel() }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        buffers[dataTask.taskIdentifier, default: Data()].append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let data = buffers.removeValue(forKey: task.taskIdentifier) ?? Data()
        lock.unlock()
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        guard let desc = task.taskDescription else { return }
        onFinish?(desc, status, data, error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

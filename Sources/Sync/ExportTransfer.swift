import Foundation

/// Rendered photos coming in while the app runs: straight to disk, with byte progress.
final class ExportDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = ExportDownloader()

    private struct Job {
        let cont: CheckedContinuation<(URL, HTTPURLResponse), Error>
        let progress: @Sendable (Int64, Int64) -> Void
        var file: Result<URL, Error>?
        var last = Date.distantPast
    }
    private var jobs: [Int: Job] = [:]
    private let lock = NSLock()

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 180
        c.timeoutIntervalForResource = 3600
        c.waitsForConnectivity = false
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    /// Lets a cancelled Swift task reach the URL task, whichever comes first.
    private final class Handle: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false
        func set(_ t: URLSessionTask) {
            lock.lock(); task = t; let c = cancelled; lock.unlock()
            if c { t.cancel() }
        }
        func cancel() {
            lock.lock(); cancelled = true; let t = task; lock.unlock()
            t?.cancel()
        }
    }

    func fetch(_ r: URLRequest, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (URL, HTTPURLResponse) {
        let handle = Handle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let t = session.downloadTask(with: r)
                lock.lock()
                jobs[t.taskIdentifier] = Job(cont: cont, progress: progress)
                lock.unlock()
                t.resume()
                handle.set(t)
            }
        } onCancel: { handle.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.lock()
        var report: (@Sendable (Int64, Int64) -> Void)?
        if let j = jobs[downloadTask.taskIdentifier], Date().timeIntervalSince(j.last) > 0.15 {
            jobs[downloadTask.taskIdentifier]?.last = Date()
            report = j.progress
        }
        lock.unlock()
        report?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // iOS deletes the file as soon as this returns
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent("export-" + UUID().uuidString)
        let moved = Result { try FileManager.default.moveItem(at: location, to: keep); return keep }
        lock.lock()
        jobs[downloadTask.taskIdentifier]?.file = moved
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let job = jobs.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let job else { return }
        if let error { job.cont.resume(throwing: error); return }
        guard let http = task.response as? HTTPURLResponse, let file = job.file else {
            job.cont.resume(throwing: URLError(.badServerResponse)); return
        }
        job.cont.resume(with: file.map { ($0, http) })
    }
}

extension API {
    func fetchExport(_ item: SyncItem, into staging: Staging, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> StagedExport {
        let (tmp, http) = try await ExportDownloader.shared.fetch(exportRequest(item), progress: progress)
        guard http.statusCode == 200 else {
            let body = (try? Data(contentsOf: tmp)).map { String(decoding: $0.prefix(300), as: UTF8.self) } ?? ""
            try? FileManager.default.removeItem(at: tmp)
            if http.statusCode == 401, http.value(forHTTPHeaderField: "X-P3K-Gate") != nil {
                Task { @MainActor in AppModel.shared.gateRefused() }
                throw APIError.gate
            }
            if http.statusCode == 409 { throw APIError.stale(body) }
            throw APIError.status(http.statusCode, body)
        }
        return try staging.adopt(tmp, item: item, recipeHash: http.value(forHTTPHeaderField: "X-Recipe-Hash") ?? item.recipe_hash,
                                 expected: http.expectedContentLength)
    }
}

/// `SyncRemote` over whatever route is live.
struct LiveRemote: SyncRemote {
    let api: API
    func syncSet() async throws -> SyncSet {
        var s = try await api.syncSet()
        let ask = s.items.filter { $0.favorite == nil }.map(\.id)
        if !ask.isEmpty {
            let likes = Dictionary(try await api.items(ask).map { ($0.id, $0.isFavorite) }, uniquingKeysWith: { a, _ in a })
            for i in s.items.indices { s.items[i].favorite = s.items[i].favorite ?? likes[s.items[i].id] }
        }
        // liked here a moment ago: the server may not have heard of it
        for u in await Outbox.shared.unsentFlags {
            guard let f = u.favorite else { continue }
            let ids = Set(u.ids)
            for i in s.items.indices where ids.contains(s.items[i].id) { s.items[i].favorite = f }
        }
        return s
    }
    func like(_ ids: [String], _ on: Bool) async throws {
        try await api.setFlags(ids, favorite: on)
        await LibraryStore.shared.flag(ids, favorite: on, hidden: nil)
    }
    func prepare() async { await api.prepare() }
    func fetch(_ item: SyncItem, into staging: Staging, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> StagedExport {
        try await api.fetchExport(item, into: staging, progress: progress)
    }
    func reconnect() async -> Bool { await AppModel.shared.probe() != .offline }
}

/// Carries on when the app leaves the screen: iOS itself fetches the photos that are left,
/// then wakes the app to put them into Photos.
final class BackgroundExports: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundExports()
    static let identifier = "dance.duckduck.p3k.exports"
    /// One batch; the next one starts when the app runs again.
    static let batch = 80

    /// From `application(_:handleEventsForBackgroundURLSession:)`.
    @MainActor var backgroundCompletion: (() -> Void)?

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        // one at a time: each may be a full-size render on the server
        c.httpMaximumConnectionsPerHost = 1
        c.timeoutIntervalForResource = 6 * 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    func wake() { _ = session }

    func start(_ items: [SyncItem], api: API) async {
        let going = Set(await session.allTasks.compactMap(\.taskDescription))
        for item in items.prefix(Self.batch) where Staging.shared.get(item) == nil {
            guard let d = try? JSONEncoder().encode(item) else { continue }
            let desc = String(decoding: d, as: UTF8.self)
            if going.contains(where: { Self.item($0)?.id == item.id }) { continue }
            var r = api.exportRequest(item)
            r.allowsCellularAccess = !Settings.wifiOnly
            let t = session.downloadTask(with: r)
            t.taskDescription = desc
            t.resume()
        }
    }

    /// The app is running again and does it itself (with progress to show).
    func stop() async { for t in await session.allTasks { t.cancel() } }

    private static func item(_ desc: String?) -> SyncItem? {
        desc.flatMap { try? JSONDecoder().decode(SyncItem.self, from: Data($0.utf8)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
              let item = Self.item(downloadTask.taskDescription) else { return }   // the next run sorts it out
        _ = try? Staging.shared.adopt(location, item: item, recipeHash: http.value(forHTTPHeaderField: "X-Recipe-Hash") ?? item.recipe_hash,
                                      expected: http.expectedContentLength)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            await SyncController.shared.importStaged()
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

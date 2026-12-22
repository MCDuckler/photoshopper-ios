import XCTest

private func item(_ id: String, hash: String = "h1", variant: String = "full", full: Bool = true, available: Bool = true) -> SyncItem {
    SyncItem(id: id, variant: variant, filename: id + ".ARW", capture_dt: "2026:12:0\(id.count) 10:00:00", rating: 0, w: 1, h: 1,
             recipe_hash: hash, rendered: true, available: available, full_available: full)
}

/// A server whose line can be cut.
private final class FakeRemote: SyncRemote, @unchecked Sendable {
    var items: [SyncItem] = []
    var errors: [String: [Error]] = [:]      // per photo, thrown in turn
    var online = true
    var cutAfter = Int.max
    var fetched: [String] = []
    var onFetch: ((String) -> Void)?

    func syncSet() async throws -> SyncSet {
        guard online else { throw URLError(.cannotConnectToHost) }
        return SyncSet(head: 1, count: items.count, items: items)
    }
    func prepare() async {}
    func reconnect() async -> Bool { online }
    func fetch(_ i: SyncItem, into staging: Staging, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> StagedExport {
        onFetch?(i.id)
        try Task.checkCancellation()
        if fetched.count >= cutAfter { online = false }
        guard online else { throw URLError(.networkConnectionLost) }
        if var e = errors[i.id], !e.isEmpty { let x = e.removeFirst(); errors[i.id] = e; throw x }
        fetched.append(i.id)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([0xFF, 0xD8, 1, 2]).write(to: tmp)
        progress(4, 4)
        return try staging.adopt(tmp, item: i, recipeHash: i.recipe_hash, expected: 4)
    }
}

private final class FakePhotos: PhotoSink, @unchecked Sendable {
    var assets: Set<String> = []
    var n = 0
    var confirm = true
    var addError: Error?
    var crashAfterCreate = false
    var asked = 0
    func authorize() async -> Bool { true }
    func albumID(named name: String) async throws -> String { "album" }
    func add(_ file: URL, created: Date?, filename: String, toAlbum albumID: String, willCreate: @escaping @Sendable (String) -> Void) async throws -> String {
        if let addError { throw addError }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        n += 1
        willCreate("a\(n)")
        assets.insert("a\(n)")
        if crashAfterCreate { throw CancellationError() }
        return "a\(n)"
    }
    func existing(_ ids: Set<String>) async -> Set<String> { ids.intersection(assets) }
    func delete(_ ids: [String]) async -> Bool {
        asked += 1
        if confirm { assets.subtract(ids) }
        return confirm
    }
    func rescan(albumID: String, into store: SyncStore, progress: @escaping (Int, Int) -> Void) async -> Int { 0 }
}

final class SyncEngineTests: XCTestCase {
    private var dir: URL!
    private var remote: FakeRemote!
    private var photos: FakePhotos!
    private var store: SyncStore!
    private var engine: SyncEngine!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        remote = FakeRemote()
        photos = FakePhotos()
        store = SyncStore(path: dir.appendingPathComponent("s.sqlite").path)
        engine = SyncEngine(remote: remote, store: store, photos: photos, staging: Staging(dir: dir.appendingPathComponent("x")),
                            albumName: "A", delays: [0, 0, 0])
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func run(force: Bool = false, ask: Bool = false, mayDelete: Bool = true) async -> SyncResult {
        var o = SyncOptions()
        o.force = force
        o.askAgain = ask
        o.mayDelete = { mayDelete }
        return await engine.run(o) { _ in }
    }

    func testAddsOnceAndIsIdempotent() async {
        remote.items = [item("a"), item("bb")]
        var r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertEqual(r.counts, SyncCounts(selected: 2, inPhotos: 2))
        r = await run()
        XCTAssertEqual(remote.fetched.count, 2)
        XCTAssertEqual(photos.assets.count, 2)
    }

    /// The old engine counted a dead line against every photo left and gave up on them for good.
    func testLostConnectionBlamesNoPhoto() async {
        remote.items = [item("a"), item("bb"), item("ccc")]
        remote.cutAfter = 1
        for _ in 0..<4 {
            let r = await run()
            XCTAssertEqual(r.outcome.kind, .offline)
        }
        XCTAssertTrue(store.failures().isEmpty)
        remote.cutAfter = .max
        remote.online = true
        let r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertEqual(remote.fetched.sorted(), ["a", "bb", "ccc"])
    }

    func testBlipIsRiddenOut() async {
        remote.items = [item("a")]
        remote.errors["a"] = [URLError(.timedOut), APIError.status(502, "")]
        let r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertTrue(store.failures().isEmpty)
    }

    func testBrokenPhotoFailsAloneAndRetriesWhenAsked() async {
        remote.items = [item("a"), item("bb")]
        remote.errors["a"] = [APIError.status(500, "boom")]
        var r = await run()
        XCTAssertEqual(r.counts, SyncCounts(selected: 2, inPhotos: 1, failed: 1))
        XCTAssertEqual(r.failures.first?.name, "a.ARW")
        r = await run()                       // its turn hasn't come yet
        XCTAssertEqual(r.counts?.failed, 1)
        r = await run(force: true)
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertTrue(r.failures.isEmpty)
    }

    func testCancelLeavesTheRestWaiting() async {
        remote.items = [item("a"), item("bb"), item("ccc")]
        let engine = self.engine!
        let box = TaskBox()
        remote.onFetch = { if $0 == "bb" { box.task?.cancel() } }
        let t = Task { () -> SyncResult in
            try? await Task.sleep(nanoseconds: 20_000_000)
            return await engine.run(SyncOptions()) { _ in }
        }
        box.task = t
        let r = await t.value
        XCTAssertEqual(r.outcome.kind, .interrupted)
        XCTAssertEqual(r.left.map(\.id), ["bb", "ccc"])
        XCTAssertEqual(r.counts, SyncCounts(selected: 3, inPhotos: 1, waiting: 2))
        XCTAssertTrue(store.failures().isEmpty)
    }

    func testCrashAfterCreatingDoesNotDuplicate() async {
        remote.items = [item("a")]
        photos.crashAfterCreate = true
        _ = await run()
        photos.crashAfterCreate = false
        let r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertEqual(photos.assets.count, 1)
    }

    func testReplacedCopyIsRememberedUntilDeleted() async {
        remote.items = [item("a")]
        _ = await run()
        remote.items = [item("a", hash: "h2")]
        _ = await run(mayDelete: false)          // in the background: iOS can't ask
        XCTAssertEqual(photos.asked, 0)
        XCTAssertEqual(photos.assets.count, 2)
        photos.confirm = false
        _ = await run()                          // asks, user says no
        _ = await run()                          // doesn't nag
        XCTAssertEqual(photos.asked, 1)
        photos.confirm = true
        _ = await run(ask: true)
        XCTAssertEqual(photos.assets, ["a2"])
        XCTAssertTrue(store.trash().isEmpty)
    }

    func testReselectingKeepsTheCopy() async {
        remote.items = [item("a")]
        _ = await run()
        remote.items = []
        photos.confirm = false
        _ = await run()
        XCTAssertEqual(store.trash().count, 1)
        remote.items = [item("a")]
        let r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertEqual(remote.fetched, ["a"])
        XCTAssertTrue(store.trash().isEmpty)
    }

    func testFullStorageStopsWithAReason() async {
        remote.items = [item("a"), item("bb")]
        photos.addError = NSError(domain: "PHPhotosErrorDomain", code: 3305)
        var r = await run()
        XCTAssertEqual(r.outcome.kind, .blocked)
        XCTAssertTrue(store.failures().isEmpty)
        photos.addError = nil
        r = await run()
        XCTAssertEqual(remote.fetched, ["a", "bb"], "the downloaded file is used, not fetched again")
        XCTAssertEqual(r.outcome.kind, .upToDate)
    }

    func testBackgroundFilesAreImportedWithoutTheServer() async throws {
        let i = item("a")
        _ = try await remote.fetch(i, into: engine.staging) { _, _ in }
        remote.online = false
        await engine.importStaged { _ in }
        XCTAssertEqual(store.all()["a"]?.assetID, "a1")
        XCTAssertTrue(engine.staging.all().isEmpty)
    }

    func testTruncatedDownloadIsRefused() throws {
        let tmp = dir.appendingPathComponent("t")
        try Data([0xFF, 0xD8, 1]).write(to: tmp)
        XCTAssertThrowsError(try engine.staging.adopt(tmp, item: item("a"), recipeHash: "h", expected: 10))
        XCTAssertNil(engine.staging.get(item("a")))
    }

    func testUnavailableIsNotAFailure() async {
        remote.items = [item("a", available: false)]
        let r = await run()
        XCTAssertEqual(r.counts, SyncCounts(selected: 1, unavailable: 1))
        XCTAssertEqual(r.outcome.kind, .upToDate)
    }
}

private final class TaskBox: @unchecked Sendable { var task: Task<SyncResult, Never>? }

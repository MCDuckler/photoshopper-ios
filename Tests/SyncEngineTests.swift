import XCTest
import SQLite3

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
    var likes: [(ids: [String], on: Bool)] = []

    func syncSet() async throws -> SyncSet {
        guard online else { throw URLError(.cannotConnectToHost) }
        return SyncSet(head: 1, count: items.count, items: items)
    }
    func prepare() async {}
    func reconnect() async -> Bool { online }
    func like(_ ids: [String], _ on: Bool) async throws {
        guard online else { throw URLError(.networkConnectionLost) }
        likes.append((ids, on))
        for i in items.indices where ids.contains(items[i].id) { items[i].favorite = on }
    }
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
    struct Asset { var tag: XMPTag?; var filename: String; var created: Date?; var liked = false; var inAlbum = true; var adjusted = false; var readable = true }
    var all: [String: Asset] = [:]
    var assets: Set<String> { Set(all.keys) }
    var n = 0
    var confirm = true
    var addError: Error?
    var badFile: String?
    var crashAfterCreate = false
    var asked = 0
    var reads = 0
    func authorize() async -> Bool { true }
    func albumID(named name: String) async throws -> String { "album" }
    private func create(_ file: URL, _ created: Date?, _ filename: String, _ liked: Bool) -> String {
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        n += 1
        let parts = file.lastPathComponent.split(separator: ".").map(String.init)     // id.hash.variant.jpg
        all["a\(n)"] = Asset(tag: XMPTag(id: parts[0], hash: parts[1], variant: parts[2]), filename: SyncItem.exportName(filename), created: created, liked: liked)
        return "a\(n)"
    }
    func add(_ file: URL, created: Date?, filename: String, liked: Bool, toAlbum albumID: String, willCreate: @escaping @Sendable (String) -> Void) async throws -> String {
        if let addError { throw addError }
        let id = create(file, created, filename, liked)
        willCreate(id)
        if crashAfterCreate { throw CancellationError() }
        return id
    }
    func look(_ ids: Set<String>) async -> [String: Bool] { all.filter { ids.contains($0.key) }.mapValues(\.liked) }
    func swap(_ new: [Replacement], deleting also: [String], album: String, willCreate: @escaping @Sendable (String, String) -> Void) async throws -> [String: String]? {
        if let badFile, new.contains(where: { $0.photoID == badFile }) { throw NSError(domain: "PHPhotosErrorDomain", code: 3302) }
        asked += 1
        guard confirm else { return nil }
        var ids: [String: String] = [:]
        for r in new {
            let id = create(r.file, r.created, r.filename, all[r.old]?.liked ?? false)
            willCreate(r.photoID, id)
            ids[r.photoID] = id
            all[r.old] = nil
        }
        for a in also { all[a] = nil }
        return ids
    }
    func like(_ ids: [String], _ on: Bool) async throws { for i in ids { all[i]?.liked = on } }
    func merge(_ spare: String, into kept: String) async { if all[spare]?.liked == true { all[kept]?.liked = true } }
    private func found(_ e: (key: String, value: Asset)) -> FoundAsset { FoundAsset(id: e.key, filename: e.value.filename, adjusted: e.value.adjusted) }
    func unknown(inAlbum id: String, named name: String, except known: Set<String>) async -> [FoundAsset] {
        all.filter { $0.value.inAlbum && !known.contains($0.key) }.sorted { $0.key < $1.key }.map(found)
    }
    func taken(_ at: Date, except known: Set<String>) async -> [FoundAsset] {
        all.filter { $0.value.created == at && !known.contains($0.key) }.sorted { $0.key < $1.key }.map(found)
    }
    func tag(_ id: String) async -> TagRead {
        reads += 1
        guard let a = all[id], a.readable else { return .unreadable }
        return a.tag.map { .tag($0) } ?? .none
    }
    /// Something that is in Photos without the record knowing.
    func plant(_ id: String, _ i: SyncItem, hash: String = "h1", _ change: (inout Asset) -> Void = { _ in }) {
        var a = Asset(tag: XMPTag(id: i.id, hash: hash, variant: "full"), filename: i.exportName, created: i.captureDate)
        change(&a)
        all[id] = a
    }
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

    func testNewVersionNeverStandsNextToTheOld() async {
        remote.items = [item("a")]
        _ = await run()
        remote.items = [item("a", hash: "h2")]
        var r = await run(mayDelete: false)      // in the background: iOS can't ask
        XCTAssertEqual(photos.asked, 0)
        XCTAssertEqual(photos.assets, ["a1"])
        XCTAssertEqual(r.counts, SyncCounts(selected: 1, inPhotos: 1, outdated: 1))
        XCTAssertEqual(r.outcome.kind, .upToDate, "nothing to try again by itself")
        photos.confirm = false
        r = await run()                          // asks, user says no
        _ = await run()                          // doesn't nag
        XCTAssertEqual(photos.asked, 1)
        XCTAssertEqual(photos.assets, ["a1"])
        XCTAssertEqual(r.counts?.outdated, 1)
        photos.confirm = true
        r = await run(ask: true)
        XCTAssertEqual(photos.assets, ["a2"])
        XCTAssertEqual(remote.fetched, ["a", "a"], "fetched once per version")
        XCTAssertEqual(r.counts, SyncCounts(selected: 1, inPhotos: 1))
        XCTAssertTrue(store.trash().isEmpty)
        XCTAssertTrue(store.intents().isEmpty)
    }

    func testDecliningAsksOnlyOnce() async {
        remote.items = [item("a"), item("bb")]
        _ = await run()
        remote.items = [item("a", hash: "h2")]    // one re-edited, one deselected
        photos.confirm = false
        _ = await run(ask: true)
        XCTAssertEqual(photos.asked, 1)
        photos.confirm = true
        _ = await run(ask: true)
        XCTAssertEqual(photos.asked, 2)
        XCTAssertEqual(photos.assets, ["a3"])
    }

    func testOneBadReplacementDoesNotStopTheOthers() async {
        remote.items = ["a", "bb", "ccc"].map { item($0) }
        _ = await run()
        remote.items = ["a", "bb", "ccc"].map { item($0, hash: "h2") }
        photos.badFile = "bb"
        let r = await run()
        XCTAssertEqual(r.counts?.failed, 1)
        XCTAssertEqual(r.failures.map(\.id), ["bb"])
        XCTAssertEqual(photos.assets.count, 3)
        XCTAssertEqual(store.all()["bb"]?.recipeHash, "h1")
        XCTAssertEqual(store.all()["ccc"]?.recipeHash, "h2")
    }

    func testReinstallRecognisesEverythingEvenInPieces() async {
        remote.items = [item("a"), item("bb"), item("ccc")]
        for (n, i) in remote.items.enumerated() { photos.plant("x\(n)", i) }
        // the first run gets through one photo only
        store.commit(SyncedRow(photoID: "a", recipeHash: "h1", variant: "full", assetID: "x0", bytes: 0, syncedAt: Date()))
        let r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertEqual(remote.fetched, [])
        XCTAssertEqual(photos.assets.count, 3)
    }

    /// A phone restored from a backup: the record is there, but Photos has given out new ids.
    func testRestoredPhoneAddsNothing() async {
        remote.items = [item("a")]
        _ = await run()
        photos.all = ["z": photos.all["a1"]!]
        let r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertEqual(photos.assets, ["z"])
        XCTAssertEqual(remote.fetched, ["a"])
    }

    func testDuplicatesAreClearedAndTheirLikeKept() async {
        remote.items = [item("a", hash: "h2")]
        photos.plant("old", remote.items[0], hash: "h1") { $0.liked = true }
        photos.plant("new", remote.items[0], hash: "h2")
        photos.plant("own", remote.items[0], hash: "h2") { $0.adjusted = true }   // cropped in Photos
        let r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertEqual(photos.assets, ["new", "own"])
        XCTAssertEqual(photos.all["new"]?.liked, true)
        XCTAssertEqual(remote.items[0].favorite, nil)
        XCTAssertEqual(remote.fetched, [])
    }

    func testCopyOutsideTheAlbumIsFound() async {
        remote.items = [item("a"), item("bb")]
        photos.plant("x", remote.items[0]) { $0.inAlbum = false }
        _ = await run()
        XCTAssertEqual(remote.fetched, ["bb"])
        // a second one of a photo that is known: only the search for duplicates looks for it
        photos.plant("y", remote.items[0]) { $0.inAlbum = false }
        _ = await run()
        XCTAssertEqual(photos.assets, ["x", "y", "a1"])
        var o = SyncOptions()
        o.deep = true
        let r = await engine.run(o) { _ in }
        XCTAssertTrue(r.searched)
        XCTAssertEqual(photos.assets, ["x", "a1"])
    }

    /// Its file is in iCloud and can't be read now: wait, rather than add it a second time.
    func testUnreadableCopyIsNotAddedAgain() async {
        remote.items = [item("a"), item("bb")]
        photos.plant("x", remote.items[0]) { $0.readable = false }
        var r = await run(force: true)
        XCTAssertEqual(remote.fetched, ["bb"])
        XCTAssertEqual(r.counts?.failed, 1)
        photos.all["x"]?.readable = true
        r = await run()
        XCTAssertEqual(r.outcome.kind, .upToDate)
        XCTAssertEqual(photos.assets, ["x", "a1"])
    }

    func testStrangersAreReadOnce() async {
        remote.items = [item("a")]
        photos.plant("x", item("q")) { $0.tag = nil }
        _ = await run()
        _ = await run()
        XCTAssertEqual(photos.reads, 1)
        XCTAssertEqual(photos.assets, ["x", "a1"])
    }

    func testLikesGoBothWays() async {
        remote.items = [item("a"), item("bb")]
        remote.items[0].favorite = true
        remote.items[1].favorite = false
        _ = await run()
        XCTAssertEqual(photos.all["a1"]?.liked, true, "added with its like")
        XCTAssertEqual(photos.all["a2"]?.liked, false)
        photos.all["a2"]?.liked = true            // liked in Photos
        remote.items[0].favorite = false          // unliked in the library
        _ = await run()
        XCTAssertEqual(remote.items.map(\.favorite), [false, true])
        XCTAssertEqual(photos.all["a1"]?.liked, false)
        photos.all["a2"]?.liked = false           // and back
        _ = await run()
        XCTAssertEqual(remote.items.map(\.favorite), [false, false])
        let sent = remote.likes.count
        _ = await run()
        XCTAssertEqual(remote.likes.count, sent, "nothing to say")
    }

    func testFirstComparisonKeepsEveryLike() async {
        remote.items = [item("a"), item("bb")]
        _ = await run()                           // a server that doesn't tell: no likes compared
        XCTAssertNil(store.all()["a"]?.liked)
        photos.all["a1"]?.liked = true
        remote.items[0].favorite = false
        remote.items[1].favorite = true
        _ = await run()
        XCTAssertEqual(remote.items.map(\.favorite), [true, true])
        XCTAssertEqual(photos.all.values.map(\.liked), [true, true])
    }

    func testLikeSurvivesALostLineAndAReEdit() async {
        remote.items = [item("a")]
        remote.items[0].favorite = false
        _ = await run()
        photos.all["a1"]?.liked = true
        remote.online = false
        _ = await run()
        remote.online = true
        remote.items = [item("a", hash: "h2")]
        remote.items[0].favorite = false
        _ = await run()
        XCTAssertEqual(photos.assets, ["a2"])
        XCTAssertEqual(photos.all["a2"]?.liked, true)
        XCTAssertEqual(remote.items[0].favorite, true)
    }

    func testOldRecordIsUpgraded() async {
        let path = dir.appendingPathComponent("old.sqlite").path
        var db: OpaquePointer?
        sqlite3_open(path, &db)
        let cols = "photo_id TEXT NOT NULL, recipe_hash TEXT NOT NULL, variant TEXT NOT NULL, asset_id TEXT NOT NULL, bytes INTEGER NOT NULL DEFAULT 0, synced_at REAL NOT NULL"
        sqlite3_exec(db, """
        CREATE TABLE synced (\(cols), PRIMARY KEY(photo_id)); CREATE TABLE intents (\(cols), PRIMARY KEY(photo_id));
        CREATE TABLE trash (\(cols), asked INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(asset_id));
        CREATE TABLE failures (photo_id TEXT PRIMARY KEY, count INTEGER NOT NULL, last_error TEXT, at REAL NOT NULL);
        INSERT INTO synced VALUES('a','h2','full','n1',5,1.0);
        INSERT INTO trash VALUES('a','h1','full','o1',5,1.0,1), ('gone','h1','full','o2',5,1.0,1);
        PRAGMA user_version = 1;
        """, nil, nil, nil)
        sqlite3_close(db)
        for _ in 0..<2 {
            let s = SyncStore(path: path)
            XCTAssertEqual(s.all()["a"]?.assetID, "n1")
            XCTAssertNil(s.all()["a"]?.liked)
            XCTAssertEqual(s.unaskedTrash().map(\.assetID), ["o1"], "a duplicate is offered again, a kept photo isn't")
        }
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

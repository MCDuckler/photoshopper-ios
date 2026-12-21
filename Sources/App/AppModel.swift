import Foundation
import SwiftUI

/// App-wide state: connection, sync status, log. One instance.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var serverURL: String = Settings.serverURL
    @Published var token: String = Settings.token
    /// The gate (`https://…`) for when the home server isn't on this network, and its device token.
    @Published var remoteURL: String = Settings.remoteURL
    @Published var remoteToken: String = Keychain.get("remoteToken") ?? ""
    @Published private(set) var route: RouteKind = .offline
    /// The gate said no to the device token: stop retrying, ask for a new one.
    @Published var remoteRefused = false
    @Published var connected: Bool = false
    @Published var serverName: String = ""
    @Published var discovered: [DiscoveredServer] = []

    @Published var running: Bool = false
    @Published var progress: Double = 0
    @Published var status: String = "Not synced yet"
    @Published var counts = SyncCounts()
    @Published var lastSync: Date? = Settings.lastSync
    @Published var log: [LogLine] = LogStore.load()

    @Published var tab: AppTab = .library
    @Published var reviewRequest: ReviewRequest?
    /// Somewhere else asks the Library to open this scope (e.g. a finished import's folder).
    @Published var libraryScope: Scope?
    /// The board shown full screen, over everything.
    @Published var board: BoardTarget?

    /// `afterSheet`: a sheet is closing right now, and iOS only presents once it's gone.
    func show(_ b: BoardTarget, afterSheet: Bool = false) {
        guard afterSheet else { board = b; return }
        Task { try? await Task.sleep(nanoseconds: 500_000_000); board = b }
    }

    /// Library → Review with the library's scope and filter.
    func startReview(scope: Scope, filter: RatingFilter) {
        reviewRequest = ReviewRequest(scope: scope, filter: filter)
        tab = .review
    }

    @Published var update: Release?
    @Published var checkingUpdate = false
    @Published var lastUpdateCheck: Date?
    @Published var dismissedBuild: String? = UserDefaults.standard.string(forKey: "dismissedBuild")

    /// Quiet check: on launch and when coming back, at most every 6 h unless forced.
    func checkForUpdate(force: Bool = false) async {
        if !force, let last = lastUpdateCheck, Date().timeIntervalSince(last) < 6 * 3600 { return }
        checkingUpdate = true
        defer { checkingUpdate = false }
        let r = await Updates.latest()
        lastUpdateCheck = Date()
        if let r { update = r }
    }

    var updateAvailable: Bool { update?.isNewer(than: Updates.running) ?? false }
    var showUpdateBanner: Bool { updateAvailable && dismissedBuild != update?.build }

    func dismissUpdate() {
        dismissedBuild = update?.build
        UserDefaults.standard.set(dismissedBuild, forKey: "dismissedBuild")
    }

    private var discovery: Discovery?
    private var pathWatch: PathWatch?
    private var probing: Task<RouteKind, Never>?
    private var lastTrouble = Date.distantPast

    var configured: Bool { !serverURL.isEmpty || !remoteURL.isEmpty }

    /// Follows the live route (home or remote) per request; nil until a server is set up.
    var api: API? { configured ? API.live : nil }

    private var homeAPI: API? {
        guard !serverURL.isEmpty, let u = URL(string: serverURL) else { return nil }
        return API(base: u, token: token.isEmpty ? nil : token)
    }

    private var remoteAPI: API? {
        guard !remoteURL.isEmpty, let u = URL(string: remoteURL), !remoteToken.isEmpty else { return nil }
        return API(base: u, token: remoteToken)
    }

    /// Home first (quick: it's on this network or it isn't), then the gate. Coalesces callers.
    @discardableResult
    func probe() async -> RouteKind {
        if let probing { return await probing.value }
        let t = Task { @MainActor () -> RouteKind in
            var kind = RouteKind.offline
            if let home = homeAPI, let h = try? await home.health(timeout: 1.5) {
                kind = .home
                serverName = h.service
            } else if let remote = remoteAPI {
                do {
                    let h = try await remote.health(timeout: 8)
                    kind = .remote
                    serverName = h.service
                    remoteRefused = false
                } catch APIError.gate {
                    remoteRefused = true
                } catch {}
            }
            apply(kind)
            return kind
        }
        probing = t
        let k = await t.value
        probing = nil
        return k
    }

    private func apply(_ kind: RouteKind) {
        let was = route
        switch kind {
        case .home: Route.shared.set(homeAPI?.base, token: token.isEmpty ? nil : token, kind: .home)
        case .remote: Route.shared.set(remoteAPI?.base, token: remoteToken, kind: .remote)
        case .offline:
            // keep pointing somewhere so requests fail normally (and trigger the next probe)
            if let h = homeAPI { Route.shared.set(h.base, token: token.isEmpty ? nil : token, kind: .offline) }
            else if let r = remoteAPI { Route.shared.set(r.base, token: remoteToken, kind: .offline) }
            else { Route.shared.set(nil, token: nil, kind: .offline) }
        }
        route = kind
        connected = kind != .offline
        if was != kind, kind != .offline { append(.info, "Route: \(kind.label)") }
        if was == .offline, kind != .offline { Task { await Outbox.shared.flush(); await BoardOutbox.shared.flush() } }
    }

    /// A request on the live route failed at the network level: re-probe, at most every 5 s.
    func networkTrouble() {
        guard Date().timeIntervalSince(lastTrouble) > 5 else { return }
        lastTrouble = Date()
        Task { await probe() }
    }

    func gateRefused() {
        guard !remoteRefused else { return }
        remoteRefused = true
        append(.error, "Remote: device token refused")
        Task { await probe() }
    }

    /// Watch for network changes; call once at launch.
    func startRouting() {
        apply(.offline)
        pathWatch = PathWatch { Task { @MainActor in await AppModel.shared.probe() } }
        Task { await probe() }
    }

    func setRemote(url: String, token: String) async -> Bool {
        var u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !u.isEmpty, !u.hasPrefix("http") { u = "https://" + u }
        while u.hasSuffix("/") { u.removeLast() }
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base = URL(string: u), !u.isEmpty, !t.isEmpty else { return false }
        do {
            _ = try await API(base: base, token: t).health(timeout: 10)
        } catch APIError.gate {
            append(.error, "Remote \(u): token refused")
            return false
        } catch {
            append(.error, "Remote \(u): \(error.localizedDescription)")
            return false
        }
        remoteURL = u
        remoteToken = t
        remoteRefused = false
        Settings.remoteURL = u
        Keychain.set("remoteToken", t)
        append(.info, "Remote set: \(u)")
        await probe()
        return true
    }

    func forgetRemote() {
        remoteURL = ""
        remoteToken = ""
        Settings.remoteURL = ""
        Keychain.set("remoteToken", nil)
        Task { await probe() }
    }

    func startDiscovery() {
        discovery = Discovery { [weak self] found in
            Task { @MainActor in self?.discovered = found }
        }
        discovery?.start()
    }

    func stopDiscovery() { discovery?.stop(); discovery = nil }

    func connect(url: String, token: String? = nil) async -> Bool {
        var u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !u.hasPrefix("http") { u = "http://" + u }
        while u.hasSuffix("/") { u.removeLast() }
        serverURL = u
        if let token { self.token = token }
        guard let api = homeAPI else { return false }
        do {
            let h = try await api.health()
            serverName = h.service
            Settings.serverURL = u
            Settings.token = self.token
            append(.info, "Connected to \(u)")
            apply(.home)
            return true
        } catch {
            connected = false
            append(.error, "Could not reach \(u): \(error.localizedDescription)")
            return false
        }
    }

    /// `photoedit://pair?url=…&token=…` or a plain server URL, as the QR shows it.
    func connect(qr: String) async -> Bool {
        guard let comps = URLComponents(string: qr) else { return false }
        let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        // `p3k://remote?url=…&token=…` from `p3k-gate device add NAME --qr`
        if comps.scheme == "p3k", comps.host == "remote" {
            return await setRemote(url: q["url"] ?? "", token: q["token"] ?? "")
        }
        if let url = q["url"], !url.isEmpty { return await connect(url: url, token: q["token"]) }
        if let scheme = comps.scheme, scheme.hasPrefix("http"), let host = comps.host {
            let port = comps.port.map { ":\($0)" } ?? ""
            return await connect(url: "\(scheme)://\(host)\(port)", token: q["token"])
        }
        return false
    }

    func syncIfDue(reason: String) async {
        guard !running else { return }
        if let last = lastSync, Date().timeIntervalSince(last) < 60, reason != "manual" { return }
        await sync(reason: reason)
    }

    func sync(reason: String, deadline: Date? = nil) async {
        guard !running, let api else { return }
        if route == .offline, await probe() == .offline { status = "Server not reachable"; return }
        running = true
        progress = 0
        defer { running = false }
        let engine = SyncEngine(api: api, store: SyncStore.shared, writer: PhotosWriter())
        let result = await engine.run(deadline: deadline) { [weak self] p, text in
            Task { @MainActor in
                self?.progress = p
                self?.status = text
            }
        }
        counts = result.counts
        connected = result.reachedServer
        for line in result.log { append(line.level, line.text) }
        if result.reachedServer {
            lastSync = Date()
            Settings.lastSync = lastSync
        }
        status = result.summary
    }

    func append(_ level: LogLine.Level, _ text: String) {
        log.insert(LogLine(date: Date(), level: level, text: text), at: 0)
        if log.count > 400 { log.removeLast(log.count - 400) }
        LogStore.save(log)
    }
}

enum AppTab: Hashable { case library, boards, review, sync, settings }

struct ReviewRequest: Equatable {
    let scope: Scope
    let filter: RatingFilter
    let n = UUID()
}

struct SyncCounts: Codable, Equatable {
    var selected = 0
    var inPhotos = 0
    var pending = 0
    var failed = 0
}

struct LogLine: Codable, Identifiable, Equatable {
    enum Level: String, Codable { case info, added, replaced, removed, error }
    var id = UUID()
    var date: Date
    var level: Level
    var text: String
}

enum LogStore {
    private static var url: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("log.json") }
    static func load() -> [LogLine] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([LogLine].self, from: d)) ?? []
    }
    static func save(_ lines: [LogLine]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(lines).write(to: url, options: .atomic)
    }
}

enum Settings {
    private static let d = UserDefaults.standard
    static var serverURL: String {
        get { d.string(forKey: "serverURL") ?? "" }
        set { d.set(newValue, forKey: "serverURL") }
    }
    /// The LAN token, in the Keychain (moved from UserDefaults on first launch of 0.8).
    static var token: String {
        get {
            if let t = Keychain.get("lanToken") { return t }
            guard let old = d.string(forKey: "token"), !old.isEmpty else { return "" }
            Keychain.set("lanToken", old)
            d.removeObject(forKey: "token")
            return old
        }
        set { Keychain.set("lanToken", newValue) }
    }

    static var remoteURL: String {
        get { d.string(forKey: "remoteURL") ?? "" }
        set { d.set(newValue, forKey: "remoteURL") }
    }

    static var lastSync: Date? {
        get { d.object(forKey: "lastSync") as? Date }
        set { d.set(newValue, forKey: "lastSync") }
    }
    static var backgroundSync: Bool {
        get { d.object(forKey: "backgroundSync") as? Bool ?? true }
        set { d.set(newValue, forKey: "backgroundSync") }
    }
    static var wifiOnly: Bool {
        get { d.object(forKey: "wifiOnly") as? Bool ?? true }
        set { d.set(newValue, forKey: "wifiOnly") }
    }
    /// Imports may use cellular data (off: they wait for Wi-Fi).
    static var importCellular: Bool {
        get { d.object(forKey: "importCellular") as? Bool ?? false }
        set { d.set(newValue, forKey: "importCellular") }
    }
    /// How many GB of copied-but-not-uploaded photos the app may hold at once.
    static var importStagingGB: Int {
        get { d.object(forKey: "importStagingGB") as? Int ?? 4 }
        set { d.set(newValue, forKey: "importStagingGB") }
    }
    static var albumName: String {
        get { d.string(forKey: "albumName") ?? "Photoshopper" }
        set { d.set(newValue, forKey: "albumName") }
    }
}

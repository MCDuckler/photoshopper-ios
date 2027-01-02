import Foundation
import Combine
import UIKit
import BackgroundTasks

/// Runs the phone sync and holds everything the screens show about it. One run at a time;
/// whatever is asked for during a run gets its own pass right after.
@MainActor
final class SyncController: ObservableObject {
    static let shared = SyncController()

    enum Reason { case manual, selection, open, resume, live, edited, background
        /// The user is waiting for it: retry failed photos, offer declined deletions again.
        var asked: Bool { self == .manual }
        /// May show iOS's delete confirmation.
        var deletes: Bool { self == .manual || self == .selection || self == .open }
    }

    /// What survives a relaunch, so the Sync tab never starts at zero.
    private struct Snapshot: Codable {
        var counts = SyncCounts()
        var outcome = SyncOutcome()
        var failures: [SyncFailure] = []
        var inPhotos: Set<String> = []
    }

    @Published private(set) var running = false
    @Published private(set) var progress = SyncProgress()
    @Published private(set) var counts: SyncCounts
    @Published private(set) var outcome: SyncOutcome
    @Published private(set) var failures: [SyncFailure]
    @Published private(set) var inPhotos: Set<String>
    /// Old copies still in Photos because the deletion wasn't confirmed.
    @Published private(set) var oldCopies = 0
    /// Rough time left in this run, once a few photos went through.
    @Published private(set) var remaining: TimeInterval?

    private var task: Task<Void, Never>?
    private var queued: Reason?
    private var soon: Task<Void, Never>?
    private var soonReason: Reason?
    private var left: [SyncItem] = []
    private var stoppedByUser = false
    private var lastEnd = Date.distantPast
    private var firstDone: (index: Int, at: Date)?
    private var systemTask: BGTask?      // a BGContinuedProcessingTask (iOS 26)
    private var systemRequested = false
    private var edits: AnyCancellable?

    private static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("sync-status.json")
    }

    private init() {
        let s = (try? Data(contentsOf: Self.url)).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) } ?? Snapshot()
        counts = s.counts
        outcome = s.outcome
        failures = s.failures
        inPhotos = s.inPhotos
        oldCopies = SyncStore.shared.trash().count
        // A synced photo was changed here: likes go over at once, a new look once the edits settle.
        edits = Outbox.shared.changes.sink { [weak self] c in
            Task { @MainActor in
                guard let self else { return }
                switch c {
                case .edited(let id, _, _): if self.inPhotos.contains(id) { self.request(.edited, after: 20) }
                case .flags(let ids, let f, _): if f != nil, !self.inPhotos.isDisjoint(with: ids) { self.request(.live, after: 2) }
                default: break
                }
            }
        }
    }

    /// Changes made elsewhere.
    func heard(_ b: LiveBatch) {
        if b.phone || !inPhotos.isDisjoint(with: b.flagged) { request(.live, after: 2) }
        else if !inPhotos.isDisjoint(with: b.edited) { request(.edited, after: 20) }
    }

    /// Reads the album anew and looks through the whole Photos library for second copies.
    func searchForDuplicates() async {
        Settings.searchedPhotos = false
        SyncStore.shared.forgetForeign()
        await sync(.manual)
    }

    private func save() {
        let s = Snapshot(counts: counts, outcome: outcome, failures: failures, inPhotos: inPhotos)
        try? JSONEncoder().encode(s).write(to: Self.url, options: .atomic)
    }

    // MARK: asking for a sync

    /// Bursts (tapping several photos) become one run.
    func request(_ reason: Reason, after seconds: Double = 0.8) {
        if soon != nil, soonReason != .edited, reason == .edited || reason == .live { return }   // one is coming anyway
        soon?.cancel()      // more edits: wait until they are done
        soonReason = reason
        soon = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            guard !Task.isCancelled else { return }
            soon = nil
            await sync(reason)
        }
    }

    /// On opening the app, and every 20 s while it is on screen.
    func resumeIfNeeded(opened: Bool = false) {
        guard task == nil, AppModel.shared.configured else { return }
        let since = Date().timeIntervalSince(lastEnd)
        if opened {
            stoppedByUser = false
            if since > 60 || outcome.resumes { request(.open, after: 0) }
            return
        }
        guard !stoppedByUser, AppModel.shared.connected, outcome.resumes, since > 45 else { return }
        if counts.waiting > 0 || outcome.kind != .incomplete || failures.contains(where: { $0.nextTry <= Date() }) {
            request(.resume, after: 0)
        }
    }

    func sync(_ reason: Reason, deadline: Date? = nil) async {
        if let task {
            // One more pass after this one; a user's request outranks an automatic one.
            if queued.map({ !$0.asked }) ?? true { queued = reason }
            await task.value
            return
        }
        guard AppModel.shared.configured else { return }
        if reason != .resume { stoppedByUser = false }
        let t = Task { await self.loop(reason, deadline: deadline) }
        task = t
        await t.value
    }

    func stop(byUser: Bool = false) {
        if byUser { stoppedByUser = true }
        queued = nil
        task?.cancel()
    }

    // MARK: running

    private func loop(_ first: Reason, deadline: Date?) async {
        running = true
        let grace = Grace { SyncController.shared.graceEnded() }
        await BackgroundExports.shared.stop()
        var reason = first
        while true {
            queued = nil
            await pass(reason, deadline: deadline)
            guard !Task.isCancelled, let next = queued, outcome.kind != .offline, outcome.kind != .blocked else { break }
            reason = next
        }
        // Off screen with photos left: iOS carries on downloading without the app.
        if UIApplication.shared.applicationState != .active { await handOff() }
        lastEnd = Date()
        running = false
        remaining = nil
        UIApplication.shared.isIdleTimerDisabled = false
        endSystemTask()
        task = nil
        grace.end()
        BackgroundSync.schedule()
        // asked for while this run was winding down
        if let q = queued { queued = nil; request(q, after: 0) }
    }

    private func pass(_ reason: Reason, deadline: Date?) async {
        progress = SyncProgress()
        firstDone = nil
        remaining = nil
        let model = AppModel.shared
        if model.route == .offline, await model.probe() == .offline {
            outcome = SyncOutcome(kind: .offline, message: model.remoteRefused ? "The remote device token was refused. Set a new one in Settings." : "The server can't be reached.")
            save()
            return
        }
        guard let api = model.api else { return }
        UIApplication.shared.isIdleTimerDisabled = UIApplication.shared.applicationState == .active
        var opt = SyncOptions()
        opt.force = reason.asked
        opt.askAgain = reason.asked
        opt.deadline = deadline
        let deletes = reason.deletes
        opt.deep = deletes && !Settings.searchedPhotos
        opt.mayDelete = { await MainActor.run { deletes && UIApplication.shared.applicationState == .active } }
        let interactive = reason == .manual || reason == .selection
        await Outbox.shared.flush()     // likes made here come first
        let engine = Self.engine(api)
        let r = await engine.run(opt) { e in
            DispatchQueue.main.async { MainActor.assumeIsolated { SyncController.shared.handle(e, interactive: interactive) } }
        }
        await Task.yield()
        if r.searched { Settings.searchedPhotos = true }
        PhotosWatch.shared.start()
        if let c = r.counts {
            counts = c
            failures = r.failures
            inPhotos = r.inPhotos
            left = r.left
            model.lastSync = Date()
            Settings.lastSync = model.lastSync
        }
        outcome = r.outcome
        oldCopies = SyncStore.shared.trash().count
        save()
    }

    private static func engine(_ api: API) -> SyncEngine {
        SyncEngine(remote: LiveRemote(api: api), store: .shared, photos: PhotosWriter(), staging: .shared, albumName: Settings.albumName)
    }

    private func handle(_ e: SyncEvent, interactive: Bool) {
        switch e {
        case .progress(let p):
            guard running else { return }
            progress = p
            estimate(p)
            if interactive, p.total >= 2, p.photoID != nil { askSystemTask() }
            updateSystemTask()
        case .log(let level, let text): AppModel.shared.append(level, text)
        case .saved(let id):
            if inPhotos.insert(id).inserted {
                counts.inPhotos += 1
                counts.waiting = max(0, counts.waiting - 1)
            }
        }
    }

    private func estimate(_ p: SyncProgress) {
        guard p.photoID != nil else { remaining = nil; return }
        guard let f = firstDone else { firstDone = (p.index, Date()); return }
        let done = p.index - f.index
        guard done >= 3 else { return }
        remaining = Date().timeIntervalSince(f.at) / Double(done) * Double(p.total - p.index + 1)
    }

    /// Files iOS fetched while the app was away.
    func importStaged() async {
        if let task { await task.value; return }
        guard !Staging.shared.all().isEmpty else { return }
        let t = Task {
            running = true
            let grace = Grace { SyncController.shared.stop() }
            await Self.engine(API.live).importStaged { e in
                DispatchQueue.main.async { MainActor.assumeIsolated { SyncController.shared.handle(e, interactive: false) } }
            }
            await Task.yield()
            running = false
            oldCopies = SyncStore.shared.trash().count
            save()
            task = nil
            grace.end()
        }
        task = t
        await t.value
        if let q = queued { queued = nil; request(q, after: 0) }
    }

    // MARK: leaving the screen

    private func graceEnded() {
        guard systemTask == nil else { return }   // iOS lets this run finish
        stop()
    }

    private func handOff() async {
        guard Settings.backgroundSync, !stoppedByUser, AppModel.shared.route != .offline,
              outcome.kind == .interrupted || outcome.kind == .incomplete, !left.isEmpty, let api = AppModel.shared.api else { return }
        await BackgroundExports.shared.start(left, api: api)
    }

    // MARK: iOS 26: keeps running off screen, with progress on the Lock Screen

    private static let continuedID = (Bundle.main.bundleIdentifier ?? "dance.duckduck.p3k") + ".syncnow"
    private static var continuedAllowed = false

    /// Once, at launch. SideStore's bundle IDs differ from ours, hence the runtime identifier.
    static func registerContinued() {
        guard #available(iOS 26.0, *) else { return }
        continuedAllowed = BGTaskScheduler.shared.register(forTaskWithIdentifier: continuedID, using: .main) { task in
            MainActor.assumeIsolated { SyncController.shared.adopt(task) }
        }
    }

    private func askSystemTask() {
        guard #available(iOS 26.0, *), Self.continuedAllowed, !systemRequested, systemTask == nil,
              UIApplication.shared.applicationState == .active else { return }
        systemRequested = true
        let r = BGContinuedProcessingTaskRequest(identifier: Self.continuedID, title: "Syncing to Photos", subtitle: headline)
        r.strategy = .fail
        try? BGTaskScheduler.shared.submit(r)   // refused: the grace period and the hand-off cover it
    }

    private func adopt(_ t: BGTask) {
        guard running, systemRequested else { t.setTaskCompleted(success: true); return }
        systemTask = t
        t.expirationHandler = { DispatchQueue.main.async { MainActor.assumeIsolated { SyncController.shared.stop() } } }
        updateSystemTask()
    }

    private func updateSystemTask() {
        guard #available(iOS 26.0, *), let t = systemTask as? BGContinuedProcessingTask else { return }
        t.progress.totalUnitCount = 1000
        t.progress.completedUnitCount = Int64(progress.fraction * 1000)
        if t.subtitle != headline { t.updateTitle("Syncing to Photos", subtitle: headline) }
    }

    private func endSystemTask() {
        if let t = systemTask { t.setTaskCompleted(success: outcome.kind == .upToDate) }
        else if systemRequested { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.continuedID) }
        systemTask = nil
        systemRequested = false
    }

    // MARK: words

    var headline: String {
        if running {
            switch progress.phase {
            case .checking: return "Checking…"
            case .scanning: return "Reading the album \(progress.index) of \(progress.total)"
            case .tidying: return "Clearing old copies…"
            case .retrying: return progress.total > 0 ? "Reconnecting at \(progress.index) of \(progress.total)" : "Reconnecting…"
            default: return "Photo \(progress.index) of \(progress.total)"
            }
        }
        switch outcome.kind {
        case .never: return "Not synced yet"
        case .upToDate: return counts.selected == 0 ? "No photos selected" : "All in Photos"
        case .incomplete: return counts.waiting > 0 ? "\(counts.waiting) still to go" : "\(counts.failed) failed"
        case .offline: return "Server not reachable"
        case .interrupted: return stoppedByUser ? "Stopped" : "Paused"
        case .blocked: return "Needs your attention"
        }
    }

    var detail: String {
        if running {
            switch progress.phase {
            case .checking: return "Comparing photos and likes with your Photos library."
            case .scanning: return "Recognising photos that are already there, so nothing is added twice."
            case .tidying: return "iOS asks before anything is deleted."
            case .retrying(let n): return "Connection lost. Try \(n) of 3."
            case .rendering: return "\(progress.name) · rendering on the server"
            case .saving: return "\(progress.name) · saving to Photos"
            case .downloading:
                guard progress.got > 0 else { return "\(progress.name) · starting download" }
                let got = ByteCountFormatter.string(fromByteCount: progress.got, countStyle: .file)
                guard progress.expected > 0 else { return "\(progress.name) · \(got)" }
                return "\(progress.name) · \(got) of \(ByteCountFormatter.string(fromByteCount: progress.expected, countStyle: .file))"
            }
        }
        switch outcome.kind {
        case .never: return "Pick photos in the Library, then Sync to phone."
        case .upToDate: return counts.selected == 0 ? "Pick photos in the Library, then Sync to phone." : "iCloud Photos uploads them from there."
        case .offline: return outcome.message + " Continues by itself once it's back."
        case .interrupted: return stoppedByUser ? "Tap Sync now to go on." : "Continues by itself; nothing is fetched twice."
        case .incomplete, .blocked: return outcome.message
        }
    }

    /// Selected photos not in Photos yet (tab badge).
    var open: Int { counts.waiting + counts.failed }
}

/// The half minute iOS grants an app that just left the screen.
@MainActor
private final class Grace {
    private var id = UIBackgroundTaskIdentifier.invalid
    init(_ expired: @escaping @MainActor () -> Void) {
        id = UIApplication.shared.beginBackgroundTask(withName: "sync") { [weak self] in
            MainActor.assumeIsolated {
                expired()
                // leave the run a moment to stop cleanly and hand over what is left
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    self?.end()
                }
            }
        }
    }
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

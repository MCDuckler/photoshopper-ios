import SwiftUI

/// Behind the button at the top right: what the phone sync is doing, what is left, and what went
/// wrong; import and settings.
struct StatusView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var sync = SyncController.shared
    @ObservedObject private var outbox = Outbox.shared
    @ObservedObject private var boardOutbox = BoardOutbox.shared
    @ObservedObject private var imports = ImportEngine.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(spacing: 8) {
                        Star().fill(Theme.red).frame(width: 14, height: 14)
                        Theme.label("Photoshopper3000")
                        Spacer()
                        RouteBadge()
                    }
                    VStack(spacing: 0) {
                        Hairline()
                        Button { model.openImport() } label: {
                            line("Import Photos", "square.and.arrow.down.on.square", imports.active ? "\(Int(imports.progress * 100)) %" : nil)
                        }
                        Hairline()
                        NavigationLink { SettingsView() } label: { line("Settings", "gearshape", model.updateAvailable ? "Update" : nil) }
                        Hairline()
                    }
                    .buttonStyle(.plain)
                    status
                    stats
                    buttons
                    if !sync.failures.isEmpty { failed }
                    if sync.oldCopies > 0 || updates > 0, !sync.running { old }
                    waiting
                    about
                    NavigationLink { LogView() } label: {
                        HStack { Theme.label("Activity"); Spacer(); Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary) }
                    }
                    .buttonStyle(.plain)
                }
                .padding(20)
            }
            .refreshable { await sync.sync(.manual) }
            .navigationTitle("Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
    }

    private func line(_ title: String, _ icon: String, _ note: String?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(Theme.red).frame(width: 24)
            Text(title).font(.custom("Helvetica Neue", size: 16))
            Spacer()
            if let note { Text(note).font(.custom("Helvetica Neue", size: 13)).foregroundStyle(Theme.red).monospacedDigit() }
            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
        }
        .frame(height: 48)
        .contentShape(Rectangle())
    }

    private var symbol: String {
        if sync.running { return "arrow.triangle.2.circlepath" }
        switch sync.outcome.kind {
        case .upToDate: return "checkmark.circle.fill"
        case .offline: return "wifi.slash"
        case .blocked: return "exclamationmark.triangle.fill"
        case .incomplete: return sync.counts.failed > 0 ? "exclamationmark.circle" : "clock"
        case .interrupted: return "pause.circle"
        case .never: return "iphone"
        }
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol).font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.red)
                Text(sync.headline).font(.custom("Helvetica Neue", size: 26).weight(.bold)).monospacedDigit()
            }
            Text(sync.detail).font(.custom("Helvetica Neue", size: 13)).foregroundStyle(.secondary).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
            if sync.running {
                if sync.progress.total > 0 {
                    ProgressView(value: sync.progress.fraction).tint(Theme.red)
                } else {
                    ProgressView().controlSize(.small)
                }
                if let s = sync.remaining { Theme.meta(Self.left(s)) }
            } else if let last = model.lastSync {
                Theme.meta("Last checked \(last.formatted(.relative(presentation: .named)))")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private static func left(_ s: TimeInterval) -> String {
        s < 60 ? "Less than a minute left" : "About \(Int((s / 60).rounded(.up))) min left"
    }

    private var stats: some View {
        HStack(spacing: 22) {
            stat("Selected", sync.counts.selected)
            stat("In Photos", sync.counts.inPhotos)
            stat("To go", sync.counts.waiting)
            if updates > 0 { stat("Edited", updates) }
            stat("Failed", sync.counts.failed, warn: sync.counts.failed > 0)
            if sync.counts.unavailable > 0 { stat("RAW missing", sync.counts.unavailable) }
        }
    }

    private var buttons: some View {
        VStack(alignment: .leading, spacing: 16) {
            if sync.running {
                TextButton(title: "Stop") { sync.stop(byUser: true) }
            } else {
                TextButton(title: "Sync now", primary: true) { Task { await sync.sync(.manual) } }
            }
            if sync.outcome.kind == .blocked, !sync.running {
                Button {
                    if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                } label: { Theme.label("Open iOS Settings").foregroundStyle(Theme.red) }
            }
            Button {
                if let u = URL(string: "photos-redirect://") { UIApplication.shared.open(u) }
            } label: { Theme.label("Open Photos").foregroundStyle(Theme.red) }
        }
    }

    private var failed: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Theme.label("Failed")
                Spacer()
                if !sync.running {
                    Button("Retry now") { Task { await sync.sync(.manual) } }
                        .font(.custom("Helvetica Neue", size: 13).weight(.medium))
                }
            }
            ForEach(sync.failures.prefix(20)) { f in
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.name).font(.custom("Helvetica Neue", size: 13).weight(.medium))
                    Text(f.error).font(.custom("Helvetica Neue", size: 12)).foregroundStyle(Theme.red).lineLimit(3)
                    Theme.meta(f.nextTry > Date() ? "Next try \(f.nextTry.formatted(.relative(presentation: .named)))" : "Tried again with the next sync")
                }
            }
            if sync.failures.count > 20 { Theme.meta("and \(sync.failures.count - 20) more") }
        }
    }

    private var updates: Int { sync.counts.outdated ?? 0 }

    private var old: some View {
        VStack(alignment: .leading, spacing: 4) {
            Theme.label("Needs your OK")
            if updates > 0 {
                Theme.meta("\(updates) photo\(updates == 1 ? " was" : "s were") edited again. The new look takes the old one's place once you allow it, so none is there twice.")
            }
            if sync.oldCopies > 0 {
                Theme.meta("\(sync.oldCopies) duplicate or deselected photo\(sync.oldCopies == 1 ? " is" : "s are") still in Photos.")
            }
            Button(updates > 0 ? "Update Photos" : "Clear them") { Task { await sync.sync(.manual) } }.font(.custom("Helvetica Neue", size: 13).weight(.medium))
        }
    }

    @ViewBuilder private var waiting: some View {
        if outbox.pending > 0 || outbox.lastError != nil {
            VStack(alignment: .leading, spacing: 4) {
                Theme.label("Waiting to send")
                Theme.meta(outbox.pending == 0 ? "Everything sent." : "\(outbox.pending) rating/album change\(outbox.pending == 1 ? "" : "s") queued — sent when the server is reachable.")
                if let e = outbox.lastError { Text(e).font(.custom("Helvetica Neue", size: 12)).foregroundStyle(Theme.red) }
                Button("Send now") { Task { await Outbox.shared.flush() } }.font(.custom("Helvetica Neue", size: 13).weight(.medium))
            }
        }
        if boardOutbox.pending > 0 {
            Theme.meta("\(boardOutbox.pending) board change\(boardOutbox.pending == 1 ? "" : "s") waiting for the server.")
        }
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 6) {
            Theme.label("Photos album · \(Settings.albumName)")
            Theme.meta("Likes are shared: a heart given in Photos shows here and on the computer, and the other way round.")
            Theme.meta("“In Photos” means the photo is in this phone's library. The upload to iCloud after that is up to iOS, and iOS doesn't tell apps about it: the Photos app shows it at the top or bottom of the library.")
        }
    }

    private func stat(_ k: String, _ v: Int, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k.uppercased()).font(.custom("Helvetica Neue", size: 9)).tracking(1.4).foregroundStyle(.secondary)
            Text("\(v)").font(.custom("Helvetica Neue", size: 20).weight(.bold)).monospacedDigit().foregroundStyle(warn ? Theme.red : .primary)
        }
    }
}

/// Where a selected photo stands, for the grid badge and the viewer.
enum PhoneState { case none, waiting, active, inPhotos, failed

    @MainActor static func of(_ id: String, selected: Bool, _ s: SyncController) -> PhoneState {
        guard selected else { return .none }
        if s.running, s.progress.photoID == id { return .active }
        if s.failures.contains(where: { $0.id == id }) { return .failed }
        return s.inPhotos.contains(id) ? .inPhotos : .waiting
    }

    var symbol: String {
        switch self {
        case .none, .inPhotos: return "iphone"
        case .waiting: return "clock"
        case .active: return "arrow.down"
        case .failed: return "exclamationmark"
        }
    }

    var label: String {
        switch self {
        case .none: return "Sync to phone"
        case .waiting: return "Waiting to sync"
        case .active: return "Syncing now"
        case .inPhotos: return "In Photos"
        case .failed: return "Sync failed"
        }
    }
}

/// The grid badge. Watches the sync itself, so progress redraws badges and not the grid.
struct PhoneBadge: View {
    let id: String
    @ObservedObject private var sync = SyncController.shared
    init(id: String) { self.id = id }

    var body: some View {
        let state = PhoneState.of(id, selected: true, sync)
        Image(systemName: state.symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
            .frame(width: 12, height: 12)
            .padding(3).background(state == .inPhotos || state == .failed ? Theme.red : Color.black.opacity(0.55)).padding(4)
            .accessibilityLabel(state.label)
    }
}

/// The viewer's phone button: what tapping does, and where the photo stands.
struct PhoneStateLabel: View {
    let id: String
    let selected: Bool
    @ObservedObject private var sync = SyncController.shared
    init(id: String, selected: Bool) { self.id = id; self.selected = selected }

    var body: some View {
        let state = PhoneState.of(id, selected: selected, sync)
        HStack(spacing: 8) {
            Image(systemName: state == .none ? "iphone.and.arrow.forward" : state == .inPhotos ? "checkmark" : state.symbol)
            Text(state == .none ? "SYNC TO PHONE" : "\(state.label.uppercased()) — TAP TO REMOVE")
                .font(.custom("Helvetica Neue", size: 12).weight(.bold)).tracking(1.2)
        }
    }
}

import SwiftUI

/// The top of a tab: its name, what is in it, its buttons, and the way to sync and settings.
struct ScreenHeader<Trailing: View>: View {
    let title: String
    let sub: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.custom("Helvetica Neue", size: 22).weight(.bold)).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(sub).font(.custom("Helvetica Neue", size: 12)).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
            }
            Spacer(minLength: 0)
            trailing
            StatusButton()
        }
        .font(.system(size: 18))
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }
}

extension ScreenHeader where Trailing == EmptyView {
    init(title: String, sub: String) { self.init(title: title, sub: sub) { EmptyView() } }
}

/// Top right on every tab: how the phone sync, an import and waiting changes stand. Opens the
/// screen about them.
struct StatusButton: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var sync = SyncController.shared
    @ObservedObject private var imports = ImportEngine.shared
    @ObservedObject private var outbox = Outbox.shared
    @ObservedObject private var boardOutbox = BoardOutbox.shared

    private struct Look { let icon: String; var part: Double = 0; var warn = false; let says: String }

    private var look: Look {
        if imports.active { return Look(icon: "arrow.up", part: imports.progress, says: "Importing, \(Int(imports.progress * 100)) percent") }
        if sync.running { return Look(icon: "arrow.down", part: sync.progress.total > 0 ? sync.progress.fraction : 0.05, says: "Syncing to the phone") }
        if app.remoteRefused || sync.outcome.kind == .blocked { return Look(icon: "exclamationmark", part: 1, warn: true, says: "Sync needs you") }
        if sync.counts.failed > 0 { return Look(icon: "exclamationmark", part: 1, warn: true, says: "\(sync.counts.failed) failed to sync") }
        if app.route == .offline { return Look(icon: "wifi.slash", says: "Offline") }
        let n = outbox.pending + boardOutbox.pending + sync.counts.waiting
        return n > 0 ? Look(icon: "clock", says: "\(n) waiting") : Look(icon: "checkmark", says: "Up to date")
    }

    var body: some View {
        let l = look
        Button { app.showStatus = true } label: {
            ZStack {
                Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 2)
                Circle().trim(from: 0, to: l.part).stroke(Theme.red, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: l.icon).font(.system(size: 10, weight: .bold)).foregroundStyle(l.warn ? Theme.red : .primary)
            }
            .frame(width: 26, height: 26)
            .padding(6)
            .contentShape(Rectangle())
            .padding(-6)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sync and settings")
        .accessibilityValue(l.says)
        .accessibilityIdentifier("status")
    }
}

/// The search field of a tab. (The system's lives in a navigation bar, which these don't have.)
struct SearchField: View {
    let prompt: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(.secondary)
            field
                .font(.custom("Helvetica Neue", size: 16))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary).padding(6) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var field: some View {
        if let focus { TextField(prompt, text: $text).focused(focus) } else { TextField(prompt, text: $text) }
    }
}

/// Words side by side, the chosen one underlined.
struct UnderlineTabs<T: Hashable>: View {
    let items: [(T, String)]
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 20) {
            ForEach(items, id: \.0) { it in
                Button { selection = it.0 } label: {
                    Text(it.1)
                        .font(.custom("Helvetica Neue", size: 14).weight(it.0 == selection ? .bold : .regular))
                        .foregroundStyle(it.0 == selection ? .primary : .secondary)
                        .padding(.vertical, 9)
                        .overlay(alignment: .bottom) { if it.0 == selection { Rectangle().fill(Theme.red).frame(height: 2.5) } }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(it.0 == selection ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

/// A round-ended choice: black when on.
struct Chip: View {
    let title: String
    var icon: String? = nil
    var on = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon { Image(systemName: icon).font(.system(size: 11, weight: .bold)) }
                Text(title).lineLimit(1)
            }
            .font(.custom("Helvetica Neue", size: 13).weight(on ? .bold : .regular))
            .padding(.horizontal, 13).padding(.vertical, 8)
            .foregroundStyle(on ? Color(uiColor: .systemBackground) : .primary)
            .background(on ? Color.primary : Color.primary.opacity(0.07), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

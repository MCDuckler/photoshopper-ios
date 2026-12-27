import SwiftUI

/// The Library tab: everything by time, as years, months or all photos.
struct LibraryView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var lib = LibraryModel()
    @ObservedObject private var store = LibraryStore.shared
    @ObservedObject private var imports = ImportEngine.shared
    @ObservedObject private var cams = CameraBrowser.shared
    @State private var level = TimeLevel.all
    @State private var jump: GridJump?
    @State private var spot = GridSpot()
    /// The card on top in Years and Months, and the one it opened at.
    @State private var card: String?
    @State private var cardWas: String?

    private let below: CGFloat = 58

    var body: some View {
        // the grid stays under the cards: it keeps its place, and is there at once
        PhotoPane(lib: lib, jump: jump, spot: spot, below: below)
            .accessibilityHidden(level != .all)
            .overlay {
                if level != .all, !lib.items.isEmpty {
                    TimeCards(periods: lib.periods(level == .years ? Period.year : Period.month), level: level, at: $card, below: below + 8, open: open)
                        .id(level)
                }
            }
            .overlay(alignment: .bottom) {
                if !lib.selecting, !lib.items.isEmpty { LevelSwitch(level: level) { go($0) }.padding(.bottom, 10) }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    header
                    if !lib.selecting { FilterChips(lib: lib); camera }
                }
                .background(.bar)
            }
            .task { await store.sync() }
            .onChange(of: app.libraryJump) { _, j in
                guard let j else { return }
                app.libraryJump = nil
                lib.endSelection()
                if !j.isEmpty {
                    // the photos meant must not be filtered away, nor stand in another order
                    lib.clearFilter()
                    if lib.sort == .name { lib.sort = .newest }
                }
                level = .all
                jump = GridJump(key: j)
            }
    }

    @ViewBuilder private var header: some View {
        if lib.selecting { SelectionHeader(lib: lib) } else {
            ScreenHeader(title: "Library", sub: subtitle) {
                FilterMenu(lib: lib).foregroundStyle(lib.filtered ? Theme.red : .primary)
                if level == .all {
                    Button("Select") { lib.selecting = true }
                        .font(.custom("Helvetica Neue", size: 15))
                        .buttonStyle(.plain)
                }
            }
        }
    }

    private var subtitle: String {
        if case .loading(let n) = store.state { return "Loading… \(n.formatted())" }
        switch level {
        case .all: return store.line(lib.items.count)
        case .months: return "\(lib.periods(Period.month).count.formatted()) months"
        case .years: return "\(lib.periods(Period.year).count.formatted()) years"
        }
    }

    /// Same date on every level.
    private func go(_ l: TimeLevel) {
        guard l != level else { return }
        if l == .all {
            if let card, card != cardWas { jump = GridJump(key: card) }
        } else {
            let from = level == .all ? spot.key : card
            let n = l == .years ? Period.year : Period.month
            // from a year to its newest month in the list
            let key = from.flatMap { f in lib.periods(n).first { $0.key == String(f.prefix(n)) || $0.key.hasPrefix(f) && !f.isEmpty }?.key }
            card = key
            cardWas = key
        }
        if lib.sort == .name, l != .all { lib.sort = .newest }
        level = l
    }

    private func open(_ p: Period) {
        Haptics.tick()
        if level == .years {
            card = p.key
            go(.months)
        } else {
            jump = GridJump(key: p.key)
            level = .all
        }
    }

    /// A card or camera is plugged in.
    @ViewBuilder private var camera: some View {
        if let s = cams.sources.first, !imports.active {
            Button { app.openImport() } label: {
                HStack {
                    Image(systemName: "sdcard")
                    Text("\(s.title) connected").font(.custom("Helvetica Neue", size: 13).weight(.medium))
                    Spacer()
                    Theme.label("Import")
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

/// While photos are being picked.
struct SelectionHeader: View {
    @ObservedObject var lib: LibraryModel

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(lib.selected.isEmpty ? "Select photos" : "\(lib.selected.count) selected").font(.custom("Helvetica Neue", size: 22).weight(.bold)).monospacedDigit()
                Text("Tap photos to pick them").font(.custom("Helvetica Neue", size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Done") { lib.endSelection() }
                .font(.custom("Helvetica Neue", size: 15).weight(.bold)).foregroundStyle(Theme.red).buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 8)
    }
}

extension LibraryStore {
    /// "5,997 RAW photos", and how old the list is when it can't be asked.
    @MainActor func line(_ count: Int) -> String {
        let n = "\(count.formatted()) RAW photo\(count == 1 ? "" : "s")"
        guard AppModel.shared.route == .offline || error != nil, let at = syncedAt else { return n }
        return "\(n) · offline, as of \(at.formatted(date: Calendar.current.isDateInToday(at) ? .omitted : .abbreviated, time: .shortened))"
    }
}

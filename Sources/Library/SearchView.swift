import SwiftUI

/// The Search tab: albums, folders, months and photos by one field.
struct SearchView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var lib = LibraryModel()
    @ObservedObject private var shelf = LibraryShelf.shared
    @ObservedObject private var store = LibraryStore.shared
    @ObservedObject private var films = FilmCatalog.shared
    @ObservedObject private var people = PeopleStore.shared
    @State private var path: [PlaceRoute] = []
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack(path: $path) {
            results
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        if lib.selecting { SelectionHeader(lib: lib) } else {
                            ScreenHeader(title: "Search", sub: lib.filtered ? store.line(lib.items.count) : "People, albums, months and photos") {
                                if lib.filtered {
                                    FilterMenu(lib: lib)
                                    Button("Select") { typing = false; lib.selecting = true }.font(.custom("Helvetica Neue", size: 15)).buttonStyle(.plain)
                                }
                            }
                            SearchField(prompt: "Person, album, month, lens…", text: $lib.search.text, focus: $typing)
                            quick
                        }
                    }
                    .background(.bar)
                }
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: PlaceRoute.self) { PlaceScreen(route: $0) }
        }
    }

    /// The suggestions stay in place under the results: taking the scroll view away with the first
    /// letter took the keyboard with it.
    private var results: some View {
        ZStack {
            suggestions
                .opacity(lib.filtered ? 0 : 1)
                .allowsHitTesting(!lib.filtered)
                .accessibilityHidden(lib.filtered)
            if lib.filtered {
                let hits = hits
                PhotoPane(lib: lib, lead: hits.isEmpty ? nil : (AnyView(HitList(hits: hits) { typing = false; go($0) }.environmentObject(app)), HitList.height(hits.count)),
                          quiet: !hits.isEmpty)
            }
        }
        .onChange(of: lib.search.text) { old, new in
            // the first letter swaps what is below the field, the field keeps the keyboard
            if old.isEmpty != new.isEmpty { typing = true }
        }
    }

    // MARK: places

    private var hits: [SearchHit] {
        let q = lib.search.text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let found = People.search(q, people.shown).prefix(3).map { SearchHit.person($0) }
        let albums = AlbumShelf.shelves(shelf.albums, search: q).flatMap(\.cards).prefix(3).map { SearchHit.album($0) }
        let months = Period.search(q, months: shelf.months).prefix(3).map { SearchHit.time($0) }
        let folders = q.count > 1 ? shelf.folders.search(q).prefix(2).map { SearchHit.folder($0) } : []
        return found + albums + months + folders
    }

    private func go(_ h: SearchHit) {
        switch h {
        case .album(let c): path.append(.place(.album(c.id, c.album.name)))
        case .folder(let f): path.append(.place(.folder(f.path)))
        case .time(let p): app.showTime(p.key)
        case .person(let p): path.append(.place(.person(p.id, p.name ?? "")))
        }
    }

    // MARK: filters at hand

    private var quick: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Chip(title: "★4 and up", on: lib.filter == .four) { lib.filter = lib.filter == .four ? .any : .four }
                Chip(title: "Unrated", on: lib.filter == .unrated) { lib.filter = lib.filter == .unrated ? .any : .unrated }
                Chip(title: "Edited", on: lib.search.editedOnly) { lib.search.editedOnly.toggle() }
                ForEach(lib.facets.cameras.prefix(4), id: \.self) { c in
                    Chip(title: c, on: lib.search.camera == c) { lib.search.camera = lib.search.camera == c ? nil : c }
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 10)
    }

    private var suggestions: some View {
        let f = lib.facets
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                group("Film", f.films.map { v in (films.label(v), { lib.search.film = v }) })
                group("Lens", f.lenses.map { v in (v, { lib.search.lens = v }) })
                group("Keyword", f.keywords.prefix(40).map { v in (v, { lib.search.keyword = v }) })
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .scrollDismissesKeyboard(.immediately)
    }

    @ViewBuilder private func group(_ title: String, _ rows: [(String, () -> Void)]) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Theme.label(title)
                Wrap(spacing: 8) { ForEach(rows.indices, id: \.self) { i in Chip(title: rows[i].0, action: rows[i].1) } }
            }
        }
    }
}

enum SearchHit: Identifiable {
    case album(AlbumCard), time(Period), folder(FolderNode), person(Person)
    var id: String {
        switch self {
        case .album(let c): return "a\(c.id)"
        case .time(let p): return "t" + p.key
        case .folder(let f): return "f" + f.path
        case .person(let p): return "p\(p.id)"
        }
    }
}

/// Places that match, above the photos that do.
struct HitList: View {
    @EnvironmentObject var app: AppModel
    let hits: [SearchHit]
    let open: (SearchHit) -> Void

    static func height(_ n: Int) -> CGFloat { 36 + CGFloat(n) * 52 + 6 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Theme.label(hits.contains { if case .person = $0 { return true }; return false } ? "People and places" : "Albums and months").frame(height: 36)
            ForEach(hits) { h in
                Button { open(h) } label: { row(h) }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func row(_ h: SearchHit) -> some View {
        switch h {
        case .album(let c): ListRow(cover: c.cover.flatMap { app.api?.thumb($0) }, title: c.album.name, count: c.count)
        case .person(let p): ListRow(cover: p.cover.flatMap { app.api?.face($0) }, title: p.name ?? "", count: PeopleStore.shared.count(p), round: true)
        case .time(let p): ListRow(cover: nil, symbol: "calendar", title: Period.name(p.key), count: p.count)
        case .folder(let f): ListRow(cover: nil, symbol: "folder", title: f.name, sub: f.path == f.name ? nil : f.path, count: f.count)
        }
    }
}

/// Chips in lines, as many to a line as fit.
struct Wrap: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let p = place(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: proposal.width ?? p.width, height: p.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (i, o) in place(subviews, width: bounds.width).at.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + o.x, y: bounds.minY + o.y), anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }

    private func place(_ views: Subviews, width: CGFloat) -> (at: [CGPoint], width: CGFloat, height: CGFloat) {
        var out: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for v in views {
            let s = v.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + s.width > width { x = 0; y += line + spacing; line = 0 }
            out.append(CGPoint(x: x, y: y))
            x += s.width + spacing
            line = max(line, s.height)
            widest = max(widest, x - spacing)
        }
        return (out, widest, y + line)
    }
}

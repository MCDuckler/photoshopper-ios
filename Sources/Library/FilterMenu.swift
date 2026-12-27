import SwiftUI

/// Rating, order, camera, lens, film, keyword, edited, dates: what a place shows.
struct FilterMenu: View {
    @ObservedObject var lib: LibraryModel
    @ObservedObject private var films = FilmCatalog.shared
    @State private var showDates = false

    var body: some View {
        Menu {
            Picker("Rating", selection: $lib.filter) {
                ForEach(RatingFilter.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Sort", selection: $lib.sort) {
                ForEach(SortOrder.allCases) { Text($0.label).tag($0) }
            }
            Divider()
            facets
        } label: {
            Image(systemName: lib.filtered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Filter and sort")
        .sheet(isPresented: $showDates) { DateRangeSheet(search: $lib.search) }
    }

    @ViewBuilder private var facets: some View {
        let f = lib.facets
        if !f.cameras.isEmpty { facet("Camera", f.cameras, \.camera) }
        if !f.lenses.isEmpty { facet("Lens", f.lenses, \.lens) }
        if !f.films.isEmpty { facet("Film", f.films, \.film) { films.label($0) } }
        if !f.keywords.isEmpty { facet("Keyword", f.keywords, \.keyword) }
        Toggle("Edited only", isOn: $lib.search.editedOnly)
        Button { showDates = true } label: { Label("Dates…", systemImage: "calendar") }
        if lib.filtered { Button("Clear Filter", role: .destructive) { lib.clearFilter() } }
    }

    private func facet(_ title: String, _ values: [String], _ key: WritableKeyPath<LibrarySearch, String?>,
                       label: @escaping (String) -> String = { $0 }) -> some View {
        Menu(title) {
            Button("Any") { lib.search[keyPath: key] = nil }
            Divider()
            ForEach(values, id: \.self) { v in
                Button { lib.search[keyPath: key] = v } label: {
                    if lib.search[keyPath: key] == v { Label(label(v), systemImage: "checkmark") } else { Text(label(v)) }
                }
            }
        }
    }
}

/// What is filtered by, each to be taken off with a tap.
struct FilterChips: View {
    @ObservedObject var lib: LibraryModel
    @ObservedObject private var films = FilmCatalog.shared

    var body: some View {
        let chips = list
        if !chips.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(chips.indices, id: \.self) { i in
                        Button(action: chips[i].1) {
                            HStack(spacing: 4) { Text(chips[i].0); Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                                .font(.custom("Helvetica Neue", size: 12))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Theme.red.opacity(0.12), in: Capsule()).foregroundStyle(Theme.red)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
        }
    }

    private var list: [(String, () -> Void)] {
        let s = lib.search
        var out: [(String, () -> Void)] = []
        if lib.filter != .any { out.append((lib.filter.rawValue, { lib.filter = .any })) }
        if let c = s.camera { out.append((c, { lib.search.camera = nil })) }
        if let l = s.lens { out.append((l, { lib.search.lens = nil })) }
        if let f = s.film { out.append((films.label(f), { lib.search.film = nil })) }
        if let k = s.keyword { out.append(("#" + k, { lib.search.keyword = nil })) }
        if s.editedOnly { out.append(("Edited", { lib.search.editedOnly = false })) }
        if s.from != nil || s.to != nil { out.append((dates(s), { lib.search.from = nil; lib.search.to = nil })) }
        return out
    }

    private func dates(_ s: LibrarySearch) -> String {
        let a = s.from?.formatted(date: .abbreviated, time: .omitted) ?? "…"
        let b = s.to?.formatted(date: .abbreviated, time: .omitted) ?? "…"
        return "\(a) – \(b)"
    }
}

import SwiftUI
import Combine

enum Scope: Hashable {
    case all, phone, favorites, hidden, deleted
    case album(Int, String)
    case folder(String)

    var query: String {
        switch self {
        case .all: return ""
        case .phone: return "phone=true"
        case .favorites: return "kinds=raw&favorite=only"
        case .hidden: return "kinds=raw&hidden=only"
        case .deleted: return "kinds=raw&deleted=only"
        case .album(let id, _): return "album_id=\(id)"
        case .folder(let p): return "folder=" + (p.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? p)
        }
    }
    var title: String {
        switch self {
        case .all: return "All photos"
        case .phone: return "On the phone"
        case .favorites: return "Favourites"
        case .hidden: return "Hidden"
        case .deleted: return "Recently Deleted"
        case .album(_, let n): return n
        case .folder(let p): return p.isEmpty ? "Pictures" : (p.split(separator: "/").last.map(String.init) ?? p)
        }
    }
}

enum SortOrder: String, CaseIterable, Identifiable {
    case newest = "capture_desc", oldest = "capture_asc", name = "filename"
    var id: String { rawValue }
    var label: String { self == .newest ? "Newest first" : self == .oldest ? "Oldest first" : "File name" }
}

enum RatingFilter: String, CaseIterable, Identifiable {
    case any = "Any", unrated = "Unrated", one = "★1+", two = "★2+", three = "★3+", four = "★4+", five = "★5", rejected = "Rejected"
    var id: String { rawValue }
    var query: String {
        switch self {
        case .any: return ""
        case .unrated: return "unrated=true"
        case .one: return "min_rating=1"
        case .two: return "min_rating=2"
        case .three: return "min_rating=3"
        case .four: return "min_rating=4"
        case .five: return "min_rating=5"
        case .rejected: return "only_rejected=true"
        }
    }
}

struct JCell: Identifiable { let item: PhotoItem; let w: CGFloat; var id: String { item.id } }
struct JRow: Identifiable { let id: String; let cells: [JCell]; let height: CGFloat }
struct JSection: Identifiable { let key: String; let rows: [JRow]; let count: Int; var id: String { key } }

@MainActor
final class LibraryModel: ObservableObject {
    @Published var scope: Scope = .all
    @Published var filter: RatingFilter = .any
    /// What the grid and viewer show: `loaded` through the search.
    @Published private(set) var items: [PhotoItem] = []
    /// Everything in the scope, as the server sent it.
    private var loaded: [PhotoItem] = [] { didSet { refilter() } }
    @Published var search = LibrarySearch() { didSet { if search != oldValue { refilter() } } }

    private func refilter() {
        items = search.isEmpty ? loaded : loaded.filter(search.matches)
        layoutKey = ""
    }

    /// Cameras / lenses / film stocks / keywords in this scope, for the search menus.
    var facets: (cameras: [String], lenses: [String], films: [String], keywords: [String]) {
        func uniq(_ xs: [String?]) -> [String] { Array(Set(xs.compactMap { $0 }.filter { !$0.isEmpty })).sorted() }
        return (uniq(loaded.map(\.camera)), uniq(loaded.map(\.lens)), uniq(loaded.map(\.film)),
                uniq(loaded.flatMap { $0.keywords ?? [] }))
    }
    @Published private(set) var loading = false
    @Published var folders: [Folder] = []
    @Published var phoneIDs: Set<String> = []
    @Published var selecting = false
    @Published var selected: Set<String> = []
    @Published var error: String?
    @Published var rowHeight: CGFloat = 120

    /// A fixed list (a board's photos): never reloaded from the server as a scope.
    private let fixed: Bool
    /// The album's own order, when it was made by hand.
    private var manual: [String: Int]?

    private var gen = 0
    private var layoutKey = ""
    private var layoutCache: [JSection] = []
    private var bag: Set<AnyCancellable> = []

    init(fixed: Bool = false) {
        self.fixed = fixed
        Outbox.shared.changes.sink { [weak self] c in self?.apply(c) }.store(in: &bag)
        LiveEvents.shared.batches.sink { [weak self] b in Task { await self?.live(b) } }.store(in: &bag)
    }

    /// Does `p` belong in the current scope (after a flag / trash change)?
    private func fits(_ p: PhotoItem) -> Bool {
        let deleted = p.deleted_at != nil, hidden = p.hidden ?? false
        switch scope {
        case .deleted: return deleted
        case .hidden: return hidden && !deleted
        case .favorites: return p.isFavorite && !hidden && !deleted
        default: return !hidden && !deleted
        }
    }

    /// Changes from other devices / the computer, via the server's live feed.
    private func live(_ b: LiveBatch) async {
        guard let api = AppModel.shared.api else { return }
        if !fixed {
            if !b.reordered.isEmpty { await AlbumStore.shared.load(api) }
            if case .album(let id, _) = scope, b.albums.contains(id) { await reload(api); return }
            if b.reload { await reload(api); return }
        }
        let mine = b.ids.filter { id in loaded.contains { $0.id == id } }
        guard !mine.isEmpty, let fresh = try? await api.items(Array(mine)) else {
            // flags on photos not in this list can bring them into Favourites / Hidden / Deleted
            if !fixed, !b.ids.isEmpty, [Scope.favorites, .hidden, .deleted].contains(scope) { await reload(api) }
            return
        }
        patch(fresh)
    }

    /// Replace these items in place; drop the ones that no longer belong here.
    func patch(_ fresh: [PhotoItem]) {
        let byID = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        loaded = loaded.compactMap { old in
            guard let n = byID[old.id] else { return old }
            return fits(n) ? n : nil
        }
        layoutKey = ""
    }

    /// Optimistic local flag change, then the server; reverts on failure.
    func setFlags(_ ids: [String], favorite: Bool? = nil, hidden: Bool? = nil, api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        let before = loaded
        let set = Set(ids)
        patch(loaded.filter { set.contains($0.id) }.map { var p = $0; if let favorite { p.favorite = favorite }; if let hidden { p.hidden = hidden }; return p })
        do { try await api.setFlags(ids, favorite: favorite, hidden: hidden); return true }
        catch { loaded = before; layoutKey = ""; self.error = error.localizedDescription; return false }
    }

    enum TrashOutcome { case done, published([String]), failed }

    func trash(_ ids: [String], force: Bool = false, api: API?) async -> TrashOutcome {
        guard let api, !ids.isEmpty else { return .failed }
        do {
            try await api.trash(ids, force: force)
            let set = Set(ids)
            patch(loaded.filter { set.contains($0.id) }.map { var p = $0; p.deleted_at = Date().timeIntervalSince1970; return p })
            selected.subtract(ids)
            return .done
        } catch let r as TrashRefused {
            return .published(r.published)
        } catch { self.error = error.localizedDescription; return .failed }
    }

    func restore(_ ids: [String], api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        do {
            try await api.restore(ids)
            let set = Set(ids)
            patch(loaded.filter { set.contains($0.id) }.map { var p = $0; p.deleted_at = nil; return p })
            selected.subtract(ids)
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func deleteNow(_ ids: [String], api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        do {
            try await api.deleteNow(ids)
            let set = Set(ids)
            loaded.removeAll { set.contains($0.id) }
            selected.subtract(ids)
            layoutKey = ""
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    private func apply(_ c: LocalChange) {
        switch c {
        case .rating(let ids, let r):
            let set = Set(ids)
            var l = loaded; for i in l.indices where set.contains(l[i].id) { l[i].rating = r }; loaded = l
            layoutKey = ""
        case .edited(let id, let has, let at):
            if let i = loaded.firstIndex(where: { $0.id == id }) { loaded[i].has_edit = has; loaded[i].edited_at = has ? at : nil }
            layoutKey = ""
        case .album(let albumID, let ids, let added):
            if !added, case .album(let open, _) = scope, open == albumID {
                let set = Set(ids)
                loaded.removeAll { set.contains($0.id) }
                layoutKey = ""
            }
        }
    }

    @Published var sort: SortOrder = SortOrder(rawValue: UserDefaults.standard.string(forKey: "librarySort") ?? "") ?? .newest {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "librarySort") }
    }

    var query: String { [scope.query, filter.query, "sort=" + sort.rawValue].filter { !$0.isEmpty }.joined(separator: "&") }

    /// Shows exactly these photos in this order (the viewer over a board).
    func show(_ list: [PhotoItem]) {
        loaded = list
    }

    func reload(_ api: API?) async {
        guard let api, !fixed else { return }
        gen += 1
        let my = gen
        var order: [String: Int]?
        if case .album(let id, _) = scope, AlbumStore.shared.albums.first(where: { $0.id == id })?.order_mode == "manual",
           let o = try? await api.albumOrder(id) {
            order = Dictionary(o.members.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        }
        guard my == gen else { return }
        manual = order
        loading = true
        error = nil
        var all: [PhotoItem] = []
        var cursor: String? = nil
        defer { if my == gen { loading = false } }
        repeat {
            do {
                let page = try await api.photos(query: query, cursor: cursor)
                guard my == gen else { return }
                all.append(contentsOf: page.items)
                cursor = page.next_cursor
                // show the first page right away
                loaded = order.map { o in all.sorted { (o[$0.id] ?? .max) < (o[$1.id] ?? .max) } } ?? all
            } catch {
                if my == gen { self.error = error.localizedDescription }
                return
            }
        } while cursor != nil
    }

    func loadMeta(_ api: API?) async {
        guard let api else { return }
        async let f = try? api.folders()
        async let p = try? api.phoneIDs()
        await AlbumStore.shared.load(api)
        if let v = await f { folders = v }
        if let v = await p { phoneIDs = v }
    }

    func update(_ item: PhotoItem) {
        if let i = loaded.firstIndex(where: { $0.id == item.id }) { loaded[i] = item; layoutKey = "" }
    }

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
        if !selecting && !selected.isEmpty { selecting = true }
    }

    func endSelection() { selecting = false; selected.removeAll() }

    func addToPhone(_ ids: [String], variant: String, api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        do {
            try await api.addToPhone(ids, variant: variant)
            phoneIDs.formUnion(ids)
            SyncController.shared.request(.selection)
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func removeFromPhone(_ ids: [String], api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        do {
            try await api.removeFromPhone(ids)
            phoneIDs.subtract(ids)
            SyncController.shared.request(.selection)
            if scope == .phone { loaded.removeAll { ids.contains($0.id) }; layoutKey = "" }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    // MARK: justified layout (same idea as the web app's shared/layout.js)

    func sections(width: CGFloat, gap: CGFloat) -> [JSection] {
        // an order made by hand runs across months: one section
        if manual != nil, !items.isEmpty {
            return [JSection(key: "manual", rows: Self.pack(items, width: width, targetH: rowHeight, gap: gap), count: items.count)]
        }
        let key = "\(Int(width))|\(Int(rowHeight))|\(items.count)|\(items.first?.id ?? "")|\(items.last?.id ?? "")"
        if key == layoutKey { return layoutCache }
        var out: [JSection] = []
        var group: [PhotoItem] = []
        var current: String? = nil
        for it in items {
            if let c = current, it.monthKey != c {
                out.append(JSection(key: c, rows: Self.pack(group, width: width, targetH: rowHeight, gap: gap), count: group.count))
                group = []
            }
            current = it.monthKey
            group.append(it)
        }
        if let c = current, !group.isEmpty {
            out.append(JSection(key: c, rows: Self.pack(group, width: width, targetH: rowHeight, gap: gap), count: group.count))
        }
        layoutKey = key
        layoutCache = out
        return out
    }

    static func pack(_ items: [PhotoItem], width: CGFloat, targetH: CGFloat, gap: CGFloat) -> [JRow] {
        var rows: [JRow] = []
        var cur: [PhotoItem] = []
        var ar: CGFloat = 0
        func flush(last: Bool) {
            guard !cur.isEmpty else { return }
            let n = CGFloat(cur.count)
            var h = (width - (n - 1) * gap) / ar
            if last { h = min(h, targetH * 1.3) }
            let cells = cur.map { JCell(item: $0, w: floor($0.aspect * h)) }
            rows.append(JRow(id: cur[0].id, cells: cells, height: floor(h)))
            cur = []
            ar = 0
        }
        for it in items {
            cur.append(it)
            ar += it.aspect
            if ar * targetH + CGFloat(cur.count - 1) * gap >= width { flush(last: false) }
        }
        flush(last: true)
        return rows
    }

    static func monthTitle(_ key: String) -> String {
        if key == "manual" { return "ALBUM ORDER" }
        let parts = key.split(separator: ":")
        guard parts.count == 2, let m = Int(parts[1]), (1...12).contains(m) else { return "Undated" }
        return "\(DateFormatter().monthSymbols[m - 1]) \(parts[0])".uppercased()
    }
}

/// On-device search over the loaded scope: free text (file name, caption, keywords,
/// camera, lens, film) plus exact facets.
struct LibrarySearch: Equatable {
    var text = ""
    var camera: String?
    var lens: String?
    var film: String?
    var keyword: String?
    var editedOnly = false
    var from: Date?
    var to: Date?

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespaces).isEmpty && camera == nil && lens == nil && film == nil
            && keyword == nil && !editedOnly && from == nil && to == nil
    }

    private static func exif(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd"
        return f.string(from: d)
    }

    func matches(_ p: PhotoItem) -> Bool {
        if let camera, p.camera != camera { return false }
        if let lens, p.lens != lens { return false }
        if let film, p.film != film { return false }
        if let keyword, !(p.keywords ?? []).contains(keyword) { return false }
        if editedOnly && !p.has_edit { return false }
        if from != nil || to != nil {
            guard let d = p.capture_dt?.prefix(10) else { return false }
            if let from, d < Self.exif(from) { return false }
            if let to, d > Self.exif(to) { return false }
        }
        let words = text.lowercased().split(separator: " ").map(String.init)
        if words.isEmpty { return true }
        let hay = ([p.filename, p.caption, p.camera, p.lens, p.film] + (p.keywords ?? []).map { Optional($0) })
            .compactMap { $0?.lowercased() }.joined(separator: " ")
        return words.allSatisfy { hay.contains($0) }
    }
}

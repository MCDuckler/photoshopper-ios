import SwiftUI
import Combine

/// One view of the library: a place, filtered, searched and in order. It asks the copy on the
/// phone (`LibraryStore`), so changing any of these shows at once.
@MainActor
final class LibraryModel: ObservableObject {
    @Published var scope: Scope = .all { didSet { if scope != oldValue { rebuild() } } }
    @Published var filter: RatingFilter = .any { didSet { if filter != oldValue { rebuild() } } }
    @Published var search = LibrarySearch() { didSet { if search != oldValue { rebuild(searchOnly: true) } } }
    @Published var sort: SortOrder = SortOrder(rawValue: UserDefaults.standard.string(forKey: "librarySort") ?? "") ?? .newest {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "librarySort"); if sort != oldValue { rebuild() } }
    }
    /// What the grid and viewer show.
    @Published private(set) var items: [PhotoItem] = []
    /// Goes up with every change of `items`; `order` only when photos came, went or moved.
    private(set) var revision = 0
    private(set) var order = 0
    @Published var selecting = false
    @Published var selected: Set<String> = []
    @Published var error: String?
    /// How large the grid shows them (pinch).
    @Published var rowHeight: CGFloat = UserDefaults.standard.object(forKey: "gridRowHeight") as? Double ?? 120 {
        didSet { UserDefaults.standard.set(Double(rowHeight), forKey: "gridRowHeight") }
    }

    /// A fixed list (a board's photos), not a place in the library.
    private let fixed: Bool
    private let store = LibraryStore.shared
    private var bag: Set<AnyCancellable> = []

    init(_ scope: Scope = .all, fixed: Bool = false) {
        self.scope = scope
        self.fixed = fixed
        if fixed {
            Outbox.shared.changes.sink { [weak self] c in self?.apply(c) }.store(in: &bag)
            LiveEvents.shared.batches.sink { [weak self] b in Task { await self?.live(b) } }.store(in: &bag)
        }
        store.changed.sink { [weak self] in self?.rebuild() }.store(in: &bag)
        rebuild()
    }

    private func rebuild(searchOnly: Bool = false) {
        if phoneIDs != store.copy.phone { phoneIDs = store.copy.phone }
        guard !fixed else { return }
        if !searchOnly { facetCache = nil }
        set(store.copy.list(scope, filter, sort, search))
        if !selected.isEmpty {
            // what left the place isn't selected any more: nothing happens to photos out of sight
            let there = Set(items.lazy.map(\.id))
            if !selected.isSubset(of: there) { selected.formIntersection(there) }
        }
    }

    private func set(_ list: [PhotoItem]) {
        let same = list.count == items.count && !zip(list, items).contains { $0.id != $1.id || $0.w != $1.w || $0.h != $1.h || $0.capture_dt != $1.capture_dt }
        if same && list == items { return }
        revision += 1
        if !same { order += 1 }
        items = list
    }

    /// Cameras / lenses / film stocks / keywords in this place, for the search menus.
    typealias Facets = (cameras: [String], lenses: [String], films: [String], keywords: [String])
    private var facetCache: Facets?
    var facets: Facets {
        if let f = facetCache { return f }
        func uniq(_ xs: [String?]) -> [String] {
            var seen: [String: String] = [:]
            for case let x? in Set(xs) where !x.isEmpty { seen[x.lowercased()] = min(seen[x.lowercased()] ?? "\u{10FFFF}", x) }
            return seen.values.sorted()
        }
        let all = fixed ? items : store.copy.list(scope, filter)
        let f: Facets = (uniq(all.map(\.camera)), uniq(all.map(\.lens)), uniq(all.map(\.film)), Array(Set(all.flatMap { $0.keywords ?? [] })).sorted())
        facetCache = f
        return f
    }

    /// Selected for this phone.
    @Published private(set) var phoneIDs: Set<String> = []

    /// One photo as it is now.
    func photo(_ id: String) -> PhotoItem? { (fixed ? items.first { $0.id == id } : nil) ?? store.copy[id] }

    /// Still at home in the place shown (it may have been deleted, hidden, restored).
    func belongs(_ p: PhotoItem) -> Bool { (fixed ? .all : scope).admits(p) }

    /// In days, or one run in an order that isn't time.
    var runs: [(String, Int)] {
        if items.isEmpty { return [] }
        if !byTime { return [("", items.count)] }
        var out: [(String, Int)] = []
        for p in items {
            let k = p.key(Period.day)
            if out.last?.0 == k { out[out.count - 1].1 += 1 } else { out.append((k, 1)) }
        }
        return out
    }

    var byTime: Bool { !fixed && sort != .name && !store.copy.byHand(scope) }

    /// The heading over a run.
    func heading(_ key: String) -> String {
        if store.copy.byHand(scope) { return "ALBUM ORDER" }
        return sort == .name ? "BY FILE NAME" : Period.name(key).uppercased()
    }

    /// Years or months of what is shown, made once per change.
    func periods(_ length: Int) -> [Period] {
        if periodsOf != revision { periodCache = [:]; periodsOf = revision }
        if let p = periodCache[length] { return p }
        let p = Period.of(items, length)
        periodCache[length] = p
        return p
    }
    private var periodCache: [Int: [Period]] = [:]
    private var periodsOf = -1

    func clearFilter() { filter = .any; search = LibrarySearch() }
    var filtered: Bool { filter != .any || !search.isEmpty }

    // MARK: a fixed list

    /// Shows exactly these photos in this order (the viewer over a board).
    func show(_ list: [PhotoItem]) { set(list) }

    private func live(_ b: LiveBatch) async {
        guard let api = AppModel.shared.api else { return }
        let mine = b.ids.filter { id in items.contains { $0.id == id } }
        guard !mine.isEmpty, let fresh = try? await api.items(Array(mine)) else { return }
        patchFixed(fresh)
    }

    private func patchFixed(_ fresh: [PhotoItem]) {
        let byID = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        set(items.compactMap { old in
            guard let n = byID[old.id] else { return old }
            return Scope.all.admits(n) ? n : nil
        })
    }

    private func apply(_ c: LocalChange) {
        switch c {
        case .rating(let ids, let r):
            let ids = Set(ids)
            patchFixed(items.filter { ids.contains($0.id) }.map { var p = $0; p.rating = r; return p })
        case .edited(let id, let has, let at):
            patchFixed(items.filter { $0.id == id }.map { var p = $0; p.has_edit = has; p.edited_at = has ? at : nil; return p })
        case .album: break
        }
    }

    // MARK: changes

    /// The server sent these photos as they are now.
    func patch(_ fresh: [PhotoItem]) {
        if fixed { patchFixed(fresh) }
        store.put(fresh)
    }

    /// Shows at once, then the server; back as it was if that fails.
    func setFlags(_ ids: [String], favorite: Bool? = nil, hidden: Bool? = nil, api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        let set = Set(ids)
        let before = items.filter { set.contains($0.id) }
        if fixed { patchFixed(before.map { var p = $0; if let favorite { p.favorite = favorite }; if let hidden { p.hidden = hidden }; return p }) }
        store.flag(ids, favorite: favorite, hidden: hidden)
        do { try await api.setFlags(ids, favorite: favorite, hidden: hidden); return true }
        catch {
            if fixed { patchFixed(before) }
            for p in before { store.flag([p.id], favorite: favorite == nil ? nil : p.isFavorite, hidden: hidden == nil ? nil : p.hidden ?? false) }
            self.error = error.localizedDescription
            return false
        }
    }

    enum TrashOutcome { case done, published([String]), failed }

    func trash(_ ids: [String], force: Bool = false, api: API?) async -> TrashOutcome {
        guard let api, !ids.isEmpty else { return .failed }
        do {
            try await api.trash(ids, force: force)
            deleted(ids, at: Date().timeIntervalSince1970)
            return .done
        } catch let r as TrashRefused {
            return .published(r.published)
        } catch { self.error = error.localizedDescription; return .failed }
    }

    func restore(_ ids: [String], api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        do { try await api.restore(ids); deleted(ids, at: nil); return true }
        catch { self.error = error.localizedDescription; return false }
    }

    private func deleted(_ ids: [String], at: Double?) {
        let set = Set(ids)
        if fixed { patchFixed(items.filter { set.contains($0.id) }.map { var p = $0; p.deleted_at = at; return p }) }
        store.deleted(ids, at: at)
        selected.subtract(ids)
    }

    func deleteNow(_ ids: [String], api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        do {
            try await api.deleteNow(ids)
            store.forget(ids)
            selected.subtract(ids)
            return true
        } catch { self.error = error.localizedDescription; return false }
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
            store.setPhone(ids, on: true)
            SyncController.shared.request(.selection)
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func removeFromPhone(_ ids: [String], api: API?) async -> Bool {
        guard let api, !ids.isEmpty else { return false }
        do {
            try await api.removeFromPhone(ids)
            store.setPhone(ids, on: false)
            SyncController.shared.request(.selection)
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
}

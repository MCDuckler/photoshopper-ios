import SwiftUI
import Combine

enum SwipeDir { case right, left, up }

/// The deck: a place's photos (or one day's), one at a time. They are dealt once from the phone's
/// own list, so rating one doesn't pull it out from under the finger, and it works offline.
/// Ratings go through the outbox.
@MainActor
final class ReviewModel: ObservableObject {
    let scope: Scope
    @Published private(set) var day: String?
    @Published var filter: RatingFilter { didSet { if filter != oldValue { deal() } } }
    @Published private(set) var items: [PhotoItem] = []
    @Published private(set) var idx = 0
    @Published private(set) var reviewed = 0
    @Published private(set) var streak = 0

    struct Step { let idx: Int; let prev: Int; let changed: Bool; let dir: SwipeDir }
    private(set) var history: [Step] = []
    private var bag: Set<AnyCancellable> = []

    init(_ r: ReviewRequest) {
        scope = r.scope
        filter = r.filter
        day = r.day
        Outbox.shared.changes.sink { [weak self] c in self?.apply(c) }.store(in: &bag)
        deal()
    }

    var current: PhotoItem? { items.indices.contains(idx) ? items[idx] : nil }
    func item(_ i: Int) -> PhotoItem? { items.indices.contains(i) ? items[i] : nil }
    var finished: Bool { idx >= items.count && !items.isEmpty }
    var canUndo: Bool { !history.isEmpty }

    /// What is gone through.
    var title: String { day.map { Period.name($0) } ?? scope.title }

    func deal() {
        let list = LibraryStore.shared.copy.list(scope, filter)
        items = day.map { d in list.filter { $0.key(Period.day) == d } } ?? list
        idx = 0
        restart()
    }

    /// The next day with something left: the one before in time, else the newest.
    func after(_ days: [SortDay]) -> SortDay? {
        guard let day, filter == .unrated else { return nil }
        let rest = days.filter { $0.key != day }
        return rest.first { $0.key < day } ?? rest.first
    }

    func go(to d: SortDay) {
        day = d.key
        UserDefaults.standard.set(d.key, forKey: "sortDay")
        deal()
    }

    /// Rate (or leave as is, for skip) and move on.
    func commit(_ rating: Int?, dir: SwipeDir) {
        guard let p = current else { return }
        let changed = rating != nil && rating != p.rating
        history.append(Step(idx: idx, prev: p.rating, changed: changed, dir: dir))
        if let rating, changed { Outbox.shared.rate([p.id], rating) }
        reviewed += 1
        streak = (rating ?? 0) > 0 ? streak + 1 : 0
        idx += 1
    }

    /// Steps back one card and restores its rating. Returns the step for the animation.
    func undo() -> Step? {
        guard let s = history.popLast() else { return nil }
        idx = s.idx
        reviewed = max(0, reviewed - 1)
        streak = 0
        if s.changed, let p = item(s.idx) { Outbox.shared.rate([p.id], s.prev) }
        return s
    }

    func restart() { idx = 0; reviewed = 0; streak = 0; history = [] }

    private func apply(_ c: LocalChange) {
        switch c {
        case .rating(let ids, let r):
            let set = Set(ids)
            for i in items.indices where set.contains(items[i].id) { items[i].rating = r }
        case .edited(let id, let has, let at):
            if let i = items.firstIndex(where: { $0.id == id }) { items[i].has_edit = has; items[i].edited_at = has ? at : nil }
        case .flags(let ids, let f, let h):
            let set = Set(ids)
            for i in items.indices where set.contains(items[i].id) { if let f { items[i].favorite = f }; if let h { items[i].hidden = h } }
        case .album:
            break
        }
    }
}

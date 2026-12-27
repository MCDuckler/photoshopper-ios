import Foundation

/// A stretch of time in a list: a year ("2026"), a month ("2026:06") or a day ("2026:06:14");
/// "" is undated.
struct Period: Identifiable, Equatable {
    let key: String
    var count: Int
    /// Stands for all of it: the best rated, else the first.
    var cover: PhotoItem
    var id: String { key }

    static let year = 4, month = 7, day = 10

    /// In the order they come up in `items`.
    static func of(_ items: [PhotoItem], _ length: Int) -> [Period] {
        var out: [Period] = []
        var at: [String: Int] = [:]
        for p in items {
            let k = p.key(length)
            // one run after the other nearly always, so the dictionary is rarely asked
            let i = out.last?.key == k ? out.count - 1 : at[k]
            guard let i else {
                at[k] = out.count
                out.append(Period(key: k, count: 1, cover: p))
                continue
            }
            out[i].count += 1
            if p.better(than: out[i].cover) { out[i].cover = p }
        }
        return out
    }

    // MARK: names

    private static let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    private static let weekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    /// "2026", "June 2026", "Sunday, 14 June" (with the year unless it is `now`'s).
    static func name(_ key: String, now: Date = Date()) -> String {
        let n = key.split(separator: ":").compactMap { Int($0) }
        guard let y = n.first else { return "Undated" }
        guard n.count > 1, (1...12).contains(n[1]) else { return String(y) }
        let m = months[n[1] - 1]
        guard n.count > 2 else { return "\(m) \(y)" }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let day = cal.date(from: DateComponents(year: y, month: n[1], day: n[2])).map { weekdays[cal.component(.weekday, from: $0) - 1] + ", " } ?? ""
        let this = Calendar(identifier: .gregorian).component(.year, from: now)
        return "\(day)\(n[2]) \(m)" + (y == this ? "" : " \(y)")
    }

    /// "June" of "2026:06".
    static func monthName(_ key: String) -> String {
        let n = key.split(separator: ":").compactMap { Int($0) }
        return n.count > 1 && (1...12).contains(n[1]) ? months[n[1] - 1] : "Undated"
    }

    /// Months (or a whole year) that `text` names: "june", "jun 2025", "2026".
    static func search(_ text: String, months list: [Period]) -> [Period] {
        let words = text.lowercased().split(whereSeparator: { " ,.".contains($0) }).map(String.init)
        guard !words.isEmpty, words.count <= 2 else { return [] }
        func isYear(_ w: String) -> Bool { w.count == 4 && Int(w) != nil }
        if words.count == 1, isYear(words[0]) {
            let all = list.filter { $0.key.hasPrefix(words[0]) }
            guard var year = all.first.map({ Period(key: words[0], count: 0, cover: $0.cover) }) else { return [] }
            for m in all {
                year.count += m.count
                if m.cover.better(than: year.cover) { year.cover = m.cover }
            }
            return [year]
        }
        // three letters, or "ma" would be March and May of every year
        return list.filter { m in
            words.contains { !isYear($0) } && words.allSatisfy { w in
                isYear(w) ? m.key.hasPrefix(w) : w.count >= 3 && monthName(m.key).lowercased().hasPrefix(w)
            }
        }
    }
}

extension PhotoItem {
    /// Its year, month or day (`Period.year` …); "" without a date.
    func key(_ length: Int) -> String {
        guard let d = capture_dt, d.utf8.count >= length else { return "" }
        return String(d.prefix(length))
    }

    /// The better one to stand for several.
    func better(than o: PhotoItem) -> Bool {
        rating != o.rating ? rating > o.rating : isFavorite && !o.isFavorite
    }
}

/// A day with photos nobody has rated yet.
struct SortDay: Identifiable, Equatable {
    let key: String
    var total: Int
    var left: Int
    /// The first unrated one.
    var cover: PhotoItem
    /// The album most of the day is in.
    var album: String?
    var id: String { key }
    var done: Double { total > 0 ? Double(total - left) / Double(total) : 0 }
}

/// An album as the Albums tab shows it.
struct AlbumCard: Identifiable, Equatable {
    let album: Album
    /// RAWs to see in it.
    let count: Int
    let cover: PhotoItem?
    /// When its newest photo was taken.
    let latest: String?
    var id: Int { album.id }
    var year: String { latest.map { String($0.prefix(4)) } ?? "" }
}

/// Albums under one heading.
struct AlbumShelf: Identifiable, Equatable {
    let title: String
    let cards: [AlbumCard]
    var id: String { title }

    /// Pinned ones, then by the year of their newest photo, the newest first; empty ones last.
    static func shelves(_ cards: [AlbumCard], search: String = "") -> [AlbumShelf] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let found = q.isEmpty ? cards : cards.filter { $0.album.name.localizedCaseInsensitiveContains(q) }
        let sorted = found.sorted { a, b in
            (a.latest ?? "") == (b.latest ?? "") ? a.album.name.localizedStandardCompare(b.album.name) == .orderedAscending
                : (a.latest ?? "") > (b.latest ?? "")
        }
        var out: [AlbumShelf] = []
        let pinned = sorted.filter { $0.album.pinned == true }
        if !pinned.isEmpty { out.append(AlbumShelf(title: "Pinned", cards: pinned)) }
        let rest = sorted.filter { $0.album.pinned != true }
        var years: [String] = []
        for c in rest where years.last != c.year { years.append(c.year) }
        for y in years {
            let of = rest.filter { $0.year == y }
            out.append(AlbumShelf(title: y.isEmpty ? (of.allSatisfy { $0.count == 0 } ? "Empty" : "Undated") : y, cards: of))
        }
        return out
    }
}

/// A folder that holds RAWs, in itself or further down.
struct FolderNode: Identifiable, Equatable {
    let path: String
    /// With everything below it: what opening it shows.
    var count: Int
    /// Right in it.
    var own: Int
    /// The newest photo.
    let cover: PhotoItem
    var id: String { path }
    var name: String { path.isEmpty ? "Pictures" : path.split(separator: "/").last.map(String.init) ?? path }
}

/// The folders, by the one they lie in.
struct FolderTree: Equatable {
    private(set) var all: [String: FolderNode] = [:]
    private(set) var below: [String: [String]] = [:]

    init() {}

    /// `items` newest first.
    init(_ items: [PhotoItem]) {
        for p in items {
            guard let f = p.folder else { continue }
            var path = f
            while true {
                if all[path] == nil {
                    all[path] = FolderNode(path: path, count: 0, own: 0, cover: p)
                    if !path.isEmpty { below[Self.parent(path), default: []].append(path) }
                }
                all[path]!.count += 1
                if path == f { all[path]!.own += 1 }
                guard !path.isEmpty else { break }
                path = Self.parent(path)
            }
        }
        for k in below.keys { below[k]!.sort { $0.localizedStandardCompare($1) == .orderedDescending } }
    }

    private static func parent(_ p: String) -> String { p.lastIndex(of: "/").map { String(p[..<$0]) } ?? "" }

    subscript(path: String) -> FolderNode? { all[path] }

    /// The highest (newest) name first: folders are mostly dates.
    func children(of path: String) -> [FolderNode] { (below[path] ?? []).compactMap { all[$0] } }

    func search(_ text: String) -> [FolderNode] {
        let q = text.trimmingCharacters(in: .whitespaces)
        return all.values.filter { !$0.path.isEmpty && $0.name.localizedCaseInsensitiveContains(q) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedDescending }
    }
}

extension LibraryCopy {
    /// Days with something left to rate, in the library's order. A rejected photo is done.
    func sortDays() -> [SortDay] {
        var out: [SortDay] = []
        var at: [String: Int] = [:]
        for p in items where Scope.all.admits(p) {
            let k = p.key(Period.day)
            if let i = at[k] {
                out[i].total += 1
                if p.rating == 0 {
                    if out[i].left == 0 { out[i].cover = p }
                    out[i].left += 1
                }
            } else {
                at[k] = out.count
                out.append(SortDay(key: k, total: 1, left: p.rating == 0 ? 1 : 0, cover: p))
            }
        }
        var most: [String: (n: Int, name: String)] = [:]
        for a in albums {
            var days: [String: Int] = [:]
            for id in members[a.id] ?? [] { if let p = self[id] { days[p.key(Period.day), default: 0] += 1 } }
            for (k, n) in days where n > most[k]?.n ?? 0 { most[k] = (n, a.name) }
        }
        return out.filter { $0.left > 0 }.map { d in
            var d = d
            if let m = most[d.key], m.n * 2 >= d.total { d.album = m.name }
            return d
        }
    }

    /// Albums worth listing here: those with RAWs, and empty ones (to fill).
    func albumCards() -> [AlbumCard] {
        albums.compactMap { a in
            // its photos as the library sorts them, so the first is the newest
            let there = list(.album(a.id, a.name))
            guard !there.isEmpty || a.count == 0 else { return nil }
            let cover = a.cover_id.flatMap { id in there.first { $0.id == id } } ?? there.first
            return AlbumCard(album: a, count: there.count, cover: cover, latest: there.lazy.compactMap(\.capture_dt).max())
        }
    }

    func folderTree() -> FolderTree { FolderTree(items.filter { $0.rating >= 0 && Scope.all.admits($0) }) }

    func monthsSeen() -> [Period] { Period.of(items.filter { $0.rating >= 0 && Scope.all.admits($0) }, Period.month) }
}

import Foundation

/// What the library can show.
enum Scope: Hashable {
    case all, phone, favorites, hidden, deleted
    case album(Int, String)
    case folder(String)
    /// Someone the computer found in the photos.
    case person(Int, String)

    var query: String {
        switch self {
        case .all: return ""
        case .phone: return "phone=true"
        case .favorites: return "kinds=raw&favorite=only"
        case .hidden: return "kinds=raw&hidden=only"
        case .deleted: return "kinds=raw&deleted=only"
        case .album(let id, _): return "album_id=\(id)"
        case .person: return ""     // only the copy on the phone is asked
        case .folder(let p): return "folder=" + (p.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? p)
        }
    }
    /// Does it belong here? (Albums, people and "on the phone" are lists of their own.)
    func admits(_ p: PhotoItem) -> Bool {
        let deleted = p.deleted_at != nil, hidden = p.hidden ?? false
        switch self {
        case .deleted: return deleted
        case .hidden: return hidden && !deleted
        case .favorites: return p.isFavorite && !hidden && !deleted
        case .folder(let f): return !hidden && !deleted && p.lies(in: f)
        default: return !hidden && !deleted
        }
    }

    var title: String {
        switch self {
        case .all: return "All photos"
        case .phone: return "On the phone"
        case .favorites: return "Favourites"
        case .hidden: return "Hidden"
        case .deleted: return "Recently Deleted"
        case .album(_, let n), .person(_, let n): return n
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

    func admits(_ rating: Int) -> Bool {
        switch self {
        case .any: return rating >= 0
        case .unrated: return rating == 0
        case .one: return rating >= 1
        case .two: return rating >= 2
        case .three: return rating >= 3
        case .four: return rating >= 4
        case .five: return rating >= 5
        case .rejected: return rating < 0
        }
    }
}

/// Search on the phone, over the open place: free text (file name, caption, keywords,
/// camera, lens, film) plus exact facets.
struct LibrarySearch: Hashable {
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

    /// What to ask of every photo. The words and days are made ready once, not per photo.
    /// `names`: who is in a photo.
    func matcher(names: [String: String] = [:]) -> (PhotoItem) -> Bool {
        let s = self
        let words = text.lowercased().split(separator: " ").map(String.init)
        let from = self.from.map(Self.exif), to = self.to.map(Self.exif)
        return { p in
            // one camera under two spellings (SONY / Sony) is one camera
            if let c = s.camera, p.camera?.caseInsensitiveCompare(c) != .orderedSame { return false }
            if let l = s.lens, p.lens?.caseInsensitiveCompare(l) != .orderedSame { return false }
            if let f = s.film, p.film != f { return false }
            if let k = s.keyword, !(p.keywords ?? []).contains(k) { return false }
            if s.editedOnly && !p.has_edit { return false }
            if from != nil || to != nil {
                guard let d = p.capture_dt?.prefix(10) else { return false }
                if let from, d < from { return false }
                if let to, d > to { return false }
            }
            if words.isEmpty { return true }
            let hay = ([p.filename, p.caption, p.camera, p.lens, p.film, names[p.id]] + (p.keywords ?? []).map { Optional($0) })
                .compactMap { $0?.lowercased() }.joined(separator: " ")
            return words.allSatisfy { hay.contains($0) }
        }
    }
}

import Foundation

/// Someone the computer found in the photos. Without a name until the user gives one.
struct Person: Codable, Identifiable, Hashable {
    let id: Int
    var name: String?
    var hidden: Bool
    /// Photos with them, JPEGs too (what this app shows: `LibraryStore.count`).
    var photos: Int
    /// The face to show.
    var cover: Int?
}

/// How far the computer is with looking.
struct PeopleProgress: Equatable {
    var on = false
    var total = 0
    var done = 0
    /// "battery", "memory" or "thumbnails": what it waits for.
    var waits: String?
    var error: String?

    var busy: Bool { on && error == nil && done < total }

    var line: String? {
        let of = "\(done.formatted()) of \(total.formatted()) photos"
        if on, let error { return error }
        guard busy else { return nil }
        switch waits {
        case "battery": return "Waiting for the computer's charger · \(of)"
        case "memory", "thumbnails": return "The computer is busy · \(of)"
        default: return "Looking for people… \(of)"
        }
    }
}

struct PeopleAnswer: Decodable {
    let on: Bool
    let total: Int
    let done: Int
    let waits: String?
    let error: String?
    let people: [Person]
    var progress: PeopleProgress { PeopleProgress(on: on, total: total, done: done, waits: waits, error: error) }
}

/// Two who may be one.
struct PersonPair: Codable, Hashable { let a: Int; let b: Int }

/// A face in a photo.
struct FaceAt: Decodable, Identifiable, Hashable { let id: Int; let person: Int?; let name: String? }

/// Who had which faces before a merge.
struct PeoplePart: Codable, Hashable { let name: String?; let faces: [Int] }

/// What the last answer about people changed, to take it back.
enum PeopleUndo: Equatable {
    case merged([PeoplePart])
    case notThem(person: Int, faces: [Int])
}

/// People as the library's lists need them.
struct PeopleIndex: Equatable {
    var members: [Int: [String]] = [:]
    /// The names in a photo, lower case.
    private(set) var names: [String: String] = [:]

    init() {}

    init(_ people: [Person], _ members: [Int: [String]]) {
        self.members = members
        for p in people where !p.hidden {
            guard let n = p.name?.lowercased() else { continue }
            for id in members[p.id] ?? [] { names[id] = names[id].map { $0 + " " + n } ?? n }
        }
    }
}

enum People {
    /// The pair whose answer settles the most photos; first those where a name is known.
    static func question(_ pairs: [PersonPair], _ people: [Person], count: (Person) -> Int) -> (pair: PersonPair, a: Person, b: Person)? {
        let by = Dictionary(people.filter { !$0.hidden }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var best: (pair: PersonPair, a: Person, b: Person)?
        var top = (-1, -1, -1)
        for q in pairs {
            guard let a = by[q.a], let b = by[q.b] else { continue }
            let x = count(a), y = count(b)
            guard x > 0, y > 0 else { continue }
            let weight = (a.name != nil || b.name != nil ? 1 : 0, min(x, y), max(x, y))
            if weight > top { top = weight; best = (q, a, b) }
        }
        return best
    }

    /// Who stays when two become one: the one with a name, else the one with more photos.
    static func stays(_ a: Person, _ b: Person) -> (into: Int, from: Int) {
        let x = (a.name != nil ? 1 : 0, a.photos), y = (b.name != nil ? 1 : 0, b.photos)
        return x >= y ? (a.id, b.id) : (b.id, a.id)
    }

    static func search(_ q: String, _ people: [Person]) -> [Person] {
        let words = q.lowercased().split(separator: " ")
        guard !words.isEmpty else { return [] }
        return people.filter { p in
            guard !p.hidden, let n = p.name?.lowercased() else { return false }
            return words.allSatisfy { n.contains($0) }
        }
    }
}

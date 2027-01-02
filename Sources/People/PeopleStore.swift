import Foundation
import Combine

/// Who is in the photos, as the computer found them. Kept on the phone, so names and faces
/// are there without a connection; changing them needs one.
@MainActor
final class PeopleStore: ObservableObject {
    static let shared = PeopleStore()

    /// Named first, then those with the most photos.
    @Published private(set) var people: [Person] = []
    @Published private(set) var progress = PeopleProgress()
    @Published private(set) var pairs: [PersonPair] = []
    @Published private(set) var undoable: PeopleUndo?

    private var members: [Int: [String]] = [:]
    private var running: Task<Void, Never>?
    private var again = false
    private var soon: Task<Void, Never>?

    private struct Saved: Codable { var people: [Person]; var members: [Int: [String]] }
    private static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("people.json")
    }

    private init() {
        if let d = try? Data(contentsOf: Self.url), let s = try? JSONDecoder().decode(Saved.self, from: d) {
            people = s.people
            members = s.members
            LibraryStore.shared.setPeople(PeopleIndex(people, members))
        }
    }

    subscript(id: Int) -> Person? { people.first { $0.id == id } }

    func name(_ id: Int) -> String { self[id]?.name ?? "This Person" }

    /// RAWs of them to see here.
    func count(_ p: Person) -> Int { LibraryStore.shared.count(p) ?? p.photos }

    /// To show: with photos here, and not hidden.
    var shown: [Person] { people.filter { !$0.hidden && count($0) > 0 } }

    // MARK: reading

    /// The server says something about people changed: a burst becomes one look.
    func heard() {
        guard soon == nil else { return }
        soon = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            soon = nil
            await load()
        }
    }

    func load() async {
        if let running {
            again = true
            return await running.value
        }
        let t = Task {
            repeat {
                again = false
                await read()
            } while again
            running = nil
        }
        running = t
        await t.value
    }

    private func read() async {
        guard let api = AppModel.shared.api else { return }
        do {
            let got = try await api.people()
            let new = got.people.isEmpty ? [:] : try await api.peopleMembers()
            if got.progress != progress { progress = got.progress }
            if got.people != people || new != members {
                people = got.people
                members = new
                LibraryStore.shared.setPeople(PeopleIndex(people, members))
                let s = Saved(people: people, members: members), url = Self.url
                Task.detached(priority: .utility) { try? JSONEncoder().encode(s).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
            }
        } catch APIError.status(404, _) {
            progress = PeopleProgress()     // an older engine
        } catch {}                          // no connection: what is here stays
    }

    /// Only the page about people asks for these: they take the computer a moment.
    func loadPairs() async {
        guard let api = AppModel.shared.api, !progress.busy, !people.isEmpty else { return }
        if let p = try? await api.peoplePairs(), p != pairs { pairs = p }
    }

    // MARK: changing

    enum Named { case done, taken(by: Int) }

    func rename(_ id: Int, _ name: String, anyway: Bool = false) async throws -> Named {
        guard let api = AppModel.shared.api else { throw URLError(.notConnectedToInternet) }
        do { try await api.changePerson(id, ["name": .string(name), "anyway": .bool(anyway)]) } catch APIError.stale(let body) {
            struct Same: Decodable { let same: Int }
            guard let s = try? JSONDecoder().decode(Same.self, from: Data(body.utf8)) else { throw APIError.stale(body) }
            return .taken(by: s.same)
        }
        await load()
        return .done
    }

    func hide(_ id: Int, _ on: Bool) async throws {
        guard let api = AppModel.shared.api else { throw URLError(.notConnectedToInternet) }
        try await api.changePerson(id, ["hidden": .bool(on)])
        await load()
    }

    /// `from` and `into` are one person.
    func merge(_ from: Int, into: Int) async throws {
        guard let api = AppModel.shared.api else { throw URLError(.notConnectedToInternet) }
        undoable = .merged(try await api.mergePeople(into: into, from: from))
        pairs.removeAll { $0.a == from || $0.b == from }
        await load()
    }

    func apart(_ q: PersonPair) async throws {
        guard let api = AppModel.shared.api else { throw URLError(.notConnectedToInternet) }
        try await api.peopleApart(q)
        pairs.removeAll { $0 == q }
    }

    /// These photos don't show them.
    func notThem(_ id: Int, _ photos: [String]) async throws {
        guard let api = AppModel.shared.api else { throw URLError(.notConnectedToInternet) }
        undoable = .notThem(person: id, faces: try await api.notPerson(id, photos))
        await load()
    }

    func undo() async throws {
        guard let u = undoable else { return }
        guard let api = AppModel.shared.api else { throw URLError(.notConnectedToInternet) }
        switch u {
        case .merged(let parts): for p in parts { try await api.splitPerson(p) }
        case .notThem(let id, let faces): if !faces.isEmpty { try await api.addFaces(id, faces) }
        }
        undoable = nil
        await load()
    }
}

extension API {
    private struct List<T: Decodable>: Decodable { let items: [T] }

    private func post(_ path: String, _ o: [String: JSONValue], method: String = "POST") async throws -> Data {
        try await send(request("/api/people" + path, method: method, body: JSONValue.object(o).data, timeout: 30)).0
    }

    private func numbers(_ v: [Int]) -> JSONValue { .array(v.map { .number(Double($0)) }) }

    func people() async throws -> PeopleAnswer {
        try JSONDecoder().decode(PeopleAnswer.self, from: try await send(request("/api/people")).0)
    }

    func peopleMembers() async throws -> [Int: [String]] {
        struct M: Decodable { let id: Int; let ids: [String] }
        let (d, _) = try await send(request("/api/people/members", timeout: 40))
        return Dictionary(try JSONDecoder().decode(List<M>.self, from: d).items.map { ($0.id, $0.ids) }, uniquingKeysWith: { a, _ in a })
    }

    func peoplePairs() async throws -> [PersonPair] {
        try JSONDecoder().decode(List<PersonPair>.self, from: try await send(request("/api/people/suggestions", timeout: 40)).0).items
    }

    func faces(_ photo: String) async throws -> [FaceAt] {
        try JSONDecoder().decode(List<FaceAt>.self, from: try await send(request("/api/photos/\(photo)/faces")).0).items
    }

    func changePerson(_ id: Int, _ o: [String: JSONValue]) async throws { _ = try await post("/\(id)", o, method: "PATCH") }

    func mergePeople(into: Int, from: Int) async throws -> [PeoplePart] {
        struct R: Decodable { let parts: [PeoplePart] }
        return try JSONDecoder().decode(R.self, from: try await post("/merge", ["into": .number(Double(into)), "from": numbers([from])])).parts
    }

    func splitPerson(_ p: PeoplePart) async throws {
        _ = try await post("/split", ["name": p.name.map { .string($0) } ?? .null, "faces": numbers(p.faces)])
    }

    func peopleApart(_ q: PersonPair) async throws { _ = try await post("/apart", ["a": .number(Double(q.a)), "b": .number(Double(q.b))]) }

    func notPerson(_ id: Int, _ photos: [String]) async throws -> [Int] {
        struct R: Decodable { let faces: [Int] }
        return try JSONDecoder().decode(R.self, from: try await post("/\(id)/not", ["photo_ids": .array(photos.map { .string($0) })])).faces
    }

    func addFaces(_ id: Int, _ faces: [Int]) async throws { _ = try await post("/\(id)/faces", ["faces": numbers(faces)]) }

    func face(_ id: Int) -> URLRequest { imageRequest("/api/faces/\(id)/thumb") }
}

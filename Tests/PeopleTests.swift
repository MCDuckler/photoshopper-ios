import XCTest

final class PeopleTests: XCTestCase {
    private func photo(_ id: String, _ dt: String, rating: Int = 0, hidden: Bool = false) -> PhotoItem {
        PhotoItem(id: id, filename: id + ".ARW", w: 6000, h: 4000, capture_dt: dt, rating: rating, has_edit: false, edited_at: nil,
                  camera: "ILCE-7M3", favorite: false, hidden: hidden, deleted_at: nil, film: nil, lens: "35mm", focal_mm: 35, fnumber: 1.8,
                  exposure: "1/200", iso: 100, caption: nil, keywords: nil, kind: "raw", pair_id: nil, path: nil)
    }
    private func person(_ id: Int, _ name: String?, _ photos: Int = 3, hidden: Bool = false) -> Person {
        Person(id: id, name: name, hidden: hidden, photos: photos, cover: nil)
    }

    private func library() -> LibraryCopy {
        var c = LibraryCopy(items: [photo("a", "2026:01:01 10:00:00"), photo("b", "2026:01:03 10:00:00"), photo("c", "2026:01:02 10:00:00"),
                                    photo("d", "2026:01:04 10:00:00", rating: -1), photo("e", "2026:01:05 10:00:00", hidden: true)])
        // "jpeg" is on the computer only
        c.people = PeopleIndex([person(1, "Anna Berg"), person(2, nil), person(3, "Ben"), person(4, "Zoe", hidden: true)],
                               [1: ["a", "b", "d", "e", "jpeg"], 2: ["c"], 3: ["b"], 4: ["c"]])
        return c
    }

    func testSomebodysPhotos() {
        let c = library()
        XCTAssertEqual(c.list(.person(1, "Anna Berg")).map(\.id), ["b", "a"], "newest first, without rejected and hidden ones")
        XCTAssertEqual(c.list(.person(1, ""), .rejected).map(\.id), ["d"])
        XCTAssertEqual(c.list(.person(1, ""), .any, .oldest).map(\.id), ["a", "b"])
        XCTAssertEqual(c.list(.person(99, "")).count, 0)
        XCTAssertEqual(c.peopleCounts(), [1: 2, 2: 1, 3: 1, 4: 1])
    }

    func testSearchByName() {
        let c = library()
        func find(_ s: String) -> [String] { var q = LibrarySearch(); q.text = s; return c.list(.all, .any, .newest, q).map(\.id) }
        XCTAssertEqual(find("anna"), ["b", "a"])
        XCTAssertEqual(find("ben anna"), ["b"], "both in one photo")
        XCTAssertEqual(find("zoe"), [], "hidden people aren't found")
        XCTAssertEqual(People.search("be an", [person(1, "Anna Berg"), person(2, nil), person(3, "Anna", hidden: true)]).map(\.id), [1])
        XCTAssertEqual(People.search(" ", [person(1, "Anna")]), [])
    }

    func testWhatIsAskedFirst() {
        let all = [person(1, nil, 50), person(2, nil, 40), person(3, "Ben", 5), person(4, nil, 6), person(5, "Zoe", 90, hidden: true)]
        let pairs = [PersonPair(a: 1, b: 2), PersonPair(a: 3, b: 4), PersonPair(a: 1, b: 5), PersonPair(a: 1, b: 77)]
        XCTAssertEqual(People.question(pairs, all, count: \.photos)?.pair, PersonPair(a: 3, b: 4), "a known name first")
        XCTAssertEqual(People.question([pairs[0]], all, count: \.photos)?.pair, pairs[0])
        XCTAssertNil(People.question([pairs[2], pairs[3]], all, count: \.photos), "hidden or gone")
        XCTAssertNil(People.question(pairs, all) { _ in 0 }, "no photos here")
        XCTAssertEqual(People.stays(all[0], all[2]).into, 3, "the name stays")
        XCTAssertEqual(People.stays(all[1], all[0]).into, 1)
    }

    func testTheServersWords() throws {
        let json = #"{"on":true,"ready":true,"fetched":0,"working":true,"waits":"battery","error":null,"total":2000,"done":500,"people":[{"id":7,"name":null,"hidden":false,"photos":12,"cover":93}]}"#
        let a = try JSONDecoder().decode(PeopleAnswer.self, from: Data(json.utf8))
        XCTAssertEqual(a.people, [Person(id: 7, name: nil, hidden: false, photos: 12, cover: 93)])
        XCTAssertTrue(a.progress.busy)
        XCTAssertTrue(a.progress.line?.hasPrefix("Waiting for the computer's charger") ?? false)
        XCTAssertNil(PeopleProgress(on: true, total: 5, done: 5).line)
    }
}

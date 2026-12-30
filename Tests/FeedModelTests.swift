import XCTest

/// The feed model: the same cases as Lumen's `board/feed.rs`, so both show the same posts,
/// crops and order.
final class FeedModelTests: XCTestCase {
    private func feed(_ n: Int) -> (BoardItems, [String]) {
        var m = BoardItems()
        let ids = m.feedAdd((0..<n).map { "p\($0)" })
        return (m, ids)
    }
    private func grid(_ m: BoardItems) -> [String] { m.feedPosts().map { $0.shots.map(\.photo).joined(separator: "+") } }
    private func loose(_ m: BoardItems) -> [String] { m.feedTray().map(\.photo) }
    private func near(_ a: CGRect, _ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat, line: UInt = #line) {
        XCTAssertEqual(a.minX, x0, accuracy: 1e-4, line: line)
        XCTAssertEqual(a.minY, y0, accuracy: 1e-4, line: line)
        XCTAssertEqual(a.maxX, x1, accuracy: 1e-4, line: line)
        XCTAssertEqual(a.maxY, y1, accuracy: 1e-4, line: line)
    }

    func testCuts() {
        // a 3:2 photo stays whole in the feed, the grid shows the middle half of it
        var r = FeedRatio.original.of(1.5)
        XCTAssertEqual(r, 1.5)
        near(FeedCrop.cut(1.5, r, 0.5, 0.5), 0, 0, 1, 1)
        near(FeedCrop.thumb(1.5, r, 0.5, 0.5, 0.5), 0.25, 0, 0.75, 1)
        near(FeedCrop.thumb(1.5, r, 0.5, 0.5, 0), 0, 0, 0.5, 1)
        // 2:3 is taller than Instagram takes: cut to 3:4, which the grid shows whole
        r = FeedRatio.original.of(2 / 3)
        near(FeedCrop.cut(2 / 3, r, 0.5, 0), 0, 0, 1, 8 / 9)
        near(FeedCrop.thumb(2 / 3, r, 0.5, 0, 0.5), 0, 0, 1, 8 / 9)
        // 1080 x 1350 shows 1012.5 of its 1080 in the grid
        near(FeedCrop.thumb(0.8, FeedRatio.portrait.of(0.8), 0.5, 0.5, 0.5), 0.03125, 0, 0.96875, 1)
        XCTAssertEqual(FeedRatio(rawValue: "4:5"), .portrait)
        XCTAssertNil(FeedRatio(rawValue: "?"))
    }

    func testPanning() {
        XCTAssertEqual(FeedCrop.pan(0.5, 50, room: 100), 0)
        XCTAssertEqual(FeedCrop.pan(0.5, -25, room: 100), 0.75)
        XCTAssertEqual(FeedCrop.pan(0.5, -25, room: 0), 0.5)
    }

    func testPhotosWaitInTheTrayUntilPlaced() {
        var (m, ids) = feed(4)
        XCTAssertEqual(grid(m).count, 0)
        XCTAssertEqual(loose(m).count, 4)
        XCTAssertEqual(m.feedAdd(["p1"]), [], "no photo twice")
        m.feedPlace(Array(ids[..<3]))
        XCTAssertEqual(grid(m), ["p0", "p1", "p2"])
        XCTAssertEqual(loose(m), ["p3"])
        m.feedPlace([ids[3]], before: m.feedPosts()[0].id)
        XCTAssertEqual(grid(m), ["p3", "p0", "p1", "p2"])
    }

    func testMovingPosts() {
        var (m, ids) = feed(5)
        let p = m.feedPlace(ids)
        m.feedPlace([p[4]], before: p[1])
        XCTAssertEqual(grid(m), ["p0", "p4", "p1", "p2", "p3"])
        // two at once, onto one of themselves
        m.feedPlace([p[1], p[2]], before: p[2])
        XCTAssertEqual(grid(m), ["p0", "p4", "p1", "p2", "p3"])
        m.feedPlace([p[0], p[2]])
        XCTAssertEqual(grid(m), ["p4", "p1", "p3", "p0", "p2"])
    }

    func testCarousels() {
        var (m, ids) = feed(5)
        let p = m.feedPlace(Array(ids[..<4]))
        XCTAssertEqual(m.feedCarousel([p[1], p[3], ids[4]]), p[1])
        XCTAssertEqual(grid(m), ["p0", "p1+p3+p4", "p2"])
        XCTAssertEqual(m.all.filter { $0.kind == .frame }.count, 3, "emptied posts go")
        XCTAssertEqual(m.feedPhotoIDs([p[1], p[2]]), ["p1", "p3", "p4", "p2"])
        m.feedSlide(ids[4], to: 0)
        XCTAssertEqual(grid(m)[1], "p4+p1+p3")
        m.feedTakeOut(ids[1])
        XCTAssertEqual(grid(m)[1], "p4+p3")
        XCTAssertEqual(loose(m), ["p1"])
        m[p[1]]?.data["ratio"] = "1:1"
        XCTAssertEqual(m.feedSplit(p[1]).count, 2)
        XCTAssertEqual(grid(m), ["p0", "p4", "p3", "p2"])
        XCTAssertEqual(m.feedPosts().map(\.ratio), [.original, .square, .square, .original])
        XCTAssertNil(m.feedCarousel([p[0]]))
        // only from the tray
        (m, ids) = feed(2)
        m.feedCarousel(Set(ids))
        XCTAssertEqual(grid(m), ["p0+p1"])
    }

    func testTakingOff() {
        var (m, ids) = feed(3)
        let p = m.feedPlace(Array(ids[..<2]))
        m.feedTakeOff([p[0], ids[2]])
        XCTAssertEqual(grid(m), ["p1"])
        XCTAssertEqual(loose(m), ["p0"])
        XCTAssertEqual(m.feedPosts { $0 != "p1" }.count, 0, "a deleted photo's post doesn't show")
        // its post deleted elsewhere: the photo is in the tray again
        m[p[1]] = nil
        XCTAssertEqual(Set(loose(m)), ["p0", "p1"])
    }

    func testHandles() {
        XCTAssertEqual(Feed.handle("Ellen Tattoo"), "ellen_tattoo")
        XCTAssertEqual(Feed.handle("@gaff.26!"), "gaff.26")
        XCTAssertEqual(Feed.handle("  "), "feed")
    }
}

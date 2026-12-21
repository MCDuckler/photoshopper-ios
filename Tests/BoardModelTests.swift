import XCTest

/// The board model: the same cases as Lumen's `board/mod.rs`, so both clients read, lay out
/// and snap a board alike.
final class BoardModelTests: XCTestCase {
    private func photo(_ id: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, z: CGFloat = 0, parent: String? = nil) -> BoardItem {
        BoardItem(id: id, kind: .photo, photo: "p" + id, rect: CGRect(x: x, y: y, width: w, height: h), z: z, parent: parent)
    }
    private func frame(_ id: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> BoardItem {
        BoardItem(id: id, kind: .frame, rect: CGRect(x: x, y: y, width: w, height: h), z: 0)
    }

    func testCameraRoundTripAndZoomAnchor() {
        var c = BoardCamera(x: 100, y: 50, zoom: 2)
        let w = CGPoint(x: 130, y: 80), s = c.toScreen(w)
        XCTAssertEqual(c.toWorld(s), w)
        c.zoom(by: 1.5, at: s)
        XCTAssertEqual(c.toWorld(s).x, w.x, accuracy: 1e-6)
        XCTAssertEqual(c.toWorld(s).y, w.y, accuracy: 1e-6)
        let f = BoardCamera.fit(CGRect(x: 0, y: 0, width: 1000, height: 500), in: CGRect(x: 0, y: 0, width: 800, height: 600), max: 4)
        XCTAssertEqual(f.zoom, 0.8, accuracy: 1e-6)
        XCTAssertEqual(f.visible(CGSize(width: 800, height: 600)).midX, 500, accuracy: 1e-6)
        // an area that isn't the whole view (bars) is where the content's middle lands
        let g = BoardCamera.fit(CGRect(x: 0, y: 0, width: 100, height: 100), in: CGRect(x: 0, y: 100, width: 400, height: 400), max: 1)
        XCTAssertEqual(g.toScreen(CGPoint(x: 50, y: 50)), CGPoint(x: 200, y: 300))
    }

    func testReadingOrderRowsAndFrames() {
        let m = BoardItems([photo("b", 300, 0, 200, 150), photo("a", 0, 20, 200, 150), photo("c", 0, 400, 200, 150),
                            frame("f", 0, 700, 600, 300), photo("d", 300, 750, 200, 150, parent: "f"), photo("e", 20, 760, 200, 150, parent: "f")])
        XCTAssertEqual(m.readingOrder(), ["a", "b", "c", "f", "e", "d"])
    }

    func testOrphansReadAtTopLevelAndLoopsEnd() {
        let m = BoardItems([photo("a", 0, 0, 10, 10, parent: "gone"), photo("b", 50, 0, 10, 10)])
        XCTAssertEqual(m.readingOrder(), ["a", "b"])
        var f = frame("f", 0, 0, 100, 100)
        f.parent = "f"
        XCTAssertEqual(BoardItems([f]).readingOrder(), ["f"])
    }

    func testFramesOfOneNameMakeOneAlbum() {
        var f = frame("f", 0, 0, 400, 400), g = frame("g", 0, 500, 400, 400), e = frame("e", 0, 1500, 90, 90)
        f.text = "Best"
        g.text = " best "
        e.text = "Empty"
        var again = photo("a2", 100, 510, 50, 50, parent: "g")
        again.photo_id = "pa"
        let m = BoardItems([f, g, e, frame("n", 0, 1000, 400, 400), again, photo("a", 10, 10, 50, 50, parent: "f"),
                            photo("b", 10, 510, 50, 50, parent: "g"), photo("c", 10, 1010, 50, 50, parent: "n")])
        XCTAssertEqual(m.titledFrames().map(\.title), ["Best"])
        XCTAssertEqual(m.titledFrames().first?.photos, ["pa", "pb"])
        XCTAssertEqual(m.titledFrames(["f"]).first?.photos, ["pa"])
    }

    func testHitFramesByTitleOrEdge() {
        let m = BoardItems([frame("f", 0, 0, 400, 400), photo("p", 50, 50, 100, 100, z: 1)])
        func hit(_ x: CGFloat, _ y: CGFloat) -> String? { m.hit(CGPoint(x: x, y: y), edge: 4, titleH: 20)?.id }
        XCTAssertEqual(hit(60, 60), "p")
        XCTAssertNil(hit(300, 300))
        XCTAssertEqual(hit(10, -10), "f")
        XCTAssertEqual(hit(399, 200), "f")
    }

    func testSetKeepsOrderAndChildrenFollow() {
        var m = BoardItems([frame("f", 0, 0, 400, 400)])
        m["a"] = photo("a", 10, 10, 50, 50, z: 2, parent: "f")
        m["b"] = photo("b", 500, 0, 50, 50, z: 1)
        XCTAssertEqual(m.all.map(\.id), ["f", "b", "a"])
        XCTAssertEqual(m["a"]?.x, 10)
        XCTAssertEqual(m["b"]?.x, 500)
        XCTAssertEqual(m.withChildren(["f"]), ["f", "a"])
        m["b"] = nil
        XCTAssertNil(m["b"])
        XCTAssertNotNil(m["a"])
        let r = CGRect(x: 100, y: 100, width: 50, height: 50)
        XCTAssertEqual(m.frame(at: r), "f")
        XCTAssertNil(m.frame(at: r, skip: ["f"]))
        var a = m["a"]!
        a.z = -5
        m["a"] = a
        XCTAssertEqual(m.all.map(\.id), ["a", "f"])
        XCTAssertEqual(m["f"]?.kind, .frame)
    }

    func testLayouts() {
        let items = (0..<5).map { BoardAspect(id: "\($0)", aspect: $0 % 2 == 0 ? 1.5 : 0.667) }
        let edge = BoardMetrics.photoEdge
        let g = BoardLayout.arrange(items, origin: .zero, width: 3 * (edge + BoardMetrics.gap), edge: edge, .grid)
        XCTAssertEqual(g.map(\.id), items.map(\.id))
        XCTAssertGreaterThan(g[3].rect.minY, g[0].rect.minY)
        XCTAssertTrue(g.allSatisfy { $0.rect.width <= edge + 0.01 && $0.rect.height <= edge + 0.01 })
        let r = BoardLayout.arrange(items, origin: .zero, width: 800, edge: edge, .rows)
        XCTAssertEqual(r.filter { $0.rect.minY == 0 }.last!.rect.maxX, 800, accuracy: 0.5)
        XCTAssertEqual(BoardLayout.arrange(items, origin: .zero, width: 800, edge: edge, .pile).count, 5)
        XCTAssertTrue(BoardLayout.arrange([], origin: .zero, width: 800, edge: edge, .rows).isEmpty)
        let fr = BoardLayout.groups([("★★★", Array(items[..<2])), ("Rest", Array(items[2...])), ("Empty", [])], origin: .zero, edge: edge, maxRow: 4000)
        XCTAssertEqual(fr.map(\.title), ["★★★", "Rest"])
        for f in fr { for i in f.items { XCTAssertTrue(f.frame.contains(i.rect)) } }
        XCTAssertFalse(fr[0].frame.intersects(fr[1].frame))
    }

    func testSnapAndAlign() {
        let s = boardSnap(CGRect(x: 103, y: 205, width: 50, height: 50), to: [CGRect(x: 0, y: 0, width: 100, height: 100)], tol: 6)
        XCTAssertEqual(s.dx, -3)
        XCTAssertEqual(s.dy, 0)
        XCTAssertEqual(s.guides, [BoardGuide(vertical: true, v: 100, a: 0, b: 255)])
        func p(_ id: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> BoardPlaced { BoardPlaced(id: id, rect: CGRect(x: x, y: y, width: w, height: h)) }
        let rs = [p("a", 0, 0, 10, 10), p("b", 50, 30, 10, 20), p("c", 100, 5, 10, 10)]
        XCTAssertTrue(BoardAlign.top.apply(rs).allSatisfy { $0.rect.minY == 0 })
        XCTAssertTrue(BoardAlign.right.apply(rs).allSatisfy { $0.rect.maxX == 110 })
        let m = BoardAlign.spreadX.apply([rs[2], rs[0], p("m", 10, 0, 10, 10)])
        XCTAssertEqual(m[2].rect.minX, 50, accuracy: 1e-6)
        XCTAssertEqual(m[0].rect.minX, 100, accuracy: 1e-6)
    }

    func testResize() {
        let b = CGRect(x: 0, y: 0, width: 100, height: 50)
        XCTAssertEqual(boardResize(b, corner: 2, to: CGPoint(x: 200, y: 60), keepAspect: true), CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertEqual(boardResize(b, corner: 0, to: CGPoint(x: 50, y: 10), keepAspect: false), CGRect(x: 50, y: 10, width: 50, height: 40))
        // past the fixed corner it stops instead of flipping over
        XCTAssertEqual(boardResize(b, corner: 2, to: CGPoint(x: -50, y: -50), keepAspect: false), CGRect(x: 0, y: 0, width: 8, height: 8))
        var t = BoardItem(id: "t", kind: .text, rect: b, z: 0, data: ["text": "x", "size": 20])
        t = t.scaled(from: b, to: CGRect(x: 10, y: 10, width: 200, height: 100))
        XCTAssertEqual(t.fontSize, 40)
        XCTAssertEqual(t.rect, CGRect(x: 10, y: 10, width: 200, height: 100))
        var a = BoardItem(id: "a", kind: .arrow, rect: b, z: 0)
        a.setArrow(CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 50))
        a = a.scaled(from: b, to: CGRect(x: 0, y: 0, width: 50, height: 25))
        XCTAssertEqual(a.arrow?.1, CGPoint(x: 50, y: 25))
    }

    func testMergeKeepsPendingLocalState() {
        let local = BoardItems([photo("a", 1, 1, 5, 5), photo("b", 2, 2, 5, 5)])
        let m = local.merged(with: [photo("a", 9, 9, 5, 5), photo("b", 9, 9, 5, 5), photo("c", 0, 0, 5, 5)], pending: ["a", "gone"])
        XCTAssertEqual(m["a"]?.x, 1)
        XCTAssertEqual(m["b"]?.x, 9)
        XCTAssertNotNil(m["c"])
        XCTAssertEqual(m.all.count, 3)
    }

    func testJSONMatchesTheServer() throws {
        let j = ##"{"id":4,"name":"B","album_id":null,"bg":"dots","camera":null,"version":3,"items":[{"id":"x1","kind":"note","photo_id":null,"x":1,"y":2.5,"w":3,"h":4,"rot":0,"z":5,"parent":null,"data":{"text":"hi","color":"#ffd60a","keep":[1]},"updated_at":7.0}]}"##
        let doc = try JSONDecoder().decode(BoardDoc.self, from: Data(j.utf8))
        var it = doc.items[0]
        XCTAssertEqual(it.kind, .note)
        XCTAssertEqual(it.text, "hi")
        XCTAssertEqual(it.colorHex, "#ffd60a")
        it.text = "new"
        let op = BoardWrite(id: it.id, item: it, ts: 8).op
        XCTAssertEqual(op["op"]?.string, "put")
        XCTAssertEqual(op["item"]?["kind"]?.string, "note")
        XCTAssertEqual(op["item"]?["parent"], .null)
        XCTAssertEqual(op["item"]?["data"]?["text"]?.string, "new")
        XCTAssertEqual(op["item"]?["data"]?["keep"], [1], "fields the phone doesn't know travel back untouched")
        XCTAssertEqual(BoardWrite(id: "x1", item: nil, ts: 9).op, ["op": "del", "ts": 9, "id": "x1"])
        XCTAssertNil(BoardItem.newID().range(of: "[^A-Za-z0-9_-]", options: .regularExpression))
        var arrow = BoardItem(id: "r", kind: .arrow, rect: .zero, z: 0, data: ["pts": [[0, 0], [10, 0]]])
        arrow.translate(5, 1)
        XCTAssertEqual(arrow.arrow?.0, CGPoint(x: 5, y: 1))
        XCTAssertEqual(arrow.arrow?.1, CGPoint(x: 15, y: 1))
    }

    func testQueueReplacesAndDropsOnlyWhatWent() throws {
        var q = BoardQueue()
        q.add(1, [BoardWrite(id: "a", item: photo("a", 0, 0, 5, 5), ts: 1), BoardWrite(id: "b", item: nil, ts: 1)])
        let batch = q.boards[1]!
        q.add(1, [BoardWrite(id: "a", item: photo("a", 9, 0, 5, 5), ts: 2)])
        XCTAssertEqual(q.count, 2)
        q.sent(1, batch)
        XCTAssertEqual(q.boards[1]?.map(\.id), ["a"])
        XCTAssertEqual(try JSONDecoder().decode(BoardQueue.self, from: JSONEncoder().encode(q)).boards, q.boards)
        q.sent(1, q.boards[1]!)
        XCTAssertNil(q.boards[1])
    }

    func testGroupings() {
        func f(_ id: String, _ r: Int, _ d: String?, _ cam: String? = "A7") -> BoardPhotoFacts { BoardPhotoFacts(id: id, rating: r, date: d, camera: cam, filename: id) }
        let p = [f("a", 5, "2026:12:20 10:00:00"), f("b", 0, "2026:12:20 10:00:01"), f("c", -1, "2026:12:20 10:00:01"), f("d", 3, "2026:11:02 09:00:00"), f("e", 3, nil, nil)]
        let r = BoardSortKey.rating.groups(p)
        XCTAssertEqual(r["a"]?.title, "★★★★★")
        XCTAssertEqual(["a", "d", "b", "c"].map { r[$0]!.key }, ["a", "d", "b", "c"].map { r[$0]!.key }.sorted(), "best first, rejects last")
        XCTAssertEqual(BoardSortKey.day.groups(p)["a"]?.title, "20 December 2026")
        XCTAssertEqual(BoardSortKey.month.groups(p)["d"]?.title, "November 2026")
        XCTAssertEqual(BoardSortKey.day.groups(p)["e"]?.title, "No Date")
        XCTAssertEqual(BoardSortKey.camera.groups(p)["e"]?.title, "Unknown Camera")
        let b = BoardSortKey.burst.groups(p)
        XCTAssertEqual(b["b"]?.title, "Burst 10:00:00")
        XCTAssertEqual(b["d"]?.title, "Singles")
        XCTAssertTrue(BoardSortKey.burst.groups([]).isEmpty)
        XCTAssertEqual(BoardColour.bin(rgba: [200, 20, 20, 255, 210, 30, 30, 255]), 0)
        XCTAssertEqual(BoardColour.bin(rgba: [20, 40, 200, 255]), 5)
        XCTAssertEqual(BoardColour.bin(rgba: [128, 128, 128, 255]), 8)
    }
}

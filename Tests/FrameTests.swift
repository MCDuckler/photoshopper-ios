import XCTest

final class FrameTests: XCTestCase {
    private let screen = CGSize(width: 750, height: 1334)
    private let lying = CGSize(width: 1500, height: 1000), standing = CGSize(width: 1000, height: 1500)

    func testWholePhotoTouchesTwoSides() {
        let p = Frame().place(photo: lying, screen: screen)
        XCTAssertEqual(p.page, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(p.photo, CGRect(x: 0, y: 600, width: 1080, height: 720))
        XCTAssertFalse(p.turned || p.covers)
        // up to the top edge
        XCTAssertEqual(Frame().place(photo: lying, at: CGPoint(x: 0.5, y: 0), screen: screen).photo.minY, 0)
    }

    func testFillLeavesNoRoom() {
        var f = Frame()
        f.fit = .fill
        for photo in [lying, standing] {
            for x in [0, 0.5, 1] {
                let p = f.place(photo: photo, at: CGPoint(x: x, y: 0.5), screen: screen)
                XCTAssertTrue(p.covers)
            }
        }
        XCTAssertEqual(f.place(photo: lying, screen: screen).longEdge, 2880)
        // a border stays a border
        f.border = 0.1
        let p = f.place(photo: lying, screen: screen)
        XCTAssertFalse(p.covers)
        XCTAssertEqual(p.hole, CGRect(x: 108, y: 108, width: 864, height: 1704))
    }

    func testOnlyALyingPhotoIsTurned() {
        var f = Frame()
        f.fit = .turned
        let p = f.place(photo: lying, screen: screen)
        XCTAssertTrue(p.turned)
        XCTAssertEqual(p.photo, CGRect(x: 0, y: 150, width: 1080, height: 1620))
        XCTAssertFalse(f.place(photo: standing, screen: screen).turned)
        f.shape = .wide
        XCTAssertTrue(f.place(photo: standing, screen: screen).turned)
        f.shape = .square
        XCTAssertFalse(f.place(photo: lying, screen: screen).turned)
    }

    func testOriginalShapeGrowsByItsBorder() {
        var f = Frame()
        f.shape = .original
        XCTAssertTrue(f.plain)
        f.border = 0.05
        XCTAssertFalse(f.plain)
        let p = f.place(photo: lying, screen: screen)
        XCTAssertEqual(p.page, CGSize(width: 1600, height: 1100))
        XCTAssertEqual(p.photo, CGRect(x: 50, y: 50, width: 1500, height: 1000))
    }

    func testDraggingStopsAtTheEdgesAndCatchesInTheMiddle() {
        var f = Frame()
        f.fit = .fill
        let mid = CGPoint(x: 0.5, y: 0.5)
        let p = f.place(photo: lying, screen: screen)
        // to the right shows more of the photo's left
        XCTAssertEqual(Frame.drag(mid, by: CGSize(width: 180, height: 90), in: p), CGPoint(x: 0.4, y: 0.5))
        XCTAssertEqual(Frame.drag(mid, by: CGSize(width: 5000, height: 0), in: p).x, 0)
        XCTAssertEqual(Frame.drag(CGPoint(x: 0.4, y: 0.5), by: CGSize(width: -175, height: 0), in: p).x, 0.5)
    }

    func testAnOlderChoiceIsRead() throws {
        var f = Frame()
        f.shape = .tall; f.back = .blur; f.border = 0.04
        XCTAssertEqual(try JSONDecoder().decode(Frame.self, from: JSONEncoder().encode(f)), f)
    }

    // MARK: the drawing

    /// Red above, blue below.
    private func flag(_ w: Int, _ h: Int) -> CGImage {
        let c = CGContext.page(w, h)!
        c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h / 2))
        c.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        c.fill(CGRect(x: 0, y: h / 2, width: w, height: h - h / 2))
        return c.makeImage()!
    }

    private func pixel(_ i: CGImage, _ x: Int, _ y: Int) -> [Int] {
        let d = i.dataProvider!.data! as Data, at = y * i.bytesPerRow + x * 4
        return (0..<3).map { Int(d[at + $0]) }
    }

    func testTheFileIsUprightAndTurnsClockwise() throws {
        let red = [255, 0, 0], blue = [0, 0, 255], black = [0, 0, 0]
        var f = Frame()
        var i = try XCTUnwrap(f.draw(flag(300, 200), at: CGPoint(x: 0.5, y: 0.5), screen: screen))
        XCTAssertEqual([i.width, i.height], [1080, 1920])
        XCTAssertEqual([pixel(i, 540, 300), pixel(i, 540, 700), pixel(i, 540, 1200), pixel(i, 540, 1600)], [black, red, blue, black])
        f.fit = .turned
        i = try XCTUnwrap(f.draw(flag(300, 200), at: CGPoint(x: 0.5, y: 0.5), screen: screen))
        XCTAssertEqual([pixel(i, 200, 960), pixel(i, 900, 960), pixel(i, 540, 60)], [blue, red, black])
    }

    func testBackdropsComeFromThePhoto() throws {
        var f = Frame()
        let grey = CGContext.page(300, 200)!
        grey.setFillColor(CGColor(srgbRed: 0.2, green: 0.6, blue: 0.4, alpha: 1))
        grey.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        let photo = grey.makeImage()!
        f.back = .color
        var i = try XCTUnwrap(f.draw(photo, at: CGPoint(x: 0.5, y: 0.5), screen: screen))
        for (a, b) in zip(pixel(i, 20, 20), [51, 153, 102]) { XCTAssertEqual(a, b, accuracy: 2) }
        f.back = .blur
        i = try XCTUnwrap(f.draw(photo, at: CGPoint(x: 0.5, y: 0.5), screen: screen))
        for (a, b) in zip(pixel(i, 20, 20), [38, 115, 77]) { XCTAssertEqual(a, b, accuracy: 4) }
    }
}

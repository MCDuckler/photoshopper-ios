import XCTest
@testable import Photoshopper3000

final class CardStackTests: XCTestCase {
    private let months = ["2026:12", "2026:10", "2026:09", "2025:07", "2025:01", "2024:03"]

    func testEveryCardIsOnTopWhereItStands() {
        for headings in [true, false] {
            let s = CardStack(keys: months, card: 158, headings: headings)
            for i in months.indices { XCTAssertEqual(s.index(at: s.tops[i]), i) }
        }
    }

    func testHeadingsStartAYearAndTakeRoom() {
        let s = CardStack(keys: months, card: 158, headings: true)
        XCTAssertEqual(s.headed, [true, false, false, true, false, true])
        XCTAssertEqual(s.tops[1], 36 + 158 + 6)
        XCTAssertEqual(s.tops[3], 36 + 3 * (158 + 6))
    }

    func testHalfGoneIsGoneAndTheEndsHold() {
        let s = CardStack(keys: months, card: 158, headings: false)
        XCTAssertEqual(s.index(at: 70), 0)
        XCTAssertEqual(s.index(at: 90), 1)
        XCTAssertEqual(s.index(at: -300), 0)
        XCTAssertEqual(s.index(at: 99_999), 5)
        XCTAssertEqual(CardStack(keys: [], card: 158, headings: true).index(at: 10), 0)
    }
}

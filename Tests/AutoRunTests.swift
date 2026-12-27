import XCTest

final class AutoRunTests: XCTestCase {
    private let says = AutoSays(values: ["exposure": 1, "contrast": 0.2, "wb_temp": 5000], lean: -0.2)

    private func recipe(_ v: [String: Double]) -> Recipe {
        var r = Recipe.fresh
        for (k, x) in v { r.set(k, x) }
        return r
    }

    private func values(_ r: Recipe) -> [Double] { [r.num("exposure"), r.num("contrast"), r.num("wb_temp")] }

    func testStrengthGoesBothWays() throws {
        let start = recipe(["exposure": 0.4])
        let run = try XCTUnwrap(AutoRun(now: start, last: nil, says: says, part: .all))
        var r = start
        run.apply(to: &r)
        XCTAssertEqual(values(r), [1, 0.2, 5000])
        XCTAssertEqual(try XCTUnwrap(run.strength(in: r)), 1, accuracy: 0.01)
        for k in [0.5, 0, 1.5, 1] {
            run.turn(&r, held: run.held(in: r), to: k)
            XCTAssertEqual(try XCTUnwrap(run.strength(in: r)), k, accuracy: 0.03)
        }
        XCTAssertEqual(values(r), [1, 0.2, 5000])
        // undone: none of it
        XCTAssertEqual(run.strength(in: start), 0)
    }

    func testWhatWasChangedByHandStays() throws {
        let run = try XCTUnwrap(AutoRun(now: .fresh, last: nil, says: says, part: .all))
        var r = Recipe.fresh
        run.apply(to: &r)
        r.set("contrast", -0.5)
        run.turn(&r, held: run.held(in: r), to: 0.5)
        XCTAssertEqual(values(r), [0.5, -0.5, 5250])
    }

    func testAgainStartsFromTheSamePlace() throws {
        let first = try XCTUnwrap(AutoRun(now: .fresh, last: nil, says: says, part: .light))
        var r = Recipe.fresh
        first.apply(to: &r)
        XCTAssertEqual(r.num("wb_temp"), 5500)
        let both = try XCTUnwrap(AutoRun(now: r, last: first, says: says, part: .color))
        both.apply(to: &r)
        XCTAssertEqual(values(r), [1, 0.2, 5000])
        both.turn(&r, held: both.held(in: r), to: 0)
        XCTAssertEqual(values(r), [0, 0, 5500])
        XCTAssertNil(AutoRun(now: r, last: nil, says: AutoSays(values: ["exposure": 1]), part: .color))
    }

    func testCorrectionsTeachAndRefusalsDoNot() throws {
        let run = try XCTUnwrap(AutoRun(now: .fresh, last: nil, says: AutoSays(values: ["exposure": 0.8], lean: -0.2), part: .all))
        XCTAssertEqual(try XCTUnwrap(run.lesson(recipe(["exposure": 0.8]))).by, -0.2, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(run.lesson(recipe(["exposure": 0.5]))).by, -0.5, accuracy: 0.01)
        XCTAssertNil(run.lesson(.fresh))
        var film = recipe(["exposure": 0.5])
        film.film = FilmSpec.fresh(stock: "kodak_portra_400")
        XCTAssertNil(run.lesson(film))
    }

    func testBrightnessCountsAsExposure() {
        XCTAssertEqual(AutoRun.asExposure(0.7, 0), 0.7, accuracy: 1e-6)
        XCTAssertEqual(AutoRun.asExposure(3, 0), 3, accuracy: 1e-6)
        XCTAssertGreaterThan(AutoRun.asExposure(0, 0.3), 0.3)
        XCTAssertLessThan(AutoRun.asExposure(0, -0.3), -0.3)
    }

    func testOneSliderBringsItsPartner() {
        XCTAssertEqual(AutoPart.one("wb_tint").keys, ["wb_temp", "wb_tint"])
        XCTAssertEqual(AutoPart.one("shadows").keys, ["shadows"])
        XCTAssertTrue(AutoPart.offers("exposure"))
        XCTAssertFalse(AutoPart.offers("brightness") || AutoPart.offers("grain_amount"))
    }

    func testTasteInPlainWords() {
        let t = AutoTaste(film: .init(corrections: 9, lean: -0.3), plain: .init(corrections: 0, lean: 0))
        XCTAssertEqual(t.says(film: true), "Learned with film: 0.3 stops darker")
        XCTAssertEqual(t.says(film: false), "Nothing learned without film yet")
    }
}

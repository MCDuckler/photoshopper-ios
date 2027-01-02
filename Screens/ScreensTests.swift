import XCTest

/// Goes through the app as a person would, over the made-up library of `server.py`, checks that
/// each step lands where it should, and keeps a picture of it.
final class ScreensTests: XCTestCase {
    private var app: XCUIApplication!
    private var n = 0

    override func setUp() {
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments = ["-serverURL", "http://127.0.0.1:8199", "-reviewEffects", "NO", "-slowHands", "YES"]
        // Photos or the local network may be asked for
        addUIInterruptionMonitor(withDescription: "permission") { a in
            for t in ["Allow Full Access", "Allow", "OK"] where a.buttons[t].exists { a.buttons[t].tap(); return true }
            return false
        }
        app.launch()
    }

    private func shot(_ name: String) {
        n += 1
        // pictures and animations
        Thread.sleep(forTimeInterval: 1.5)
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = String(format: "%02d %@", n, name)
        a.lifetime = .keepAlways
        add(a)
    }

    private func tab(_ name: String) { app.tabBars.buttons[name].tap() }

    private var photo: XCUIElement { app.descendants(matching: .any).matching(identifier: "photo").firstMatch }

    private func there(_ e: XCUIElement, _ what: String, _ wait: TimeInterval = 20) {
        if e.waitForExistence(timeout: wait) { return }
        // The monitor in setUp only answers when something is tapped: a question from iOS that
        // comes up while waiting would hide the app until then.
        if answerQuestion(), e.waitForExistence(timeout: wait) { return }
        XCTFail("missing: \(what)")
    }

    private func gone(_ e: XCUIElement, _ what: String, _ wait: TimeInterval = 60) {
        let e = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: e)
        if XCTWaiter().wait(for: [e], timeout: wait) != .completed { XCTFail("still there: \(what)") }
    }

    /// Says yes to a permission question that stands over the app. False if there is none.
    private func answerQuestion() -> Bool {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard alert.exists else { return false }
        for t in ["Allow Full Access", "Allow", "OK"] where alert.buttons[t].exists { alert.buttons[t].tap(); return true }
        return false
    }

    private func text(starting s: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH[c] %@", s)).firstMatch
    }

    /// The nth card in sight in Years or Months, from the top.
    private func card(_ n: Int) -> XCUIElement {
        let all = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'period '")).allElementsBoundByIndex
        let seen = all.filter { $0.frame.midY > 80 && $0.frame.midY < app.frame.height - 130 }.sorted { $0.frame.minY < $1.frame.minY }
        guard seen.indices.contains(n) else { XCTFail("no card \(n) in sight"); return all.first ?? app.buttons.firstMatch }
        return seen[n]
    }

    /// The card on top is of `year`, and hasn't been pushed off to the left.
    private func stands(at year: String) {
        let c = card(0)
        XCTAssertTrue(c.identifier.hasPrefix("period \(year)"), "\(c.identifier) on top, not \(year)")
        XCTAssertEqual(c.frame.minX, 12, accuracy: 1, "the cards slid sideways")
    }

    func testLibrary() {
        there(photo, "photos", 60)
        there(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH 'RAW photos'")).firstMatch, "the count", 60)
        shot("Library")
        app.swipeUp()
        app.swipeUp()
        shot("Library scrolled")
        // it goes a moment after scrolling: read where it is in one go, scroll again and take it
        app.swipeUp()
        if let f = try? app.descendants(matching: .any)["scrubber"].firstMatch.snapshot().frame {
            let corner = app.coordinate(withNormalizedOffset: .zero)
            let from = corner.withOffset(CGVector(dx: f.maxX - 10, dy: f.minY + 34)), to = corner.withOffset(CGVector(dx: f.maxX - 10, dy: f.midY))
            // headings of other years carry the year; the handle fades, so a drag can miss it
            let other = app.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES[c] '.*day, .* 20[0-9][0-9].*'")).firstMatch
            for _ in 0..<3 where !other.exists {
                app.swipeUp()
                from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.5)
            }
            XCTAssertTrue(other.exists, "the scrubber didn't reach another year")
            shot("Library scrubbed")
            let label = other.label
            let year = label.range(of: "20[0-9][0-9]", options: .regularExpression).map { String(label[$0]) } ?? "? in \(label)"
            app.buttons["Months"].tap()
            shot("Months at the same date")
            stands(at: year)
            app.buttons["All"].tap()
            Thread.sleep(forTimeInterval: 1)
            XCTAssertTrue(other.exists && other.label.contains(year), "back from Months, the photos stand elsewhere")
            app.buttons["Months"].tap()
            Thread.sleep(forTimeInterval: 1)
            app.buttons["Years"].tap()
            shot("Years")
            stands(at: year)
            card(0).tap()
            shot("Months of a year")
            stands(at: year)
        } else { XCTFail("no scrubber") }
        card(1).tap()
        there(photo, "photos of the month")
        shot("Photos of a month")
        tab("Library")
        shot("Library tapped again")
        app.buttons["Filter and sort"].tap()
        shot("Filter menu")
        app.buttons["Unrated"].firstMatch.tap()
        shot("Unrated only")
        app.buttons["Select"].tap()
        photo.tap()
        shot("Selecting")
        app.buttons["Done"].tap()
        photo.tap()
        shot("Viewer")
    }

    private var photos: [XCUIElement] {
        app.descendants(matching: .any).matching(identifier: "photo").allElementsBoundByIndex.filter { $0.isHittable }
    }

    func testExport() {
        there(photo, "photos", 60)
        // one lying and one standing
        let all = photos
        guard let lying = all.first(where: { $0.frame.width > $0.frame.height }), let standing = all.first(where: { $0.frame.width < $0.frame.height }) else { return XCTFail("no two shapes") }
        app.buttons["Select"].tap()
        lying.tap()
        standing.tap()
        app.buttons["Export"].firstMatch.tap()
        shot("Export menu")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'For Story'")).firstMatch.tap()
        let page = app.descendants(matching: .any)["export preview"].firstMatch
        there(page, "the preview")
        XCTAssertEqual(page.frame.width / page.frame.height, 9.0 / 16, accuracy: 0.01)
        shot("Export for a story")
        app.buttons["Next"].tap()
        there(page, "the second preview")
        shot("Export, the second photo")
        app.buttons["Previous"].tap()
        there(page, "the first preview again")
        app.buttons["Fill"].tap()
        page.swipeLeft()
        shot("Export filling")
        app.buttons["Turned"].tap()
        shot("Export turned")
        app.buttons["Whole"].tap()
        app.buttons["Blurred photo"].tap()
        app.sliders["Border"].adjust(toNormalizedSliderPosition: 0.3)
        shot("Export blurred with a border")
        app.buttons["Square"].tap()
        app.buttons["White"].tap()
        XCTAssertEqual(page.frame.width / page.frame.height, 1, accuracy: 0.01)
        shot("Export square and white")
        app.buttons["SHARE…"].firstMatch.tap()
        there(app.otherElements["ActivityListView"].firstMatch, "the share sheet", 60)
        shot("Export shared")
    }

    func testAuto() {
        there(photo, "photos", 60)
        app.buttons["Select"].tap()
        for p in photos.prefix(3) { p.tap() }
        app.buttons["Edits"].firstMatch.tap()
        shot("Edits menu")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Match to'")).firstMatch.tap()
        there(app.descendants(matching: .any)["match to"].firstMatch, "the photos to match to")
        shot("Match to which")
        app.buttons.matching(identifier: "match to").firstMatch.tap()
        there(text(starting: "Matched 2 photos"), "how matching went")
        shot("Matched")
        app.buttons["Undo"].tap()
        there(text(starting: "2 photos"), "how undo went")
        app.buttons["Close"].firstMatch.tap()
        photo.tap()
        app.buttons["Edit"].tap()
        there(app.staticTexts["EXPOSURE"], "the editor")
        shot("Editor")
        app.buttons["Auto"].firstMatch.tap()
        there(app.staticTexts["AUTO STRENGTH"], "Auto's strength")
        XCTAssertTrue(app.staticTexts["100%"].exists, "not at full strength")
        shot("Auto")
        app.buttons["More"].firstMatch.tap()
        shot("Editor menu")
    }

    func testAlbums() {
        // the first test waits for the simulator to wake up
        there(photo, "photos", 180)
        tab("Albums")
        there(text(starting: "Pinned"), "pinned albums", 60)
        shot("Albums")
        app.swipeUp()
        shot("Albums by year")
        let field = app.textFields.firstMatch
        field.tap()
        field.typeText("alps")
        shot("Albums searched")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Alps'")).firstMatch.tap()
        there(photo, "the album's photos")
        shot("An album")
        app.buttons["More"].tap()
        shot("An album's menu")
        app.buttons["Search Here"].tap()
        shot("Searching in an album")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Clear"].tap()
        app.buttons["Boards"].tap()
        shot("Boards")
        app.buttons["Galleries"].tap()
        shot("Galleries")
        app.buttons["Folders"].tap()
        shot("Folders")
        app.buttons.matching(NSPredicate(format: "label CONTAINS '2026'")).firstMatch.tap()
        shot("A year's folders")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'All Photos in'")).firstMatch.tap()
        there(photo, "the folder's photos")
        shot("A folder")
    }

    /// People: the strip, the page, a name, one or two, somebody's photos, search.
    func testPeople() {
        there(photo, "photos", 180)
        tab("Albums")
        let all = app.buttons["All people"]
        there(all, "the people on top of the albums", 60)
        there(app.buttons["Anna"].firstMatch, "Anna")
        shot("Albums with people")
        all.tap()
        there(app.staticTexts["Is this the same person?"], "the question")
        shot("People")
        app.buttons["Same person"].tap()
        // What stays is looked for, not the messages: they are gone after two seconds, and the
        // simulator stalls for longer than that.
        gone(app.staticTexts["37"], "Anna's old number of photos")
        app.buttons["More"].firstMatch.tap()
        there(app.buttons["Undo Last Change"], "undo")
        app.buttons["Undo Last Change"].tap()
        there(app.staticTexts["37"], "Anna as before", 60)
        app.swipeUp()
        app.buttons["Add name"].firstMatch.tap()
        let field = app.textFields["Name"]
        there(field, "the name field", 60)
        field.tap()
        field.typeText("Dora")
        shot("Naming somebody")
        // Not the keyboard's own Done: iOS lays its tip about sliding over that one.
        app.navigationBars["Who Is This?"].buttons["Done"].tap()
        gone(app.navigationBars["Who Is This?"], "the name sheet", 90)
        // she moved up to those with a name
        app.swipeDown()
        app.swipeDown()
        there(app.buttons["Dora"].firstMatch, "Dora", 60)
        shot("People, one more named")
        app.buttons["Photos of Anna"].firstMatch.tap()
        there(photo, "Anna's photos")
        shot("Anna's photos")
        app.buttons["Select"].tap()
        photo.tap()
        app.buttons["More"].firstMatch.tap()
        shot("Anna's photos, the menu")
        app.buttons["Not Anna"].tap()
        there(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '36 RAW photos'")).firstMatch, "one photo less of Anna", 60)
        tab("Search")
        let find = app.textFields.firstMatch
        find.tap()
        find.typeText("ben")
        there(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ben'")).firstMatch, "Ben in the search")
        shot("Search for somebody")
    }

    /// Holds `a` as long as people do and drags it onto `b`.
    private func drag(_ a: XCUIElement, to b: XCUIElement) {
        a.press(forDuration: 1, thenDragTo: b, withVelocity: .slow, thenHoldForDuration: 1)
        Thread.sleep(forTimeInterval: 1.5)
    }

    /// The first drag after a launch gets nowhere on the simulator, wherever it starts and
    /// however long the hold; all later ones work. Does it catch up if the finger stays down?
    /// Not part of the walk.
    func testDragTimes() {
        let post = app.descendants(matching: .any).matching(identifier: "post")
        for (hold, stay) in [(1.0, 10.0), (5.0, 1.0)] {
            app.terminate()
            app.launch()
            there(photo, "photos", 180)
            tab("Albums")
            app.buttons["Feeds"].tap()
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Night Diary'")).firstMatch.tap()
            there(post.firstMatch, "the grid")
            Thread.sleep(forTimeInterval: 3)
            post.element(boundBy: 0).press(forDuration: hold, thenDragTo: post.element(boundBy: 2), withVelocity: .slow, thenHoldForDuration: stay)
            Thread.sleep(forTimeInterval: 1.5)
            print("DRAGTIME first drag, hold \(hold), stay \(stay): \(app.buttons["Undo"].firstMatch.isEnabled ? "MOVED" : "stayed")")
        }
    }

    /// The mock-up of an Instagram profile: the grid, a post, its menu, picking, the crop.
    func testFeed() {
        there(photo, "photos", 180)
        tab("Albums")
        app.buttons["Feeds"].tap()
        let feed = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Night Diary'")).firstMatch
        there(feed, "the feed")
        shot("Feeds")
        feed.tap()
        let post = app.descendants(matching: .any).matching(identifier: "post")
        there(post.firstMatch, "the grid")
        shot("A feed's grid")
        // hold the first post and move it to the third place: the one with three photos leads
        drag(post.element(boundBy: 0), to: post.element(boundBy: 2))
        if !post.element(boundBy: 0).label.contains("3 photos") {
            // the first drag after a launch gets nowhere on the simulator (testDragTimes)
            print("DRAGTIME the walk's first drag stayed")
            drag(post.element(boundBy: 0), to: post.element(boundBy: 2))
        }
        XCTAssertTrue(post.element(boundBy: 0).label.contains("3 photos"), "the first post didn't move: \(post.element(boundBy: 0).label)")
        XCTAssertTrue(app.staticTexts["14 posts · 5 not placed"].exists, "still 14 posts")
        shot("A post moved")
        let placed = app.staticTexts["15 posts · 4 not placed"]
        drag(app.descendants(matching: .any).matching(identifier: "tray photo").firstMatch, to: post.element(boundBy: 1))
        // on a busy simulator the drop hands its photo over seconds later
        there(placed, "a photo dragged up from the strip", 45)
        shot("A photo placed")
        app.buttons["Place All"].tap()
        there(app.staticTexts["19 posts"], "all placed", 5)
        app.swipeUp()
        shot("The grid scrolled")
        app.swipeDown()
        post.element(boundBy: 1).tap()
        there(app.staticTexts["Posts"], "the posts")
        shot("A feed's posts")
        app.buttons["Change this post"].firstMatch.tap()
        shot("A post's menu")
        app.buttons["Crop…"].tap()
        there(app.navigationBars["Crop"], "the crop sheet")
        app.buttons["1:1"].tap()
        shot("A post's crop")
        app.buttons["Done"].tap()
        app.buttons["Back to the grid"].tap()
        app.buttons["Feed"].tap()
        app.buttons["Select Posts"].tap()
        post.element(boundBy: 0).tap()
        post.element(boundBy: 1).tap()
        there(app.buttons.matching(NSPredicate(format: "label CONTAINS '2 picked'")).firstMatch, "two picked", 5)
        shot("Picking posts")
    }

    func testSortingAndSearch() {
        there(photo, "photos", 60)
        tab("To Sort")
        let first = app.buttons["sort first"]
        there(first, "a day to sort", 60)
        shot("To Sort")
        first.tap()
        there(app.buttons["Reject"].firstMatch, "the deck")
        shot("The deck")
        // the keyboard's own "Reject" has no place on the screen
        if let b = app.buttons.matching(identifier: "Reject").allElementsBoundByIndex.first(where: { $0.isHittable }) { b.tap() } else { XCTFail("no Reject") }
        shot("One rejected")
        app.buttons["Close"].tap()
        shot("To Sort after one")
        tab("Search")
        shot("Search")
        let field = app.textFields.firstMatch
        field.tap()
        field.typeText("harb")
        shot("Search for an album")
        app.buttons["Clear"].tap()
        field.typeText("oct")
        shot("Search for a month")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'October'")).firstMatch.tap()
        there(photo, "the month in the Library")
        shot("Library at the month")
        app.buttons["status"].tap()
        there(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Import Photos'")).firstMatch, "the status sheet")
        shot("Sync sheet")
        app.buttons.matching(NSPredicate(format: "label CONTAINS 'Settings'")).firstMatch.tap()
        shot("Settings")
    }

    func testDark() {
        // the workflow has turned the simulator dark for this one
        XCTAssertEqual(XCUIDevice.shared.appearance, .dark, "not dark")
        there(photo, "photos", 60)
        shot("Library dark")
        app.buttons["Months"].tap()
        shot("Months dark")
        tab("Albums")
        shot("Albums dark")
        tab("To Sort")
        shot("To Sort dark")
    }

    func testSideways() {
        there(photo, "photos", 60)
        XCUIDevice.shared.orientation = .landscapeLeft
        shot("Library sideways")
        tab("Albums")
        shot("Albums sideways")
        XCUIDevice.shared.orientation = .portrait
    }
}

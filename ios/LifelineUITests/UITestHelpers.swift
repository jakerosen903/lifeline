import UIKit
import XCTest

/// A class in the UI test bundle, so `Bundle(for:)` finds the bundled fixtures.
private final class FixtureBundle {}

extension XCUIApplication {
    /// First open: "Add a little context" then Skip, which saves an empty profile and leads home.
    func skipFirstOpen() {
        XCTAssertTrue(waitHittable(buttons["firstOpen.context"], timeout: 15), "the first-open context button is tappable")
        buttons["firstOpen.context"].tap()
        XCTAssertTrue(waitHittable(buttons["aboutYou.skip"], timeout: 15), "the Skip button is tappable")
        buttons["aboutYou.skip"].tap()
    }

    /// Most card tests start from the transcript and explicitly request review.
    /// Listening tests leave the session on its initial screen.
    func startSession(review: Bool = true) {
        XCTAssertTrue(waitHittable(buttons["home.start"], timeout: 10), "the Start button is on screen and tappable")
        buttons["home.start"].tap()
        XCTAssertTrue(buttons["session.finish"].waitForExistence(timeout: 5))
        if review { openReview() }
    }

    func previewQuestion() {
        let button = buttons["timeline.questionPreview"]
        XCTAssertTrue(waitHittable(button, timeout: 10))
        button.tap()
        XCTAssertTrue(staticTexts["question.preview"].waitForExistence(timeout: 5))
    }

    func recordPreview() {
        buttons["question.record"].tap()
        XCTAssertTrue(buttons["session.finish"].waitForExistence(timeout: 10))
    }

    /// Finish, then leave the landing with Done, even if transcription never started.
    func finishSession() {
        buttons["session.finish"].tap()
        let done = buttons["landing.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15), "the landing appears at once after Finish")
        done.tap()
        XCTAssertTrue(waitHittable(buttons["home.start"], timeout: 10), "Done for now leads back to the timeline")
    }

    /// Elements under a full-screen cover still "exist"; only a hittable one is really on screen.
    func waitHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        // Asking isHittable of an element mid-transition records a failure instead of answering no,
        // so ask only once its frame is on screen and has held still for a poll.
        var last = CGRect.null
        func settled() -> Bool {
            guard element.exists else { last = .null; return false }
            let frame = element.frame
            defer { last = frame }
            return !frame.isEmpty && frame == last && self.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if settled() && element.isHittable { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return settled() && element.isHittable
    }

    /// A label set as a page appears (the record bar's) can lag the page: waits until it reads `label`.
    func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 5) -> Bool {
        let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        return XCTWaiter().wait(for: [match], timeout: timeout) == .completed
    }

    /// An alert focuses its text field and raises the keyboard by itself. A second tap on the field only opens
    /// the edit menu, so tap it only when the keyboard did not come up.
    func focusAlertField(_ field: XCUIElement) {
        if !keyboards.firstMatch.waitForExistence(timeout: 2) { field.tap() }
    }

    /// While typing, the keyboard can hide and come back, and an alert moves with it. A tap aimed while it was
    /// centred then lands outside it. Taps `button` once it holds still, then waits for `container` to go;
    /// tries again (the query finds the button anew) while it is still there.
    func tapUntilGone(_ button: XCUIElement, closing container: XCUIElement, tries: Int = 3, timeout: TimeInterval = 2) -> Bool {
        let gone = NSPredicate(format: "exists == false")
        for _ in 0..<tries {
            guard container.exists else { return true }
            if waitHittable(button, timeout: timeout) { button.tap() }
            if XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: gone, object: container)], timeout: timeout) == .completed { return true }
        }
        return !container.exists
    }

    /// Lists are lazy: a row below the fold is not in the tree until it scrolls into view.
    func reveal(_ element: XCUIElement, swipes: Int = 6) -> Bool {
        for _ in 0..<swipes {
            if element.exists { return true }
            swipeUp()
        }
        return element.waitForExistence(timeout: 2)
    }

    /// Timeline is a lazy List: scrolls until `last`, the row known to be its last, is on screen and stays there
    /// after one more swipe. Anything below it would then be in the tree, so its absence can be asserted.
    func scrollTimelineToItsEnd(last: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(reveal(last, swipes: 8), "the Timeline's last row exists", file: file, line: line)
        swipeUp()
        XCTAssertTrue(waitHittable(last, timeout: 5), "the last row stays on screen: this is the end of the list", file: file, line: line)
    }

    /// A plain ScrollView holds every element, so existing says nothing about being on screen: swipes up until
    /// the element is hittable.
    func scrollIntoView(_ element: XCUIElement, swipes: Int = 6) -> Bool {
        for _ in 0..<swipes {
            if element.exists, waitHittable(element, timeout: 1) { return true }
            swipeUp()
        }
        return waitHittable(element, timeout: 2)
    }

    /// Any element with this identifier, whatever its type.
    func any(_ identifier: String) -> XCUIElement {
        descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func openTranscript() {
        let transcript = buttons["session.transcript"]
        XCTAssertTrue(waitHittable(transcript, timeout: 5))
        transcript.tap()
        XCTAssertTrue(buttons["session.listen"].waitForExistence(timeout: 5))
    }

    func openReview() {
        openTranscript()
        let review = buttons["session.reviewMemories"]
        XCTAssertTrue(waitHittable(review, timeout: 5))
        review.tap()
    }

    func openListen() {
        let listen = buttons["session.listen"]
        XCTAssertTrue(waitHittable(listen, timeout: 5))
        listen.tap()
        XCTAssertTrue(buttons["session.transcript"].waitForExistence(timeout: 5))
    }

    /// Wait for the second scripted segment without relying on a count of suggestions.
    func waitForSampleSpeech(file: StaticString = #filePath, line: UInt = #line) {
        openTranscript()
        let words = staticTexts.matching(identifier: "session.segment")
            .matching(NSPredicate(format: "label CONTAINS %@", "climbed it in 1998")).firstMatch
        XCTAssertTrue(words.waitForExistence(timeout: 15), "the second segment arrived", file: file, line: line)
        openListen()
    }

    // MARK: - The invented family

    /// Launches with `-uiTesting-seedPeople`: Jordan with Maya, Dad, Sam, Lena and Alder Street. The seed saves a
    /// profile, so first open is done; do not call `skipFirstOpen()`.
    static func launchWithPeople(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-uiTesting-seedPeople"] + extra
        app.launch()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15), "the seeded app lands on the timeline")
        return app
    }

    /// Launches with `-uiTesting-seedPortrait`: the invented family, then Jordan's own facts, feelings and a goal
    /// (born 1990 in Dayton). First open is done; do not call `skipFirstOpen()`.
    static func launchWithPortrait(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-uiTesting-seedPortrait"] + extra
        app.launch()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15), "the seeded app lands on the timeline")
        return app
    }

    /// Launches with `-uiTesting-seedPhotos`: the invented family, then generated photos. Maya has two (a dated
    /// landscape cover, then an undated portrait), "The tree house" one, Jordan one; Dad, Sam and Lena none.
    /// First open is done; do not call `skipFirstOpen()`.
    static func launchWithPhotos(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-uiTesting-seedPhotos"] + extra
        app.launch()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15), "the seeded app lands on the timeline")
        return app
    }

    /// Launches with `-uiTesting-seedPhotoStory`: the family, then two landed photo sessions. The first has the kept memories
    /// "The beach" (unplaced; Maya and Dad) and "The drive home" (stated 2012; Dad), both holding a photo dated 14 June 2012, which
    /// Keep put on Maya's and Dad's pages by a story link. The second has no kept memory, and its photo has no other home.
    /// `opening` leaves that session unlanded, so the app opens on its landing. First open is done.
    static func launchWithPhotoStory(opening: String? = nil, _ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-uiTesting-seedPhotoStory"] + (opening.map { ["-uiTesting-photoStoryLanding", $0] } ?? []) + extra
        app.launch()
        if opening == nil {
            XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15), "the seeded app lands on the timeline")
        } else {
            XCTAssertTrue(app.staticTexts["landing.headline"].waitForExistence(timeout: 15), "the seeded app resumes on the landing")
        }
        return app
    }

    /// The viewer hands off the saved photo to a private preview.
    func previewMayasCoverStory() {
        openEntityPage("Maya")
        XCTAssertTrue(waitHittable(buttons["photo.header"], timeout: 10), "Maya's cover is on screen")
        buttons["photo.header"].tap()
        let tell = buttons["photo.tellStory"]
        XCTAssertTrue(waitHittable(tell, timeout: 5), "the viewer offers Tell its story")
        XCTAssertEqual(tell.label, "Tell its story")
        tell.tap()
        assertPhotoPreview()
    }

    func assertPhotoPreview(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(any("photo.preview").waitForExistence(timeout: 10), "the picture is ready", file: file, line: line)
        XCTAssertTrue(staticTexts["question.preview"].waitForExistence(timeout: 5), "the prompt is visible", file: file, line: line)
        XCTAssertTrue(waitHittable(buttons["photo.record"], timeout: 5), "Record is available", file: file, line: line)
        XCTAssertFalse(buttons["session.finish"].exists, "selecting a photo does not start a session", file: file, line: line)
    }

    func tellMayasCoversStory() {
        previewMayasCoverStory()
        buttons["photo.record"].tap()
        XCTAssertTrue(buttons["session.finish"].waitForExistence(timeout: 10), "the session starts after Record")
    }

    /// Launches with `-uiTesting-seedSpine`: Jordan (born 1990) with six placed moments, a gap of three years, one named
    /// chapter, one chapter without a title and one undated moment. First open is done; do not call `skipFirstOpen()`.
    static func launchWithSpine(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-uiTesting-seedSpine"] + extra
        app.launch()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15), "the seeded app lands on the timeline")
        return app
    }

    // MARK: - The Things shelf

    /// Launches with `-uiTesting-seedThings` (Jordan, born 1990, and the shelf's things), then opens Things.
    /// First open is done; do not call `skipFirstOpen()`.
    static func launchWithThings(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-uiTesting-seedThings"] + extra
        app.launch()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15), "the seeded app lands on the timeline")
        app.openTab("Things")
        return app
    }

    /// The shelf's tile for a thing: the `entities.row` button with this label, scrolled onto the screen.
    /// The grid is lazy: a tile below the fold is not in the tree, and one scrolled far above it leaves the tree.
    /// So this scrolls down the shelf until the tile shows, then back up. A tile it cannot find is returned as is,
    /// and the caller's assertion on it fails.
    func shelfTile(_ title: String) -> XCUIElement {
        let tile = buttons.matching(identifier: "entities.row").matching(NSPredicate(format: "label == %@", title)).firstMatch
        let grid = any("things.grid")
        guard grid.waitForExistence(timeout: 10) else { return tile }
        for direction in [CGFloat(1), -1] {
            for _ in 0..<12 {
                if shelfShows(tile) { return tile }
                // An existing tile says which way it lies; past it, only the other direction can help.
                if tile.exists, (tile.frame.minY < shelfBand.minY) == (direction > 0) { break }
                let before = shelfSnapshot().map(\.frame.minY)
                scrollShelf(grid, by: direction)
                if shelfSnapshot().map(\.frame.minY) == before { break }  // the end of the shelf
            }
        }
        return tile
    }

    /// The part of the screen the shelf shows: under the navigation bar, above the record bar.
    private var shelfBand: CGRect {
        let window = windows.firstMatch.frame
        let top = navigationBars.firstMatch.exists ? navigationBars.firstMatch.frame.maxY : window.minY
        let bar = buttons["home.start"]
        let bottom = bar.exists ? bar.frame.minY - 8 : window.maxY
        return CGRect(x: window.minX, y: top, width: window.width, height: max(0, bottom - top))
    }

    /// The tile is in the tree and on the screen: whole when it fits, else its top.
    private func shelfShows(_ tile: XCUIElement) -> Bool {
        guard tile.exists else { return false }
        let frame = tile.frame, band = shelfBand
        guard !frame.isEmpty else { return false }
        return frame.height <= band.height ? band.contains(frame) : (frame.minY >= band.minY && frame.minY < band.maxY)
    }

    /// Scrolls the shelf about a third of a screen (`direction` 1: further down the shelf) and stops it there.
    private func scrollShelf(_ grid: XCUIElement, by direction: CGFloat) {
        let (from, to) = direction > 0 ? (0.65, 0.4) : (0.4, 0.65)
        grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
            .press(forDuration: 0.05, thenDragTo: grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// The shelf's headings and tile labels in reading order, from its top to its end. The grid is lazy, so this
    /// scrolls down and places each element it sees at its spot in the content: its frame, moved by how far the
    /// shelf has scrolled, which an element seen on both screens measures. One element at one spot (x and y) counts once;
    /// a label at two spots counts twice, so a thing on the shelf twice is never hidden.
    func shelfLabels() -> [String] {
        let grid = any("things.grid")
        XCTAssertTrue(grid.waitForExistence(timeout: 10), "the shelf is up")
        for _ in 0..<30 {  // to the top of the shelf
            let before = shelfSnapshot().map(\.frame.minY)
            scrollShelf(grid, by: -1)
            if shelfSnapshot().map(\.frame.minY) == before { break }
        }
        var previous = shelfSnapshot()
        var placed = previous.map { (label: $0.label, x: $0.frame.minX, y: $0.frame.minY) }
        var scrolled: CGFloat = 0
        for _ in 0..<30 {
            scrollShelf(grid, by: 1)
            let current = shelfSnapshot()
            // An anchor: a label once on each screen, so the two frames are the same element.
            let anchors = current.filter { item in
                current.filter { $0.label == item.label }.count == 1 && previous.filter { $0.label == item.label }.count == 1
            }
            guard let anchor = anchors.first, let before = previous.first(where: { $0.label == anchor.label }) else {
                XCTFail("the shelf scrolled past every element it knew"); break
            }
            scrolled += before.frame.minY - anchor.frame.minY
            var added = false
            for item in current {
                let y = item.frame.minY + scrolled
                // The spot is x and y: two tiles with one label in one row are two tiles.
                if !placed.contains(where: { $0.label == item.label && abs($0.x - item.frame.minX) < 2 && abs($0.y - y) < 2 }) {
                    placed.append((item.label, item.frame.minX, y))
                    added = true
                }
            }
            previous = current
            if !added && before.frame.minY == anchor.frame.minY { break }  // the end of the shelf
        }
        return placed.sorted { abs($0.y - $1.y) > 1 ? $0.y < $1.y : $0.x < $1.x }.map(\.label)
    }

    /// The headings and tiles in the tree now, with their frames.
    private func shelfSnapshot() -> [(label: String, frame: CGRect)] {
        let tiles = buttons.matching(identifier: "entities.row").allElementsBoundByIndex
        let headings = ["things.period", "things.unplaced"].flatMap { descendants(matching: .any).matching(identifier: $0).allElementsBoundByIndex }
        return (tiles + headings).filter { $0.exists && !$0.frame.isEmpty }.map { (label: $0.label, frame: $0.frame) }
    }

    /// Launches with `-uiTesting-seedSearch`: the invented family, then Zoë, Lena's alias "Linny", "Dad's Volvo",
    /// "São Paulo", and moments and a fact with words of their own (one hidden, one kept from AI). First open is done.
    static func launchWithSearch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-uiTesting-seedSearch"] + extra
        app.launch()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15), "the seeded app lands on the timeline")
        return app
    }

    // MARK: - Search

    /// Search, from the Search button in the open tab's top bar. Already on search, it stays there.
    func openSearch() {
        if searchFields.firstMatch.exists { return }
        let button = buttons["shell.search"]
        XCTAssertTrue(waitHittable(button, timeout: 10), "the Search button is on screen")
        button.tap()
    }

    /// Search, then its field, then `text` typed into it.
    func search(_ text: String) {
        openSearch()
        let field = searchFields.firstMatch
        XCTAssertTrue(waitHittable(field, timeout: 10), "the search field is on screen")
        field.tap()
        field.typeText(text)
    }

    /// Empties the search field, keeping it active.
    func clearSearch() {
        let field = searchFields.firstMatch
        XCTAssertTrue(waitHittable(field, timeout: 5), "the search field is on screen")
        let typed = (field.value as? String) ?? ""
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: typed.count))
    }

    /// The keyboard's Search key: the keyboard goes and the query stays in the field.
    func dismissSearchKeyboard() {
        searchFields.firstMatch.typeText("\n")
    }

    /// The one control that closes search while its field is active (ruling R5): it leads back to the tab.
    func leaveSearch() {
        let close = navigationBars.buttons["Close"].firstMatch
        XCTAssertTrue(waitHittable(close, timeout: 5), "the close control is on screen")
        close.tap()
    }

    /// The search result whose label (its first line) is `label`.
    func searchResult(_ label: String) -> XCUIElement {
        buttons.matching(identifier: "search.result").matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// An entity page's "…" menu, then "Change the name": the field holds the title, so it is emptied before `title` is typed.
    func renameEntity(to title: String) {
        let more = buttons["entity.more"]
        XCTAssertTrue(waitHittable(more, timeout: 10), "the page's menu is on screen")
        more.tap()
        let rename = buttons["entity.rename"]
        XCTAssertTrue(waitHittable(rename, timeout: 5), "Change the name is in the menu")
        rename.tap()
        // An alert's field loses its identifier in the tree (as ChaptersUITests finds): it is the alert's only field.
        let field = alerts.textFields.firstMatch
        XCTAssertTrue(waitHittable(field, timeout: 5), "the name field is on screen")
        field.tap()
        let typed = (field.value as? String) ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: typed.count) + title)
        alerts.buttons["Save"].firstMatch.tap()
    }

    /// Timeline, the row whose label begins with `title`, its "…" menu, Delete, then the confirmation.
    func deleteTimelineMemory(_ title: String) {
        openTab("Timeline")
        let row = buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(scrollIntoView(row), "\(title) is on the Timeline")
        // A row under the record bar still counts as hittable, but a tap there misses it: keep its middle above the bar.
        let bar = buttons["home.start"]
        for _ in 0..<4 where bar.exists && row.frame.midY >= bar.frame.minY { swipeUp() }
        let more = buttons.matching(identifier: "row.more").allElementsBoundByIndex
            .first { $0.exists && abs($0.frame.midY - row.frame.midY) < row.frame.height / 2 }
        guard let more else { return XCTFail("\(title) has its own menu: \(row.frame)") }
        more.tap()
        let delete = buttons["row.delete"]
        XCTAssertTrue(waitHittable(delete, timeout: 5), "Delete is in the row's menu")
        delete.tap()
        // The iOS 26 dialog lists its button twice in the tree: take the first.
        let confirm = buttons["row.confirmDelete"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "the delete dialog is up")
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5), "the dialog goes")
    }

    /// Launches with `-uiTesting-seedGuesses`: Robin Okafor guessed for "Robin" in two moments of the latest session,
    /// with two older moments of his own; Tomas (new) and Danielle (said) in a third; Priya, made by a guess, in one
    /// older moment. With `landing` the latest session's landing is open; otherwise the app is on the timeline.
    /// First open is done; do not call `skipFirstOpen()`.
    static func launchWithGuesses(landing: Bool = false, _ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-uiTesting-seedGuesses"] + (landing ? ["-uiTesting-guessesLanding"] : []) + extra
        app.launch()
        if landing {
            XCTAssertTrue(app.buttons["landing.done"].waitForExistence(timeout: 15), "the seeded session's landing is open")
        } else {
            XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15), "the seeded app lands on the timeline")
        }
        return app
    }

    /// A copy of a bundled fixture in the temporary folder, for a launch argument such as `-uiTesting-pickPhoto`.
    static func fixturePath(_ name: String, ext: String) throws -> String {
        let url = try XCTUnwrap(Bundle(for: FixtureBundle.self).url(forResource: name, withExtension: ext), "fixture \(name).\(ext) in the UI test bundle")
        let dest = FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString).\(ext)")
        try FileManager.default.copyItem(at: url, to: dest)
        return dest.path
    }

    /// Opens a page's "…" menu, then taps "Add a photo" in it.
    func addPhotoFromMenu(_ menu: String, _ item: String) {
        let more = buttons[menu]
        XCTAssertTrue(waitHittable(more, timeout: 10), "the page's menu is on screen")
        more.tap()
        let add = buttons[item]
        XCTAssertTrue(waitHittable(add, timeout: 5), "Add a photo is in the menu")
        add.tap()
    }

    /// The 0xRRGGBB of the pixel at a unit point (0...1 each way) of the element's screenshot.
    func colour(of element: XCUIElement, at unit: CGPoint) -> Int {
        guard let image = element.screenshot().image.cgImage,
              let pixel = Self.pixel(of: image, x: Int(unit.x * CGFloat(image.width - 1)), y: Int(unit.y * CGFloat(image.height - 1)))
        else { XCTFail("the element has a screenshot to sample"); return -1 }
        return pixel
    }

    /// Whether two 0xRRGGBB values are within 24 per channel (the copy is JPEG in Display P3).
    func isNear(_ a: Int, _ b: Int) -> Bool {
        guard a >= 0, b >= 0 else { return false }
        return [16, 8, 0].allSatisfy { abs(((a >> $0) & 0xFF) - ((b >> $0) & 0xFF)) <= 24 }
    }

    /// Redraws one pixel into sRGB, so the comparison does not depend on the screenshot's colour space.
    private static func pixel(of image: CGImage, x: Int, y: Int) -> Int? {
        guard let one = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var rgba = [UInt8](repeating: 0, count: 4)
        let drew = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        return drew ? Int(rgba[0]) << 16 | Int(rgba[1]) << 8 | Int(rgba[2]) : nil
    }

    /// The You tab, once its header is up.
    func openYou() {
        openTab("You")
        XCTAssertTrue(staticTexts["you.name"].waitForExistence(timeout: 10), "the portrait's header is up")
    }

    /// The `you.line` labels on You, top to bottom. A fact or a goal is a button; a feeling is its text.
    func youLineLabels() -> [String] {
        let lines = (buttons.matching(identifier: "you.line").allElementsBoundByIndex + staticTexts.matching(identifier: "you.line").allElementsBoundByIndex)
            .filter { $0.exists && !$0.frame.isEmpty }
        return lines.sorted { $0.frame.minY < $1.frame.minY }.map(\.label)
    }

    /// The `entities.row` labels, top to bottom, then leading to trailing.
    func entityRowLabels() -> [String] {
        let rows = buttons.matching(identifier: "entities.row").allElementsBoundByIndex
            .filter { $0.exists && !$0.frame.isEmpty }
        return rows.sorted { a, b in
            let (fa, fb) = (a.frame, b.frame)
            return abs(fa.minY - fb.minY) > 1 ? fa.minY < fb.minY : fa.minX < fb.minX
        }.map(\.label)
    }

    /// People, then the row with this label, then wait for the page's title.
    func openEntityPage(_ title: String) {
        openTab("People")
        let row = buttons.matching(identifier: "entities.row").matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(waitHittable(row, timeout: 10), "the \(title) row is on screen")
        row.tap()
        XCTAssertTrue(staticTexts["entity.title"].waitForExistence(timeout: 10), "the \(title) page is up")
    }

    // MARK: - Routes through the tabs

    /// Select a tab by its title. Tapping the tab the app is already on is harmless.
    func openTab(_ title: String) {
        // An active search field's keyboard covers the tab bar: put it away first; the query stays.
        if keyboards.count > 0, searchFields.firstMatch.exists { dismissSearchKeyboard() }
        let tab = tabBars.buttons[title]
        XCTAssertTrue(waitHittable(tab, timeout: 10), "the \(title) tab is on screen")
        tab.tap()
    }

    /// The entity list for a type: People, Places or Things have a tab; Ideas are listed on You.
    func openEntities(_ type: String) {
        openTab(type == "Ideas" ? "You" : type)
    }

    /// You, then the Settings button.
    func openSettings() {
        openTab("You")
        let settings = buttons["home.settings"]
        XCTAssertTrue(waitHittable(settings, timeout: 10), "Settings is on the You tab")
        settings.tap()
    }

    /// Timeline, then the Sessions button.
    func openSessions() {
        openTab("Timeline")
        let sessions = buttons["timeline.sessions"]
        XCTAssertTrue(waitHittable(sessions, timeout: 10), "Sessions is on the Timeline tab")
        sessions.tap()
        XCTAssertTrue(navigationBars["Sessions"].waitForExistence(timeout: 5), "the Sessions screen is up")
    }

    /// People, the overflow menu, then "Names you mentioned".
    func openNamesQueue() {
        openTab("People")
        let more = buttons["people.more"]
        XCTAssertTrue(waitHittable(more, timeout: 10), "the People overflow menu is on screen")
        more.tap()
        let names = buttons["home.people"]
        XCTAssertTrue(waitHittable(names, timeout: 5), "Names you mentioned is in the menu")
        names.tap()
    }

    /// Timeline, its overflow menu, then the "Show hidden memories" toggle.
    func toggleShowHiddenMemories() {
        openTab("Timeline")
        let more = buttons["timeline.more"]
        XCTAssertTrue(waitHittable(more, timeout: 10), "the Timeline overflow menu is on screen")
        more.tap()
        let toggle = any("timeline.showHidden")
        XCTAssertTrue(waitHittable(toggle, timeout: 5), "Show hidden memories is in the menu")
        toggle.tap()
    }

    /// The record bar's menu, then "Settle in".
    func previewSettleIn() {
        let more = buttons["home.more"]
        XCTAssertTrue(waitHittable(more, timeout: 10), "the record bar's menu is on screen")
        more.tap()
        let settle = buttons["home.settleIn"]
        XCTAssertTrue(waitHittable(settle, timeout: 5), "Settle in is in the bar's menu")
        settle.tap()
        XCTAssertTrue(staticTexts["question.preview"].waitForExistence(timeout: 5))
        XCTAssertFalse(buttons["session.finish"].exists)
    }

    func startSettleIn() {
        previewSettleIn()
        recordPreview()
    }
}

// MARK: - The Timeline's whole spine

extension XCUIApplication {
    /// Calls `visit` on every screen of the lazy Timeline, from its top to its last row, "The blue kite" (the spine seed).
    func eachScreenOfTheTimeline(_ visit: () -> Void) {
        let app = self
        func memoryRow(_ title: String) -> XCUIElement {
            app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
        let first = memoryRow("The tree house")
        for _ in 0..<10 where !(first.exists && app.waitHittable(first, timeout: 1)) { app.swipeDown() }
        let last = memoryRow("The blue kite")
        for _ in 0..<10 {
            visit()
            if last.exists && app.waitHittable(last, timeout: 1) { break }
            app.swipeUp()
        }
        visit()
        XCTAssertTrue(last.exists, "the scroll reached the last row, so every row above it was on screen once")
    }

    /// Every tag on the whole Timeline as (row title: tag label). A tag belongs to the row whose top is the nearest above it.
    func tagsOnTheWholeTimeline() -> [String: String] {
        let app = self
        var seen: [String: String] = [:]
        eachScreenOfTheTimeline {
            let rows = app.buttons.matching(identifier: "timeline.memory").allElementsBoundByIndex
                .filter { $0.exists && !$0.frame.isEmpty }
                .map { (title: $0.label.components(separatedBy: " · ")[0], y: $0.frame.minY) }
            let tags = app.descendants(matching: .any).matching(identifier: "timeline.tag")
            for tag in tags.allElementsBoundByIndex where tag.exists && !tag.frame.isEmpty {
                guard let row = rows.filter({ $0.y <= tag.frame.minY }).max(by: { $0.y < $1.y }) else { continue }
                seen[row.title] = tag.label
            }
        }
        return seen
    }
}

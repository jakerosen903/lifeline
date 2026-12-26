import XCTest

/// The shell: five labeled tabs, and a record bar under them that starts a session from anywhere
/// and names the page it would be about.
final class ShellUITests: XCTestCase {
    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting"] + arguments
        app.launch()
        app.skipFirstOpen()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10), "the record bar is on screen")
        return app
    }

    /// People, then the seeded person's page.
    @MainActor
    private func openMaya(_ app: XCUIApplication) {
        app.tabBars.buttons["People"].tap()
        let row = app.any("entities.row")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(row.label, "Maya")
        row.tap()
        XCTAssertTrue(app.staticTexts["entity.title"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testFiveLabeledTabs() {
        let app = launch()
        for title in ["Timeline", "People", "Places", "Things", "You"] {
            XCTAssertTrue(app.tabBars.buttons[title].waitForExistence(timeout: 5), "a tab titled \(title)")
        }
    }

    @MainActor
    func testTheBarStartsASessionFromAnyTab() {
        let app = launch()
        app.tabBars.buttons["Things"].tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 5))
        app.buttons["home.start"].tap()
        XCTAssertTrue(app.buttons["session.finish"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testTheBarNamesThePageAndTheSessionOpensAboutIt() {
        let app = launch(["-uiTesting-seed", "-uiTesting-noTranscript"])
        openMaya(app)
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story about Maya"), "the bar reads “Tell a story about Maya”, was “\(app.buttons["home.start"].label)”")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "task-5-person"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["home.start"].tap()
        XCTAssertTrue(app.staticTexts["When did Maya catch you off guard?"].waitForExistence(timeout: 5), "the session opens about the page")
    }

    @MainActor
    func testTheBarForgetsThePageWhenTheTabChanges() {
        let app = launch(["-uiTesting-seed"])
        openMaya(app)
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story about Maya"), "the bar reads “Tell a story about Maya”, was “\(app.buttons["home.start"].label)”")
        app.tabBars.buttons["Timeline"].tap()
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story"), "the bar reads “Tell a story”, was “\(app.buttons["home.start"].label)”")
    }

    @MainActor
    func testAStartErrorShowsOnTheBarOnAnyTab() {
        let app = launch(["-uiTesting-denyMicrophone"])
        app.tabBars.buttons["Things"].tap()
        app.buttons["home.start"].tap()
        XCTAssertTrue(app.any("timeline.error.settings").waitForExistence(timeout: 5), "the start error, with its Settings action, shows on the bar")
        XCTAssertFalse(app.buttons["session.finish"].exists, "no session started")
    }

    @MainActor
    func testAStartErrorClearsWhenTheTabChanges() {
        let app = launch(["-uiTesting-denyMicrophone"])
        app.buttons["home.start"].tap()
        XCTAssertTrue(app.any("timeline.error.settings").waitForExistence(timeout: 5))
        app.any("timeline.error.settings").tap()   // Settings does not open under UI testing
        XCTAssertTrue(app.any("timeline.error.settings").exists, "the bar still shows the error and the app stays up")
        app.tabBars.buttons["Things"].tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 5), "the bar shows its label again")
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story"), "the bar reads “Tell a story”, was “\(app.buttons["home.start"].label)”")
        XCTAssertFalse(app.any("timeline.error.settings").exists)
    }

    @MainActor
    func testTellAnotherKeepsThePagesSubject() {
        // `-uiTesting-seedPerson`: no earlier session, so this is the first and its landing offers "Tell another".
        let app = launch(["-uiTesting-seedPerson", "-uiTesting-slow"])
        openMaya(app)
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story about Maya"), "the bar reads “Tell a story about Maya”, was “\(app.buttons["home.start"].label)”")
        app.buttons["home.start"].tap()
        XCTAssertTrue(app.staticTexts["When did Maya catch you off guard?"].waitForExistence(timeout: 5))
        app.openTranscript()
        XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["session.finish"].tap()
        XCTAssertTrue(app.buttons["landing.tellAnother"].waitForExistence(timeout: 15))
        app.buttons["landing.tellAnother"].tap()
        XCTAssertTrue(app.buttons["session.finish"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["What did an ordinary afternoon with Maya look like?"].waitForExistence(timeout: 5), "the second session is about Maya too")
    }

    @MainActor
    func testASecondStartFromAnotherTabDoesNothing() {
        // The microphone answers after five seconds: time to change tab and tap again while the first start waits.
        let app = launch(["-uiTesting-slowMicrophone"])
        app.buttons["home.start"].tap()
        app.tabBars.buttons["Places"].tap()
        XCTAssertTrue(app.buttons["home.start"].isHittable, "the session screen is not up yet")
        app.buttons["home.start"].tap()
        XCTAssertTrue(app.buttons["session.finish"].waitForExistence(timeout: 10))
        app.openTranscript()
        XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 15), "the session hears something, so it lands")
        app.finishSession()

        app.openSessions()
        XCTAssertTrue(app.any("home.sessionRow").waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "home.sessionRow").count, 1, "one session, not two")
    }

    @MainActor
    func testSettleInIsInTheBarsMenu() {
        let app = launch()
        app.startSettleIn()
        XCTAssertEqual(app.staticTexts["session.kind"].label, "You chose settling in")
    }

    @MainActor
    func testSessionsAndSettingsAreLabeled() {
        let app = launch()
        XCTAssertTrue(app.buttons["Sessions"].waitForExistence(timeout: 5))
        app.tabBars.buttons["You"].tap()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 5))
    }

    /// The You root and the owner's own page are both about yourself, also after going back.
    @MainActor
    func testTheYouTabIsAboutYourself() {
        // The owner's page is reached through the strip, which shows only with an owner moment: Jordan has two.
        let app = XCUIApplication.launchWithPeople()
        app.tabBars.buttons["You"].tap()
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story about yourself"), "the bar reads “Tell a story about yourself”, was “\(app.buttons["home.start"].label)”")
        app.buttons["entities.aboutYou"].tap()
        XCTAssertTrue(app.staticTexts["entity.title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story about yourself"), "the bar reads “Tell a story about yourself”, was “\(app.buttons["home.start"].label)”")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["entities.aboutYou"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story about yourself"), "the bar reads “Tell a story about yourself”, was “\(app.buttons["home.start"].label)”")
        app.tabBars.buttons["Places"].tap()
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story"), "the bar reads “Tell a story”, was “\(app.buttons["home.start"].label)”")
    }

    /// A profile with no owner page: You has nothing to be about.
    @MainActor
    func testTheYouTabWithNoOwnerSaysTellAStory() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-uiTesting-noOwner"]   // first open is already done
        app.launch()
        XCTAssertTrue(app.waitHittable(app.tabBars.buttons["You"], timeout: 10))
        app.tabBars.buttons["You"].tap()
        XCTAssertTrue(app.navigationBars["You"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["entities.aboutYou"].exists, "no owner, no About you")
        XCTAssertTrue(app.waitForLabel(app.buttons["home.start"], "Tell a story"), "the bar reads “Tell a story”, was “\(app.buttons["home.start"].label)”")
    }

    @MainActor
    func testTheLastTimelineRowIsReachableAboveTheBar() {
        let app = launch(["-uiTesting-seed"])
        let last = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The lake in 1991")).firstMatch
        XCTAssertTrue(app.reveal(last, swipes: 10), "the twelfth memory scrolls into view")
        app.swipeUp()   // to the very end of the list
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(last.isHittable, "the last row is not under the bar")
        XCTAssertLessThanOrEqual(last.frame.maxY, app.buttons["home.start"].frame.minY, "the last row ends above the record bar")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "task-5-timeline"
        shot.lifetime = .keepAlways
        add(shot)
    }
}

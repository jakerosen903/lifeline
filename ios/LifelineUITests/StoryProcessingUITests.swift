import XCTest

/// The test app uses a fictional story, an in-memory key and a delayed, scripted extractor.
final class StoryProcessingUITests: XCTestCase {
    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func finishStory(_ app: XCUIApplication) {
        app.startSession()
        XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["session.finish"].tap()
        XCTAssertTrue(app.buttons["landing.done"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testDisclosureAfterFinishPrecedesReview() {
        continueAfterFailure = false
        let dir = FileManager.default.temporaryDirectory.appending(path: "lifeline-disclosure-\(UUID().uuidString)").path
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-uiTesting-db", dir, "-uiTesting-localOnly", "-uiTesting-heavy"]
        app.launch()
        app.skipFirstOpen()
        app.openSettings()
        let toggle = app.switches["settings.aiEnabled"]
        XCTAssertTrue(app.scrollIntoView(toggle))
        toggle.switches.firstMatch.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        app.buttons["settings.done"].tap()
        app.openTab("Timeline")
        app.startSession()
        let second = app.staticTexts.matching(identifier: "session.segment").element(boundBy: 1)
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        app.buttons["session.finish"].tap()
        let disclosure = app.any("session.disclosure")
        XCTAssertTrue(disclosure.waitForExistence(timeout: 15))
        let text = app.staticTexts["session.disclosureText"].label
        XCTAssertTrue(text.hasPrefix("Thank you for telling me that. You can stop here, or keep going."))
        XCTAssertFalse(app.any("landing.crisisLine").exists, "The scripted flag is about the past")
        XCTAssertFalse(app.any("landing.row").exists)
        XCTAssertFalse(app.buttons["landing.tellAnother"].exists)
        XCTAssertEqual(app.staticTexts["landing.closing"].label, "Thank you. That's enough for today.")
        app.buttons["landing.done"].tap()

        // A pending response survives a relaunch without another request.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 15))
        XCTAssertFalse(app.any("card.memory").exists)
        app.openSessions()
        let row = app.buttons["home.sessionRow"].firstMatch
        XCTAssertTrue(app.waitHittable(row, timeout: 10))
        row.tap()
        XCTAssertTrue(disclosure.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["session.disclosureText"].label, text)
        XCTAssertFalse(app.any("card.memory").exists)
        app.buttons["session.disclosureOkay"].tap()
        XCTAssertTrue(disclosure.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.any("card.memory").waitForExistence(timeout: 10), "The earlier, unflagged suggestion remains")
    }

    @MainActor
    func testProcessSkippedThenEnableNewStories() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-uiTesting-localOnly", "-uiTesting-slow", "-uiTesting-slowExtract"]
        app.launch()
        app.skipFirstOpen()

        finishStory(app)
        XCTAssertFalse(app.any("landing.processing").exists)
        XCTAssertFalse(app.any("landing.row").exists)
        app.buttons["landing.done"].tap()
        app.openSettings()

        let process = app.buttons["settings.processSkipped"]
        let count = app.any("settings.skippedCount")
        XCTAssertTrue(app.scrollIntoView(process))
        XCTAssertEqual(count.label, "1 skipped recording is ready to process.")
        capture("Skipped", in: app)
        process.tap()
        let confirm = app.buttons["settings.confirmProcessSkipped"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let progress = app.any("settings.aiProgress")
        XCTAssertTrue(progress.exists || progress.waitForExistence(timeout: 3))
        let stop = app.buttons["settings.stopProcessing"]
        XCTAssertTrue(stop.isEnabled)
        stop.tap()
        XCTAssertTrue(app.waitForLabel(count, "1 skipped recording is ready to process."))
        XCTAssertTrue(process.isEnabled, "Stopped work stays available for a manual retry")
        process.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(progress.exists || progress.waitForExistence(timeout: 3))
        XCTAssertTrue(progress.waitForNonExistence(timeout: 20))
        XCTAssertTrue(app.waitForLabel(count, "No skipped recordings are ready to process."))
        XCTAssertTrue(process.exists)
        XCTAssertFalse(process.isEnabled, "A second tap cannot reprocess the same transcript")
        app.buttons["settings.done"].tap()

        app.openSettings()
        let toggle = app.switches["settings.aiEnabled"]
        XCTAssertTrue(app.scrollIntoView(toggle))
        XCTAssertEqual(toggle.value as? String, "0", "Processing skipped stories did not enable automatic processing")
        toggle.switches.firstMatch.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        capture("Enabled", in: app)
        app.buttons["settings.done"].tap()
        app.openTab("Timeline")

        finishStory(app)
        let processing = app.any("landing.processing")
        XCTAssertTrue(processing.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["landing.done"].isHittable, "The person can leave while suggestions are on the way")
        capture("Processing", in: app)
        XCTAssertTrue(app.any("landing.row").waitForExistence(timeout: 22))
        XCTAssertTrue(processing.waitForNonExistence(timeout: 20))
        capture("Review", in: app)
    }
}

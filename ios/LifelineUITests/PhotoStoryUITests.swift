import XCTest

/// “Tell its story” in the viewer previews a photo before the person taps Record. The photo
/// stays on the session screen, the interviewer asks nothing after its opening, and a memory dated from a
/// photo says so. The seed's first Maya photo is a dated landscape: "taken 14 June 2012".
final class PhotoStoryUITests: XCTestCase {
    /// Maya's page, her cover in the viewer, then "Tell its story".
    @MainActor
    private func tellMayasCoversStory(_ app: XCUIApplication) { app.tellMayasCoversStory() }

    @MainActor
    func testCancellingSavedPhotoPreviewKeepsTheCover() {
        let app = XCUIApplication.launchWithPhotos()
        app.previewMayasCoverStory()
        XCTAssertFalse(app.any("photo.viewer").exists)
        app.buttons["Cancel"].tap()
        let cover = app.buttons["photo.header"]
        XCTAssertTrue(app.waitHittable(cover, timeout: 10))
        XCTAssertEqual(cover.value as? String, "taken 14 June 2012")
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 5))
        XCTAssertFalse(app.buttons["session.finish"].exists)
    }

    @MainActor
    func testTellItsStoryStartsASessionWithThePhotoOnScreen() {
        let app = XCUIApplication.launchWithPhotos(["-uiTesting-noTranscript"])
        tellMayasCoversStory(app)
        XCTAssertFalse(app.any("photo.viewer").exists, "the viewer closed first")
        XCTAssertEqual(app.staticTexts["session.kind"].label, "You chose a story about a photo", "the header names the session")
        let photo = app.any("session.photo")
        XCTAssertTrue(photo.waitForExistence(timeout: 5))
        XCTAssertEqual(photo.label, "Photo for this story")
        XCTAssertEqual(photo.value as? String, "taken 14 June 2012")
        let opening = app.staticTexts["session.prompt"]
        XCTAssertTrue(opening.waitForExistence(timeout: 5))
        XCTAssertEqual(opening.label, "What was happening just outside the frame?")
        XCTAssertLessThan(photo.frame.maxY, opening.frame.minY, "the photo sits above the question")
    }

    @MainActor
    func testThePhotoStaysWhileThePersonTalks() {
        let app = XCUIApplication.launchWithPhotos()
        tellMayasCoversStory(app)
        app.waitForSampleSpeech()
        let image = app.any("session.photo")
        XCTAssertTrue(image.waitForExistence(timeout: 5))
        let small = image.frame.height
        let expand = app.buttons["session.expandPhoto"]
        XCTAssertTrue(app.waitHittable(expand, timeout: 5))
        expand.tap()
        XCTAssertTrue(app.waitHittable(image, timeout: 5))
        XCTAssertGreaterThan(image.frame.height, small, "the speaker can restore the whole photo")
        XCTAssertTrue(app.buttons["session.finish"].isHittable)
        app.openTranscript()
        XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 5))
        app.swipeDown()
        XCTAssertTrue(app.waitHittable(image, timeout: 5), "the photo remains available above the transcript")
    }

    @MainActor
    func testAPhotoSessionAsksNothingAfterItsOpening() {
        let app = XCUIApplication.launchWithPhotos(["-uiTesting-speaks", "-uiTesting-followUps"])
        tellMayasCoversStory(app)
        // The follow-ups script says one thing; an interviewer that asked would answer it within seconds.
        app.openTranscript()
        XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 20), "the scripted segment arrived")
        RunLoop.current.run(until: Date().addingTimeInterval(5))
        XCTAssertFalse(app.staticTexts["transcript.turn"].exists, "no interviewer turn appears between the person's words")
        app.openListen()
        XCTAssertFalse(app.staticTexts["session.turn"].exists, "no turn on the Listen view: the opening is the prompt")
        app.buttons["session.finish"].tap()
        XCTAssertTrue(app.buttons["landing.done"].waitForExistence(timeout: 15))
    }

    @MainActor
    func testThePhotoKeepsItsPage() {
        let app = XCUIApplication.launchWithPhotos()
        tellMayasCoversStory(app)
        app.waitForSampleSpeech()
        app.finishSession()
        app.openEntityPage("Maya")
        XCTAssertTrue(app.buttons["photo.header"].waitForExistence(timeout: 10), "the photo is still Maya's cover")
    }

    @MainActor
    func testTheSessionsListNamesAPhotoStory() {
        let app = XCUIApplication.launchWithPhotos()
        tellMayasCoversStory(app)
        app.waitForSampleSpeech()
        app.finishSession()
        app.openSessions()
        XCTAssertTrue(app.staticTexts["A story about a photo"].waitForExistence(timeout: 5), "the session is named for what it was about")
    }

    @MainActor
    func testTheSessionScreenHoldsAtTheLargestText() {
        let app = XCUIApplication.launchWithPhotos(["-uiTesting-noTranscript", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        tellMayasCoversStory(app)
        XCTAssertTrue(app.reveal(app.any("session.photo")), "the photo is reachable")
        XCTAssertTrue(app.reveal(app.staticTexts["session.prompt"]), "the opening is reachable")
        let finish = app.buttons["session.finish"]
        XCTAssertTrue(app.reveal(finish), "Finish is reachable")
        for id in ["session.finish", "session.pause"] { XCTAssertGreaterThanOrEqual(app.buttons[id].frame.height, 44, "\(id) is at least 44 points high") }
    }

    @MainActor
    func testADateFromAPhotoSaysSo() {
        let app = XCUIApplication.launchWithPhotos()
        app.openTab("Timeline")
        let beach = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The beach")).firstMatch
        XCTAssertTrue(app.reveal(beach, swipes: 10), "The beach is on the timeline")
        // The swipe that brings the row in can leave it under the record bar, and the tap point with it.
        XCTAssertTrue(app.bringClearOfTheCardAndBar(beach), "The beach is between the pinned card and the record bar")
        beach.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.35)).tap()
        let range = app.buttons["memory.range"]
        XCTAssertTrue(range.waitForExistence(timeout: 5))
        XCTAssertTrue(range.label.contains("14 June 2012"), "the day is shown: \(range.label)")
        XCTAssertTrue(range.label.contains("from a photo"), "and its source: \(range.label)")
        XCTAssertFalse(app.staticTexts["memory.evidence"].exists, "the person did not say the date: no \"you said\" line")
    }
}

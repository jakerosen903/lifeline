import XCTest

/// The timeline, the memory screen and the relative question, with the scripted services.
final class TimelineUITests: XCTestCase {
    @MainActor
    private func launchToTimeline(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting"] + arguments
        app.launch()
        app.skipFirstOpen()
        XCTAssertTrue(app.buttons["home.start"].waitForExistence(timeout: 5))
        return app
    }

    /// Records one scripted session, accepting the first `accept` memory cards, then stops.
    @MainActor
    private func record(_ app: XCUIApplication, accept: Int) {
        app.startSession()
        XCTAssertTrue(app.buttons["session.finish"].waitForExistence(timeout: 5))
        for _ in 0..<accept {
            let add = app.buttons["card.add"].firstMatch
            XCTAssertTrue(add.waitForExistence(timeout: 15), "a memory card should arrive")
            add.tap()
        }
        if accept == 0 {
            XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 15))
        }
        app.finishSession()
        XCTAssertTrue(app.buttons["home.start"].waitForExistence(timeout: 10))
    }

    /// Lists are lazy: a row below the fold is not in the tree until it scrolls into view.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, swipes: Int = 6) -> Bool {
        for _ in 0..<swipes {
            if element.exists { return true }
            app.swipeUp()
        }
        return element.waitForExistence(timeout: 2)
    }

    @MainActor
    func testTimelineWithOnlyUnplacedMemoriesShowsTheShelf() {
        let app = launchToTimeline()
        record(app, accept: 1)   // the blue door: an age anchor with no birthday, a before-anchor with no target
        XCTAssertTrue(reveal(app.staticTexts["timeline.shelf"], in: app), "unplaced memories sit on the shelf")
        let memory = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The blue door")).firstMatch
        XCTAssertTrue(reveal(memory, in: app))
        XCTAssertTrue(memory.label.contains("no date yet"), memory.label)
        XCTAssertFalse(app.any("timeline.period").exists, "no waypoint when nothing is placed")
        XCTAssertTrue(app.buttons["home.start"].exists)
    }

    @MainActor
    func testAddingABirthdayPlacesTheAgeMemory() {
        let app = launchToTimeline()
        record(app, accept: 1)
        app.openSettings()
        let toggle = app.switches["aboutYou.hasBirthday"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(app.datePickers["aboutYou.birthday"].waitForExistence(timeout: 3), "the birthday picker appears once the toggle is on")
        app.buttons["aboutYou.continue"].tap()
        app.openTab("Timeline")   // Settings opens from You; the memory is on the timeline
        XCTAssertTrue(app.buttons["home.start"].waitForExistence(timeout: 5))
        let memory = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The blue door")).firstMatch
        XCTAssertTrue(reveal(memory, in: app))
        XCTAssertTrue(memory.label.contains("around"), "a placed guess reads as a guess: \(memory.label)")
        XCTAssertTrue(app.any("timeline.period").waitForExistence(timeout: 3), "a placed memory brings its period")
    }


    /// M5 folds the two scripted moments under one story row; open it so the member rows show.
    @MainActor
    private func openStory(_ app: XCUIApplication) {
        let story = app.buttons["timeline.story"].firstMatch
        XCTAssertTrue(app.reveal(story), "the scripted moments sit under a story row")
        var tries = 0
        while tries < 4 && story.frame.maxY > app.buttons["home.start"].frame.minY - 8 { app.swipeUp(); tries += 1 }
        story.tap()
        XCTAssertTrue(app.buttons["timeline.memory"].firstMatch.waitForExistence(timeout: 3))
    }

    @MainActor
    func testAnsweringTheRelativeQuestionConfirmsTheRange() {
        let app = launchToTimeline()
        record(app, accept: 2)   // the blue door (before Maya climbed it) and Maya climbed it (in 1998)
        openStory(app)
        app.swipeDown(); app.swipeDown()
        let question = app.otherElements["timeline.question"]
        XCTAssertTrue(reveal(question, in: app), "the timeline asks the one question it can")
        XCTAssertTrue(app.staticTexts["When was this compared with “Maya climbed it” in 1998?"].exists)
        let sameYear = app.buttons["refine.choice.in"]
        XCTAssertTrue(app.scrollIntoView(sameYear))
        XCTAssertEqual(sameYear.label, "In 1998")
        XCTAssertTrue(app.buttons["refine.choice.before"].exists)
        XCTAssertFalse(app.buttons["refine.choice.after"].exists, "the current guess ends in 1998")
        sameYear.tap()
        app.swipeDown(); app.swipeDown()
        let blueDoor = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The blue door")).firstMatch
        XCTAssertTrue(reveal(blueDoor, in: app))
        XCTAssertTrue(blueDoor.label.contains("1998") && !blueDoor.label.contains("around") && !blueDoor.label.contains("sometime"), blueDoor.label)
        XCTAssertFalse(app.otherElements["timeline.question"].exists, "the answered question goes away")
    }

    @MainActor
    func testUnsureDismissesTheQuestionWithoutConfirmingTheDate() {
        let app = launchToTimeline()
        record(app, accept: 2)
        openStory(app)
        let door = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The blue door")).firstMatch
        XCTAssertTrue(reveal(door, in: app))
        let before = door.label
        XCTAssertTrue(before.contains("sometime"), before)
        app.swipeDown(); app.swipeDown()
        let unsure = app.buttons["refine.keep"]
        XCTAssertTrue(app.scrollIntoView(unsure))
        XCTAssertEqual(unsure.label, "I’m not sure")
        unsure.tap()
        XCTAssertTrue(unsure.waitForNonExistence(timeout: 3))
        app.swipeDown(); app.swipeDown()
        XCTAssertTrue(reveal(door, in: app))
        XCTAssertEqual(door.label, before)
    }

    @MainActor
    func testMemoryScreenPlaysAndShowsEvidence() {
        let app = launchToTimeline()
        record(app, accept: 2)
        openStory(app)
        let maya = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "Maya climbed it")).firstMatch
        XCTAssertTrue(reveal(maya, in: app))
        // The Check-this tag shows its words, not an icon beside a blank row (bug seen on device 2026-10-23).
        let tag = app.staticTexts.matching(identifier: "card.checkThis").matching(NSPredicate(format: "label == %@", "Check this: Maya?")).firstMatch
        XCTAssertTrue(tag.exists)
        XCTAssertGreaterThan(tag.frame.width, 60, "the tag's text is laid out: \(tag.frame)")
        XCTAssertLessThan(maya.frame.height, 160, "a memory row is not stretched by its tags: \(maya.frame)")
        // The floating Start button can sit over a row's centre; tap the row's title instead.
        maya.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.35)).tap()
        XCTAssertTrue(app.buttons["memory.play"].waitForExistence(timeout: 5))
        app.buttons["memory.play"].tap()
        XCTAssertTrue(app.buttons["memory.range"].exists)
        XCTAssertTrue(app.staticTexts["memory.evidence"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["memory.evidence"].label.contains("in 1998"))
        XCTAssertFalse(app.staticTexts["memory.error"].exists)
    }

    @MainActor
    func testSecondSessionOpensWithADifferentPrompt() {
        let app = launchToTimeline(["-uiTesting-noTranscript"])
        app.previewQuestion()
        let preview = app.staticTexts["question.preview"]
        XCTAssertEqual(preview.label, "When dinner was over, who stayed at the table?")
        app.buttons["question.another"].tap()
        XCTAssertEqual(preview.label, "Where did you go when you had an hour to kill?")
        app.recordPreview()
        let prompt = app.staticTexts["session.prompt"]
        XCTAssertEqual(prompt.label, "Where did you go when you had an hour to kill?")
        let nudge = app.buttons["session.nudge"]
        XCTAssertTrue(app.waitHittable(nudge, timeout: 5))
        nudge.tap()
        XCTAssertTrue(app.waitForLabel(app.staticTexts["session.cue"], "When did you get the giggles at the worst possible time?"))
        app.buttons["session.showQuestion"].tap()
        XCTAssertTrue(app.waitForLabel(prompt, "Where did you go when you had an hour to kill?"))
        app.finishSession()

        app.previewQuestion()
        XCTAssertEqual(preview.label, "When dinner was over, who stayed at the table?", "a skipped preview is still fresh")
        app.buttons["question.another"].tap()
        XCTAssertEqual(preview.label, "When did you get the giggles at the worst possible time?", "only the recorded opening was logged")
    }

    @MainActor
    func testMutedQuestionSurvivesCancellationUntilResetInSettings() {
        let app = launchToTimeline()
        app.previewQuestion()
        let preview = app.staticTexts["question.preview"]
        let first = preview.label
        app.buttons["question.options"].tap()
        let mute = app.buttons["question.mute"]
        XCTAssertTrue(mute.waitForExistence(timeout: 5))
        mute.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Where did you go when you had an hour to kill?", timeout: 5))
        app.buttons["question.cancel"].tap()
        app.previewQuestion()
        XCTAssertNotEqual(preview.label, first)
        app.buttons["question.cancel"].tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 5))
        XCTAssertFalse(app.buttons["timeline.latestRecording"].exists)
        app.openSettings()
        let reset = app.buttons["settings.resetQuestions"]
        XCTAssertTrue(app.reveal(reset))
        reset.tap()
        app.buttons["settings.done"].tap()
        app.openTab("Timeline")
        app.previewQuestion()
        XCTAssertEqual(preview.label, first)
    }

    @MainActor
    func testRetryKeepsTheQuestionSelectedBeforeAnAudioFailure() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-uiTesting-failFirstActivation", "-uiTesting-noTranscript"]
        app.launch()
        app.skipFirstOpen()
        app.previewQuestion()
        app.buttons["question.another"].tap()
        let selected = app.staticTexts["question.preview"].label
        app.buttons["question.record"].tap()
        let retry = app.buttons["timeline.error"]
        XCTAssertTrue(app.waitHittable(retry, timeout: 10))
        XCTAssertFalse(app.buttons["session.finish"].exists)
        retry.tap()
        XCTAssertTrue(app.staticTexts["session.prompt"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["session.prompt"].label, selected)
    }

    @MainActor
    func testOwnStoryClearsTheQuestionAndLeavesItFresh() {
        let app = launchToTimeline(["-uiTesting-noTranscript"])
        app.previewQuestion()
        let first = app.staticTexts["question.preview"].label
        app.buttons["question.own"].tap()
        XCTAssertEqual(app.staticTexts["question.preview"].label, "Start wherever you like.")
        XCTAssertFalse(app.buttons["session.finish"].exists)
        app.recordPreview()
        XCTAssertEqual(app.staticTexts["session.prompt"].label, "Start wherever you like.")
        XCTAssertTrue(app.buttons["session.finish"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        app.finishSession()
        app.previewQuestion()
        XCTAssertEqual(app.staticTexts["question.preview"].label, first)
    }

    @MainActor
    func testTappingAWaitingCardDoesNotDismissIt() {
        let app = launchToTimeline()
        record(app, accept: 0)
        let title = app.staticTexts.matching(identifier: "card.title").matching(NSPredicate(format: "label == %@", "The blue door")).firstMatch
        XCTAssertTrue(reveal(title, in: app), "the unacted card waits on the timeline")
        title.tap()   // a tap on the card's body, not on a button
        XCTAssertTrue(title.waitForExistence(timeout: 2), "a tap on the card must not act on it")
        XCTAssertFalse(app.buttons["card.followUp"].exists, "a waiting memory's follow-ups show only after Keep, never as cards of their own")
        let maya = app.staticTexts.matching(identifier: "card.title").matching(NSPredicate(format: "label == %@", "Maya climbed it")).firstMatch
        XCTAssertTrue(reveal(maya, in: app))
        maya.tap()
        XCTAssertTrue(maya.waitForExistence(timeout: 2), "same for the Maya card")
    }

    @MainActor
    func testDismissedCardsCanBeBroughtBack() {
        let app = launchToTimeline()
        app.startSession()
        let dismiss = app.buttons["card.dismiss"].firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout: 15))
        dismiss.tap()   // "Not quite" on the blue door, in the session
        app.finishSession()
        app.openSessions()
        XCTAssertTrue(app.buttons["home.sessionRow"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["home.sessionRow"].firstMatch.tap()
        let bringBack = app.buttons["detail.bringBack"].firstMatch
        XCTAssertTrue(reveal(bringBack, in: app), "a dismissed card is listed with a way back")
        bringBack.tap()
        let title = app.staticTexts.matching(identifier: "card.title").matching(NSPredicate(format: "label == %@", "The blue door")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "it waits again")
    }

    @MainActor
    func testSessionsAreOneTapAway() {
        let app = launchToTimeline()
        record(app, accept: 0)
        app.openSessions()
        XCTAssertTrue(app.buttons["home.sessionRow"].firstMatch.waitForExistence(timeout: 5))
    }

    /// One moment carries the tag "Graduations" (`-uiTesting-seedTaggedMoment`). Hiding it leaves no moment with
    /// that tag, so the filter must turn itself off: the other moments show and the empty state does not.
    @MainActor
    func testAFilterTurnsOffWhenItsLastMomentIsHidden() {
        let app = XCUIApplication.launchWithPortrait(["-uiTesting-seedTaggedMoment"]); app.openTab("Timeline")
        app.buttons["timeline.more"].tap()
        let filter = app.buttons["timeline.tagFilter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5), "one moment carries a tag, so the menu is offered")
        filter.tap()
        app.buttons["Graduations"].tap()
        let rows = app.buttons.matching(identifier: "timeline.memory")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 1, "only the tagged moment shows")
        app.buttons["row.more"].firstMatch.tap()
        app.buttons["row.hide"].tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5), "the filter is off, so the other moments show")
        XCTAssertGreaterThan(rows.count, 1, "the moments that are left")
        XCTAssertFalse(app.staticTexts["Tap “Tell a story” to record something you remember."].exists, "not the first-story empty state")
        app.buttons["timeline.more"].tap()
        XCTAssertTrue(app.any("timeline.showHidden").waitForExistence(timeout: 5), "the menu is open")
        XCTAssertFalse(app.buttons["timeline.tagFilter"].exists, "no moment carries a tag now, so no tag menu shows")
    }
}

import XCTest

/// A recording continues while a question is hidden, shown on request or put away.
final class ListeningUITests: XCTestCase {
    @MainActor
    private func launch(_ arguments: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-uiTesting-localOnly"] + arguments
        app.launch()
        app.skipFirstOpen()
        return app
    }

    @MainActor
    func testSilenceKeepsTheOriginalQuestionUntilThePersonAsks() {
        let app = launch("-uiTesting-longPause")
        app.previewQuestion()
        let original = app.staticTexts["question.preview"].label
        app.recordPreview()

        let show = app.buttons["session.showQuestion"]
        XCTAssertTrue(show.waitForExistence(timeout: 10), "the first speech folds the question")
        let cue = app.staticTexts["session.cue"]
        let question = app.staticTexts["session.prompt"]
        // The single scripted segment has closed once the menu of angles is available.
        XCTAssertTrue(app.buttons["session.moreNudges"].waitForExistence(timeout: 5))
        let elapsed = app.staticTexts["session.elapsed"]
        XCTAssertTrue(elapsed.exists)
        let before = elapsed.label
        XCTAssertFalse(cue.waitForExistence(timeout: 6), "silence alone cannot select a nudge")
        XCTAssertNotEqual(elapsed.label, before, "the recording continues through the pause")
        XCTAssertFalse(question.exists)
        XCTAssertFalse(app.staticTexts["session.turn"].exists)
        show.tap()
        XCTAssertTrue(app.waitForLabel(question, original))
        app.buttons["session.putAway"].tap()
        XCTAssertFalse(question.exists)
        XCTAssertTrue(show.exists)
        app.finishSession()
    }

    @MainActor
    func testAnOnDemandCueDisappearsOnSpeechAndPause() {
        let app = launch("-uiTesting-slow")
        app.startSession(review: false)
        let nudge = app.buttons["session.nudge"]
        let cue = app.staticTexts["session.cue"]
        XCTAssertTrue(nudge.waitForExistence(timeout: 5))
        nudge.tap()
        XCTAssertTrue(cue.waitForExistence(timeout: 3))
        XCTAssertTrue(cue.waitForNonExistence(timeout: 6), "speech clears a cue")
        app.openTranscript()
        let last = app.staticTexts.matching(identifier: "session.segment")
            .matching(NSPredicate(format: "label CONTAINS %@", "we moved away")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 15))
        app.openListen()
        nudge.tap()
        XCTAssertTrue(cue.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["session.finish"].isHittable)
        let pause = app.buttons["session.pause"]
        pause.tap()
        XCTAssertTrue(app.waitForLabel(pause, "Resume"))
        XCTAssertFalse(cue.exists)
        XCTAssertFalse(nudge.exists)
        pause.tap()
        XCTAssertTrue(app.waitForLabel(pause, "Pause"))
        XCTAssertFalse(cue.exists)
        app.finishSession()
    }

    @MainActor
    func testOnlyAnExplicitChoiceUsesASpecificAngle() {
        let app = launch("-uiTesting-longPause")
        app.startSession(review: false)
        let menu = app.buttons["session.moreNudges"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        let cue = app.staticTexts["session.cue"]
        for (id, expected) in [("session.routine", "Is there one time you can picture?"),
                               ("session.uncertain", "Which part comes back most clearly?"),
                               ("session.tangent", "What happened next?")] {
            XCTAssertTrue(app.waitHittable(menu, timeout: 5))
            menu.tap()
            let choice = app.buttons.matching(identifier: id).firstMatch
            XCTAssertTrue(app.waitHittable(choice, timeout: 5))
            choice.tap()
            XCTAssertTrue(app.waitForLabel(cue, expected))
            XCTAssertTrue(app.buttons["session.finish"].isHittable)
            app.buttons["session.putAway"].tap()
            XCTAssertFalse(cue.exists)
        }
        app.openTranscript()
        XCTAssertFalse(app.staticTexts["transcript.turn"].exists)
        app.finishSession()
    }

    @MainActor
    func testUnavailableTranscriptNeverBlocksFinish() {
        let app = launch("-uiTesting-noTranscript")
        app.startSession(review: false)
        XCTAssertTrue(app.waitForLabel(app.any("session.recording"), "Recording · Transcription unavailable"))
        let nudge = app.buttons["session.nudge"]
        XCTAssertTrue(app.waitHittable(nudge, timeout: 5))
        nudge.tap()
        let cue = app.staticTexts["session.cue"]
        XCTAssertTrue(app.waitForLabel(cue, "When dinner was over, who stayed at the table?"))
        app.buttons["session.putAway"].tap()
        XCTAssertFalse(cue.exists)
        XCTAssertTrue(app.buttons["session.finish"].isHittable)
        app.finishSession()
        XCTAssertTrue(app.buttons["timeline.latestRecording"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testSettleInCanReadALocalQuestionBeforeRecording() {
        let app = launch("-uiTesting-noTranscript")
        app.previewSettleIn()
        let read = app.buttons["question.readAloud"]
        XCTAssertTrue(app.waitHittable(read, timeout: 5))
        read.tap()
        XCTAssertFalse(app.buttons["session.finish"].exists)
        let question = app.staticTexts["question.preview"].label
        app.recordPreview()
        XCTAssertTrue(app.waitForLabel(app.staticTexts["session.prompt"], question))
        XCTAssertFalse(app.staticTexts["session.turn"].exists)
        app.finishSession()
    }
}

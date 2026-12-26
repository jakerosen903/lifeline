import XCTest

/// M6: the sorting status line, sorting that starts again, Your copy, and Which part of the recording.
final class SteadyUITests: XCTestCase {
    @MainActor
    private func launchToTimeline(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting"] + arguments
        app.launch()
        app.skipFirstOpen()
        XCTAssertTrue(app.buttons["home.start"].waitForExistence(timeout: 5))
        return app
    }

    /// The status line, whatever element type carries it.
    @MainActor
    private func sortingLine(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "timeline.sorting").firstMatch
    }

    @MainActor
    func testStatusLineShowsWhileSortingAndGoes() {
        let app = launchToTimeline(arguments: ["-uiTesting-slowExtract"])
        app.startSession(review: false)
        sleep(3)   // two segments are stored; sorting them takes seconds each
        app.finishSession()
        let line = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@ AND label CONTAINS %@", "timeline.sorting", "Still sorting", "today's recording")).firstMatch
        XCTAssertTrue(line.waitForExistence(timeout: 5), "the timeline says sorting is still going on")
        let deadline = Date().addingTimeInterval(40)
        while sortingLine(app).exists && Date() < deadline { usleep(500_000) }
        XCTAssertFalse(sortingLine(app).exists, "the line goes when the last moment lands")
        XCTAssertTrue(app.reveal(app.buttons["card.add"].firstMatch), "the sorted cards wait on the timeline")
    }

    @MainActor
    func testLocalRecordingWithLegacyKeyHasNoSortingOrSuggestionsAfterRelaunch() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let app = launchToTimeline(arguments: ["-uiTesting-localOnly", "-uiTesting-db", root.path])
        app.startSession(review: false)
        app.openTranscript()
        XCTAssertFalse(app.buttons["session.reviewMemories"].exists)
        XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 10))
        app.finishSession()
        XCTAssertTrue(app.buttons["timeline.latestRecording"].waitForExistence(timeout: 5))
        XCTAssertFalse(sortingLine(app).exists)
        XCTAssertFalse(app.buttons["card.add"].firstMatch.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["home.start"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["timeline.latestRecording"].exists)
        XCTAssertFalse(sortingLine(app).exists)
        XCTAssertFalse(app.buttons["card.add"].firstMatch.exists)
        app.openSessions()
        XCTAssertTrue(app.buttons["home.sessionRow"].firstMatch.waitForExistence(timeout: 5))
    }
}

// MARK: - Your copy

extension SteadyUITests {
    /// A fixture archive copied to a path the app can read.
    private func fixtureArchive(_ name: String) throws -> String {
        let bundle = Bundle(for: SteadyUITests.self)
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "lifeline")
                               ?? bundle.url(forResource: name, withExtension: "lifeline", subdirectory: "Fixtures"),
                               "fixture \(name) in the UI test bundle")
        let dest = FileManager.default.temporaryDirectory.appending(path: "restore-\(UUID().uuidString).lifeline")
        try FileManager.default.copyItem(at: url, to: dest)
        return dest.path
    }

    @MainActor
    private func openSettings(_ app: XCUIApplication) {
        app.openSettings()
        XCTAssertTrue(app.buttons["settings.done"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testExportMakesAFileAndRemembersWhen() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launch()
        app.skipFirstOpen()
        app.startSession()
        XCTAssertTrue(app.buttons["card.add"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["card.add"].firstMatch.tap()
        app.finishSession()
        openSettings(app)
        XCTAssertTrue(app.reveal(app.buttons["settings.export"]))
        let last = app.staticTexts["settings.lastExport"]
        XCTAssertFalse(last.exists, "a fresh archive has no export receipt")
        app.buttons["settings.export"].tap()
        // UI testing saves directly to Documents, so the test need not drive Files.
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        XCTAssertTrue(last.label.hasPrefix("Last export"), last.label)
        app.buttons["settings.done"].tap()
        openSettings(app)
        XCTAssertTrue(app.reveal(last), "the successful export is still listed after reopening Settings")
    }

    @MainActor
    func testRescueCopyRequiresConsentAndPreservesTheLastExport() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "lifeline-ui-\(UUID().uuidString)")
        let app = launchToTimeline(arguments: ["-uiTesting-db", root.path, "-uiTesting-localOnly", "-uiTesting-noTranscript"])
        app.startSession(review: false)
        app.finishSession()
        openSettings(app)
        let save = app.buttons["settings.export"]
        XCTAssertTrue(app.scrollIntoView(save))
        save.tap()
        let last = app.staticTexts["settings.lastExport"]
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        // Compare the actual receipt since the relative date on screen changes as time passes.
        let receipt = root.appending(path: "Lifeline/last-export.json")
        let previous = try Data(contentsOf: receipt)
        app.terminate()

        // This seed adds one session without its audio to the otherwise complete library.
        app.launchArguments.append("-uiTesting-seed")
        app.launch()
        openSettings(app)
        XCTAssertTrue(app.scrollIntoView(save))
        save.tap()
        let warning = app.staticTexts["rescue.warning"]
        XCTAssertTrue(warning.waitForExistence(timeout: 10))
        XCTAssertTrue(warning.label.contains("1 recording") && warning.label.contains("can’t replace your library"), warning.label)
        XCTAssertFalse(app.staticTexts["rescue.saved"].exists)
        XCTAssertFalse(save.isEnabled)
        let cancel = app.buttons["rescue.cancel"]
        XCTAssertTrue(app.scrollIntoView(cancel))
        cancel.tap()
        XCTAssertTrue(warning.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["rescue.saved"].exists)
        XCTAssertEqual(try Data(contentsOf: receipt), previous)
        app.buttons["settings.done"].tap()

        openSettings(app)
        XCTAssertTrue(app.scrollIntoView(save))
        save.tap()
        let confirm = app.buttons["rescue.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        XCTAssertTrue(app.scrollIntoView(confirm))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["rescue.saved"].waitForExistence(timeout: 10))
        XCTAssertTrue(last.exists)
        XCTAssertEqual(try Data(contentsOf: receipt), previous)
        XCTAssertFalse(app.staticTexts["settings.backupError"].exists)
    }

    @MainActor
    func testRestoreFromACopyReplacesTheTimeline() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "lifeline-ui-\(UUID().uuidString)").path
        let archive = try fixtureArchive("fixture-v8")
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-uiTesting-db", dir, "-uiTesting-restoreFrom", archive]
        app.launch()
        app.skipFirstOpen()
        app.startSession()
        XCTAssertTrue(app.buttons["card.add"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["card.add"].firstMatch.tap()
        app.finishSession()
        openSettings(app)
        XCTAssertTrue(app.reveal(app.buttons["settings.restore"]))
        app.buttons["settings.restore"].tap()
        let summary = app.staticTexts["restore.summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        XCTAssertTrue(summary.label.contains("1 memory") && summary.label.contains("1 recording"), summary.label)
        app.buttons["restore.confirm"].tap()
        XCTAssertTrue(app.staticTexts["restore.relaunch"].waitForExistence(timeout: 20))
        app.terminate()
        let again = XCUIApplication()
        again.launchArguments = ["-uiTesting", "-uiTesting-db", dir]
        again.launch()
        if again.buttons["firstOpen.context"].waitForExistence(timeout: 3) { again.skipFirstOpen() }   // the fixture has no profile row
        XCTAssertTrue(again.waitHittable(again.buttons["home.start"], timeout: 10))
        let orange = again.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The orange house")).firstMatch
        XCTAssertTrue(again.reveal(orange), "the copy's memory is on the timeline")
        XCTAssertEqual(again.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The blue door")).count, 0, "the scripted memory is gone")
        again.openSessions()
        let row = again.buttons["home.sessionRow"].firstMatch
        XCTAssertTrue(again.waitHittable(row, timeout: 5))
        row.tap()
        let play = again.buttons["recording.play"]
        XCTAssertTrue(again.waitHittable(play, timeout: 5))
        play.tap()
        XCTAssertTrue(again.waitForLabel(play, "Pause recording"))
        XCTAssertTrue(again.reveal(again.buttons["detail.segment"].firstMatch))
        XCTAssertFalse(again.staticTexts["recording.error"].exists)
    }

    @MainActor
    func testRestoreRefusesMissingAudioAndKeepsCurrentLibrary() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "lifeline-ui-\(UUID().uuidString)").path
        let archive = try fixtureArchive("fixture-v7-missing-audio")
        let app = launchToTimeline(arguments: ["-uiTesting-db", dir, "-uiTesting-restoreFrom", archive])
        app.startSession()
        let add = app.buttons["card.add"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        add.tap()
        app.finishSession()
        openSettings(app)
        XCTAssertTrue(app.reveal(app.buttons["settings.restore"]))
        app.buttons["settings.restore"].tap()
        XCTAssertTrue(app.staticTexts["restore.summary"].waitForExistence(timeout: 10))
        app.buttons["restore.confirm"].tap()
        let error = app.staticTexts["settings.backupError"]
        XCTAssertTrue(error.waitForExistence(timeout: 20))
        XCTAssertTrue(error.label.contains("1 recording is missing or unreadable. Your current archive is unchanged."), error.label)
        XCTAssertFalse(app.staticTexts["restore.relaunch"].exists)
        XCTAssertTrue(app.buttons["settings.restore"].isEnabled)
        app.buttons["settings.done"].tap()
        app.openTab("Timeline")
        let blue = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The blue door")).firstMatch
        XCTAssertTrue(app.reveal(blue), "the original memory remains available")
        app.openSessions()
        let row = app.buttons["home.sessionRow"].firstMatch
        XCTAssertTrue(app.waitHittable(row, timeout: 5))
        row.tap()
        XCTAssertTrue(app.waitHittable(app.buttons["recording.play"], timeout: 5), "the original recording is still playable")
    }
}

// MARK: - Which part of the recording

extension SteadyUITests {
    @MainActor
    func testTrimMovesTheTellingToTheChosenWords() {
        let app = launchToTimeline()
        app.startSession()
        XCTAssertTrue(app.buttons["card.add"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["card.add"].firstMatch.tap()   // the blue door
        app.finishSession()
        let row = app.buttons.matching(identifier: "timeline.memory").matching(NSPredicate(format: "label CONTAINS %@", "The blue door")).firstMatch
        XCTAssertTrue(app.reveal(row))
        var tries = 0
        while tries < 4 && row.frame.maxY > app.buttons["home.start"].frame.minY - 8 { app.swipeUp(); tries += 1 }
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.35)).tap()
        XCTAssertTrue(app.buttons["memory.change"].waitForExistence(timeout: 5))
        app.buttons["memory.change"].tap()
        XCTAssertTrue(app.buttons["change.whichPart"].waitForExistence(timeout: 5))
        app.buttons["change.whichPart"].tap()
        let door = app.buttons.matching(identifier: "trim.word").matching(NSPredicate(format: "label == %@", "door")).firstMatch
        XCTAssertTrue(door.waitForExistence(timeout: 5), "the segment's words are laid out")
        door.tap()
        app.buttons["trim.setEnd"].tap()
        let range = app.staticTexts["trim.range"]
        XCTAssertTrue(range.waitForExistence(timeout: 3))
        XCTAssertTrue(range.label.hasSuffix("to “door”"), range.label)
        app.buttons["trim.save"].tap()
        XCTAssertTrue(app.staticTexts["change.trimmed"].waitForExistence(timeout: 5), "the sheet says what it did and offers Undo")
        XCTAssertTrue(app.buttons["change.undoTrim"].exists)
        // Reopen: the highlight ends at "door".
        app.buttons["change.whichPart"].tap()
        XCTAssertTrue(app.staticTexts["trim.range"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["trim.range"].label.hasSuffix("to “door”"), app.staticTexts["trim.range"].label)
        app.buttons["trim.cancel"].tap()
        app.buttons["change.done"].tap()
        XCTAssertTrue(app.buttons["memory.play"].firstMatch.waitForExistence(timeout: 5))
    }
}

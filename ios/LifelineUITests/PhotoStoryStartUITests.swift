import XCTest

/// The system picker has a one-file stand-in under UI testing. Favorites has three generated photos,
/// newest first (2019, 2015, 2008). The single-file picker has a different photo from 2012.
final class PhotoStoryStartUITests: XCTestCase {
    private static let frameQuestion = "What was happening just outside the frame?"
    private static let newestCaption = "taken 14 July 2019"
    /// The caption of the `photo-orange` fixture that `-uiTesting-pickPhoto` serves.
    private static let pickedCaption = "taken 14 June 2012"

    @MainActor
    private func launch(_ arguments: [String] = [], fixture: String = "photo-orange") throws -> XCUIApplication {
        let app = XCUIApplication()
        let path = try XCUIApplication.fixturePath(fixture, ext: "jpg")
        app.launchArguments = ["-uiTesting", "-uiTesting-pickPhoto", path] + arguments
        app.launch()
        app.skipFirstOpen()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10), "the record bar is on screen")
        return app
    }

    /// The record bar's menu, then "Tell a story about a photo".
    @MainActor
    private func tapTheEntry(_ app: XCUIApplication) {
        let more = app.buttons["home.more"]
        XCTAssertTrue(app.waitHittable(more, timeout: 10), "the record bar's menu is on screen")
        more.tap()
        let entry = app.buttons["home.photoStory"]
        XCTAssertTrue(app.waitHittable(entry, timeout: 5), "the entry is in the bar's menu")
        entry.tap()
        XCTAssertTrue(app.buttons["photo.favorites"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["photoAccess.continue"].exists)
        XCTAssertFalse(app.any("favorites.grid").exists)
        XCTAssertFalse(app.buttons["session.finish"].exists)
    }

    @MainActor
    private func openFavorites(_ app: XCUIApplication) {
        let favorites = app.buttons["photo.favorites"]
        XCTAssertTrue(app.scrollIntoView(favorites))
        favorites.tap()
    }

    @MainActor
    private func choosePhoto(_ app: XCUIApplication) {
        let choose = app.buttons["photo.choose"]
        XCTAssertTrue(app.waitHittable(choose, timeout: 10))
        choose.tap()
    }

    @MainActor
    private func waitForGrid(_ app: XCUIApplication) {
        XCTAssertTrue(app.any("favorites.grid").waitForExistence(timeout: 10), "the grid is up")
        XCTAssertTrue(app.waitHittable(app.buttons.matching(identifier: "favorites.photo").firstMatch, timeout: 10), "the photos are on screen")
    }

    /// Record only after checking that the chosen photo and question are still in the preview.
    @MainActor
    private func recordPhoto(_ app: XCUIApplication, caption: String, file: StaticString = #filePath, line: UInt = #line) {
        app.assertPhotoPreview(file: file, line: line)
        let question = app.staticTexts["question.preview"].label
        app.buttons["photo.record"].tap()
        XCTAssertTrue(app.buttons["session.finish"].waitForExistence(timeout: 15), "the session starts", file: file, line: line)
        let prompt = app.staticTexts["session.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertEqual(prompt.label, question, "the chosen question carries over", file: file, line: line)
        let photo = app.any("session.photo")
        XCTAssertTrue(photo.waitForExistence(timeout: 5), "the photo is on the session screen", file: file, line: line)
        XCTAssertEqual(photo.value as? String, caption, file: file, line: line)
    }

    /// Waits for the scripted words, then Finish and "Done for now".
    @MainActor
    private func finishWithWords(_ app: XCUIApplication) {
        app.openReview()
        XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 15), "the session hears something, so it lands")
        app.finishSession()
    }

    @MainActor
    func testTheEntryIsInTheRecordBarMenuOnEveryTab() throws {
        let app = try launch()
        for tab in ["Timeline", "People", "Places", "Things", "You"] {
            app.openTab(tab)
            let more = app.buttons["home.more"]
            XCTAssertTrue(app.waitHittable(more, timeout: 10), "the bar's menu is on \(tab)")
            more.tap()
            let entry = app.buttons["home.photoStory"]
            XCTAssertTrue(app.waitHittable(entry, timeout: 5), "the entry is in the menu on \(tab)")
            XCTAssertEqual(entry.label, "Tell a story about a photo")
            let settle = app.buttons["home.settleIn"]
            XCTAssertTrue(settle.exists)
            XCTAssertGreaterThanOrEqual(entry.frame.minY, settle.frame.maxY - 1, "the entry sits below Settle in on \(tab)")
            // A tap away from the menu closes it and does nothing else.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
            XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 5), "the menu closed on \(tab)")
        }
    }

    @MainActor
    func testFavoritesExplainsAccessBeforeShowingTheGrid() throws {
        let app = try launch(["-uiTesting-photoAccess", "notAsked"])
        tapTheEntry(app)
        openFavorites(app)
        let explanation = "Lifeline will ask to see your photos. They stay on this phone. Lifeline shows them only so you can pick one."
        XCTAssertTrue(app.staticTexts[explanation].waitForExistence(timeout: 10), "the explanation comes before the system prompt")
        let next = app.buttons["photoAccess.continue"]
        XCTAssertTrue(app.waitHittable(next, timeout: 5))
        XCTAssertEqual(next.label, "Continue")
        next.tap()
        waitForGrid(app)
        XCTAssertEqual(app.staticTexts["favorites.heading"].label, "Your favorites")
        XCTAssertEqual(app.buttons.matching(identifier: "favorites.photo").count, 3)
        // Newest first: the first photo is the newest of the three.
        app.buttons.matching(identifier: "favorites.photo").firstMatch.tap()
        recordPhoto(app, caption: Self.newestCaption)
    }

    @MainActor
    func testTheExplanationShowsOnce() throws {
        let app = try launch(["-uiTesting-photoAccess", "notAsked"])
        tapTheEntry(app)
        openFavorites(app)
        XCTAssertTrue(app.waitHittable(app.buttons["photoAccess.continue"], timeout: 10))
        app.buttons["photoAccess.continue"].tap()
        waitForGrid(app)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10), "the grid closed")
        tapTheEntry(app)
        openFavorites(app)
        waitForGrid(app)
        XCTAssertFalse(app.buttons["photoAccess.continue"].exists, "a second start goes straight to the grid")
    }

    @MainActor
    func testAFavoriteWaitsForRecord() throws {
        let app = try launch()
        tapTheEntry(app)
        openFavorites(app)
        waitForGrid(app)
        app.buttons.matching(identifier: "favorites.photo").firstMatch.tap()
        recordPhoto(app, caption: Self.newestCaption)
        XCTAssertFalse(app.any("favorites.grid").exists, "the grid closed before the session")
        XCTAssertFalse(app.alerts.firstMatch.exists, "no confirmation appears")
        XCTAssertEqual(app.staticTexts["session.prompt"].label, Self.frameQuestion)
    }

    @MainActor
    func testLimitedAccessShowsWhatWasAllowed() throws {
        let app = try launch(["-uiTesting-photoAccess", "limited"])
        tapTheEntry(app)
        openFavorites(app)
        waitForGrid(app)
        XCTAssertEqual(app.staticTexts["favorites.heading"].label, "Photos you allowed")
        XCTAssertFalse(app.staticTexts["Your favorites"].exists, "the grid does not say Favorites")
    }

    @MainActor
    func testNoAccessOpensThePicker() throws {
        let app = try launch(["-uiTesting-photoAccess", "none"])
        tapTheEntry(app)
        openFavorites(app)
        XCTAssertTrue(app.any("photo.notice").waitForExistence(timeout: 5))
        choosePhoto(app)
        recordPhoto(app, caption: Self.pickedCaption)
        XCTAssertFalse(app.any("favorites.grid").exists, "no grid")
        XCTAssertFalse(app.any("photo.error").exists, "no error")
        XCTAssertFalse(app.buttons["photoAccess.continue"].exists, "no second ask")
    }

    @MainActor
    func testAnEmptyAlbumOpensThePicker() throws {
        let app = try launch(["-uiTesting-photoAccess", "empty"])
        tapTheEntry(app)
        openFavorites(app)
        XCTAssertTrue(app.any("photo.notice").waitForExistence(timeout: 5))
        choosePhoto(app)
        recordPhoto(app, caption: Self.pickedCaption)
        XCTAssertFalse(app.any("favorites.grid").exists, "no grid")
        XCTAssertFalse(app.any("photo.error").exists, "no error")
    }

    @MainActor
    func testAllPhotosOpensThePicker() throws {
        let app = try launch()
        tapTheEntry(app)
        openFavorites(app)
        waitForGrid(app)
        let all = app.buttons["favorites.allPhotos"]
        XCTAssertTrue(app.waitHittable(all, timeout: 5))
        XCTAssertEqual(all.label, "All photos")
        all.tap()
        choosePhoto(app)
        recordPhoto(app, caption: Self.pickedCaption)
    }

    @MainActor
    func testCancellingTheSystemPickerCreatesNoStory() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-uiTesting-photoAccess", "notAsked"]
        app.launch()
        app.skipFirstOpen()
        tapTheEntry(app)
        let another = app.buttons["photo.anotherIdea"]
        XCTAssertTrue(app.waitHittable(another, timeout: 10))
        let idea = app.staticTexts["photo.idea"]
        let previous = idea.label
        another.tap()
        XCTAssertNotEqual(idea.label, previous)
        XCTAssertFalse(app.buttons["photoAccess.continue"].exists)
        XCTAssertFalse(app.buttons["photo.choose"].exists)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10))
        app.openSessions()
        XCTAssertFalse(app.any("home.sessionRow").waitForExistence(timeout: 2))
    }

    #if targetEnvironment(simulator)
    /// Exercise the real inline Photos picker. The file stand-in bypasses its dismissal behavior.
    @MainActor
    func testSystemPhotoSelectionKeepsTheStoryPreviewOpen() throws {
        continueAfterFailure = false
        let app = XCUIApplication.launchWithPeople(["-uiTesting-localOnly", "-uiTesting-photoAccess", "notAsked"])
        tapTheEntry(app)
        let photo = app.images.matching(identifier: "PXGGridLayout-Info").element(boundBy: 1)
        try XCTSkipUnless(photo.waitForExistence(timeout: 10), "Requires the simulator's sample photos")
        photo.tap()
        app.assertPhotoPreview()
        app.buttons["photo.change"].tap()
        XCTAssertTrue(photo.waitForExistence(timeout: 10))
        photo.tap()
        app.assertPhotoPreview()
        let question = app.staticTexts["question.preview"].label
        app.buttons["photo.record"].tap()
        XCTAssertTrue(app.buttons["session.finish"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.any("session.photo").waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["session.prompt"].label, question)
    }
    #endif

    @MainActor
    func testSinglePhotoSkipsLibraryAccessAndWaitsForRecord() throws {
        let app = try launch(["-uiTesting-photoAccess", "notAsked"])
        tapTheEntry(app)
        app.buttons["photo.anotherIdea"].tap()
        choosePhoto(app)
        app.assertPhotoPreview()
        let question = app.staticTexts["question.preview"]
        XCTAssertEqual(question.label, Self.frameQuestion, "seeing another idea does not select it")
        XCTAssertFalse(app.buttons["photoAccess.continue"].exists)
        app.buttons["question.another"].tap()
        XCTAssertTrue(app.waitForLabel(question, "What happened a minute later?"))
        recordPhoto(app, caption: Self.pickedCaption)
    }

    @MainActor
    func testEnlargingThePhotoKeepsThePreviewAndQuestion() throws {
        let app = try launch()
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        let question = app.staticTexts["question.preview"].label
        app.buttons["photo.preview"].tap()
        let done = app.buttons["photo.zoomDone"]
        XCTAssertTrue(app.waitHittable(done, timeout: 5))
        XCTAssertFalse(app.buttons["photo.record"].exists && app.buttons["photo.record"].isHittable)
        done.tap()
        app.assertPhotoPreview()
        XCTAssertEqual(app.staticTexts["question.preview"].label, question)
    }

    @MainActor
    func testAnExplicitIdeaSetsTheFirstQuestion() throws {
        let app = try launch()
        tapTheEntry(app)
        app.buttons["photo.anotherIdea"].tap()
        app.buttons["photo.useIdea"].tap()
        choosePhoto(app)
        app.assertPhotoPreview()
        XCTAssertEqual(app.staticTexts["question.preview"].label, "Where would you walk if you stepped into this picture?")
        recordPhoto(app, caption: Self.pickedCaption)
    }

    @MainActor
    func testKnowingOnlyThePictureKeepsQuestionsAboutWhatIsVisible() throws {
        let app = try launch()
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        let onlyPicture = app.any("photo.onlyPicture")
        XCTAssertTrue(app.scrollIntoView(onlyPicture))
        onlyPicture.tap()
        let question = app.staticTexts["question.preview"]
        XCTAssertTrue(app.waitForLabel(question, "Where does your eye go first?"))
        app.buttons["question.another"].tap()
        XCTAssertTrue(app.waitForLabel(question, "What’s a detail someone else might miss?"))
        recordPhoto(app, caption: Self.pickedCaption)
    }

    @MainActor
    func testOwnStoryKeepsTheChosenPicture() throws {
        let app = try launch()
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        let own = app.buttons["question.own"]
        XCTAssertTrue(app.scrollIntoView(own))
        own.tap()
        XCTAssertTrue(app.waitForLabel(app.staticTexts["question.preview"], "Start wherever you like."))
        recordPhoto(app, caption: Self.pickedCaption)
    }

    @MainActor
    func testCancelledPreviewCreatesNoSessionAndDoesNotUseTheQuestion() throws {
        let app = try launch()
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        let first = app.staticTexts["question.preview"].label
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10))
        app.openSessions()
        XCTAssertFalse(app.any("home.sessionRow").waitForExistence(timeout: 2))
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        XCTAssertEqual(app.staticTexts["question.preview"].label, first)
    }

    @MainActor
    func testChangingThePhotoRecordsOnlyTheReplacement() throws {
        let app = try launch()
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        app.buttons["photo.change"].tap()
        openFavorites(app)
        waitForGrid(app)
        app.buttons.matching(identifier: "favorites.photo").firstMatch.tap()
        recordPhoto(app, caption: Self.newestCaption)
        finishWithWords(app)
        app.openSessions()
        XCTAssertTrue(app.any("home.sessionRow").waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "home.sessionRow").count, 1)
    }

    @MainActor
    func testReplacingASlowFavoriteUsesOnlyTheLaterChoice() throws {
        let app = try launch(["-uiTesting-slowPhotoFile"])
        tapTheEntry(app)
        openFavorites(app)
        waitForGrid(app)
        app.buttons.matching(identifier: "favorites.photo").firstMatch.tap()
        XCTAssertTrue(app.any("photo.adding").waitForExistence(timeout: 2))
        app.buttons["photo.change"].tap()
        choosePhoto(app)
        recordPhoto(app, caption: Self.pickedCaption)
    }

    @MainActor
    func testMicrophoneDenialLeavesTheSelectedPreviewAvailable() throws {
        let app = try launch(["-uiTesting-denyMicrophone"])
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        let settings = app.buttons["photo.micSettings"]
        XCTAssertFalse(settings.exists, "no permission request before Record")
        app.buttons["question.another"].tap()
        let selected = app.staticTexts["question.preview"].label
        app.buttons["photo.record"].tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertTrue(app.any("photo.preview").exists)
        XCTAssertEqual(app.staticTexts["question.preview"].label, selected)
        XCTAssertFalse(app.buttons["session.finish"].exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10))
        app.openSessions()
        XCTAssertFalse(app.any("home.sessionRow").waitForExistence(timeout: 2))
    }

    @MainActor
    func testReturningFromTheBackgroundKeepsThePreviewWithoutStartingAudio() throws {
        let app = try launch(["-uiTesting-denyMicrophone"])
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        let first = app.staticTexts["question.preview"].label
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        app.assertPhotoPreview()
        XCTAssertEqual(app.staticTexts["question.preview"].label, first)
        XCTAssertFalse(app.buttons["photo.micSettings"].exists)
    }

    @MainActor
    func testRelaunchDuringPreviewLeavesNoStoryOrQuestionHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "lifeline-preview-\(UUID().uuidString)").path
        let app = try launch(["-uiTesting-db", dir, "-uiTesting-localOnly"])
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        let first = app.staticTexts["question.preview"].label
        app.terminate()
        app.launch()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10))
        XCTAssertFalse(app.any("photo.preview").exists)
        app.openSessions()
        XCTAssertFalse(app.any("home.sessionRow").waitForExistence(timeout: 2))
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        XCTAssertEqual(app.staticTexts["question.preview"].label, first)
    }

    @MainActor
    func testFailedActivationKeepsThePhotoAndQuestionForRetry() throws {
        let app = try launch(["-uiTesting-failFirstActivation"])
        tapTheEntry(app)
        choosePhoto(app)
        app.assertPhotoPreview()
        app.buttons["question.another"].tap()
        let selected = app.staticTexts["question.preview"].label
        app.buttons["photo.record"].tap()
        let error = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Could not start audio")).firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["question.preview"].label, selected)
        recordPhoto(app, caption: Self.pickedCaption)
    }

    @MainActor
    func testAnUnreadablePhotoNeedsConfirmationToRecordWithoutIt() throws {
        let app = try launch(fixture: "not-a-photo")
        tapTheEntry(app)
        choosePhoto(app)
        let retry = app.buttons["photo.retry"]
        XCTAssertTrue(app.waitHittable(retry, timeout: 10))
        retry.tap()
        let without = app.buttons["photo.without"]
        XCTAssertTrue(app.waitHittable(without, timeout: 10))
        without.tap()
        // iOS can expose both the sheet action and its nested button with this identifier.
        let dialog = app.sheets["Record without the photo?"]
        let confirm = dialog.buttons.matching(identifier: "photo.confirmWithout").firstMatch
        XCTAssertTrue(app.waitHittable(confirm, timeout: 5))
        XCTAssertFalse(app.buttons["session.finish"].exists)
        confirm.tap()
        XCTAssertTrue(app.buttons["session.finish"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.any("session.photo").exists)
        XCTAssertEqual(app.staticTexts["session.prompt"].label, "Start wherever you like.")
    }

    @MainActor
    func testAnUnreadablePhotoStartsNoSession() throws {
        let app = try launch(["-uiTesting-photoAccess", "none"], fixture: "not-a-photo")
        tapTheEntry(app)
        choosePhoto(app)
        XCTAssertTrue(app.any("photo.error").waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["photo.retry"].exists)
        XCTAssertTrue(app.buttons["photo.change"].exists)
        XCTAssertTrue(app.buttons["photo.without"].exists)
        XCTAssertFalse(app.buttons["session.finish"].exists, "no session screen")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10))
        XCTAssertFalse(app.buttons["session.finish"].exists, "no session started after the sheet closed")
        app.openSessions()
        XCTAssertFalse(app.any("home.sessionRow").waitForExistence(timeout: 3), "Sessions has no new row")
    }

    /// The copy takes three seconds. This checks that a late result cannot reopen the sheet.
    /// PhotoStoryDraftTests checks that the copy and its database rows are gone.
    @MainActor
    func testCancellingWhileThePhotoIsAddedStoresNothing() throws {
        let app = try launch(["-uiTesting-slowPhotoFile"])
        tapTheEntry(app)
        openFavorites(app)
        waitForGrid(app)
        app.buttons.matching(identifier: "favorites.photo").firstMatch.tap()
        XCTAssertTrue(app.any("photo.adding").waitForExistence(timeout: 2), "Loading preview… shows while the copy is written")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.waitHittable(app.buttons["home.start"], timeout: 10), "the sheet closed")
        XCTAssertFalse(app.any("photo.preview").waitForExistence(timeout: 4), "a late file cannot reopen preview")
        XCTAssertFalse(app.buttons["session.finish"].exists, "no session screen after the copy finished")
        app.openSessions()
        XCTAssertFalse(app.any("home.sessionRow").waitForExistence(timeout: 3), "Sessions has no new row")

        tapTheEntry(app)
        openFavorites(app)
        waitForGrid(app)
        app.buttons.matching(identifier: "favorites.photo").firstMatch.tap()
        recordPhoto(app, caption: Self.newestCaption)
    }

    @MainActor
    func testTwoStoriesFromTheSameFavorite() throws {
        let app = try launch()
        for _ in 0..<2 {
            tapTheEntry(app)
            openFavorites(app)
            waitForGrid(app)
            app.buttons.matching(identifier: "favorites.photo").firstMatch.tap()
            recordPhoto(app, caption: Self.newestCaption)
            finishWithWords(app)
        }
        app.openSessions()
        XCTAssertTrue(app.any("home.sessionRow").waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "home.sessionRow").count, 2, "two stories")
    }

    @MainActor
    func testTellAnotherReturnsToChoosingAPhoto() throws {
        let app = try launch()
        tapTheEntry(app)
        openFavorites(app)
        waitForGrid(app)
        app.buttons.matching(identifier: "favorites.photo").firstMatch.tap()
        recordPhoto(app, caption: Self.newestCaption)
        app.openReview()
        XCTAssertTrue(app.staticTexts["session.segment"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["session.finish"].tap()
        let another = app.buttons["landing.tellAnother"]
        XCTAssertTrue(another.waitForExistence(timeout: 15), "the first session's landing offers Tell another")
        another.tap()
        XCTAssertTrue(app.buttons["photo.favorites"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.any("favorites.grid").exists, "Favorites remains optional")
        XCTAssertFalse(app.any("photo.preview").exists, "the previous photo is not preselected")
        XCTAssertFalse(app.buttons["session.finish"].exists)
    }

    @MainActor
    func testTheGridHoldsAtTheLargestText() throws {
        // The seeded launch skips first open, whose Skip button is out of reach at this size.
        let path = try XCUIApplication.fixturePath("photo-orange", ext: "jpg")
        let app = XCUIApplication.launchWithPeople(["-uiTesting-pickPhoto", path,
                                                   "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        tapTheEntry(app)
        openFavorites(app)
        XCTAssertTrue(app.any("favorites.grid").waitForExistence(timeout: 10))
        XCTAssertTrue(app.scrollIntoView(app.staticTexts["favorites.heading"]), "the heading is reachable")
        let all = app.buttons["favorites.allPhotos"]
        XCTAssertTrue(app.scrollIntoView(all), "All photos is reachable")
        XCTAssertGreaterThanOrEqual(all.frame.height, 44, "All photos is at least 44 points high")
        let photos = app.buttons.matching(identifier: "favorites.photo")
        for i in 0..<3 { XCTAssertTrue(app.scrollIntoView(photos.element(boundBy: i)), "photo \(i + 1) is reachable") }
    }

    @MainActor
    func testAddAPhotoStillAsksForNoAccess() throws {
        let app = XCUIApplication.launchWithPeople(["-uiTesting-photoAccess", "notAsked",
                                                    "-uiTesting-pickPhoto", try XCUIApplication.fixturePath("photo-orange", ext: "jpg")])
        app.openEntityPage("Maya")
        app.addPhotoFromMenu("entity.more", "entity.addPhoto")
        let header = app.buttons["photo.header"]
        XCTAssertTrue(header.waitForExistence(timeout: 10), "the picked file is added")
        XCTAssertEqual(header.value as? String, Self.pickedCaption)
        XCTAssertFalse(app.buttons["photoAccess.continue"].exists, "Add a photo never shows the explanation")
        XCTAssertFalse(app.any("favorites.grid").exists)
    }
}

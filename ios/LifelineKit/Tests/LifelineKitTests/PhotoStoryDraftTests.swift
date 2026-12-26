import Foundation
import Testing
@testable import LifelineKit

@Suite struct PhotoStoryDraftTests {
    private final class Fixture: Sendable {
        let root: URL
        let db: AppDatabase
        let store: ExtractionStore
        let library: PhotoLibrary
        let source: URL

        init(width: Int = 400) throws {
            root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            db = try AppDatabase.open(at: root.appending(path: "Lifeline/lifeline.sqlite"))
            store = ExtractionStore(db)
            library = PhotoLibrary(root: root, photos: store.photos)
            source = root.appending(path: "picked.jpg")
            try GeneratedPhoto.write(to: source, width: width, height: 300, rgb: 0x517A5E,
                                     takenAt: "2019:07:14 10:00:00", gps: (0.5, -30.0))
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func stage() async throws -> PhotoStoryDraft {
            try await library.stageStory(fileAt: source, assetLocalID: "picker")
        }

        func session() -> Session {
            Session(id: SessionID(), startedAt: .now, endedAt: nil, audioPath: "story.m4a",
                    stageLog: "[]", landingChoiceMade: false, startedFrom: .photo)
        }

        func recorder(_ voice: FakeVoiceSession) -> SessionRecorder {
            SessionRecorder(voice: voice, sessions: store.sessions, turns: InterviewerTurnRepository(db),
                            audioURL: { [root] in try AudioLocation.url(for: $0, under: root) })
        }
    }

    @Test func previewIsPrivateAndACommitTransfersOnlyTheDownscaledJPEG() async throws {
        let f = try Fixture(width: 3_000)
        let draft = try await f.stage()
        let preview = try Data(contentsOf: draft.previewURL)
        let folder = draft.previewURL.deletingLastPathComponent()
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try PhotoImport.metadata(of: draft.previewURL).takenAt == nil)
        #expect(try PhotoImport.metadata(of: draft.previewURL).lat == nil)
        #expect(draft.photo.pixelWidth == PhotoImport.maxPixel)
        #expect(try PhotoStoryDraft.previewImage(at: draft.previewURL).width == draft.photo.pixelWidth)
        #expect(try f.store.photos.fileNames().isEmpty)
        #expect(try f.store.sessions.listSessions().isEmpty)
        #expect(try await f.library.sweep() == .init(rows: 0, files: 0))
        let archive = f.root.appending(path: "copy.lifeline")
        let manifest = try Backup.export(root: f.root, appVersion: "1", to: archive, database: f.db)
        #expect(manifest.photoFiles == 0)
        #expect(try Backup.entryNames(of: archive).allSatisfy { !$0.hasSuffix(".jpg") })

        let session = try draft.commit(f.session(), in: f.store.sessions)
        let photo = try #require(try f.store.photos.subjectPhoto(of: session.id))
        #expect(photo.id == draft.photo.id && session.subjectPhotoID == photo.id)
        #expect(photo.assetLocalID == "picker" && photo.takenAt?.stored == "2019-07-14T10:00:00")
        #expect(photo.lat == 0.5 && photo.lon == -30.0)
        #expect(try PhotoImport.sha256(of: f.source) == photo.sha256)
        #expect(!FileManager.default.fileExists(atPath: draft.previewURL.path))
        await f.library.discardStory(draft)
        #expect(try Data(contentsOf: f.library.url(for: photo)) == preview)
        #expect(throws: PhotoImport.Error.unreadable) { try draft.commit(f.session(), in: f.store.sessions) }
    }

    @Test func replacingAndCancellingTouchOnlyTheirOwnPreview() async throws {
        let f = try Fixture()
        let first = try await f.stage()
        let second = try await f.stage()
        #expect(first.id != second.id)
        await f.library.discardStory(first)
        await f.library.discardStory(first)
        #expect(throws: PhotoImport.Error.unreadable) { try first.commit(f.session(), in: f.store.sessions) }
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: first.previewURL.path))
        #expect(fm.fileExists(atPath: second.previewURL.path))
        await f.library.discardStory(second)
        #expect(!fm.fileExists(atPath: second.previewURL.path))
        #expect(fm.fileExists(atPath: f.source.path))
        #expect(try f.store.photos.fileNames().isEmpty)
        #expect(try f.store.sessions.listSessions().isEmpty)
    }

    @Test func aFailedSessionInsertRollsBackThePhotoAndLeavesThePreviewCancellable() async throws {
        let f = try Fixture()
        let row = f.session()
        try f.store.sessions.insert(row)
        let draft = try await f.stage()
        #expect(throws: (any Error).self) { try draft.commit(row, in: f.store.sessions) }
        #expect(try f.store.photos.fileNames().isEmpty)
        #expect(try f.store.sessions.listSessions().count == 1)
        #expect(!FileManager.default.fileExists(atPath: f.library.url(for: draft.photo).path))
        #expect(FileManager.default.fileExists(atPath: draft.previewURL.path))
        await f.library.discardStory(draft)
        #expect(!FileManager.default.fileExists(atPath: draft.previewURL.path))
    }

    @Test func aNewOwnerForTheSameSourceInvalidatesTheEarlierPreview() async throws {
        let f = try Fixture()
        let draft = try await f.stage()
        let page = try f.store.entities.insert(type: .person, title: "Maya")
        let other = try await f.library.add(fileAt: f.source, assetLocalID: "original", to: .entity(page.id))
        #expect(other.id != draft.photo.id)
        #expect(throws: PhotoImport.Error.unreadable) { try draft.commit(f.session(), in: f.store.sessions) }
        await f.library.discardStory(draft)
        #expect(try f.store.sessions.listSessions().isEmpty)
        #expect(try f.store.photos.fileNames() == [other.fileName])
        #expect(FileManager.default.fileExists(atPath: f.library.url(for: other).path))
    }

    @Test func deduplicationPreservesThePageAndRepairsAMissingFileOnlyOnRecord() async throws {
        let f = try Fixture()
        let page = try f.store.entities.insert(type: .person, title: "Maya")
        let original = try await f.library.add(fileAt: f.source, assetLocalID: "original", to: .entity(page.id))
        let file = f.library.url(for: original)
        try FileManager.default.removeItem(at: file)
        let draft = try await f.stage()
        #expect(draft.photo.id == original.id && draft.photo.assetLocalID == "original")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let row = try draft.commit(f.session(), in: f.store.sessions)
        #expect(row.subjectPhotoID == original.id)
        try draft.deleteEmptySession(row.id, in: f.store.sessions)
        #expect(try f.store.sessions.listSessions().isEmpty)
        #expect(try f.store.photos.isLinked(original.id, to: .entity(page.id)))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aTruncatedPreviewCannotStartCaptureOrInsertRows() async throws {
        let f = try Fixture()
        let draft = try await f.stage()
        let bytes = try Data(contentsOf: draft.previewURL)
        try bytes.dropLast(64).write(to: draft.previewURL)
        let voice = FakeVoiceSession()
        let recorder = f.recorder(voice)
        await #expect(throws: PhotoImport.Error.unreadable) {
            try await recorder.start(startedFrom: .photo, stagedPhoto: draft)
        }
        #expect(await !voice.startCalled)
        #expect(try f.store.sessions.listSessions().isEmpty)
        #expect(try f.store.photos.fileNames().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.library.url(for: draft.photo).path))
        await f.library.discardStory(draft)
        #expect(!FileManager.default.fileExists(atPath: draft.previewURL.path))
    }

    @Test func aCorruptSavedDuplicateStopsCaptureAndPreservesTheOriginalPage() async throws {
        let f = try Fixture()
        let page = try f.store.entities.insert(type: .person, title: "Maya")
        let saved = try await f.library.add(fileAt: f.source, assetLocalID: "original", to: .entity(page.id))
        let file = f.library.url(for: saved)
        let corrupt = Data(count: try Data(contentsOf: file).count)
        try corrupt.write(to: file)
        #expect(throws: PhotoImport.Error.unreadable) { try PhotoStoryDraft.previewImage(at: file) }
        let draft = try await f.stage()
        #expect(draft.photo.id == saved.id)
        let voice = FakeVoiceSession()
        let recorder = f.recorder(voice)
        await #expect(throws: PhotoImport.Error.unreadable) {
            try await recorder.start(startedFrom: .photo, stagedPhoto: draft)
        }
        #expect(await !voice.startCalled)
        await f.library.discardStory(draft)
        #expect(try f.store.sessions.listSessions().isEmpty)
        #expect(try f.store.photos.isLinked(saved.id, to: .entity(page.id)))
        #expect(try f.store.photos.photo(id: saved.id)?.assetLocalID == "original")
        #expect(try Data(contentsOf: file) == corrupt)
    }

    @Test func anEmptyAttemptPreservesASecondSessionUsingThePhoto() async throws {
        let f = try Fixture()
        let draft = try await f.stage()
        let first = try draft.commit(f.session(), in: f.store.sessions)
        let duplicate = try await f.stage()
        let second = try duplicate.commit(f.session(), in: f.store.sessions)
        #expect(throws: PhotoImport.Error.unreadable) { try draft.deleteEmptySession(second.id, in: f.store.sessions) }
        try draft.deleteEmptySession(first.id, in: f.store.sessions)
        #expect(try f.store.photos.subjectPhoto(of: second.id)?.id == draft.photo.id)
        #expect(FileManager.default.fileExists(atPath: f.library.url(for: draft.photo).path))
    }

    @Test func failedStartupAndEmptyCancellationCleanUpTheNewPhoto() async throws {
        let f = try Fixture()
        for fail in [true, false] {
            let draft = try await f.stage()
            let voice = FakeVoiceSession()
            let recorder = f.recorder(voice)
            if fail {
                await voice.setFailOnStart()
                await #expect(throws: (any Error).self) { try await recorder.start(startedFrom: .photo, stagedPhoto: draft) }
            } else {
                let id = try await recorder.start(startedFrom: .photo, stagedPhoto: draft)
                #expect(try f.store.photos.subjectPhoto(of: id)?.id == draft.photo.id)
                try await recorder.stop(cancelIfEmpty: true)
            }
            #expect(try f.store.photos.fileNames().isEmpty)
            #expect(try f.store.sessions.listSessions().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: draft.previewURL.path))
            #expect(!FileManager.default.fileExists(atPath: f.library.url(for: draft.photo).path))
        }
    }

    @Test func launchRepairsAnAbandonedPreviewAndARenameBeforeCommit() async throws {
        let f = try Fixture()
        let abandoned = try await f.stage()
        let interrupted = try await f.stage()
        let folder = try PhotoLocation.directory(under: f.root)
        let file = folder.appending(path: interrupted.photo.fileName)
        try FileManager.default.moveItem(at: interrupted.previewURL, to: file)
        try PhotoLibrary.discardAbandonedStories(root: f.root)
        #expect(!FileManager.default.fileExists(atPath: abandoned.previewURL.path))
        #expect(try PhotoLibrary.sweep(root: f.root, photos: f.store.photos) == .init(rows: 0, files: 1))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(throws: (any Error).self) { try abandoned.commit(f.session(), in: f.store.sessions) }
        #expect(try f.store.sessions.listSessions().isEmpty)
    }

    @Test func aCrashAfterCommitBeforeAudioKeepsThePhotoOnTheInterruptedSession() async throws {
        let f = try Fixture()
        let draft = try await f.stage()
        let jpeg = try Data(contentsOf: draft.previewURL)
        let row = try draft.commit(f.session(), in: f.store.sessions)
        let audio = f.root.appending(path: "Lifeline/audio/\(row.audioPath)")
        #expect(!FileManager.default.fileExists(atPath: audio.path))

        // Simulate relaunch before voice startup. Use only the committed database and files.
        let reopened = ExtractionStore(try AppDatabase.open(at: f.root.appending(path: "Lifeline/lifeline.sqlite")))
        try PhotoLibrary.discardAbandonedStories(root: f.root)
        #expect(try PhotoLibrary.sweep(root: f.root, photos: reopened.photos) == .init(rows: 0, files: 0))
        let interrupted = try SessionRecorder.recoverUnfinishedSessions(reopened.sessions)
        #expect(interrupted.map(\.id) == [row.id])
        let recovered = try #require(try reopened.sessions.fetch(row.id))
        #expect(recovered.endedAt != nil && recovered.audioOutcome == nil && recovered.verifiedDurationMs == nil)
        #expect(recovered.subjectPhotoID == draft.photo.id)
        let card = try #require(try PhotoStoryReader(store: reopened).card(for: row.id))
        #expect(card.photo.id == draft.photo.id)
        #expect(try Data(contentsOf: f.library.url(for: card.photo)) == jpeg)
        #expect(try SessionRecorder.recoverUnfinishedSessions(reopened.sessions).isEmpty)
    }

    @Test func aCommittedPhotoAndLocalRecordingRoundTripTogether() async throws {
        let f = try Fixture()
        let draft = try await f.stage()
        let jpeg = try Data(contentsOf: draft.previewURL)
        let voice = FakeVoiceSession()
        let recorder = f.recorder(voice)
        let id = try await recorder.start(startedFrom: .photo, stagedPhoto: draft)
        let audio = try #require(await voice.audioURL)
        try BackupTone.write(to: audio)
        await voice.emit(.firstWrite(throughMs: 100))
        try await recorder.stop()

        let archive = f.root.appending(path: "photo-story.lifeline")
        let manifest = try Backup.export(root: f.root, appVersion: "1", to: archive, database: f.db)
        #expect(manifest.sessions == 1 && manifest.audioFiles == 1 && manifest.photoFiles == 1)
        let target = f.root.appending(path: "restored")
        let documents = f.root.appending(path: "safety-copies")
        let database = target.appending(path: "Lifeline/lifeline.sqlite")
        _ = try AppDatabase.open(at: database)
        try Backup.stage(archive, root: target, appVersion: "1", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        let restored = ExtractionStore(try AppDatabase.open(at: database))
        #expect(try PhotoLibrary.sweep(root: target, photos: restored.photos) == .init(rows: 0, files: 0))
        let row = try #require(try restored.sessions.fetch(id))
        let photo = try #require(try restored.photos.subjectPhoto(of: id))
        #expect(row.startedFrom == .photo && photo.id == draft.photo.id)
        #expect(try Data(contentsOf: PhotoLocation.path(under: target).appending(path: photo.fileName)) == jpeg)
        let recording = try AudioLocation.directory(under: target).appending(path: row.audioPath)
        let duration = try SegmentPlayer.durationMs(at: recording)
        #expect(row.audioOutcome == .complete && row.verifiedDurationMs == duration)
        let original = try Data(contentsOf: AudioLocation.url(for: id, under: f.root))
        #expect(try Data(contentsOf: recording) == original)
    }
}

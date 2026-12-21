import Foundation
import GRDB
import Testing
@testable import LifelineKit

private func picture(_ name: String) -> Photo {
    Photo(fileName: "\(name).jpg", sha256: "hash-\(name)", pixelWidth: 120, pixelHeight: 90, addedAt: .now)
}

private func recording(about photo: Photo) -> Session {
    Session(id: .init(), startedAt: .now, endedAt: .now, audioPath: "test.m4a", stageLog: "[]",
            landingChoiceMade: true, subjectPhotoID: photo.id, startedFrom: .photo)
}

@Suite struct RecordingPhotosTests {
    @Test func sharingAPhotoAfterPreviewRequiresANewConfirmation() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try AppDatabase.inMemory(), store = ExtractionStore(app)
        let service = RecordingDeletion(database: app, root: root)
        let photo = picture("garden"), session = recording(about: photo)
        let file = try PhotoLocation.directory(under: root).appending(path: photo.fileName)
        try Data([7]).write(to: file)
        try store.photos.insert(photo)
        try store.sessions.insert(session)
        let original = try service.preview(session.id)
        #expect(original.removedPhotos == 1 && original.removesSubjectPhoto)
        let page = try store.entities.insert(type: .person, title: "Maya")
        try store.photos.link(photo.id, to: .entity(page.id))
        #expect(throws: RecordingDeletion.Failure.changed) { try service.delete(original) }
        let changed = try service.preview(session.id)
        #expect(changed.survivingPhotos == 1 && !changed.removesSubjectPhoto)
        #expect(try service.delete(changed))
        #expect(try store.photos.isLinked(photo.id, to: .entity(page.id)))
        #expect(try Data(contentsOf: file) == Data([7]))
    }

    @Test func onlyTheDeletedRecordingsPhotosAreSwept() throws {
        let app = try AppDatabase.inMemory(), store = ExtractionStore(app)
        let (id, segments) = try StoreFixtures.session(in: store.sessions, segments: ["A walk", "A picnic"])
        let walk = try StoreFixtures.memory(in: store.memories, candidates: store.candidates, segment: segments[0].id)
        let picnic = try StoreFixtures.memory(in: store.memories, candidates: store.candidates, segment: segments[1].id)
        let subject = picture("subject"), first = picture("walk"), second = picture("picnic"), pending = picture("import")
        try store.photos.insert(subject)
        try store.photos.insert(first, linkingTo: .memory(walk.id))
        try store.photos.insert(second, linkingTo: .memory(picnic.id))
        try store.photos.insert(pending)

        let files = try app.writer.write { db in
            try db.execute(sql: "update session set subject_photo_id = ? where id = ?", arguments: [subject.id.rawValue, id.rawValue])
            // A legacy memory can be identifiable by only its span or only its original candidate.
            try db.execute(sql: "update memory set created_from_candidate_id = null where id = ?", arguments: [walk.id.rawValue])
            try db.execute(sql: "delete from memory_span where memory_id = ?", arguments: [picnic.id.rawValue])
            let photos = try RecordingPhotos.candidates(for: id, in: db)
            #expect(photos == [subject.id, first.id, second.id])
            _ = try Memory.deleteOne(db, key: walk.id.rawValue)
            _ = try Memory.deleteOne(db, key: picnic.id.rawValue)
            _ = try Session.deleteOne(db, key: id.rawValue)
            return try RecordingPhotos.removeOrphans(photos, in: db)
        }
        #expect(files == ["picnic.jpg", "subject.jpg", "walk.jpg"])
        #expect(try store.photos.fileNames() == [pending.fileName])
    }

    @Test func aHiddenRecordingAMemoryAndAStoryPageEachKeepTheirCopy() throws {
        let app = try AppDatabase.inMemory(), store = ExtractionStore(app)
        let (id, segments) = try StoreFixtures.session(in: store.sessions)
        let leaving = try StoreFixtures.memory(in: store.memories, candidates: store.candidates, segment: segments[0].id)
        let (_, other) = try StoreFixtures.session(in: store.sessions)
        let kept = try StoreFixtures.memory(in: store.memories, candidates: store.candidates, segment: other[0].id)
        let page = try store.entities.insert(type: .person, title: "Maya")
        let about = picture("garden"), attached = picture("tree"), cover = picture("door")
        for photo in [about, attached, cover] { try store.photos.insert(photo, linkingTo: .memory(leaving.id)) }
        var hidden = recording(about: about)
        hidden.hiddenFromTimeline = true
        try store.sessions.insert(hidden)
        try store.photos.link(attached.id, to: .memory(kept.id))

        let files = try app.writer.write { db in
            _ = try PhotoRepository.link(cover.id, to: .entity(page.id), origin: .story, in: db)
            let photos = try RecordingPhotos.candidates(for: id, in: db)
            #expect(photos == [about.id, attached.id, cover.id])
            _ = try Memory.deleteOne(db, key: leaving.id.rawValue)
            _ = try Session.deleteOne(db, key: id.rawValue)
            return try RecordingPhotos.removeOrphans(photos, in: db)
        }
        #expect(files.isEmpty)
        #expect(try store.photos.subjectPhoto(of: hidden.id)?.id == about.id)
        #expect(try store.photos.isLinked(attached.id, to: .memory(kept.id)))
        #expect(try store.photos.storyPages(of: cover.id) == [page.id])
    }

    @Test func aContactPointerSurvivesBothSweepsUntilThePersonRemovesThePicture() throws {
        let app = try AppDatabase.inMemory(), store = ExtractionStore(app)
        let person = try store.people.insertPerson(displayName: "Robin")
        let copy = picture("robin"), session = recording(about: copy)
        try store.photos.insert(copy)
        try store.sessions.insert(session)
        try app.writer.write { db in
            try db.execute(sql: "update person set contact_photo_id = ? where id = ?", arguments: [copy.id.rawValue, person.id.rawValue])
        }
        #expect(try store.photos.hasOtherHome(copy.id, than: session.id))
        let files = try app.writer.write { db in
            let photos = try RecordingPhotos.candidates(for: session.id, in: db)
            _ = try Session.deleteOne(db, key: session.id.rawValue)
            return try RecordingPhotos.removeOrphans(photos, in: db)
        }
        #expect(files.isEmpty)
        #expect(try store.photos.deleteUnlinked().isEmpty)
        #expect(try store.people.person(id: person.id)?.contactPhotoID == copy.id)
        try store.photos.link(copy.id, to: .entity(person.entityID))
        #expect(try store.photos.unlink(copy.id, from: .entity(person.entityID))?.id == copy.id)
        #expect(try store.people.person(id: person.id)?.contactPhotoID == nil)
    }

    @Test func aSharedFileNameIsNotQueuedWhileAnyRowStillUsesIt() throws {
        let app = try AppDatabase.inMemory(), store = ExtractionStore(app)
        let first = picture("summer"), second = picture("SUMMER")
        let session = recording(about: first)
        try store.photos.insert(first)
        try store.sessions.insert(session)
        try store.photos.insert(second)
        try store.sessions.insert(recording(about: second))
        let files = try app.writer.write { db in
            let photos = try RecordingPhotos.candidates(for: session.id, in: db)
            _ = try Session.deleteOne(db, key: session.id.rawValue)
            return try RecordingPhotos.removeOrphans(photos, in: db)
        }
        #expect(files.isEmpty)
        #expect(try store.photos.fileNames() == [second.fileName])
    }

    @Test func aLaterSweepKeepsTheSharedFileAndNeverFollowsStoredPaths() throws {
        let app = try AppDatabase.inMemory(), store = ExtractionStore(app)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try PhotoLocation.directory(under: root)
        let kept = picture("SUMMER"), orphan = picture("summer")
        try store.photos.insert(kept)
        try store.sessions.insert(recording(about: kept))
        try store.photos.insert(orphan)
        try store.photos.insert(picture("../outside"))
        let file = directory.appending(path: orphan.fileName)
        let outside = directory.deletingLastPathComponent().appending(path: "outside.jpg")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: file)
        try bytes.write(to: outside)
        #expect(try PhotoLibrary.sweep(root: root, photos: store.photos) == .init(rows: 2, files: 0))
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Data(contentsOf: outside) == bytes)
    }

    @Test func sweepRefusesARedirectedPhotoDirectory() throws {
        let app = try AppDatabase.inMemory(), store = ExtractionStore(app)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: AudioLocation.rootDirectory(under: root), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: PhotoLocation.path(under: root), withDestinationURL: outside)
        let file = outside.appending(path: "unrelated.jpg")
        try Data([7]).write(to: file)
        #expect(throws: (any Error).self) { try PhotoLibrary.sweep(root: root, photos: store.photos) }
        #expect(try Data(contentsOf: file) == Data([7]))
    }

    @Test func rollbackRestoresThePhotoAndItsRecording() throws {
        struct Fail: Error {}
        let app = try AppDatabase.inMemory(), store = ExtractionStore(app)
        let subject = picture("porch"), session = recording(about: subject)
        try store.photos.insert(subject)
        try store.sessions.insert(session)
        #expect(throws: Fail.self) {
            try app.writer.write { db in
                let photos = try RecordingPhotos.candidates(for: session.id, in: db)
                _ = try Session.deleteOne(db, key: session.id.rawValue)
                #expect(try RecordingPhotos.removeOrphans(photos, in: db) == [subject.fileName])
                throw Fail()
            }
        }
        #expect(try store.photos.subjectPhoto(of: session.id)?.id == subject.id)
    }
}

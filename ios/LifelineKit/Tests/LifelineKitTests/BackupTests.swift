import Foundation
import Testing
import GRDB
@testable import LifelineKit

/// A root the way the app lays it out: <root>/Lifeline/lifeline.sqlite, audio/, pauses.log.
private struct Root {
    let url: URL
    let db: AppDatabase
    let store: ExtractionStore
    /// The person the photos hang on; nil when the root has no photos.
    private(set) var maya: Entity?

    init(sessions: Int = 2, memories: Int = 3, photos: Int = 0) throws {
        url = FileManager.default.temporaryDirectory.appending(path: "lifeline-backup-\(UUID().uuidString)")
        db = try AppDatabase.open(at: url.appending(path: "Lifeline/lifeline.sqlite"))
        store = ExtractionStore(db)
        // Memories are spread over the sessions, one per segment (a card's ordinal is unique per segment).
        var made = 0
        for i in 0..<sessions {
            let share = (memories - made) / (sessions - i) + ((memories - made) % (sessions - i) > 0 ? 1 : 0)
            let texts = (0..<max(1, share)).map { "the garden had a pomegranate tree \(i) \($0)" }
            let (id, segs) = try StoreFixtures.session(in: store.sessions, segments: texts)
            let audio = try AudioLocation.url(for: id, under: url)
            try BackupTone.write(to: audio, hz: 440 + 40 * Double(i))
            var session = try #require(try store.sessions.fetch(id))
            session.audioPath = audio.lastPathComponent
            try store.sessions.update(session)
            for seg in segs where made < memories {
                try StoreFixtures.memory(in: store.memories, candidates: store.candidates, segment: seg.id, title: "Memory \(made)")
                made += 1
            }
        }
        try "paused once\n".write(to: url.appending(path: "Lifeline/pauses.log"), atomically: true, encoding: .utf8)
        if photos > 0 {
            let person = try store.entities.insert(type: .person, title: "Maya")
            maya = person
            for i in 0..<photos { _ = try addPhoto(to: person, rgb: 0x204060 + i * 0x101010) }
        }
    }

    /// One generated photo added through the library, as the app adds it (the sweep runs first, as at launch).
    /// The library is an actor; this runs the call on its own thread so the fixture stays synchronous.
    @discardableResult
    func addPhoto(to person: Entity, rgb: Int) throws -> Photo {
        let sources = url.appending(path: "sources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let source = sources.appending(path: "\(UUID().uuidString).jpg")
        try GeneratedPhoto.write(to: source, width: 600, height: 400, rgb: rgb)
        try PhotoLibrary.sweep(root: url, photos: store.photos)
        let library = PhotoLibrary(root: url, photos: store.photos)
        let box = ResultBox<Photo>()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            Task {
                box.result = await Result { try await library.add(fileAt: source, assetLocalID: nil, to: .entity(person.id)) }
                done.signal()
            }
        }
        done.wait()
        return try #require(box.result).get()
    }

    /// A story about a photo (photo story): the photo is stored with no link and the first session points at it,
    /// as the app does at the start of a photo session. Returns the photo and the session.
    func storyPhoto(rgb: Int) throws -> (photo: Photo, session: SessionID) {
        let source = url.appending(path: "story-\(UUID().uuidString).jpg")
        try GeneratedPhoto.write(to: source, width: 600, height: 400, rgb: rgb)
        let library = PhotoLibrary(root: url, photos: store.photos)
        let box = ResultBox<Photo>()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            Task {
                box.result = await Result { try await library.store(fileAt: source, assetLocalID: nil) }
                done.signal()
            }
        }
        done.wait()
        let photo = try #require(box.result).get()
        var session = try #require(try store.sessions.listSessions().first)
        session.subjectPhotoID = photo.id; session.startedFrom = .photo
        try store.sessions.update(session)
        return (photo, session.id)
    }

    private var photosDirectory: URL { PhotoLocation.path(under: url) }

    /// Sorted, as the archive lists them.
    func photoFileNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: photosDirectory.path)) ?? []).filter { $0.hasSuffix(".jpg") }.sorted()
    }

    func photoBytes() -> Int64 {
        photoFileNames().reduce(0) { $0 + Int64((try? FileManager.default.attributesOfItem(atPath: photosDirectory.appending(path: $1).path)[.size] as? Int) ?? 0) }
    }

    func photoData() throws -> [String: Data] {
        Dictionary(uniqueKeysWithValues: try photoFileNames().map { ($0, try Data(contentsOf: photosDirectory.appending(path: $0))) })
    }

    func audioBytes() throws -> [String: Data] {
        let dir = try AudioLocation.directory(under: url)
        return Dictionary(uniqueKeysWithValues: try FileManager.default.contentsOfDirectory(atPath: dir.path).map { ($0, try Data(contentsOf: dir.appending(path: $0))) })
    }
}

private final class ResultBox<T>: @unchecked Sendable { var result: Result<T, any Error>? }

private extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

private func integrity(_ db: AppDatabase) throws -> String? {
    try db.writer.read { try String.fetchOne($0, sql: "pragma integrity_check") }
}

// MARK: - Review fixes

private func docs() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "lifeline-docs-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func archives(in dir: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "lifeline" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
}

private func breakPhotoReference(in directory: URL) throws {
    var config = Configuration()
    config.foreignKeysEnabled = false
    let queue = try DatabaseQueue(path: directory.appending(path: Backup.databaseName).path, configuration: config)
    try queue.write { db in try db.execute(sql: "UPDATE session SET subject_photo_id = 'missing'") }
}

// MARK: - Photos (S4)

private func isExcluded(_ url: URL) throws -> Bool {
    try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
}

/// A phone with one photo, and a copy of another phone (with a photo) staged onto it.
private func stagedRestore() throws -> (target: Root, documents: URL) {
    let source = try Root(sessions: 1, memories: 1, photos: 1)
    let archive = source.url.appending(path: "photos.lifeline")
    try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
    let target = try Root(sessions: 1, memories: 1)
    let documents = try docs()
    _ = try Backup.stage(archive, root: target.url, appVersion: "1.0", database: target.db, safetyCopyDirectory: documents)
    return (target, documents)
}

/// These tests zip and copy whole archives on the test's own thread. One at a time, they leave the shared pool free for timing tests.
@Suite(.serialized) struct BackupTests {
    @Test func exportRoundTripsEverything() throws {
        let source = try Root(sessions: 2, memories: 3)
        try PromptLogRepository(source.db).mute(promptID: "v2.photo.frame")
        let noon = Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 24, hour: 12))!
        let archive = source.url.appending(path: Backup.defaultFileName(now: noon))
        #expect(archive.lastPathComponent == "Lifeline-2026-10-24.lifeline")
        let manifest = try Backup.export(root: source.url, appVersion: "1.0 (7)", to: archive, database: source.db)
        let bytes = try source.audioBytes()
        #expect(manifest.sessions == 2 && manifest.memories == 3 && manifest.audioFiles == 2)
        #expect(manifest.audioBytes == bytes.values.reduce(Int64(0)) { $0 + Int64($1.count) })
        #expect(manifest.schemaVersion == Migrations.currentSchemaVersion && manifest.appVersion == "1.0 (7)")
        #expect(try Backup.inspect(archive) == manifest)

        let target = FileManager.default.temporaryDirectory.appending(path: "lifeline-restore-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))   // a phone with its own, empty archive
        let documents = try docs()
        let pending = try Backup.stage(archive, root: target, appVersion: "1.0 (7)", safetyCopyDirectory: documents)
        #expect(pending.manifest == manifest && FileManager.default.fileExists(atPath: pending.safetyCopy.path))
        #expect(try Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        let restoredDB = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))
        #expect(try PromptLogRepository(restoredDB).mutedIDs() == ["v2.photo.frame"])
        let restored = ExtractionStore(restoredDB)
        #expect(try restored.sessions.listSessions().count == 2 && (try restored.memories.allMemories()).count == 3)
        let restoredDir = try AudioLocation.directory(under: target)
        #expect(try Set(restored.sessions.listSessions().map(\.audioPath)) == Set(bytes.keys))
        for (name, data) in bytes { #expect(try Data(contentsOf: restoredDir.appending(path: name)) == data) }
        #expect(try String(contentsOf: target.appending(path: "Lifeline/pauses.log"), encoding: .utf8) == "paused once\n")
        #expect(!FileManager.default.fileExists(atPath: target.appending(path: "Lifeline-restore-pending.json").path))
        #expect(try !Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents), "nothing left to apply")
    }

    @Test func exportedDatabaseMatchesTheSourceUnderConcurrentWrites() async throws {
        let source = try Root(sessions: 1, memories: 1)
        let before = try source.store.sessions.listSessions().count
        // The concurrent StoreFixtures rows all point at a.m4a. Finish that file
        // before the first insert, so every possible snapshot has playable audio.
        try BackupTone.write(to: AudioLocation.directory(under: source.url).appending(path: "a.m4a"))
        let writer = Task.detached { [sessions = source.store.sessions] in
            for _ in 0..<40 { _ = try? StoreFixtures.session(in: sessions, segments: ["more"]) }
        }
        let archive = source.url.appending(path: "during.lifeline")
        _ = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        await writer.value
        let after = try source.store.sessions.listSessions().count
        let staging = FileManager.default.temporaryDirectory.appending(path: "lifeline-check-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: staging.appending(path: "Lifeline/lifeline.sqlite"))
        let documents = try docs()
        _ = try Backup.stage(archive, root: staging, appVersion: "1.0", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: staging, safetyCopyDirectory: documents))
        let copy = try AppDatabase.open(at: staging.appending(path: "Lifeline/lifeline.sqlite"))
        let count = try SessionRepository(copy).listSessions().count
        #expect(count >= before && count <= after)
        #expect(try integrity(copy) == "ok")
    }

    @Test func newerSchemaIsRefusedOlderIsMigrated() throws {
        let source = try Root(sessions: 1, memories: 1)
        let archive = source.url.appending(path: "a.lifeline")
        _ = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        // Rewrite the manifest to claim a schema from the future.
        let future = try Backup.rewritingManifest(of: archive) { $0.schemaVersion = "v99" }
        let target = FileManager.default.temporaryDirectory.appending(path: "lifeline-t-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))
        let documents = try docs()
        #expect(throws: Backup.Error.newerSchema("v99")) { try Backup.stage(future, root: target, appVersion: "1.0", safetyCopyDirectory: documents) }

        // An archive from a v7 database restores and migrates on open.
        let oldRoot = FileManager.default.temporaryDirectory.appending(path: "lifeline-v7-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: oldRoot.appending(path: "Lifeline"), withIntermediateDirectories: true)
        var config = Configuration(); config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(path: oldRoot.appending(path: "Lifeline/lifeline.sqlite").path, configuration: config)
        try Migrations.migrator.migrate(queue, upTo: "v7")
        try queue.write { try $0.execute(sql: "insert into session (id, started_at, ended_at, audio_path, stage_log, landing_choice_made) values ('s1', '2026-10-01', '2026-10-01', 'a.m4a', '[]', 1)") }
        // A pre-photo manifest could not warn about missing media. Probe its actual files.
        let rescue = oldRoot.appending(path: "missing.lifeline")
        try Backup.export(root: oldRoot, appVersion: "0.9", to: rescue)
        let missing = try Backup.rewritingManifest(of: rescue) {
            $0.photoFiles = nil
            $0.photoBytes = nil
            $0.unreadableAudio = nil
            $0.unreadablePhotos = nil
        }
        #expect(throws: Backup.IncompleteMedia(unreadableAudio: 1, unreadablePhotos: 0)) {
            try Backup.stage(missing, root: target, appVersion: "1.0", safetyCopyDirectory: documents)
        }
        #expect(try !Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        try BackupTone.write(to: AudioLocation.directory(under: oldRoot).appending(path: "a.m4a"))
        let oldArchive = oldRoot.appending(path: "old.lifeline")
        let old = try Backup.export(root: oldRoot, appVersion: "0.9", to: oldArchive)
        #expect(old.schemaVersion == "v7" && old.sessions == 1 && old.audioFiles == 1)
        _ = try Backup.stage(oldArchive, root: target, appVersion: "1.0", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        let opened = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))
        #expect(try SessionRepository(opened).listSessions().count == 1)
        #expect(try opened.writer.read { try $0.tableExists("story") }, "migrated to the current schema on open")
    }

    @Test func applyPendingRestoreIsIdempotentAndSkipsAnIncompleteStage() throws {
        let target = try Root(sessions: 1, memories: 1)
        let staging = target.url.appending(path: "Lifeline-restore-staging")
        try FileManager.default.createDirectory(at: staging.appending(path: "audio"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: target.url.appending(path: "Lifeline-restore-pending.json"))
        #expect(try !Backup.applyPendingRestore(root: target.url, safetyCopyDirectory: try docs()), "no lifeline.sqlite in the stage: discarded")
        #expect(!FileManager.default.fileExists(atPath: staging.path) && !FileManager.default.fileExists(atPath: target.url.appending(path: "Lifeline-restore-pending.json").path))
        #expect(try target.store.sessions.listSessions().count == 1, "the original is intact")
    }

    @Test func theKeyIsNeverInTheArchive() throws {
        let source = try Root(sessions: 1, memories: 1)
        let archive = source.url.appending(path: "a.lifeline")
        _ = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        let entries = try Backup.entryNames(of: archive)
        let audio = entries.filter { $0.hasPrefix("audio/") }
        #expect(Set(entries.filter { !$0.hasPrefix("audio/") }) == ["lifeline.sqlite", "pauses.log", "manifest.json"])
        #expect(audio.count == 1 && audio.allSatisfy { $0.hasSuffix(".m4a") })
    }

    @Test func applyKeepsWhatWasWrittenAfterStaging() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let other = try Root(sessions: 2, memories: 2)
        let archive = other.url.appending(path: "other.lifeline")
        _ = try Backup.export(root: other.url, appVersion: "1.0", to: archive, database: other.db)
        let documents = try docs()
        _ = try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        // The person keeps using the app before closing it: one more recording.
        try BackupTone.write(to: AudioLocation.directory(under: phone.url).appending(path: "a.m4a"))
        _ = try StoreFixtures.session(in: phone.store.sessions, segments: ["told after Replace was tapped"])
        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        let copies = try archives(in: documents)
        #expect(copies.count == 2, "the stage-time copy and the launch-time copy of what the phone held: \(copies.map(\.lastPathComponent))")
        let late = try copies.map { try Backup.inspect($0) }.max { $0.sessions < $1.sessions }
        #expect(late?.sessions == 2 && late?.audioFiles == 2, "the recording made after Replace is in the launch-time copy")
        let restored = ExtractionStore(try AppDatabase.open(at: phone.url.appending(path: "Lifeline/lifeline.sqlite")))
        #expect(try restored.sessions.listSessions().count == 2 && (try restored.memories.allMemories()).count == 2)
        #expect(!FileManager.default.fileExists(atPath: phone.url.appending(path: "Lifeline-replaced").path), "the replaced archive is zipped into Documents, then gone")
    }

    @Test func safetyCopiesNeverOverwrite() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let archive = phone.url.appending(path: "self.lifeline")
        _ = try Backup.export(root: phone.url, appVersion: "1.0", to: archive, database: phone.db)
        let documents = try docs()
        let first = try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        let second = try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        let made = try archives(in: documents)
        #expect(first.safetyCopy != second.safetyCopy && made.count == 2)
        #expect(first.safetyCopy.lastPathComponent.hasPrefix("Lifeline-before-restore-"))
    }

    @Test func parallelStagesIntoOneFolderEachKeepTheirOwnCopy() async throws {
        // Restores in the same second (parallel tests, or a second tap) once picked the same name and
        // shared one partial file, and one move failed with "no such file".
        let documents = try docs()
        let copies = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let phone = try Root(sessions: 1, memories: 1)
                    let archive = phone.url.appending(path: "self.lifeline")
                    _ = try Backup.export(root: phone.url, appVersion: "1.0", to: archive, database: phone.db)
                    return try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents).safetyCopy
                }
            }
            return try await group.reduce(into: [URL]()) { $0.append($1) }
        }
        #expect(Set(copies).count == 8)
        for copy in copies { #expect(try Backup.inspect(copy).sessions == 1, Comment(rawValue: copy.lastPathComponent)) }
        let names = try FileManager.default.contentsOfDirectory(atPath: documents.path)
        #expect(names.count == 8 && !names.contains { $0.hasSuffix(".partial") }, "no partial file or empty placeholder is left: \(names)")
    }

    @Test func aBrokenDatabaseCannotOverwriteAnExportOrProduceASafetyCopy() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let archive = phone.url.appending(path: "complete.lifeline")
        try Backup.export(root: phone.url, appVersion: "1.0", to: archive, database: phone.db)
        let original = try Data(contentsOf: archive)
        let audio = try phone.audioBytes()
        let documents = try docs()
        try breakPhotoReference(in: AudioLocation.rootDirectory(under: phone.url))

        #expect(throws: BackupValidation.Failure.invalidDatabase) {
            try Backup.export(root: phone.url, appVersion: "1.0", to: archive, database: phone.db)
        }
        #expect(try Data(contentsOf: archive) == original)
        #expect(throws: BackupValidation.Failure.invalidDatabase) {
            try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        }
        let fm = FileManager.default
        #expect(try fm.contentsOfDirectory(atPath: documents.path).isEmpty)
        #expect(!fm.fileExists(atPath: phone.url.appending(path: Backup.markerName).path))
        #expect(!fm.fileExists(atPath: phone.url.appending(path: Backup.stagingName).path))
        #expect(try phone.audioBytes() == audio)
    }

    @Test func anEarlierStageWithABrokenDatabaseDoesNotDisplaceTheCurrentLibrary() throws {
        let (phone, documents) = try stagedRestore()
        let before = try archives(in: documents)
        let audio = try phone.audioBytes()
        try breakPhotoReference(in: phone.url.appending(path: Backup.stagingName))
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try phone.audioBytes() == audio)
        #expect(try archives(in: documents) == before)
        #expect(!FileManager.default.fileExists(atPath: phone.url.appending(path: Backup.markerName).path))
    }

    @Test func aMissingStagedPhotoLeavesTheCurrentLibraryInPlace() throws {
        let (phone, documents) = try stagedRestore()
        let before = try archives(in: documents)
        let audio = try phone.audioBytes()
        let fm = FileManager.default
        let staging = phone.url.appending(path: Backup.stagingName)
        let folder = staging.appending(path: Backup.photosDirectory)
        let photo = try #require(try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "jpg" })
        try fm.removeItem(at: photo)

        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try phone.audioBytes() == audio)
        #expect(try archives(in: documents) == before)
        #expect(!fm.fileExists(atPath: phone.url.appending(path: Backup.markerName).path))
        #expect(!fm.fileExists(atPath: staging.path))
    }

    @Test func unreadableStagedAudioWithTheExpectedSizePreventsTheSwap() throws {
        let (phone, documents) = try stagedRestore()
        let original = try phone.audioBytes()
        let folder = phone.url.appending(path: Backup.stagingName).appending(path: Backup.audioDirectory)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let recording = try #require(files.first { $0.pathExtension == "m4a" })
        let bytes = try Data(contentsOf: recording).count
        try Data(count: bytes).write(to: recording)

        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try phone.audioBytes() == original)
    }

    @Test func aBrokenReplacedDatabaseKeepsItsOriginalFilesAcrossLaunches() throws {
        let (phone, documents) = try stagedRestore()
        let before = try archives(in: documents)
        let (name, audio) = try #require(try phone.audioBytes().first)
        // A change after staging makes the launch-time safety copy impossible.
        try breakPhotoReference(in: AudioLocation.rootDirectory(under: phone.url))
        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        let aside = phone.url.appending(path: Backup.replacedName)
        #expect(FileManager.default.fileExists(atPath: aside.appending(path: Backup.databaseName).path))
        #expect(try Data(contentsOf: aside.appending(path: "audio/\(name)")) == audio)
        #expect(try archives(in: documents) == before)
    }

    @Test func anIncompleteCurrentArchiveStopsRestoreBeforeTheSafetyCopyOrMarker() throws {
        let phone = try Root(sessions: 1, memories: 1, photos: 1)
        let archive = phone.url.appending(path: "complete.lifeline")
        try Backup.export(root: phone.url, appVersion: "1.0", to: archive, database: phone.db)
        let documents = try docs()
        let fm = FileManager.default
        let audio = try phone.audioBytes()
        let name = try #require(phone.photoFileNames().first)
        try fm.removeItem(at: PhotoLocation.path(under: phone.url).appending(path: name))

        let failure = Backup.IncompleteMedia(unreadableAudio: 0, unreadablePhotos: 1, source: .currentArchive)
        #expect(throws: failure) {
            try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        }
        #expect(failure.localizedDescription.contains("1 photo in your current archive"))
        #expect(try fm.contentsOfDirectory(atPath: documents.path).isEmpty)
        #expect(!fm.fileExists(atPath: phone.url.appending(path: Backup.markerName).path))
        #expect(!fm.fileExists(atPath: phone.url.appending(path: Backup.stagingName).path))
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try phone.audioBytes() == audio)
    }

    @Test func anIncompleteReplacedArchiveWaitsWithoutWritingRescueCopiesOnEveryLaunch() throws {
        let (phone, documents) = try stagedRestore()
        let fm = FileManager.default
        let before = try fm.contentsOfDirectory(atPath: documents.path)
        let (name, bytes) = try #require(try phone.audioBytes().first)
        let damaged = Data("interrupted recording".utf8)
        try damaged.write(to: AudioLocation.directory(under: phone.url).appending(path: name))

        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        let aside = phone.url.appending(path: Backup.replacedName)
        let audio = aside.appending(path: "audio/\(name)")
        #expect(try Data(contentsOf: audio) == damaged)
        #expect(fm.fileExists(atPath: aside.appending(path: Backup.databaseName).path))
        #expect(try fm.contentsOfDirectory(atPath: documents.path) == before)

        // Once a complete copy is possible, the next launch saves it and frees the folder.
        try bytes.write(to: audio)
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        let saved = try #require(try archives(in: documents).first { $0.lastPathComponent.hasPrefix("Lifeline-replaced-") })
        #expect(try Backup.entryNames(of: saved).contains("audio/\(name)"))
        #expect(try Backup.inspect(saved).unreadableAudio == nil)
        #expect(!fm.fileExists(atPath: aside.path))
    }

    @Test func aMissingReplacedDatabaseDoesNotEraseTheRemainingMedia() throws {
        let phone = try Root(sessions: 0, memories: 0)
        let documents = try docs()
        let folder = phone.url.appending(path: "\(Backup.replacedName)/audio")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appending(path: "a.m4a")
        try BackupTone.write(to: audio)
        let original = try Data(contentsOf: audio)
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try Data(contentsOf: audio) == original)
        #expect(try archives(in: documents).isEmpty)
    }

    @Test func aFailedStageReleasesTheNameItReserved() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let archive = phone.url.appending(path: "self.lifeline")
        _ = try Backup.export(root: phone.url, appVersion: "1.0", to: archive, database: phone.db)
        let documents = try docs()
        // The phone's own database is gone after the unzip check: the safety export fails.
        try FileManager.default.removeItem(at: phone.url.appending(path: "Lifeline"))
        #expect(throws: (any Error).self) { try Backup.stage(archive, root: phone.url, appVersion: "1.0", safetyCopyDirectory: documents) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: documents.path).isEmpty, "no empty placeholder and no partial file")
    }

    @Test func applyRecoversFromAHalfSwap() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let other = try Root(sessions: 3, memories: 1)
        let archive = other.url.appending(path: "other.lifeline")
        _ = try Backup.export(root: other.url, appVersion: "1.0", to: archive, database: other.db)
        let documents = try docs()
        _ = try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        // A crash after the old archive was moved aside and before the stage moved in.
        let fm = FileManager.default
        try fm.moveItem(at: phone.url.appending(path: "Lifeline"), to: phone.url.appending(path: "Lifeline-replaced"))
        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        let restored = ExtractionStore(try AppDatabase.open(at: phone.url.appending(path: "Lifeline/lifeline.sqlite")))
        #expect(try restored.sessions.listSessions().count == 3)
        #expect(try archives(in: documents).count == 2, "the moved-aside archive was still saved to Documents")
        #expect(!fm.fileExists(atPath: phone.url.appending(path: "Lifeline-replaced").path))
        // A crash after the stage moved in and before the marker went: the next launch only tidies.
        try Data("{}".utf8).write(to: phone.url.appending(path: "Lifeline-restore-pending.json"))
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try ExtractionStore(try AppDatabase.open(at: phone.url.appending(path: "Lifeline/lifeline.sqlite"))).sessions.listSessions().count == 3)
    }

    @Test func exportThroughASecondConnectionIsConsistentWhileTheAppWrites() async throws {
        let source = try Root(sessions: 1, memories: 1)
        try BackupTone.write(to: AudioLocation.directory(under: source.url).appending(path: "a.m4a"))
        let started = LogCollector(), stop = LogCollector()
        let writer = Task.detached { [sessions = source.store.sessions] in
            var n = 0
            while stop.all.isEmpty && n < 2_000 { _ = try? StoreFixtures.session(in: sessions, segments: ["more"]); n += 1; if n == 3 { started.append("go") } }
            return n
        }
        while started.all.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let archive = source.url.appending(path: "during.lifeline")
        _ = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: nil)   // the app's own path: no shared connection
        #expect(stop.all.isEmpty && !writer.isCancelled, "the writer was still going when the export finished")
        stop.append("stop")
        let total = await writer.value
        let staging = FileManager.default.temporaryDirectory.appending(path: "lifeline-check-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: staging.appending(path: "Lifeline/lifeline.sqlite"))
        let documents = try docs()
        _ = try Backup.stage(archive, root: staging, appVersion: "1.0", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: staging, safetyCopyDirectory: documents))
        let copy = try AppDatabase.open(at: staging.appending(path: "Lifeline/lifeline.sqlite"))
        let count = try SessionRepository(copy).listSessions().count
        #expect(count >= 4 && count <= total + 1)
        #expect(try integrity(copy) == "ok")
    }

    @Test func applyOpensTheAppEvenWhenTheReplacedCopyCannotBeWritten() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let other = try Root(sessions: 2, memories: 1)
        let archive = other.url.appending(path: "other.lifeline")
        _ = try Backup.export(root: other.url, appVersion: "1.0", to: archive, database: other.db)
        let documents = try docs()
        _ = try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        // Documents cannot take the copy (a file sits where the directory should be): the restore still applies.
        let blocked = FileManager.default.temporaryDirectory.appending(path: "blocked-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocked)
        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: blocked))
        #expect(try ExtractionStore(try AppDatabase.open(at: phone.url.appending(path: "Lifeline/lifeline.sqlite"))).sessions.listSessions().count == 2)
        #expect(FileManager.default.fileExists(atPath: phone.url.appending(path: "Lifeline-replaced/lifeline.sqlite").path), "the old archive waits for a launch that can save it")
        // The next launch, with room: the old archive is saved and the folder goes.
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try archives(in: documents).count == 2 && !FileManager.default.fileExists(atPath: phone.url.appending(path: "Lifeline-replaced").path))
    }

    @Test func aSecondRestoreOpensTheAppWhenTheFirstReplacedCopyIsStillWaiting() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let documents = try docs()
        let blocked = FileManager.default.temporaryDirectory.appending(path: "blocked-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocked)
        // Two restores in a row on a phone too full to save the replaced archive.
        for sessions in [2, 3] {
            let other = try Root(sessions: sessions, memories: 1)
            let archive = other.url.appending(path: "other.lifeline")
            _ = try Backup.export(root: other.url, appVersion: "1.0", to: archive, database: other.db)
            let current = try AppDatabase.open(at: phone.url.appending(path: "Lifeline/lifeline.sqlite"))
            _ = try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: current, safetyCopyDirectory: documents)
            #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: blocked), "the app opens, restore \(sessions)")
        }
        #expect(try ExtractionStore(try AppDatabase.open(at: phone.url.appending(path: "Lifeline/lifeline.sqlite"))).sessions.listSessions().count == 3)
        let fm = FileManager.default
        let aside = try fm.contentsOfDirectory(atPath: phone.url.path).filter { $0.hasPrefix("Lifeline-replaced") }
        #expect(aside.count == 2, "both replaced archives wait on the phone")
        #expect(!fm.fileExists(atPath: phone.url.appending(path: "Lifeline-restore-pending.json").path))
        // The next launch with room saves both and removes both folders.
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(try fm.contentsOfDirectory(atPath: phone.url.path).filter { $0.hasPrefix("Lifeline-replaced") }.isEmpty)
        #expect(try archives(in: documents).count == 4, "two safety copies from staging, two replaced archives")
    }

    @Test func aFailedSecondStageLeavesNoRestorePending() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let documents = try docs()
        let first = try Root(sessions: 2, memories: 1), second = try Root(sessions: 3, memories: 1)
        let a = first.url.appending(path: "a.lifeline"), b = second.url.appending(path: "b.lifeline")
        _ = try Backup.export(root: first.url, appVersion: "1.0", to: a, database: first.db)
        _ = try Backup.export(root: second.url, appVersion: "1.0", to: b, database: second.db)
        _ = try Backup.stage(a, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        // The person picks another copy before relaunching, and that stage fails after the unzip.
        let blocked = FileManager.default.temporaryDirectory.appending(path: "blocked-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocked)
        #expect(throws: (any Error).self) {
            try Backup.stage(b, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: blocked)
        }
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: phone.url.appending(path: "Lifeline-restore-pending.json").path), "no marker points at the failed copy")
        #expect(try !Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents), "the next launch applies nothing")
        #expect(try phone.store.sessions.listSessions().count == 1, "the phone keeps its own archive")
    }

    @Test func launchRemovesExportsLeftInTheTemporaryFolder() throws {
        let tmp = try docs()
        for name in ["Lifeline-2026-10-24.lifeline", "Lifeline-2026-10-23.lifeline", "restore-1.lifeline", "notes.txt"] {
            try Data("x".utf8).write(to: tmp.appending(path: name))
        }
        let work = tmp.appending(path: "lifeline-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: work.appending(path: "unfinished.partial"))
        try Data("x".utf8).write(to: tmp.appending(path: "lifeline-export-notes.txt"))
        #expect(Backup.removeTemporaryExports(in: tmp) == 3)
        #expect(try FileManager.default.contentsOfDirectory(atPath: tmp.path).sorted() == ["lifeline-export-notes.txt", "notes.txt", "restore-1.lifeline"])
    }

    @Test func launchRemovesOnlyAbandonedRestoreFiles() throws {
        let tmp = try docs()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: tmp) }
        let id = UUID().uuidString
        let kept = ["restore-notes.lifeline", "restore-\(id).zip", "restore-\(id).lifeline.bak"]
        for name in kept + ["restore-\(id).lifeline"] {
            try Data("archive".utf8).write(to: tmp.appending(path: name))
        }
        let folder = "restore-\(UUID().uuidString).lifeline"
        try fm.createDirectory(at: tmp.appending(path: folder), withIntermediateDirectories: false)
        #expect(Backup.removeTemporaryExports(in: tmp) == 1)
        #expect(try fm.contentsOfDirectory(atPath: tmp.path).sorted() == (kept + [folder]).sorted())
    }

    @Test func rejectedAndCancelledRestoreCopiesAreDiscarded() throws {
        let tmp = try docs()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: tmp) }
        let original = tmp.appending(path: "picked.lifeline")
        try Data("invalid".utf8).write(to: original)
        #expect(throws: Backup.Error.notAnArchive) { try Backup.RestoreSelection(copying: original, in: tmp) }
        #expect(try fm.contentsOfDirectory(atPath: tmp.path) == [original.lastPathComponent])
        #expect(try Data(contentsOf: original) == Data("invalid".utf8))

        let source = try Root(sessions: 1, memories: 1)
        let manifest = try Backup.export(root: source.url, appVersion: "1.0", to: original, database: source.db)
        var selection: Backup.RestoreSelection? = try Backup.RestoreSelection(copying: original, in: tmp)
        #expect(selection?.manifest == manifest)
        #expect(try archives(in: tmp).count == 2)
        selection = nil
        #expect(try fm.contentsOfDirectory(atPath: tmp.path) == [original.lastPathComponent])
        #expect(try Backup.inspect(original) == manifest)
    }

    @Test func confirmingRestoreKeepsTheSelectedCopyThroughStaging() throws {
        let tmp = try docs()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let source = try Root(sessions: 1, memories: 1)
        let original = tmp.appending(path: "picked.lifeline")
        try Backup.export(root: source.url, appVersion: "1.0", to: original, database: source.db)
        let phone = try Root()
        let documents = try docs()
        var selection: Backup.RestoreSelection? = try Backup.RestoreSelection(copying: original, in: tmp)
        try FileManager.default.removeItem(at: original)
        try selection?.stage(root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        selection = nil
        #expect(try archives(in: tmp).isEmpty)
        #expect(try archives(in: documents).count == 1)
        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
    }

    @Test func onlySavingToFilesUpdatesTheExportReceipt() throws {
        let phone = try Root()
        let fm = FileManager.default
        let archive = try BackupExport(root: phone.url, appVersion: "1.0", database: phone.db)
        #expect(BackupExport.lastReceipt(under: phone.url) == nil)
        let saved = try docs().appending(path: archive.file.lastPathComponent)
        try fm.copyItem(at: archive.file, to: saved)
        let now = Date(timeIntervalSince1970: 100)
        let receipt = try #require(try archive.finish(.success(saved), at: now))
        #expect(receipt.at == now)
        let size = try Data(contentsOf: saved).count
        #expect(receipt.bytes == Int64(size))
        #expect(BackupExport.lastReceipt(under: phone.url) == receipt)
        #expect(!fm.fileExists(atPath: archive.file.path))
        #expect(try Backup.inspect(saved).sessions == 2)

        let cancelled = try BackupExport(root: phone.url, appVersion: "1.0", database: phone.db)
        let failed = try BackupExport(root: phone.url, appVersion: "1.0", database: phone.db)
        #expect(cancelled.file != failed.file)
        #expect(try cancelled.finish(nil) == nil)
        #expect(BackupExport.lastReceipt(under: phone.url) == receipt)
        #expect(!fm.fileExists(atPath: cancelled.file.path))
        #expect(fm.fileExists(atPath: failed.file.path))
        #expect(throws: CocoaError.self) { try failed.finish(.failure(CocoaError(.fileWriteOutOfSpace))) }
        #expect(BackupExport.lastReceipt(under: phone.url) == receipt)
        #expect(!fm.fileExists(atPath: failed.file.path))
        #expect(fm.fileExists(atPath: saved.path))
    }

    @Test func theExportReceiptIsLocalToTheCurrentArchive() throws {
        let phone = try Root()
        let documents = try docs()
        let archive = try BackupExport(root: phone.url, appVersion: "1.0", database: phone.db)
        let saved = documents.appending(path: archive.file.lastPathComponent)
        try FileManager.default.copyItem(at: archive.file, to: saved)
        _ = try archive.finish(.success(saved))
        let pending = try Backup.stage(saved, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        #expect(try !Backup.entryNames(of: pending.safetyCopy).contains(BackupExport.receiptName))
        #expect(BackupExport.lastReceipt(under: phone.url) != nil)
        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        #expect(BackupExport.lastReceipt(under: phone.url) == nil)
    }

    @Test func closingSettingsWithoutPresentingFilesDiscardsTheTemporaryCopy() throws {
        let phone = try Root()
        var pending: BackupExport? = try BackupExport(root: phone.url, appVersion: "1.0", database: phone.db)
        let file = try #require(pending?.file)
        #expect(FileManager.default.fileExists(atPath: file.path))
        pending = nil
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(BackupExport.lastReceipt(under: phone.url) == nil)
    }

    @Test func copiesWrittenToDocumentsStayOutOfCloudBackup() throws {
        let phone = try Root(sessions: 1, memories: 1)
        let archive = phone.url.appending(path: "self.lifeline")
        _ = try Backup.export(root: phone.url, appVersion: "1.0", to: archive, database: phone.db)
        let documents = try docs()
        let pending = try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        #expect(try pending.safetyCopy.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "the safety copy never rides the phone's cloud backup")
        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        for copy in try archives(in: documents) {
            #expect(try copy.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, Comment(rawValue: copy.lastPathComponent))
        }
        #expect(try archive.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "every archive the app writes")
    }

    @Test func aTurnSurvivesBackupAndRestore() throws {
        let source = try Root(sessions: 1, memories: 1)
        let session = try #require(try source.store.sessions.listSessions().first).id
        let turns = InterviewerTurnRepository(source.db)
        let spoken = InterviewerTurn(id: .init(), sessionID: session, kind: .wrapUp, source: .fixed, text: "We can leave it here, or carry on.",
                                     startMs: 4_000, endMs: 6_500, interrupted: true)
        try turns.insert(spoken)
        let archive = source.url.appending(path: "turns.lifeline")
        _ = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)

        let target = FileManager.default.temporaryDirectory.appending(path: "lifeline-restore-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))
        let documents = try docs()
        _ = try Backup.stage(archive, root: target, appVersion: "1.0", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        let restored = InterviewerTurnRepository(try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite")))
        #expect(try restored.turns(in: session) == [spoken])
    }

    /// M10: a link's origin and a person's guess flag (v15) ride along with the whole file.
    @Test func aLinkOriginAndAGuessFlagSurviveBackupAndRestore() throws {
        let source = try Root(sessions: 1, memories: 1)
        let memory = MemoryID(rawValue: try #require(try source.db.writer.read { try String.fetchOne($0, sql: "select id from memory") }))
        let tomas = try source.store.people.insertPerson(displayName: "Tomas")
        try source.db.writer.write { try $0.execute(sql: "update person set created_by_guess = 1, name_origin = 'said' where id = ?", arguments: [tomas.id.rawValue]) }
        try source.store.entities.link(memory, tomas.entityID, relation: .mention, roleText: "Tomas", origin: .assumed)
        let archive = source.url.appending(path: "people.lifeline")
        _ = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)

        let target = FileManager.default.temporaryDirectory.appending(path: "lifeline-restore-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))
        let documents = try docs()
        _ = try Backup.stage(archive, root: target, appVersion: "1.0", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        let restored = ExtractionStore(try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite")))
        let person = try #require(try restored.people.person(id: tomas.id))
        #expect(person.createdByGuess && person.nameOrigin == .said)
        #expect(try restored.entities.links(of: memory).filter { $0.entity.id == tomas.entityID }.map(\.link.origin) == [.assumed])
    }

    /// v16: a link a story made, a page the owner took the photo off, and a story's "Done" ride along with the whole file.
    @Test func aStoryLinkAndADeclineSurviveBackupAndRestore() throws {
        let source = try Root(sessions: 1, memories: 1, photos: 1)
        let maya = try #require(source.maya)
        let photo = try #require(try source.store.photos.photos(of: .entity(maya.id)).first).photo
        let dad = try source.store.entities.insert(type: .person, title: "Dad")
        let grandpa = try source.store.entities.insert(type: .person, title: "Grandpa")
        try source.db.writer.write { _ = try PhotoRepository.link(photo.id, to: .entity(dad.id), origin: .story, in: $0) }
        try source.store.photos.link(photo.id, to: .entity(grandpa.id))
        _ = try source.store.photos.unlink(photo.id, from: .entity(grandpa.id))
        var session = try #require(try source.store.sessions.listSessions().first)
        session.photoPagesDone = true
        try source.store.sessions.update(session)
        let archive = source.url.appending(path: "pages.lifeline")
        _ = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)

        let target = FileManager.default.temporaryDirectory.appending(path: "lifeline-restore-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))
        let documents = try docs()
        _ = try Backup.stage(archive, root: target, appVersion: "1.0", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        let restored = ExtractionStore(try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite")))
        #expect(try restored.photos.storyPages(of: photo.id) == [dad.id])
        #expect(try restored.photos.isDeclined(photo.id, on: grandpa.id))
        #expect(try !restored.photos.isDeclined(photo.id, on: maya.id))
        #expect(try restored.sessions.fetch(session.id)?.photoPagesDone == true)
    }

    @Test func exportCarriesThePhotosAndCountsThem() throws {
        let source = try Root(sessions: 1, memories: 1, photos: 2)
        let archive = source.url.appending(path: "photos.lifeline")
        let manifest = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        #expect(manifest.photoFiles == 2 && manifest.photoBytes == source.photoBytes())
        #expect(try Backup.entryNames(of: archive).filter { $0.hasPrefix("photos/") }.sorted() == source.photoFileNames().map { "photos/\($0)" })
        #expect(try Backup.inspect(archive) == manifest)

        // No photos: the fields are present and zero, and the folder is not in the archive.
        let bare = try Root(sessions: 1, memories: 1)
        let none = try Backup.export(root: bare.url, appVersion: "1.0", to: bare.url.appending(path: "bare.lifeline"), database: bare.db)
        #expect(none.photoFiles == 0 && none.photoBytes == 0)
    }

    @Test func aRestorePutsThePhotosBack() throws {
        let source = try Root(sessions: 1, memories: 1, photos: 2)
        let maya = try #require(source.maya)
        let archive = source.url.appending(path: "photos.lifeline")
        try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        let target = FileManager.default.temporaryDirectory.appending(path: "lifeline-restore-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))
        let documents = try docs()
        _ = try Backup.stage(archive, root: target, appVersion: "1.0", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        let restored = ExtractionStore(try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite")))
        let targetPhotos = PhotoLocation.path(under: target)
        #expect(try restored.photos.photos(of: .entity(maya.id)).count == 2)
        for (name, data) in try source.photoData() { #expect(try Data(contentsOf: targetPhotos.appending(path: name)) == data) }
        #expect(try targetPhotos.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try PhotoLibrary.sweep(root: target, photos: restored.photos) == .init(rows: 0, files: 0), "the restore leaves nothing to sweep")
    }

    @Test func aManifestWithoutPhotoFieldsStillReads() throws {
        let source = try Root(sessions: 1, memories: 1, photos: 1)
        let archive = source.url.appending(path: "a.lifeline")
        _ = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        let old = try Backup.rewritingManifest(of: archive) { $0.photoFiles = nil; $0.photoBytes = nil }
        #expect(try Backup.inspect(old).photoFiles == nil)
        // What an M6 build wrote: no photo keys at all.
        let m6 = #"{"appVersion":"0.9","audioBytes":10,"audioFiles":1,"createdAt":"2026-10-24T12:00:00Z","memories":1,"schemaVersion":"v8","sessions":1}"#
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BackupManifest.self, from: Data(m6.utf8))
        #expect(decoded.photoFiles == nil && decoded.photoBytes == nil && decoded.sessions == 1)
        // A nil field is left out of the JSON, not written as null.
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let json = try #require(String(data: try encoder.encode(decoded), encoding: .utf8))
        #expect(!json.contains("photo"))
    }

    @Test func aV12ArchiveRestoresAndMigrates() throws {
        // A database migrated only to v12 (before photos), one session, the entity "Maya", no photos folder.
        let oldRoot = FileManager.default.temporaryDirectory.appending(path: "lifeline-v12-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: oldRoot.appending(path: "Lifeline"), withIntermediateDirectories: true)
        var config = Configuration(); config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(path: oldRoot.appending(path: "Lifeline/lifeline.sqlite").path, configuration: config)
        try Migrations.migrator.migrate(queue, upTo: "v12")
        try BackupTone.write(to: AudioLocation.directory(under: oldRoot).appending(path: "a.m4a"))
        try queue.write { try $0.execute(sql: "insert into session (id, started_at, ended_at, audio_path, stage_log, landing_choice_made) values ('s1', '2026-10-01', '2026-10-01', 'a.m4a', '[]', 1)") }
        let written = try Backup.export(root: oldRoot, appVersion: "0.9", to: oldRoot.appending(path: "old.lifeline"))
        // As a v12 build wrote it: no photo fields.
        let oldArchive = try Backup.rewritingManifest(of: oldRoot.appending(path: "old.lifeline")) { $0.photoFiles = nil; $0.photoBytes = nil }
        #expect(try Backup.inspect(oldArchive).schemaVersion == "v12" && written.sessions == 1)
        #expect(try Backup.entryNames(of: oldArchive).allSatisfy { !$0.hasPrefix("photos/") })

        let target = try Root(sessions: 1, memories: 1, photos: 1)
        let documents = try docs()
        _ = try Backup.stage(oldArchive, root: target.url, appVersion: "1.0", database: target.db, safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target.url, safetyCopyDirectory: documents))
        let opened = try AppDatabase.open(at: target.url.appending(path: "Lifeline/lifeline.sqlite"))
        #expect(try opened.writer.read { try $0.tableExists("photo") && $0.tableExists("photo_link") }, "migrated on open")
        #expect(try ExtractionStore(opened).photos.fileNames().isEmpty)
        // `path`, not `directory`: the restore itself must have made the folder and excluded it.
        #expect(try PhotoLocation.path(under: target.url).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try SessionRepository(opened).listSessions().count == 1)
    }

    // MARK: Photo story: a session is a home for its photo

    /// Exports `source`, restores the copy into a new root and opens it, as the next launch does.
    private func exportAndRestore(_ source: Root) throws -> (root: URL, store: ExtractionStore) {
        let archive = source.url.appending(path: "story.lifeline")
        try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        let target = FileManager.default.temporaryDirectory.appending(path: "lifeline-restore-\(UUID().uuidString)")
        _ = try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))
        let documents = try docs()
        _ = try Backup.stage(archive, root: target, appVersion: "1.0", safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target, safetyCopyDirectory: documents))
        return (target, ExtractionStore(try AppDatabase.open(at: target.appending(path: "Lifeline/lifeline.sqlite"))))
    }

    @Test func aStoryOnlyPhotoSurvivesExportAndRestore() throws {
        let source = try Root(sessions: 1, memories: 1)
        let (photo, session) = try source.storyPhoto(rgb: 0x405060)
        // What Settings does before a copy is made: the session holds the photo, so the sweep keeps it.
        #expect(try PhotoLibrary.sweep(root: source.url, photos: source.store.photos) == .init(rows: 0, files: 0))
        let data = try source.photoData()
        let (target, restored) = try exportAndRestore(source)
        #expect(try restored.photos.subjectPhoto(of: session)?.id == photo.id, "the session still points at its photo")
        #expect(try Data(contentsOf: PhotoLocation.path(under: target).appending(path: photo.fileName)) == data[photo.fileName])
        // What the next launch does.
        #expect(try PhotoLibrary.sweep(root: target, photos: restored.photos) == .init(rows: 0, files: 0), "the restore leaves nothing to sweep")
        #expect(try PhotoStoryReader(store: restored).card(for: session)?.photo.id == photo.id, "the session's page shows the card")
    }

    @Test func missingStoryPhotoPermitsRescueExportButCannotReplaceTheCurrentLibrary() throws {
        let source = try Root(sessions: 1, memories: 1)
        let (photo, session) = try source.storyPhoto(rgb: 0x506070)
        try FileManager.default.removeItem(at: PhotoLocation.path(under: source.url).appending(path: photo.fileName))
        // A later pick can repair the source. The sweep must keep its row and pointer.
        #expect(try PhotoLibrary.sweep(root: source.url, photos: source.store.photos) == .init(rows: 0, files: 0))
        #expect(try source.store.photos.subjectPhoto(of: session)?.id == photo.id)
        let archive = source.url.appending(path: "rescue.lifeline")
        let rescue = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        #expect(try Backup.inspect(archive) == rescue)
        #expect(rescue.photoFiles == 0 && rescue.audioFiles == 1 && rescue.sessions == 1)
        #expect(rescue.unreadableAudio == 0 && rescue.unreadablePhotos == 1)

        let target = try Root(sessions: 2, memories: 2, photos: 1)
        let sessions = try target.store.sessions.listSessions()
        let memories = try target.store.memories.allMemories()
        let audio = try target.audioBytes()
        let photos = try target.photoData()
        let documents = try docs()
        #expect(throws: Backup.IncompleteMedia(unreadableAudio: 0, unreadablePhotos: 1)) {
            try Backup.stage(archive, root: target.url, appVersion: "1.0", database: target.db, safetyCopyDirectory: documents)
        }
        #expect(!FileManager.default.fileExists(atPath: target.url.appending(path: Backup.stagingName).path))
        #expect(!FileManager.default.fileExists(atPath: target.url.appending(path: Backup.markerName).path))
        #expect(try archives(in: documents).isEmpty)
        #expect(try !Backup.applyPendingRestore(root: target.url, safetyCopyDirectory: documents))
        #expect(try target.store.sessions.listSessions() == sessions)
        #expect(try target.store.memories.allMemories() == memories)
        #expect(try target.audioBytes() == audio)
        #expect(try target.photoData() == photos)
    }

    @Test func aV13ArchiveRestoresAndMigrates() throws {
        // A database migrated only to v13 (photos, no session pointer), one session, one photo on a page.
        let oldRoot = FileManager.default.temporaryDirectory.appending(path: "lifeline-v13-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: oldRoot.appending(path: "Lifeline"), withIntermediateDirectories: true)
        var config = Configuration(); config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(path: oldRoot.appending(path: "Lifeline/lifeline.sqlite").path, configuration: config)
        try Migrations.migrator.migrate(queue, upTo: "v13")
        try BackupTone.write(to: AudioLocation.directory(under: oldRoot).appending(path: "a.m4a"))
        try queue.write { db in
            try db.execute(sql: "insert into session (id, started_at, ended_at, audio_path, stage_log, landing_choice_made) values ('s1', '2026-10-01', '2026-10-01', 'a.m4a', '[]', 1)")
            try db.execute(sql: "insert into entity (id, type, title, created_at) values ('e1', 'person', 'Maya', '2026-10-01')")
            try db.execute(sql: "insert into photo (id, file_name, sha256, pixel_width, pixel_height, added_at) values ('p1', 'p1.jpg', 'hash-p1', 400, 300, '2026-10-01')")
            try db.execute(sql: "insert into photo_link (photo_id, entity_id, role, sort_order) values ('p1', 'e1', 'cover', 0)")
        }
        let photos = PhotoLocation.path(under: oldRoot)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try GeneratedPhoto.write(to: photos.appending(path: "p1.jpg"), width: 400, height: 300, rgb: 0x203040)
        let oldArchive = oldRoot.appending(path: "old.lifeline")
        _ = try Backup.export(root: oldRoot, appVersion: "1.0", to: oldArchive)
        #expect(try Backup.inspect(oldArchive).schemaVersion == "v13")

        let target = try Root(sessions: 1, memories: 1)
        let documents = try docs()
        _ = try Backup.stage(oldArchive, root: target.url, appVersion: "1.0", database: target.db, safetyCopyDirectory: documents)
        #expect(try Backup.applyPendingRestore(root: target.url, safetyCopyDirectory: documents))
        let opened = try AppDatabase.open(at: target.url.appending(path: "Lifeline/lifeline.sqlite"))
        let pointer = try opened.writer.read { db in
            try Row.fetchOne(db, sql: "select subject_photo_id from session where id = 's1'")
        }
        #expect(pointer != nil, "migrated on open: the column is there")
        #expect(pointer?["subject_photo_id"] as String? == nil, "an old session is about no photo")
        let restored = ExtractionStore(opened)
        #expect(try restored.photos.photos(of: .entity(EntityID(rawValue: "e1"))).map(\.id) == [PhotoID(rawValue: "p1")])
        #expect(try PhotoLibrary.sweep(root: target.url, photos: restored.photos) == .init(rows: 0, files: 0))
        #expect(try PhotoStoryReader(store: restored).card(for: SessionID(rawValue: "s1")) == nil)
    }

    @Test func theSafetyCopyKeepsThePhonesPhotos() throws {
        let phone = try Root(sessions: 1, memories: 1, photos: 1)
        let other = try Root(sessions: 1, memories: 1)
        let otherArchive = other.url.appending(path: "other.lifeline")
        _ = try Backup.export(root: other.url, appVersion: "1.0", to: otherArchive, database: other.db)
        let documents = try docs()
        let pending = try Backup.stage(otherArchive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        #expect(try Backup.entryNames(of: pending.safetyCopy).contains("photos/\(phone.photoFileNames()[0])"))
        #expect(try Backup.inspect(pending.safetyCopy).photoFiles == 1)
    }

    @Test func theReplacedArchiveKeepsPhotosAddedAfterStaging() throws {
        let phone = try Root(sessions: 1, memories: 1, photos: 1)
        let other = try Root(sessions: 2, memories: 2)
        let archive = other.url.appending(path: "other.lifeline")
        _ = try Backup.export(root: other.url, appVersion: "1.0", to: archive, database: other.db)
        let documents = try docs()
        _ = try Backup.stage(archive, root: phone.url, appVersion: "1.0", database: phone.db, safetyCopyDirectory: documents)
        // The person keeps using the app before closing it: one more photo.
        let before = Set(phone.photoFileNames())
        try phone.addPhoto(to: try #require(phone.maya), rgb: 0xAA3355)
        let added = try #require(Set(phone.photoFileNames()).subtracting(before).first)
        #expect(try Backup.applyPendingRestore(root: phone.url, safetyCopyDirectory: documents))
        let replaced = try #require(try archives(in: documents).first { $0.lastPathComponent.hasPrefix("Lifeline-replaced-") })
        #expect(try Backup.entryNames(of: replaced).contains("photos/\(added)"))
        #expect(try Backup.inspect(replaced).photoFiles == 2)
    }

    @Test func aPhotoWhosePageWasDeletedDoesNotTravelInTheNextCopy() async throws {
        let source = try Root(sessions: 1, memories: 1)
        let memory = try #require(try source.store.memories.allMemories().first)
        let picked = source.url.appending(path: "picked.jpg")
        try GeneratedPhoto.write(to: picked, width: 600, height: 400, rgb: 0x406020)
        let library = PhotoLibrary(root: source.url, photos: source.store.photos)
        let photo = try await library.add(fileAt: picked, assetLocalID: nil, to: .memory(memory.id))
        // Deleting the memory takes the link by cascade; the row and the file wait for a sweep.
        try source.store.memories.delete(memory.id)
        // What Settings does before a copy is made.
        try await library.sweep()
        let archive = source.url.appending(path: "after-delete.lifeline")
        let manifest = try Backup.export(root: source.url, appVersion: "1.0", to: archive, database: source.db)
        #expect(manifest.photoFiles == 0)
        #expect(try Backup.entryNames(of: archive).allSatisfy { !$0.hasPrefix("photos/") })
        #expect(try source.store.photos.photo(id: photo.id) == nil)
    }

    @Test func aStagedRestoresRecordingsAndPhotosStayOutOfCloudBackup() throws {
        let (target, _) = try stagedRestore()
        // Between "Replace" and the relaunch, the unpacked audio and photos must not ride the phone's cloud backup.
        let staging = target.url.appending(path: Backup.stagingName, directoryHint: .isDirectory)
        #expect(try isExcluded(staging.appending(path: Backup.audioDirectory)))
        #expect(try isExcluded(staging.appending(path: Backup.photosDirectory)))
        // The folder itself is never flagged: it becomes the app's folder, and the database is backed up as before.
        #expect(try !isExcluded(staging))
    }

    @Test func anAppliedRestoreKeepsTheDatabaseInCloudBackup() throws {
        let (target, documents) = try stagedRestore()
        #expect(try Backup.applyPendingRestore(root: target.url, safetyCopyDirectory: documents))
        let current = AudioLocation.rootDirectory(under: target.url)
        #expect(try !isExcluded(current))
        #expect(try isExcluded(current.appending(path: Backup.audioDirectory)))
        #expect(try isExcluded(current.appending(path: Backup.photosDirectory)))
    }

    @Test func aKillRightAfterTheSwapLeavesTheDatabaseInCloudBackup() throws {
        let (target, documents) = try stagedRestore()
        // What a kill right after the swap leaves: the old folder moved aside, the staged one in its place, the marker still there.
        let fm = FileManager.default
        let current = AudioLocation.rootDirectory(under: target.url)
        try fm.moveItem(at: current, to: target.url.appending(path: Backup.replacedName, directoryHint: .isDirectory))
        try fm.moveItem(at: target.url.appending(path: Backup.stagingName, directoryHint: .isDirectory), to: current)
        _ = try Backup.applyPendingRestore(root: target.url, safetyCopyDirectory: documents)
        #expect(try !isExcluded(current))
    }
}

import Foundation
import GRDB
import Testing
@testable import LifelineKit

@Suite struct BackupValidationTests {
    private struct Snapshot {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var database: URL { root.appending(path: Backup.databaseName) }
        var audio: URL { root.appending(path: "audio/a.m4a") }
        var photo: URL { root.appending(path: "photos/p.jpg") }
        var manifest: BackupManifest

        init(version: String = Migrations.currentSchemaVersion, hasPhoto: Bool = true) throws {
            manifest = BackupManifest(appVersion: "1", schemaVersion: version, createdAt: .now, sessions: 1,
                                      memories: 0, audioFiles: 1, audioBytes: 0, photoFiles: hasPhoto ? 1 : nil)
            try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
            let queue = try DatabaseQueue(path: database.path)
            try Migrations.migrator.migrate(queue, upTo: version)
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO session (id, started_at, ended_at, audio_path)
                    VALUES ('s', '2026-01-01', '2026-01-02', 'a.m4a')
                    """)
                if hasPhoto {
                    try db.execute(sql: """
                        INSERT INTO photo (id, file_name, sha256, pixel_width, pixel_height, added_at)
                        VALUES ('p', 'p.jpg', 'hash', 80, 60, '2026-01-01')
                        """)
                }
            }
            try BackupTone.write(to: audio)
            manifest.audioBytes = Int64(try Data(contentsOf: audio).count)
            if hasPhoto {
                try FileManager.default.createDirectory(at: photo.deletingLastPathComponent(), withIntermediateDirectories: true)
                try GeneratedPhoto.write(to: photo, width: 80, height: 60, rgb: 0x586234)
                manifest.photoBytes = Int64(try Data(contentsOf: photo).count)
            }
        }

        func inspect(_ manifest: BackupManifest? = nil) throws -> BackupValidation.Inventory {
            try BackupValidation.inspect(database: database, media: root, manifest: manifest)
        }

        func execute(_ sql: String) throws {
            try DatabaseQueue(path: database.path).write { try $0.execute(sql: sql) }
        }

        func clean() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func oldDatabaseMigratesOnlyInScratchAndWallTimeIsNotAudioTime() throws {
        let copy = try Snapshot(version: "v7", hasPhoto: false)
        defer { copy.clean() }
        let original = try Data(contentsOf: copy.database)
        #expect(try copy.inspect().isComplete)
        #expect(try copy.inspect(copy.manifest).isComplete)
        #expect(try Data(contentsOf: copy.database) == original)
    }

    @Test func missingAndUndecodableFilesReportBothCountsBeforeTotals() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        try FileManager.default.removeItem(at: copy.photo)
        try Data("invalid audio".utf8).write(to: copy.audio)
        let result = try copy.inspect(copy.manifest)
        #expect(!result.isComplete && result.unreadableAudio == 1 && result.unreadablePhotos == 1)
        #expect(result.audio == ["a.m4a"] && result.photos.isEmpty)
        try FileManager.default.removeItem(at: copy.audio)
        try Data("invalid photo".utf8).write(to: copy.photo)
        let rescue = try copy.inspect()
        #expect(!rescue.isComplete && rescue.unreadableAudio == 1 && rescue.unreadablePhotos == 1)
        #expect(rescue.audio.isEmpty && rescue.photos == ["p.jpg"])
    }

    @Test func sharedPathNeedsOneFileAndTheLongestVerifiedDuration() throws {
        var copy = try Snapshot()
        defer { copy.clean() }
        try copy.execute("""
            INSERT INTO session (id, started_at, audio_path, verified_duration_ms)
            VALUES ('shared', '2026-01-01', 'a.m4a', 900), ('text', '2026-01-01', '', NULL)
            """)
        copy.manifest.sessions = 3
        let result = try copy.inspect(copy.manifest)
        #expect(result.isComplete && result.audio == ["a.m4a"])
        try copy.execute("UPDATE session SET verified_duration_ms = 5000 WHERE id = 's'")
        #expect(try copy.inspect(copy.manifest).unreadableAudio == 1)
    }

    @Test func fragmentedCaptureReadsToTheEnd() async throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        try FileManager.default.removeItem(at: copy.audio)
        let session = ScriptedVoiceSession(script: [])
        _ = try await session.start(writingTo: copy.audio)
        try await session.stop()
        try copy.execute("UPDATE session SET verified_duration_ms = 8000")
        #expect(try copy.inspect().isComplete)
        let data = try Data(contentsOf: copy.audio)
        try data.prefix(data.count * 3 / 4).write(to: copy.audio)
        #expect(try copy.inspect().unreadableAudio == 1)
    }

    @Test func jpegMissingItsTailIsRescueOnly() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        let photo = try Data(contentsOf: copy.photo)
        try photo.dropLast(64).write(to: copy.photo)
        let inventory = try copy.inspect()
        #expect(inventory.unreadablePhotos == 1 && inventory.photos == ["p.jpg"])
    }

    @Test func totalsAndSchemaMustMatchEvenWhenFilesDecode() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        #expect(try copy.inspect(copy.manifest).isComplete)
        let changes: [(inout BackupManifest) -> Void] = [
            { $0.schemaVersion = "v7" }, { $0.sessions += 1 }, { $0.memories += 1 }, { $0.audioFiles += 1 },
            { $0.audioBytes += 1 }, { $0.photoFiles = 0 }, { $0.photoBytes = 0 }, { $0.photoFiles = nil },
            { $0.unreadableAudio = 1 }, { $0.unreadablePhotos = 1 },
        ]
        for change in changes {
            var manifest = copy.manifest
            change(&manifest)
            #expect(throws: BackupValidation.Failure.wrongCounts) { try copy.inspect(manifest) }
        }
    }

    @Test func corruptAndInconsistentDatabasesAreRejected() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        try DatabaseQueue(path: copy.database.path, configuration: configuration).write { db in
            try db.execute(sql: "UPDATE session SET subject_photo_id = 'missing'")
        }
        #expect(throws: BackupValidation.Failure.invalidDatabase) { try copy.inspect() }
        #expect(throws: BackupValidation.Failure.invalidDatabase) { try copy.inspect(copy.manifest) }
        try Data("invalid database".utf8).write(to: copy.database)
        #expect(throws: BackupValidation.Failure.invalidDatabase) { try copy.inspect() }
        #expect(throws: BackupValidation.Failure.invalidDatabase) { try copy.inspect(copy.manifest) }
    }

    @Test func aGapInMigrationHistoryStopsBothExportAndRestore() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        try copy.execute("DELETE FROM grdb_migrations WHERE identifier = 'v7'")
        #expect(throws: BackupValidation.Failure.invalidDatabase) { try copy.inspect() }
        #expect(throws: BackupValidation.Failure.invalidDatabase) { try copy.inspect(copy.manifest) }
    }

    @Test func pendingDeletionsCannotEnterAReplacement() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        try copy.execute("INSERT INTO recording_cleanup (kind, file_name) VALUES ('audio', 'a.m4a')")
        #expect(throws: BackupValidation.Failure.invalidDatabase) { try copy.inspect() }
        #expect(throws: BackupValidation.Failure.invalidDatabase) { try copy.inspect(copy.manifest) }
    }

    @Test func unrelatedFilesAreSkippedOnExportAndRejectedOnRestore() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        try Data().write(to: copy.root.appending(path: "audio/abandoned.m4a"))
        try Data().write(to: copy.root.appending(path: "photos/abandoned.jpg"))
        let inventory = try copy.inspect()
        #expect(inventory.isComplete && inventory.audio == ["a.m4a"] && inventory.photos == ["p.jpg"])
        #expect(throws: BackupValidation.Failure.unexpectedMedia) { try copy.inspect(copy.manifest) }
    }

    @Test func neverFollowMediaLinksOrParentPaths() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        try FileManager.default.removeItem(at: copy.audio)
        try FileManager.default.createSymbolicLink(at: copy.audio, withDestinationURL: copy.database)
        #expect(throws: BackupValidation.Failure.unsafeMedia) { try copy.inspect() }
        #expect(throws: BackupValidation.Failure.unsafeMedia) { try copy.inspect(copy.manifest) }
        try copy.execute("UPDATE session SET audio_path = '../a.m4a'")
        #expect(throws: BackupValidation.Failure.unsafeMedia) { try copy.inspect() }
    }

    @Test func neverFollowLinkedFolders() throws {
        let copy = try Snapshot()
        defer { copy.clean() }
        let folder = copy.photo.deletingLastPathComponent()
        let other = copy.root.appending(path: "other")
        try FileManager.default.moveItem(at: folder, to: other)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
        #expect(throws: BackupValidation.Failure.unsafeMedia) { try copy.inspect() }
    }
}

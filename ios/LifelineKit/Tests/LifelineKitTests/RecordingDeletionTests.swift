import Foundation
import GRDB
import Testing
import ZIPFoundation
@testable import LifelineKit

struct RecordingDeletionTests {
    private struct Archive {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let database: AppDatabase
        let sessions: SessionRepository
        let id: SessionID
        let segment: Segment
        let audio: URL
        static let phrase = "the silver windmill at Bramblepier"

        init() throws {
            database = try AppDatabase.open(at: root.appending(path: "Lifeline/lifeline.sqlite"))
            sessions = SessionRepository(database)
            let (session, segments) = try StoreFixtures.session(in: sessions, segments: [Self.phrase])
            id = session
            segment = segments[0]
            audio = try AudioLocation.url(for: session, under: root)
            var row = try #require(try sessions.fetch(id))
            row.audioPath = audio.lastPathComponent
            row.endedAt = row.startedAt.addingTimeInterval(12)
            row.verifiedDurationMs = 12_000
            row.landingChoiceMade = true
            try sessions.update(row)
            try BackupTone.write(to: audio, durationMs: 12_000)
        }

        var service: RecordingDeletion { RecordingDeletion(database: database, root: root) }
        var fileExists: Bool { FileManager.default.fileExists(atPath: audio.path) }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
        func pending() throws -> [String] {
            try database.writer.read { try String.fetchAll($0, sql: "SELECT file_name FROM recording_cleanup") }
        }
        func save(_ name: String) throws -> URL {
            let destination = root.appending(path: "\(name).lifeline")
            try Backup.export(root: root, appVersion: "test", to: destination, database: database)
            return destination
        }
    }

    @Test func databaseFailureLeavesFileAndWordsUntouched() throws {
        let a = try Archive()
        defer { a.cleanup() }
        let preview = try a.service.preview(a.id)
        #expect(preview.durationMs == 12_000)
        let bytes = try Data(contentsOf: a.audio)
        try a.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_delete BEFORE INSERT ON recording_cleanup
                BEGIN SELECT RAISE(ABORT, 'simulated failure after reconciliation'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try a.service.delete(preview) }
        #expect(try a.service.preview(a.id) == preview)
        #expect(try a.sessions.fetchSegment(a.segment.id)?.text == Archive.phrase)
        #expect(try Data(contentsOf: a.audio) == bytes)
        #expect(try a.pending().isEmpty)
    }

    @Test func postCommitInterruptionBlocksBackupAndRetriesAfterReopening() throws {
        let a = try Archive()
        defer { a.cleanup() }
        let old = try a.save("before")
        let broken = RecordingDeletion(database: a.database, root: a.root) { _ in throw CocoaError(.fileWriteNoPermission) }
        #expect(try !broken.delete(broken.preview(a.id)))
        #expect(try a.sessions.fetch(a.id) == nil)
        #expect(a.fileExists)
        #expect(try a.pending() == [a.audio.lastPathComponent])
        #expect(throws: RecordingDeletion.Failure.cleanupPending) { try a.save("pending") }
        #expect(!FileManager.default.fileExists(atPath: a.root.appending(path: "pending.lifeline").path))
        let db = try AppDatabase.open(at: a.root.appending(path: "Lifeline/lifeline.sqlite"))
        let reopened = RecordingDeletion(database: db, root: a.root)
        #expect(reopened.retryPending())
        #expect(!a.fileExists)
        #expect(try a.pending().isEmpty)
        #expect(reopened.retryPending())
        let copy = try a.save("after")
        #expect(try Backup.inspect(old).audioFiles == 1)
        #expect(try Backup.inspect(copy).audioFiles == 0)
        let unpacked = a.root.appending(path: "after")
        try FileManager.default.unzipItem(at: copy, to: unpacked)
        let bytes = try Data(contentsOf: unpacked.appending(path: "lifeline.sqlite"))
        #expect(bytes.range(of: Data(Archive.phrase.utf8)) == nil)
    }

    @Test func pendingRestoreAndChangedSelectionRejectAnEarlierConfirmation() throws {
        let a = try Archive()
        defer { a.cleanup() }
        let preview = try a.service.preview(a.id)
        try a.sessions.setHidden(a.id, true)
        #expect(throws: RecordingDeletion.Failure.changed) { try a.service.delete(preview) }
        let fresh = try a.service.preview(a.id)
        _ = try Backup.stage(a.save("prior"), root: a.root, appVersion: "test",
                             database: a.database, safetyCopyDirectory: a.root.appending(path: "copies"))
        #expect(throws: RecordingDeletion.Failure.restoring) { try a.service.delete(fresh) }
        #expect(a.fileExists)
        #expect(try a.sessions.fetch(a.id) != nil)
    }

    @Test func aLateProcessingCompletionCannotRestoreDeletedContent() throws {
        let a = try Archive()
        defer { a.cleanup() }
        let candidates = CandidateRepository(a.database)
        let response = StoreFixtures.candidate(a.segment.id)
        #expect(try a.service.delete(a.service.preview(a.id)))
        #expect(throws: CandidateRepository.Error.statusChanged) {
            try candidates.insertAll([response], markingExtracted: a.segment.id, in: a.sessions)
        }
        #expect(try candidates.fetch(response.id) == nil)
        #expect(throws: RecordingDeletion.Failure.unavailable) { try a.service.preview(a.id) }
    }

    @Test func cleanupNeverUnlinksAnotherRecordingsFile() throws {
        let a = try Archive()
        defer { a.cleanup() }
        let broken = RecordingDeletion(database: a.database, root: a.root) { _ in throw CocoaError(.fileWriteNoPermission) }
        #expect(try !broken.delete(broken.preview(a.id)))
        let replacement = Session(id: .init(), startedAt: .now, endedAt: .now, audioPath: a.audio.lastPathComponent,
                                  stageLog: "[]", landingChoiceMade: true)
        try a.sessions.insert(replacement)
        #expect(a.service.retryPending())
        #expect(a.fileExists)
        #expect(try a.pending().isEmpty)
    }

    @Test func invalidPathRollsBackAndActiveSessionCannotBeSelected() throws {
        let a = try Archive()
        defer { a.cleanup() }
        var row = try #require(try a.sessions.fetch(a.id))
        row.audioPath = "../outside.m4a"
        try a.sessions.update(row)
        #expect(throws: RecordingDeletion.Failure.unsafeName) { try a.service.delete(a.service.preview(a.id)) }
        #expect(try a.sessions.fetch(a.id) != nil)
        row.endedAt = nil
        try a.sessions.update(row)
        #expect(throws: RecordingDeletion.Failure.unavailable) { try a.service.preview(a.id) }
        #expect(a.fileExists)
    }
}

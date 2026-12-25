import Darwin
import Foundation
import GRDB

/// The database and its media folders form one archive. Restore staging takes a safety
/// export on the same thread, so it must be able to enter this lock twice.
enum ArchiveAccess {
    static let lock = NSRecursiveLock()
}

public struct RecordingDeletion: Sendable {
    public enum Failure: LocalizedError, Equatable {
        case unavailable, changed, restoring, unsafeName, cleanupPending

        public var errorDescription: String? {
            switch self {
            case .unavailable: "This recording is no longer available for deletion."
            case .changed: "The recording changed. Review the details again before deleting."
            case .restoring: "A restore is waiting. Reopen Lifeline before deleting a recording."
            case .unsafeName: "Lifeline couldn’t identify the recording’s files safely. Nothing was deleted."
            case .cleanupPending: "Deletion pending. Finish removing the files before saving a new copy."
            }
        }
    }

    /// Keep identities as well as counts. A change to which memory survives needs new consent.
    public struct Preview: Equatable, Sendable {
        fileprivate let session: Session
        fileprivate let removed: Set<String>
        fileprivate let surviving: Set<String>
        fileprivate let photoIDs: Set<PhotoID>
        fileprivate let sharedPhotos: Set<PhotoID>
        public var removedPhotos: Int { photoIDs.count - sharedPhotos.count }
        public var survivingPhotos: Int { sharedPhotos.count }
        public var removesSubjectPhoto: Bool {
            guard let subject = session.subjectPhotoID else { return false }
            return !sharedPhotos.contains(subject)
        }
        public let segments: Int
        public var id: SessionID { session.id }
        public var date: Date { session.startedAt }
        public var durationMs: Int? { session.verifiedDurationMs }
        public var removedMemories: Int { removed.count }
        public var survivingMemories: Int { surviving.count }
    }

    private let database: AppDatabase
    private let root: URL
    private let unlinkFile: @Sendable (URL) throws -> Void

    public init(database: AppDatabase, root: URL) {
        self.init(database: database, root: root, unlinkFile: Self.unlink)
    }

    init(database: AppDatabase, root: URL, unlinkFile: @escaping @Sendable (URL) throws -> Void) {
        self.database = database
        self.root = root
        self.unlinkFile = unlinkFile
    }

    public func preview(_ id: SessionID) throws -> Preview {
        try checkForRestore()
        return try database.writer.read { try Self.preview(id, in: $0) }
    }

    private func checkForRestore() throws {
        guard !FileManager.default.fileExists(atPath: root.appending(path: Backup.markerName).path)
        else { throw Failure.restoring }
    }

    private static func preview(_ id: SessionID, in db: Database) throws -> Preview {
        guard let session = try Session.fetchOne(db, key: id.rawValue), session.endedAt != nil
        else { throw Failure.unavailable }
        let affected = try Row.fetchAll(db, sql: """
            WITH affected AS (
                SELECT s.memory_id AS id FROM memory_span s JOIN segment g ON g.id = s.segment_id WHERE g.session_id = ?1
                UNION
                SELECT m.id FROM memory m JOIN candidate c ON c.id = m.created_from_candidate_id
                JOIN segment g ON g.id = c.segment_id WHERE g.session_id = ?1
            )
            SELECT id, EXISTS (
                SELECT 1 FROM memory_span s JOIN segment g ON g.id = s.segment_id
                WHERE s.memory_id = affected.id AND g.session_id != ?1
            ) AS survives FROM affected
            WHERE id IN (SELECT id FROM memory WHERE created_from_candidate_id IS NOT NULL)
            """, arguments: [id.rawValue])
        var removed = Set<String>(), surviving = Set<String>()
        for row in affected {
            if row["survives"] as Bool { surviving.insert(row["id"]) }
            else { removed.insert(row["id"]) }
        }
        let photos = try RecordingPhotos.candidates(for: id, in: db)
        let shared = try photos.filter { try PhotoRepository.hasOtherHome($0, than: id, in: db) }
        return try Preview(session: session, removed: removed, surviving: surviving,
                           photoIDs: photos, sharedPhotos: shared,
                           segments: Segment.filter(Column("session_id") == id.rawValue).fetchCount(db))
    }

    /// A throw means nothing was deleted. False means the rows committed but media cleanup
    /// still needs a retry. Never report that as a rollback or ask the person to delete twice.
    @discardableResult
    public func delete(_ selection: Preview) throws -> Bool {
        try ArchiveAccess.lock.withLock {
            try checkForRestore()
            try database.writer.write { db in
                guard try Self.preview(selection.id, in: db) == selection else { throw Failure.changed }
                try SessionRepository.removeRecording(selection.id, in: db)
                let photos = try RecordingPhotos.removeOrphans(selection.photoIDs, in: db)
                let audio = selection.session.audioPath
                if !audio.isEmpty { try Self.enqueue(.audio, audio, in: db) }
                for photo in photos { try Self.enqueue(.photo, photo, in: db) }
            }
            return retryPending()
        }
    }

    private enum Kind: String {
        case audio, photo
        var directory: String { self == .audio ? Backup.audioDirectory : Backup.photosDirectory }

        func validate(_ name: String) throws {
            guard !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
                  !name.utf8.contains(0), name.lowercased().hasSuffix(self == .audio ? ".m4a" : ".jpg")
            else { throw Failure.unsafeName }
        }

        func isOwned(_ name: String, in db: Database) throws -> Bool {
            let sql = self == .audio
                ? "SELECT 1 FROM session WHERE audio_path = ? COLLATE NOCASE LIMIT 1"
                : "SELECT 1 FROM photo WHERE file_name = ? COLLATE NOCASE LIMIT 1"
            return try Int.fetchOne(db, sql: sql, arguments: [name]) != nil
        }
    }

    private static func enqueue(_ kind: Kind, _ name: String, in db: Database) throws {
        try kind.validate(name)
        guard try !kind.isOwned(name, in: db) else { return }
        try db.execute(sql: "INSERT OR IGNORE INTO recording_cleanup (kind, file_name) VALUES (?, ?)",
                       arguments: [kind.rawValue, name])
    }

    /// Process one path per transaction. A crash between unlink and commit is safe to replay.
    /// Recheck ownership under the writer lock so that a newly linked file cannot be removed.
    @discardableResult
    public func retryPending() -> Bool {
        ArchiveAccess.lock.withLock {
            do {
                let jobs = try database.writer.read { db in
                    try Row.fetchAll(db, sql: "SELECT kind, file_name FROM recording_cleanup")
                        .map { ($0["kind"] as String, $0["file_name"] as String) }
                }
                var complete = true
                for (value, name) in jobs {
                    do {
                        guard let kind = Kind(rawValue: value) else { throw Failure.unsafeName }
                        try kind.validate(name)
                        try database.writer.write { db in
                            if try !kind.isOwned(name, in: db) {
                                let archive = AudioLocation.rootDirectory(under: root)
                                let dir = archive.appending(path: kind.directory, directoryHint: .isDirectory)
                                guard dir.resolvingSymlinksInPath().standardizedFileURL.path ==
                                        root.resolvingSymlinksInPath().appending(path: "Lifeline/\(kind.directory)").standardizedFileURL.path
                                else { throw Failure.unsafeName }
                                try unlinkFile(dir.appending(path: name))
                            }
                            try db.execute(sql: "DELETE FROM recording_cleanup WHERE kind = ? AND file_name = ?",
                                           arguments: [value, name])
                        }
                    } catch { complete = false }
                }
                return complete
            } catch { return false }
        }
    }

    /// unlink cannot recursively remove a directory. Missing audio is already clean.
    private static func unlink(_ url: URL) throws {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw Failure.unsafeName }
            if Darwin.unlink(path) != 0 && errno != ENOENT { throw Failure.cleanupPending }
        }
    }
}

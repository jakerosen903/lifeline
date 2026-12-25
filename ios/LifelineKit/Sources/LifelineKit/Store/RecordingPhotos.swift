import GRDB

/// Both steps run in the recording deletion transaction. An unrelated import can still be waiting
/// for its first link, so deleting a recording must never sweep the whole photo library.
enum RecordingPhotos {
    /// Capture the subject and every photo attached to an affected memory before its links cascade.
    static func candidates(for id: SessionID, in db: Database) throws -> Set<PhotoID> {
        let ids = try String.fetchAll(db, sql: """
            with recording_segments as (
                select id from segment where session_id = ?1
            ), affected_memories as (
                select memory_id from memory_span where segment_id in recording_segments
                union
                select m.id from memory m join candidate c on c.id = m.created_from_candidate_id
                where c.segment_id in recording_segments
            )
            select subject_photo_id from session where id = ?1 and subject_photo_id is not null
            union
            select photo_id from photo_link where memory_id in affected_memories
            """, arguments: [id.rawValue])
        return Set(ids.map(PhotoID.init(rawValue:)))
    }

    /// After reconciliation, keep every surviving owner, including a story link on a person's page.
    /// Only the caller unlinks files, after the cleanup record and database changes commit.
    static func removeOrphans(_ candidates: Set<PhotoID>, in db: Database) throws -> [String] {
        guard !candidates.isEmpty else { return [] }
        let marks = candidates.map { _ in "?" }.joined(separator: ",")
        let removed = try String.fetchAll(db, sql: """
            delete from photo where id in (\(marks)) and \(PhotoRepository.homeless)
            returning file_name
            """, arguments: StatementArguments(candidates.map(\.rawValue)))
        guard !removed.isEmpty else { return [] }

        // SQLite's unique file_name constraint is case-sensitive. The volume may not be.
        let remaining = Set(try String.fetchAll(db, sql: "select file_name from photo").map { $0.lowercased() })
        return removed.filter { !remaining.contains($0.lowercased()) }.sorted()
    }
}

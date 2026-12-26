import Foundation
import GRDB

/// Reads and writes sessions, segments and words.
public struct SessionRepository: Sendable {
    let db: AppDatabase

    public init(_ db: AppDatabase) { self.db = db }

    public func insert(_ session: Session) throws {
        try db.writer.write { try session.insert($0) }
    }

    public func update(_ session: Session) throws {
        try db.writer.write { try session.update($0) }
    }

    public func fetch(_ id: SessionID) throws -> Session? {
        try db.writer.read { try Session.fetchOne($0, key: id.rawValue) }
    }

    /// Newest first.
    public func listSessions() throws -> [Session] {
        try db.writer.read { try Session.order(Column("started_at").desc).fetchAll($0) }
    }

    /// Sessions whose recording never ended: `ended_at` is nil (a crash, or recording now).
    public func unfinishedSessions() throws -> [Session] {
        try db.writer.read { try Session.filter(Column("ended_at") == nil).fetchAll($0) }
    }

    /// Recording and transcription can finish independently. Even an unreadable file needs a chance
    /// to recover, but a hidden recording must not reappear when the app opens.
    public func unlandedSessions() throws -> [Session] {
        try db.writer.read { db in
            try Session.fetchAll(db, sql: """
                SELECT s.* FROM session s
                WHERE s.landing_choice_made = 0
                  AND s.ended_at IS NOT NULL AND s.hidden_from_timeline = 0
                ORDER BY s.started_at DESC
                """)
        }
    }

    /// Close interrupted rows and record the interruption together, so a second kill cannot turn
    /// a partial file into an ordinary finish. The landing probes the file off the launch path.
    func endInterruptedRecordings(at date: Date) throws -> [Session] {
        try db.writer.write { db in
            var sessions = try Session.filter(Column("ended_at") == nil).order(Column("started_at").desc).fetchAll(db)
            for i in sessions.indices {
                var log = (try? SessionArc.decode(sessions[i].stageLog)) ?? []
                log.append(StageChange(stage: .ended, at: date, reason: "crash"))
                sessions[i].stageLog = try SessionArc.encode(log)
                sessions[i].endedAt = date
                try sessions[i].update(db, columns: ["stage_log", "ended_at"])
            }
            return sessions.filter { !$0.landingChoiceMade && !$0.hiddenFromTimeline }
        }
    }

    /// Only a successful media probe may mark a fragment as recovered. Never replace a normal stop.
    public func recordRecoveredDuration(_ duration: Milliseconds, for id: SessionID) throws {
        guard duration > 0 else { return }
        try db.writer.write { db in
            try db.execute(sql: """
                UPDATE session SET audio_outcome = 'partial', verified_duration_ms = ?
                WHERE id = ? AND ended_at IS NOT NULL AND audio_outcome IS NULL
                """, arguments: [duration, id.rawValue])
        }
    }

    /// Column-scoped writes: the recorder, the arc and the landing each own one column, so none
    /// overwrites another's with a stale copy of the row.
    public func updateStageLog(_ id: SessionID, _ stageLog: String) throws {
        try db.writer.write { try $0.execute(sql: "UPDATE session SET stage_log = ? WHERE id = ?", arguments: [stageLog, id.rawValue]) }
    }

    public func markEnded(_ id: SessionID, at date: Date, audioOutcome: AudioOutcome? = nil,
                          durationMs: Milliseconds? = nil, transcriptionUnavailable: Bool? = nil) throws {
        try db.writer.write { db in
            try db.execute(sql: """
                UPDATE session SET ended_at = ?, audio_outcome = ?, verified_duration_ms = ?, transcription_unavailable = ?
                WHERE id = ?
                """, arguments: [date, audioOutcome?.rawValue, durationMs, transcriptionUnavailable, id.rawValue])
            guard db.changesCount == 1 else { throw RecordError.recordNotFound(databaseTableName: "session", key: ["id": id.rawValue.databaseValue]) }
        }
    }

    /// Appends `reason` to the session's stage log (stage `ended`).
    public func appendToStageLog(_ id: SessionID, reason: String, at date: Date) throws {
        try db.writer.write { db in
            let current = try String.fetchOne(db, sql: "SELECT stage_log FROM session WHERE id = ?", arguments: [id.rawValue]) ?? "[]"
            var log = (try? SessionArc.decode(current)) ?? []
            log.append(StageChange(stage: .ended, at: date, reason: reason))
            try db.execute(sql: "UPDATE session SET stage_log = ? WHERE id = ?", arguments: [try SessionArc.encode(log), id.rawValue])
        }
    }

    /// The person left the landing (or had nothing to land): logged, and never shown again.
    public func markLanded(_ id: SessionID, now: Date = .now) throws {
        try appendToStageLog(id, reason: "landed", at: now)
        try db.writer.write { try $0.execute(sql: "UPDATE session SET landing_choice_made = 1 WHERE id = ?", arguments: [id.rawValue]) }
    }

    public func setHidden(_ id: SessionID, _ hidden: Bool) throws {
        try db.writer.write { try $0.execute(sql: "UPDATE session SET hidden_from_timeline = ? WHERE id = ?", arguments: [hidden, id.rawValue]) }
    }

    /// "Done" or "Edit" on the pages part of a photo story's card (spec part 3). One column: no other write sees it.
    public func setPhotoPagesDone(_ id: SessionID, _ done: Bool) throws {
        try db.writer.write { try $0.execute(sql: "UPDATE session SET photo_pages_done = ? WHERE id = ?", arguments: [done, id.rawValue]) }
    }

    /// Upgraded and restored archives may contain retries from a build which used an API key.
    /// Keep their words. A local launch must not leave them queued for a later worker.
    public func retirePendingProcessing() throws {
        try db.writer.write { db in
            try db.execute(sql: "UPDATE segment SET status = ? WHERE status = ?",
                           arguments: [SegmentStatus.localOnly.rawValue, SegmentStatus.pending.rawValue])
        }
    }

    /// Sessions with at least one segment still waiting to be sorted, newest first.
    public func sessionsWithPendingSegments() throws -> [Session] {
        try db.writer.read { db in
            try Session.fetchAll(db, sql: """
                SELECT s.* FROM session s
                WHERE EXISTS (SELECT 1 FROM segment g WHERE g.session_id = s.id AND g.status = 'pending')
                ORDER BY s.started_at DESC
                """)
        }
    }

    /// Inserts a segment and its words in one transaction.
    public func insert(_ segment: Segment, words: [Word]) throws {
        try db.writer.write { db in
            try segment.insert(db)
            for word in words { try word.insert(db) }
        }
    }

    /// In index order.
    public func segments(in session: SessionID) throws -> [Segment] {
        try db.writer.read {
            try Segment.filter(Column("session_id") == session.rawValue).order(Column("index")).fetchAll($0)
        }
    }

    /// In index order.
    public func words(in segment: SegmentID) throws -> [Word] {
        try db.writer.read {
            try Word.filter(Column("segment_id") == segment.rawValue).order(Column("index")).fetchAll($0)
        }
    }
}

extension SessionRepository {
    /// Removes a session and, by cascade, its segments and words.
    public func delete(_ id: SessionID) throws {
        _ = try db.writer.write { try Session.deleteOne($0, key: id.rawValue) }
    }

    /// Store-only operation for callers that own no media files. The app uses RecordingDeletion.
    func deleteSession(_ id: SessionID) throws {
        try db.writer.write { try Self.removeRecording(id, in: $0) }
    }

    static func removeRecording(_ id: SessionID, in db: Database) throws {
        try RecordingReconciliation.removeTellings(of: id, in: db)
        _ = try Session.deleteOne(db, key: id.rawValue)
        try db.execute(sql: MemoryRepository.deleteEmptyStoriesSQL)
        try db.execute(sql: ChapterRepository.deleteEmptyUntitledSQL)
    }
}

extension SessionRepository {
    public func setStatus(_ status: SegmentStatus, for segment: SegmentID) throws {
        try db.writer.write { db in
            try db.execute(sql: "update segment set status = ? where id = ?", arguments: [status.rawValue, segment.rawValue])
        }
    }

    /// In index order, only segments with `status`.
    public func segments(in session: SessionID, status: SegmentStatus) throws -> [Segment] {
        try db.writer.read {
            try Segment.filter(Column("session_id") == session.rawValue && Column("status") == status.rawValue)
                .order(Column("index")).fetchAll($0)
        }
    }

    public func fetchSegment(_ id: SegmentID) throws -> Segment? {
        try db.writer.read { try Segment.fetchOne($0, key: id.rawValue) }
    }
    /// The sessions that had a heavy moment, read back from storage as the landing reads one session
    /// (`SessionWeight`): a flag row that is heavy, or a stage log with a disclosure or a wish to stop.
    /// One read for every session, never one per line. A row or a log that does not decode counts as not heavy.
    public func heavySessionIDs() throws -> Set<SessionID> {
        try db.writer.read { db in
            let flags = try Row.fetchAll(db, sql: """
                select segment.session_id, candidate.payload from candidate
                join segment on segment.id = candidate.segment_id
                where candidate.kind = ?
                """, arguments: [CandidateKind.flag.rawValue])
            // Only logs that can be heavy are decoded; the reasons are plain words in the JSON.
            let logs = try Row.fetchAll(db, sql: """
                select id, stage_log from session where stage_log like '%disclosure%' or stage_log like '%wantsToStop%'
                """)
            var heavy = Set<SessionID>()
            for row in flags {
                guard let flags = try? CandidatePayload.decode(Flags.self, from: row["payload"] as String), flags.isHeavy else { continue }
                heavy.insert(SessionID(rawValue: row["session_id"]))
            }
            for row in logs where SessionWeight.of(log: (try? SessionArc.decode(row["stage_log"])) ?? []).heavy {
                heavy.insert(SessionID(rawValue: row["id"]))
            }
            return heavy
        }
    }
}

extension SessionRepository {
    /// One predicate for the count, the selection, sending and committing a reply.
    /// Even an older extractor's candidates mean that segment already had a pass.
    private static let processingSelection = """
        FROM segment AS g JOIN session AS s ON s.id = g.session_id
        WHERE s.ended_at IS NOT NULL AND s.hidden_from_timeline = 0
          AND NOT EXISTS (SELECT 1 FROM entity WHERE id = s.subject_entity_id AND excluded_from_ai = 1)
          AND g.status IN ('localOnly', 'pending', 'failed')
          AND trim(g.text, char(9, 10, 11, 12, 13, 32, 160)) <> ''
          AND NOT EXISTS (SELECT 1 FROM candidate WHERE segment_id = g.id)
          AND g.id NOT IN (
            SELECT span.segment_id FROM memory_span AS span JOIN memory AS m ON m.id = span.memory_id
            WHERE m.excluded_from_ai = 1
            UNION ALL
            SELECT span.segment_id FROM entity_span AS span JOIN entity AS e ON e.id = span.entity_id
            WHERE e.excluded_from_ai = 1
          )
        """

    func recordingsToProcess() throws -> [SessionID] {
        try db.writer.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT s.id \(Self.processingSelection) ORDER BY s.started_at DESC, s.id")
                .map(SessionID.init(rawValue:))
        }
    }

    func segmentsToProcess(in session: SessionID) throws -> [SegmentID] {
        try db.writer.read { db in
            try String.fetchAll(db, sql: """
                SELECT g.id \(Self.processingSelection) AND s.id = ? ORDER BY g."index"
                """, arguments: [session.rawValue]).map(SegmentID.init(rawValue:))
        }
    }

    static func segmentToProcess(_ id: SegmentID, in session: SessionID, db: Database) throws -> Segment? {
        try Segment.fetchOne(db, sql: "SELECT g.* \(processingSelection) AND s.id = ? AND g.id = ?",
                             arguments: [session.rawValue, id.rawValue])
    }

    func segmentToProcess(_ id: SegmentID, in session: SessionID) throws -> Segment? {
        try db.writer.read { try Self.segmentToProcess(id, in: session, db: $0) }
    }
}

import Foundation
import GRDB

/// Candidate rows. Insert is guarded by the `(segment_id, extractor_version, ordinal)` unique
/// index so re-running a version is a no-op; status is the only thing that changes afterwards.
public struct CandidateRepository: Sendable {
    public enum Error: Swift.Error, Equatable {
        case duplicate
        /// A row that a whole-set write needed was not in the status the write expects.
        case statusChanged
    }

    private let db: AppDatabase

    public init(_ db: AppDatabase) { self.db = db }

    public func insert(_ candidate: Candidate) throws {
        do {
            try db.writer.write { try candidate.insert($0) }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
            throw Error.duplicate
        }
    }

    /// A row of this extraction that carries on an earlier, pending card (M5).
    public struct Continuation: Sendable, Equatable {
        public var earlierID: CandidateID
        /// The superseded row stored for it in this extraction.
        public var rowID: CandidateID
        public var span: ExtraSpan
        /// The people the continuation's handles name (PC-d). The earlier card gains each handle it lacks.
        public var people: [PersonOut]
        public init(earlierID: CandidateID, rowID: CandidateID, span: ExtraSpan, people: [PersonOut] = []) {
            self.earlierID = earlierID; self.rowID = rowID; self.span = span; self.people = people
        }
    }

    /// Writes every candidate of one extraction, marks the segment extracted, and grows each
    /// continued card by its new span, in one transaction: a kill cannot leave half the rows
    /// behind a pending segment, or an extracted segment whose span no card carries. A card that
    /// stopped being pending in the meantime (Keep landed first) is not grown; its continuation
    /// row becomes an ordinary pending card that names the kept memory instead.
    /// Returns the ids of the cards that were grown.
    @discardableResult
    public func insertAll(_ candidates: [Candidate], markingExtracted segment: SegmentID, in sessions: SessionRepository,
                          extending continuations: [Continuation] = []) throws -> Set<CandidateID> {
        try insertAll(candidates, markingExtracted: segment, extending: continuations, selected: nil)
    }

    func insertAll(_ candidates: [Candidate], markingExtracted segment: SegmentID, extending continuations: [Continuation],
                   selected: Segment?) throws -> Set<CandidateID> {
        do {
            return try db.writer.write { db in
                // A reply can arrive after deletion, even with no new candidates. Check before
                // touching any earlier card, under the same write lock as the insertions.
                if let selected {
                    try Task.checkCancellation()
                    guard try SessionRepository.segmentToProcess(segment, in: selected.sessionID, db: db) == selected
                    else { throw Error.statusChanged }
                } else {
                    guard let current = try Segment.fetchOne(db, key: segment.rawValue),
                          current.status != .localOnly else { throw Error.statusChanged }
                }
                for candidate in candidates { try candidate.insert(db) }
                try db.execute(sql: "update segment set status = ? where id = ?", arguments: [SegmentStatus.extracted.rawValue, segment.rawValue])
                var grown: Set<CandidateID> = []
                for continuation in continuations {
                    if let earlier = try Candidate.fetchOne(db, key: continuation.earlierID.rawValue), earlier.status == .pending,
                       var out = CandidatePayload.memory(earlier) {
                        out.extraSpans.append(continuation.span)
                        // A handle is one person in the recording: one already on the card is not added again.
                        for person in continuation.people where !out.handlePeople.contains(where: { $0.handle == person.handle }) {
                            out.handlePeople.append(person)
                            if !out.personHandles.contains(person.handle) { out.personHandles.append(person.handle) }
                        }
                        try db.execute(sql: "update candidate set payload = ? where id = ? and status = ?",
                                       arguments: [try CandidatePayload.encode(out), earlier.id.rawValue, CandidateStatus.pending.rawValue])
                        grown.insert(earlier.id)
                    } else if let row = try Candidate.fetchOne(db, key: continuation.rowID.rawValue), var out = CandidatePayload.memory(row) {
                        let kept = try String.fetchOne(db, sql: """
                            select id from memory where created_from_candidate_id = ?
                            union select memory_id from memory_span where candidate_id = ? limit 1
                            """, arguments: [continuation.earlierID.rawValue, continuation.earlierID.rawValue])
                        if let kept { out.sameAsMemoryIDs = [kept] + out.sameAsMemoryIDs.filter { $0 != kept } }
                        out.continuesCandidateID = nil
                        try db.execute(sql: "update candidate set payload = ?, status = ?, rejection = null where id = ?",
                                       arguments: [try CandidatePayload.encode(out), CandidateStatus.pending.rawValue, row.id.rawValue])
                    }
                }
                return grown
            }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CONSTRAINT {
            throw Error.duplicate
        }
    }

    public func setStatus(_ id: CandidateID, _ status: CandidateStatus, rejection: String? = nil) throws {
        try db.writer.write { db in
            try db.execute(sql: "update candidate set status = ?, rejection = ? where id = ?",
                           arguments: [status.rawValue, rejection, id.rawValue])
        }
    }

    /// One Okay covers exactly the pending flags on the displayed card. If any
    /// changed or a write fails, roll back the whole acknowledgement.
    public func acknowledgeDisclosures(_ ids: [CandidateID]) throws {
        try db.writer.write { db in
            for id in ids {
                try db.execute(sql: """
                    UPDATE candidate SET status = ?
                    WHERE id = ? AND kind = ? AND status = ? AND rejection IS NULL
                    """, arguments: [CandidateStatus.accepted.rawValue, id.rawValue,
                                     CandidateKind.flag.rawValue, CandidateStatus.pending.rawValue])
                guard db.changesCount == 1 else { throw Error.statusChanged }
            }
        }
    }

    /// Dismisses every listed row that is still pending, in one transaction: a failure or a kill
    /// leaves every row as it was. A row that is no longer pending (the person answered it
    /// elsewhere) is skipped, because there is nothing left to dismiss. Returns the ids dismissed.
    public func dismissAll(_ ids: [CandidateID]) throws -> [CandidateID] {
        try db.writer.write { db in
            try ids.filter { id in
                try db.execute(sql: "update candidate set status = ?, rejection = null where id = ? and status = ?",
                               arguments: [CandidateStatus.dismissed.rawValue, id.rawValue, CandidateStatus.pending.rawValue])
                return db.changesCount == 1
            }
        }
    }

    /// Makes every listed row pending again, in one transaction. All rows come back or none
    /// does: a row that is not dismissed by the owner (another status, or a validator rejection)
    /// throws `statusChanged` and rolls the others back.
    public func restoreAll(_ ids: [CandidateID]) throws {
        try db.writer.write { db in
            for id in ids {
                try db.execute(sql: "update candidate set status = ? where id = ? and status = ? and rejection is null",
                               arguments: [CandidateStatus.pending.rawValue, id.rawValue, CandidateStatus.dismissed.rawValue])
                guard db.changesCount == 1 else { throw Error.statusChanged }
            }
        }
    }

    /// Status only: a continuation row keeps its "continues <id>" marker when its card is kept (M5).
    public func setStatusKeepingRejection(_ id: CandidateID, _ status: CandidateStatus) throws {
        try db.writer.write { db in
            try db.execute(sql: "update candidate set status = ? where id = ?", arguments: [status.rawValue, id.rawValue])
        }
    }

    /// A card's payload changed in place: a continuation added a span (M5). The row's identity,
    /// kind and status stay, so the stack and the timeline keep showing one card.
    public func updatePayload(_ id: CandidateID, _ payload: String) throws {
        try db.writer.write { db in
            try db.execute(sql: "update candidate set payload = ? where id = ?", arguments: [payload, id.rawValue])
        }
    }

    /// The rows stored as continuations of a card, in arrival order (M5).
    public func continuations(of id: CandidateID) throws -> [Candidate] {
        try db.writer.read { db in
            try Candidate.filter(Column("rejection") == Self.continuesReason(id)).order(Column("created_at"), Column("ordinal")).fetchAll(db)
        }
    }

    public static func continuesReason(_ id: CandidateID) -> String { "continues \(id.rawValue)" }

    public func fetch(_ id: CandidateID) throws -> Candidate? {
        try db.writer.read { try Candidate.fetchOne($0, key: id.rawValue) }
    }

    /// In ordinal order.
    public func candidates(for segment: SegmentID) throws -> [Candidate] {
        try db.writer.read {
            try Candidate.filter(Column("segment_id") == segment.rawValue).order(Column("ordinal")).fetchAll($0)
        }
    }

    /// Every candidate row of the session, whatever its status, in session order.
    public func candidates(in session: SessionID) throws -> [Candidate] {
        try db.writer.read { db in
            try Candidate.fetchAll(db, sql: """
                select candidate.* from candidate
                join segment on segment.id = candidate.segment_id
                where segment.session_id = ?
                order by segment."index", candidate.ordinal
                """, arguments: [session.rawValue])
        }
    }

    /// A post-Finish disclosure waits for Okay in the landing or recording detail.
    /// Keep organizational prompts out of the timeline until then.
    static let awaitingDisclosure = """
        SELECT g.session_id FROM candidate c JOIN segment g ON g.id = c.segment_id
        WHERE c.kind = 'flag' AND c.status = 'pending'
        """

    /// A single read for the timeline. The detail screen can still review a hidden session.
    public func visiblePending() throws -> [Candidate] {
        try db.writer.read { db in
            try Candidate.fetchAll(db, sql: """
                SELECT c.* FROM candidate c
                JOIN segment g ON g.id = c.segment_id
                JOIN session s ON s.id = g.session_id
                WHERE s.hidden_from_timeline = 0 AND c.status = 'pending'
                  AND s.id NOT IN (\(Self.awaitingDisclosure))
                ORDER BY s.started_at DESC, s.id, g."index", c.ordinal
                """)
        }
    }

    /// A follow-up can point to an earlier memory outside its own segment.
    public func visibleCandidate(_ id: CandidateID) throws -> Candidate? {
        try db.writer.read { db in
            try Candidate.fetchOne(db, sql: """
                SELECT c.* FROM candidate c
                JOIN segment g ON g.id = c.segment_id
                JOIN session s ON s.id = g.session_id
                WHERE c.id = ? AND s.hidden_from_timeline = 0
                  AND s.id NOT IN (\(Self.awaitingDisclosure))
                """, arguments: [id.rawValue])
        }
    }

    public func pending(in session: SessionID) throws -> [Candidate] {
        try db.writer.read { db in
            try Candidate.fetchAll(db, sql: """
                select candidate.* from candidate
                join segment on segment.id = candidate.segment_id
                where segment.session_id = ? and candidate.status = 'pending'
                order by segment."index", candidate.ordinal
                """, arguments: [session.rawValue])
        }
    }

    /// Memory and person candidates the owner dismissed (not ones the validator rejected or the app withheld).
    public func dismissed(in session: SessionID) throws -> [Candidate] {
        try db.writer.read { db in
            try Candidate.fetchAll(db, sql: """
                select candidate.* from candidate
                join segment on segment.id = candidate.segment_id
                where segment.session_id = ? and candidate.status = 'dismissed' and candidate.rejection is null
                  and candidate.kind in ('memory', 'person')
                order by segment."index", candidate.ordinal
                """, arguments: [session.rawValue])
        }
    }

    /// The people the extractor found in this session's segments other than `segment`, earlier and later (PC-d, D30):
    /// a segment extracted again after a later one must not mint a handle the later one already used. First every
    /// person of a handle that a memory card names, then every person of a handle that only a person mention gives
    /// (D25). Within that, by segment index and ordinal. Waiting and kept rows count. A dismissed row does not, and
    /// neither does a continuation row (its "continues" marker): its people join the earlier card. A mention gives its
    /// text as the said name and no person id.
    public func handlePeople(inSession session: SessionID, except segment: SegmentID,
                             excluding excluded: Set<SegmentID> = []) throws -> [PersonOut] {
        let rows = try db.writer.read { db in
            try Candidate.fetchAll(db, sql: """
                select candidate.* from candidate
                join segment on segment.id = candidate.segment_id
                where segment.session_id = ? and segment.status <> 'localOnly' and candidate.status in ('pending', 'accepted')
                  and ((candidate.kind = 'memory' and candidate.rejection is null) or candidate.kind = 'person')
                  and segment."index" <> (select "index" from segment where id = ? and session_id = ?)
                order by segment."index", candidate.ordinal
                """, arguments: [session.rawValue, segment.rawValue, session.rawValue])
        }
        var cardPeople: [PersonOut] = []
        let said: [PersonOut] = rows.flatMap { row -> [PersonOut] in
            guard !excluded.contains(row.segmentID) else { return [] }
            if let memory = CandidatePayload.memory(row) {
                cardPeople += memory.handlePeople
                return memory.handlePeople
            }
            guard let mention = CandidatePayload.mention(row), let handle = mention.handle else { return [] }
            return [PersonOut(handle: handle, saidName: mention.text, relationText: mention.relationText, personID: nil)]
        }
        // Each handle's rank: its first place among the cards' people, else after them by its first place said.
        var rank: [String: Int] = [:]
        for person in cardPeople + said where rank[person.handle] == nil { rank[person.handle] = rank.count }
        // A stable sort: the fold takes entries in rank order and each handle's said names in the order said.
        return said.enumerated().sorted { (rank[$0.element.handle]!, $0.offset) < (rank[$1.element.handle]!, $1.offset) }.map(\.element)
    }

    /// True when any candidate of this version exists for the segment.
    public func hasCandidates(for segment: SegmentID, version: String) throws -> Bool {
        try db.writer.read { db in
            try Candidate.filter(Column("segment_id") == segment.rawValue && Column("extractor_version") == version).fetchCount(db) > 0
        }
    }
}

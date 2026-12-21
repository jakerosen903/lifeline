import Foundation
import GRDB

/// One row per recording. The recording scope never adds transcript text to the library index.
public struct RecordingHit: Sendable, Identifiable {
    public var id: SessionID { session.id }
    public let session: Session
    public let segmentID: SegmentID?
    public let startMs: Int
    public let excerpt: String?
    public let hasTranscript: Bool

    // The bounded query stays in memory with the result, so a tap can repeat the
    // visibility and matching checks without retaining the original transcript.
    fileprivate let query: String
}

extension SessionRepository {
    /// An empty query browses by date, including recordings still waiting for words.
    public func recordingHits(matching query: String) throws -> [RecordingHit] {
        try recordingHits(matching: String(query.prefix(SearchFold.maxQueryLength)), sessionID: nil)
    }

    /// Never open a stale timestamp after a hide, deletion, restore or transcript correction.
    public func visibleRecording(for hit: RecordingHit) throws -> Session? {
        guard let current = try recordingHits(matching: hit.query, sessionID: hit.id).first,
              current.session.startedAt == hit.session.startedAt, current.session.audioPath == hit.session.audioPath,
              current.segmentID == hit.segmentID, current.startMs == hit.startMs,
              current.excerpt == hit.excerpt, current.hasTranscript == hit.hasTranscript
        else { return nil }
        return current.session
    }

    private func recordingHits(matching query: String, sessionID: SessionID?) throws -> [RecordingHit] {
        try Task.checkCancellation()
        let browse = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let terms = SearchFold.queryWords(query)
        // As in library search, single-letter terms alone don't search spoken text.
        guard browse || terms.contains(where: { $0.count > 1 }) else { return [] }
        return try db.writer.read { db in
            let args: StatementArguments = sessionID.map { [$0.rawValue] } ?? []
            let rows = try Session.fetchCursor(db, sql: """
                SELECT s.* FROM session s
                WHERE s.ended_at IS NOT NULL AND s.hidden_from_timeline = 0 AND trim(s.audio_path) <> ''
                  AND (s.subject_entity_id IS NULL OR EXISTS (
                      SELECT 1 FROM entity e WHERE e.id = s.subject_entity_id AND e.hidden_from_timeline = 0))
                  \(sessionID == nil ? "" : "AND s.id = ?")
                ORDER BY s.started_at DESC, s.id
                """, arguments: args)
            var sessions: [Session] = []
            while let session = try rows.next() {
                try Task.checkCancellation()
                // A disclosure recorded only in the stage log has no safe segment boundary.
                guard let log = try? SessionArc.decode(session.stageLog),
                      !log.contains(where: { $0.reason.hasPrefix("disclosure") }) else { continue }
                sessions.append(session)
            }
            guard !sessions.isEmpty else { return [] }
            let eligible = Set(sessions.map(\.id))
            let protected = try Self.protectedRanges(in: db, eligible: eligible)
            // Cursor rows are transient. Don't sort the transcript in SQLite or
            // materialize it in Swift. Only one short excerpt per session survives.
            let segments = try Row.fetchCursor(db, sql: """
                SELECT id, session_id, start_ms, end_ms, status, \(browse ? "trim(text) <> '' AS has_text" : "text")
                FROM segment \(sessionID == nil ? "" : "WHERE session_id = ?")
                """, arguments: args)
            var withSegments = Set<SessionID>()
            var withVisibleSegments = Set<SessionID>()
            var withTranscript = Set<SessionID>()
            var best: [SessionID: RecordingMatch] = [:]
            while let row = try segments.next() {
                try Task.checkCancellation()
                let id = SessionID(rawValue: row["session_id"])
                guard eligible.contains(id) else { continue }
                withSegments.insert(id)
                let range = MsRange(start: row["start_ms"], end: row["end_ms"])
                guard SegmentStatus(rawValue: row["status"]) != nil,
                      protected[id]?.contains(where: { $0.overlapsOrUnknown(range) }) != true else { continue }
                withVisibleSegments.insert(id)
                if browse {
                    if row["has_text"] as Bool { withTranscript.insert(id) }
                    continue
                }
                guard let match = RecordingMatch(row: row, range: range, query: query, terms: terms) else { continue }
                if let previous = best[id], !match.precedes(previous) { continue }
                best[id] = match
            }
            return try sessions.compactMap { session in
                try Task.checkCancellation()
                let id = session.id
                let match = best[id]
                // A protected transcript must never be offered as an audio-only recording.
                guard browse ? (!withSegments.contains(id) || withVisibleSegments.contains(id)) : match != nil else { return nil }
                return RecordingHit(session: session, segmentID: match?.id, startMs: match?.start ?? 0,
                                    excerpt: match?.excerpt, hasTranscript: match != nil || withTranscript.contains(id), query: query)
            }
        }
    }

    /// A segment can have many spans, or none. Its text can include words outside
    /// any span. Withhold the whole source segment and overlapping transcriptions.
    /// Exclusion from AI has no effect on this local read.
    private static func protectedRanges(in db: Database, eligible: Set<SessionID>) throws -> [SessionID: [MsRange]] {
        let cursor = try Row.fetchCursor(db, sql: """
            WITH hidden_entity AS (SELECT id FROM entity WHERE hidden_from_timeline <> 0),
            hidden_memory AS (
                SELECT id FROM memory WHERE hidden_from_timeline <> 0 OR visibility <> 'timeline'
                UNION SELECT memory_id FROM moment_entity WHERE entity_id IN hidden_entity
            ),
            blocked(segment_id) AS (
                SELECT segment_id FROM memory_span WHERE memory_id IN hidden_memory
                UNION SELECT segment_id FROM entity_span WHERE entity_id IN hidden_entity
                UNION SELECT c.segment_id FROM candidate c JOIN memory m ON m.created_from_candidate_id = c.id
                    WHERE m.id IN hidden_memory
                UNION SELECT c.segment_id FROM candidate c JOIN entity e ON e.created_from_candidate_id = c.id
                    WHERE e.id IN hidden_entity
                UNION SELECT m.segment_id FROM mention m JOIN person p ON p.id = m.person_id
                    WHERE p.entity_id IN hidden_entity
                UNION SELECT segment_id FROM candidate WHERE rejection LIKE 'withheld%'
            )
            SELECT session_id, start_ms, end_ms, NULL AS flags FROM segment WHERE id IN blocked
            UNION ALL
            SELECT s.session_id, s.start_ms, s.end_ms, c.payload FROM segment s JOIN candidate c ON c.segment_id = s.id
            WHERE c.kind = 'flag'
            """)
        var ranges: [SessionID: [MsRange]] = [:]
        while let row = try cursor.next() {
            try Task.checkCancellation()
            let id = SessionID(rawValue: row["session_id"])
            guard eligible.contains(id) else { continue }
            if let payload = row["flags"] as String?,
               let flag = try? CandidatePayload.decode(Disclosure.self, from: payload),
               flag.safe { continue }
            ranges[id, default: []].append(MsRange(start: row["start_ms"], end: row["end_ms"]))
        }
        return ranges
    }
}

/// Flags without a recognizable current or legacy disclosure field fail closed.
private struct Disclosure: Decodable {
    let disclosure: DisclosureKind?
    let serious_disclosure: Bool?
    var safe: Bool {
        (disclosure != nil || serious_disclosure != nil)
            && (disclosure ?? DisclosureKind.none) == DisclosureKind.none && serious_disclosure != true
    }
}

private extension MsRange {
    var timed: Bool { start >= 0 && end > start }
    func overlapsOrUnknown(_ other: MsRange) -> Bool {
        !timed || !other.timed || (start < other.end && end > other.start)
    }
}

private struct RecordingMatch {
    let id: SegmentID
    let start: Int
    let excerpt: String
    let rank: Int

    init?(row: Row, range: MsRange, query: String, terms: [String]) {
        let text: String = row["text"]
        let words = SearchFold.words(text)
        guard Search.unshown(terms, by: words).isEmpty,
              let line = SearchSnippet.around(text, query: query) else { return nil }
        id = SegmentID(rawValue: row["id"])
        start = range.timed ? range.start : 0
        // A stray first word can precede the phrase by many sentences. Try
        // centring on a term outside the first window before choosing the line.
        let first = line.text
        let shown = SearchFold.words(first)
        let missing = Search.unshown(terms, by: shown)
        if !missing.isEmpty, let later = SearchSnippet.around(text, query: query, centredOn: missing),
           Search.unshown(terms, by: SearchFold.words(later.text)).count < missing.count {
            excerpt = later.text
        } else {
            excerpt = first
        }
        // Prefer a phrase in order, then a snippet showing every term.
        let visible = SearchFold.words(excerpt)
        let phrase = visible.indices.contains { i in
            visible.count - i >= terms.count && zip(visible[i...], terms).allSatisfy { $0.hasPrefix($1) }
        }
        rank = phrase ? 0 : (Search.unshown(terms, by: visible).isEmpty ? 1 : 2)
    }

    func precedes(_ other: Self) -> Bool {
        (rank, start, id.rawValue) < (other.rank, other.start, other.id.rawValue)
    }
}

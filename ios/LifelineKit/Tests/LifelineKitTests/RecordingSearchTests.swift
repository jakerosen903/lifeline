import Foundation
import GRDB
import Testing
@testable import LifelineKit

@Suite struct RecordingSearchTests {
    private struct Fixture {
        let db: AppDatabase
        let store: ExtractionStore
        var sessions: SessionRepository { store.sessions }

        init() throws {
            db = try AppDatabase.inMemory()
            store = ExtractionStore(db)
        }

        @discardableResult
        func recording(_ texts: [String], at date: TimeInterval = 100) throws -> (SessionID, [Segment]) {
            let (id, segments) = try StoreFixtures.session(in: sessions, segments: texts)
            var session = try #require(try sessions.fetch(id))
            session.startedAt = Date(timeIntervalSince1970: date)
            session.endedAt = session.startedAt.addingTimeInterval(30)
            session.transcriptionUnavailable = texts.isEmpty
            try sessions.update(session)
            for segment in segments { try sessions.setStatus(.localOnly, for: segment.id) }
            return (id, segments)
        }
    }

    @Test func localWordsNeedNoCardsAndNeverEnterLibrarySearch() throws {
        let f = try Fixture()
        let (id, parts) = try f.recording(["we took the train", "At Café O’Malley’s, a red-tiled roof."])
        let hits = try f.sessions.recordingHits(matching: "CAFE o'mal red–til")
        #expect(hits.map(\.id) == [id])
        let hit = try #require(hits.first)
        #expect(hit.segmentID == parts[1].id && hit.startMs == parts[1].startMs)
        #expect(hit.hasTranscript && hit.excerpt == "“At Café O’Malley’s, a red-tiled roof.”")
        #expect(try f.sessions.visibleRecording(for: hit)?.id == id)
        #expect(try f.sessions.recordingHits(matching: "train café").isEmpty)
        #expect(try f.sessions.recordingHits(matching: "iled").isEmpty)
        #expect(try f.sessions.recordingHits(matching: "…!?").isEmpty)
        #expect(try f.sessions.recordingHits(matching: "a b").isEmpty)
        #expect(try f.store.searchIndex().memories.isEmpty)
    }

    @Test func newestRecordingFirstAndBestPhraseOnceAtItsFirstOccurrence() throws {
        let f = try Fixture()
        let (newer, parts) = try f.recording(["red on the long road", "red road", "red road"], at: 500)
        let (older, _) = try f.recording(["road ran red"], at: 200)
        let hits = try f.sessions.recordingHits(matching: "red roa")
        #expect(hits.map(\.id) == [newer, older])
        let first = try #require(hits.first)
        #expect(first.excerpt == "“red road”")
        #expect(first.segmentID == parts[1].id && first.startMs == parts[1].startMs)
    }

    @Test func anIsolatedEarlyWordDoesNotDisplaceTheFullPhrase() throws {
        let f = try Fixture()
        try f.recording(["The blue curtains were still in the window when we drove up to the old blue house."])
        let hit = try #require(try f.sessions.recordingHits(matching: "blue house").first)
        #expect(hit.excerpt?.contains("blue house") == true)
        #expect(hit.excerpt?.contains("curtains") == false)
    }

    @Test func audioOnlyRowsBrowseByDateAndCanGainAnUntimedTranscript() throws {
        let f = try Fixture()
        let (audio, _) = try f.recording([], at: 400)
        let (ordinary, _) = try f.recording(["our little boat"])
        _ = try StoreFixtures.session(in: f.sessions, segments: ["unfinished boat"])
        let hits = try f.sessions.recordingHits(matching: "  ")
        #expect(hits.map(\.id) == [audio, ordinary])
        #expect(hits.map(\.hasTranscript) == [false, true])
        #expect(hits.allSatisfy { $0.startMs == 0 && $0.excerpt == nil && $0.segmentID == nil })
        #expect(try f.sessions.recordingHits(matching: "boat").map(\.id) == [ordinary])
        let delayed = Segment(id: .init(), sessionID: audio, index: 0, startMs: 90, endMs: 90, text: "my boat", status: .localOnly)
        try f.sessions.insert(delayed, words: [])
        let stale = try #require(hits.first)
        #expect(try f.sessions.visibleRecording(for: stale) == nil)
        let hit = try #require(try f.sessions.recordingHits(matching: "boat").first)
        #expect(hit.hasTranscript && hit.segmentID == delayed.id && hit.startMs == 0)
        #expect(try f.sessions.recordingHits(matching: "").first?.hasTranscript == true)
    }

    @Test func aHideDeletionOrTranscriptChangeInvalidatesOpenHits() throws {
        let f = try Fixture()
        let (id, parts) = try f.recording(["a green bicycle"])
        let hit = try #require(try f.sessions.recordingHits(matching: "green").first)
        let browse = try #require(try f.sessions.recordingHits(matching: "").first)
        try f.sessions.setHidden(id, true)
        #expect(try f.sessions.visibleRecording(for: hit) == nil)
        #expect(try f.sessions.visibleRecording(for: browse) == nil)
        #expect(try f.sessions.recordingHits(matching: "green").isEmpty)
        #expect(try f.sessions.recordingHits(matching: "").isEmpty)
        try f.sessions.setHidden(id, false)
        try f.db.writer.write { db in
            try db.execute(sql: "UPDATE segment SET text = 'a green car' WHERE id = ?", arguments: [parts[0].id.rawValue])
        }
        #expect(try f.sessions.visibleRecording(for: hit) == nil)
        try f.sessions.deleteSession(id)
        #expect(try f.sessions.visibleRecording(for: browse) == nil)
        #expect(try f.sessions.recordingHits(matching: "green").isEmpty)
    }

    @Test func oneHiddenSpanSuppressesItsWholeSegmentButNotOtherSegments() throws {
        let f = try Fixture()
        let (id, parts) = try f.recording(["yellow bird and other words", "blue bird"])
        let memory = try StoreFixtures.memory(in: f.store.memories, candidates: f.store.candidates, segment: parts[0].id)
        try f.store.memories.setExcluded(memory.id, true)
        let hit = try #require(try f.sessions.recordingHits(matching: "yellow").first)
        try f.store.memories.setHidden(memory.id, true)
        #expect(try f.sessions.visibleRecording(for: hit) == nil)
        #expect(try f.sessions.recordingHits(matching: "other").isEmpty)
        let safe = try #require(try f.sessions.recordingHits(matching: "bird").first)
        #expect(safe.id == id && safe.excerpt == "“blue bird”")
        let overlap = Segment(id: .init(), sessionID: id, index: 2, startMs: 150, endMs: 500, text: "yellow", status: .localOnly)
        try f.sessions.insert(overlap, words: [])
        #expect(try f.sessions.recordingHits(matching: "yellow").isEmpty)
    }

    @Test func hiddenPagePrivateMemoryAndMissingSpansFailClosed() throws {
        let f = try Fixture()
        let (_, parts) = try f.recording(["behind the hill"])
        let c = StoreFixtures.candidate(parts[0].id)
        try f.store.candidates.insert(c)
        var memory = StoreFixtures.memory(from: c.id)
        memory.visibility = .private
        // Simulate a legacy row whose span was lost but whose candidate remains.
        let legacy = memory
        try f.db.writer.write { try legacy.insert($0) }
        #expect(try f.sessions.recordingHits(matching: "hill").isEmpty)
        let entity = try f.store.entities.insert(type: .place, title: "The hill", candidate: c.id)
        try f.store.entities.setHidden(entity.id, true)
        try f.store.memories.delete(memory.id)
        #expect(try f.sessions.recordingHits(matching: "hill").isEmpty)
        #expect(try f.sessions.recordingHits(matching: "").isEmpty)
    }

    @Test func withheldRowsFlagsAndUnlocalizedDisclosuresNeverBecomeExcerpts() throws {
        let f = try Fixture()
        let (id, parts) = try f.recording(["secret beach", "secret path", "secret mountain", "secret room", "safe garden"])
        let hit = try #require(try f.sessions.recordingHits(matching: "beach").first)
        var withheld = StoreFixtures.candidate(parts[0].id)
        withheld.status = .dismissed
        withheld.rejection = ExtractionQueue.withheldReason
        try f.store.candidates.insert(withheld)
        let flags = Flags(disclosure: .present, wantsToStop: false, wantsToChangeSubject: false)
        let payloads = [try CandidatePayload.encode(flags), #"{"serious_disclosure":true}"#, "{}", try CandidatePayload.encode(Flags.none)]
        for (index, payload) in payloads.enumerated() {
            try f.store.candidates.insert(StoreFixtures.candidate(parts[index + 1].id, kind: .flag, payload: payload))
        }
        #expect(try f.sessions.visibleRecording(for: hit) == nil)
        #expect(try f.sessions.recordingHits(matching: "secret").isEmpty)
        #expect(try f.sessions.recordingHits(matching: "garden").first?.id == id)
        let (other, _) = try f.recording(["quiet cove"])
        let log = try SessionArc.encode([StageChange(stage: .windDown, at: .now, reason: "disclosure:present")])
        try f.sessions.updateStageLog(other, log)
        #expect(try f.sessions.recordingHits(matching: "cove").isEmpty)
        try f.sessions.updateStageLog(other, "invalid")
        #expect(try f.sessions.recordingHits(matching: "").map(\.id) == [id])
    }

    @Test func cancelledSearchReturnsNoPartialResults() async throws {
        let sessions = try Fixture().sessions
        let search = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try sessions.recordingHits(matching: "garden")
        }
        await #expect(throws: CancellationError.self) { try await search.value }
    }
}

import Foundation
import Synchronization
import Testing
@testable import LifelineKit

struct RecordingProcessorTests {
    @Test func processingOnlyTheChosenRecordingSendsItsWordsAndStoresReviewCardsOnce() async throws {
        let store = try ExtractionStore(.inMemory())
        let (old, _) = try StoreFixtures.session(in: store.sessions, segments: ["other private story"])
        try store.sessions.markEnded(old, at: .now)
        try store.profile.save(Profile(displayName: "Fictional", birthDate: nil, birthPlaceText: nil,
                                       freeText: "private biography", updatedAt: .now))
        _ = try store.people.insertPerson(displayName: "Private Alias")
        let (id, segments) = try StoreFixtures.session(in: store.sessions)
        try store.sessions.markEnded(id, at: .now)
        try store.sessions.retirePendingProcessing()
        let transport = FakeHTTPTransport([.response(status: 200, body: APIBodies.success())])
        let service = AnthropicExtractionService(apiKey: { "fixture" }, transport: transport)
        let processor = RecordingProcessor(store: store, service: service)
        #expect(try Set(processor.eligibleSessions()) == [old, id])
        #expect(transport.requests.isEmpty)
        #expect(try await processor.process(id))
        #expect(try await !processor.process(id))
        #expect(transport.requests.count == 1)
        let body = String(decoding: try #require(transport.requests.first?.httpBody), as: UTF8.self)
        #expect(body.contains(segments[0].text))
        #expect(!body.contains("other private story"))
        #expect(!body.contains("private biography"))
        #expect(!body.contains("Private Alias"))
        #expect(try store.candidates.pending(in: id).count == 1)
        #expect(try store.sessions.fetchSegment(segments[0].id)?.status == .extracted)
        #expect(try processor.eligibleSessions() == [old])
    }

    @Test func onlyEligibleWordsAreSent() async throws {
        let store = try ExtractionStore(.inMemory())
        let (id, segments) = try StoreFixtures.session(in: store.sessions, segments: [
            "never sent", "already processed", "pending", "failed", "excluded", " \n\t ", "already has cards", "excluded entity"
        ])
        try store.sessions.setStatus(.localOnly, for: segments[0].id)
        try store.sessions.setStatus(.extracted, for: segments[1].id)
        try store.sessions.setStatus(.failed, for: segments[3].id)
        try exclude(segments[4].id, store: store)
        let entity = try store.entities.insert(type: .thing, title: "Old bicycle")
        try store.entities.insertSpan(EntitySpan(entityID: entity.id, segmentID: segments[7].id, startMs: 0, endMs: 100, order: 0))
        try store.entities.setExcluded(entity.id, true)
        try store.candidates.insert(StoreFixtures.candidate(segments[6].id))
        let service = FakeExtractionService()
        let processor = RecordingProcessor(store: store, service: service)
        #expect(try !processor.isEligible(id))
        try await processor.process(id)
        try store.sessions.markEnded(id, at: .now)
        try store.sessions.setHidden(id, true)
        #expect(try await !processor.process(id))
        #expect(service.requests.isEmpty)
        #expect(try processor.eligibleSessions().isEmpty)
        try store.sessions.setHidden(id, false)
        try await processor.process(id)
        #expect(service.requests.map(\.segmentText) == ["never sent", "pending", "failed"])
        #expect(service.requests.allSatisfy { $0.packet.previousSegments.isEmpty })
        #expect(try !processor.isEligible(id))
    }

    @Test func excludedPageSubjectProtectsTheWholeRecordingWithoutSpans() async throws {
        let store = try ExtractionStore(.inMemory())
        let subject = try store.entities.insert(type: .thing, title: "Old bicycle")
        let (id, _) = try StoreFixtures.session(in: store.sessions, segments: ["first", "second"])
        var session = try #require(try store.sessions.fetch(id))
        session.startedFrom = .page
        session.subjectEntityID = subject.id
        session.endedAt = .now
        try store.sessions.update(session)
        try store.sessions.retirePendingProcessing()
        try store.entities.setExcluded(subject.id, true)
        let service = FakeExtractionService()
        let processor = RecordingProcessor(store: store, service: service)
        #expect(try !processor.isEligible(id))
        #expect(try processor.eligibleSessions().isEmpty)
        #expect(try await !processor.process(id))
        #expect(service.requests.isEmpty)
        try store.entities.setExcluded(subject.id, false)
        #expect(try processor.eligibleSessions() == [id])
    }

    @Test(arguments: [DisclosureKind.past, .present])
    func disclosureReachesReviewBeforeTheNextRequest(_ kind: DisclosureKind) async throws {
        let store = try ExtractionStore(.inMemory())
        let text = "the garden had a pomegranate tree"
        let (id, segments) = try StoreFixtures.session(in: store.sessions, segments: [text, text])
        try store.sessions.markEnded(id, at: .now)
        let flags = Flags(disclosure: kind, wantsToStop: false, wantsToChangeSubject: false)
        let memory = MemoryOut(ref: "m1", title: "The pomegranate tree", quote: "had a pomegranate tree",
                               segmentSpan: WordSpan(startWord: 2, endWord: 5), peopleRefs: [], placeText: nil,
                               anchors: [], collectionHint: nil, chapterHint: nil, confidence: 0.9)
        let service = FakeExtractionService([
            .success(ExtractorOutput(memories: [memory], mentions: [], flags: flags)),
            .success(ExtractorOutput(memories: [memory], mentions: [], flags: .none))
        ])
        let delivered = Mutex<Flags?>(nil)
        let processor = RecordingProcessor(store: store, service: service)
        try await processor.process(id) { value in
            #expect(service.requests.count == 1)
            delivered.withLock { $0 = value }
        }
        #expect(delivered.withLock { $0 } == flags)
        let candidates = try store.candidates.candidates(in: id)
        #expect(SessionWeight.of(candidates: candidates) == SessionWeight(heavy: true, presentDanger: kind == .present))
        let withheld = try #require(candidates.first { $0.kind == .memory && $0.segmentID == segments[0].id })
        #expect(withheld.rejection == ExtractionQueue.withheldReason)
        let response = try #require(candidates.first { $0.kind == .flag })
        #expect(response.status == .pending)
        #expect(try store.candidates.visiblePending().isEmpty)
        try store.candidates.acknowledgeDisclosures([response.id])
        #expect(try store.candidates.visiblePending().map(\.segmentID) == [segments[1].id])
    }

    @Test func retryResumesAtTheFirstUnprocessedSegment() async throws {
        let store = try ExtractionStore(.inMemory())
        let (id, segments) = try StoreFixtures.session(in: store.sessions, segments: ["first", "second", "third"])
        try store.sessions.markEnded(id, at: .now)
        try store.sessions.retirePendingProcessing()
        let service = FakeExtractionService([.success(ExtractorOutput(memories: [], mentions: [], flags: .none)), .failure(.unauthorized)])
        let processor = RecordingProcessor(store: store, service: service)
        await #expect(throws: ExtractionError.unauthorized) { try await processor.process(id) }
        #expect(try store.sessions.fetchSegment(segments[1].id)?.status == .localOnly)
        #expect(try processor.isEligible(id))
        try await processor.process(id)
        #expect(service.requests.map(\.segmentText) == ["first", "second", "second", "third"])
        #expect(try !processor.isEligible(id))
    }

    @Test func cancellingTheCallDiscardsTheReplyAndStopsBeforeTheNextSegment() async throws {
        let store = try ExtractionStore(.inMemory())
        let (id, _) = try StoreFixtures.session(in: store.sessions, segments: ["first", "second"])
        try store.sessions.markEnded(id, at: .now)
        try store.sessions.retirePendingProcessing()
        let service = DuringRequest { withUnsafeCurrentTask { $0?.cancel() } }
        let processor = RecordingProcessor(store: store, service: service)
        let call = Task { try await processor.process(id) }
        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(service.fake.requests.count == 1)
        #expect(try store.sessions.segments(in: id).allSatisfy { $0.status == .localOnly })
    }

    @Test(arguments: ["delete", "hide", "exclude"])
    func lateReplyCannotCommitAfterAChange(_ change: String) async throws {
        let store = try ExtractionStore(.inMemory())
        let (id, segments) = try StoreFixtures.session(in: store.sessions)
        try store.sessions.markEnded(id, at: .now)
        try store.sessions.retirePendingProcessing()
        let service = DuringRequest {
            switch change {
            case "delete": try store.sessions.delete(id)
            case "hide": try store.sessions.setHidden(id, true)
            default: try exclude(segments[0].id, store: store)
            }
        }
        let processor = RecordingProcessor(store: store, service: service)
        #expect(try await !processor.process(id), "A revoked request is skipped and needs no retry")
        #expect(service.fake.requests.count == 1)
        #expect(try store.sessions.fetchSegment(segments[0].id)?.status != .extracted)
        #expect(try store.candidates.candidates(in: id).isEmpty)
        #expect(try !processor.isEligible(id))
    }
}

/// Exclude a span independently of whether the segment already has suggestions.
private func exclude(_ id: SegmentID, store: ExtractionStore) throws {
    let memory = Memory(id: .init(), title: "Old tree", summaryQuote: "I remember", visibility: .timeline, chapterID: nil,
                        createdFromCandidateID: nil, createdAt: .now, excludedFromAI: true)
    let span = MemorySpan(memoryID: memory.id, segmentID: id, startMs: 0, endMs: 100, order: 0)
    try store.memories.insert(memory, spans: [span], people: [], places: [], anchors: [])
}

/// Simulate a change while the response is in flight, without a race against a timer.
private struct DuringRequest: ExtractionService {
    let fake = FakeExtractionService()
    let change: @Sendable () throws -> Void
    var version: String { fake.version }

    func extract(_ request: ExtractionRequest) async throws(ExtractionError) -> ExtractionResponse {
        let response = try await fake.extract(request)
        do { try change() } catch { throw .badOutput("failed test setup") }
        return response
    }
}

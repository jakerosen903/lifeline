import Foundation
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
        await #expect(throws: CandidateRepository.Error.statusChanged) { try await processor.process(id) }
        #expect(service.fake.requests.count == 1)
        #expect(try store.sessions.fetchSegment(segments[0].id)?.status != .extracted)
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

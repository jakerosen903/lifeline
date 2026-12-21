import Foundation
import GRDB
import Testing
@testable import LifelineKit

struct RecordingReconciliationTests {
    private struct Fixture {
        let database: AppDatabase
        let store: ExtractionStore
        let actions: CandidateActions

        init() throws {
            database = try AppDatabase.inMemory()
            store = ExtractionStore(database)
            actions = CandidateActions(store: store)
        }

        func card(_ sentence: String, title: String, people: [String] = [], place: String? = nil,
                  anchors: [AnchorOut] = [], story: String? = nil, prefix: [String] = [],
                  continuation: String? = nil) throws -> (session: SessionID, segment: Segment, card: Candidate) {
            let lines = prefix + [sentence] + (continuation.map { [$0] } ?? [])
            let (session, segments) = try StoreFixtures.session(in: store.sessions, segments: lines)
            let segment = segments[prefix.count]
            let extras = continuation.map { [ExtraSpan(segmentID: segments.last!.id.rawValue, startWord: 0, endWord: $0.split(separator: " ").count - 1)] } ?? []
            let output = MemoryOut(ref: "m1", kind: .event, title: title, quote: sentence,
                                   segmentSpan: .init(startWord: 0, endWord: sentence.split(separator: " ").count - 1),
                                   peopleRefs: people, placeText: place, anchors: anchors, storyTitleHint: story,
                                   collectionHint: nil, chapterHint: nil, confidence: 0.95, extraSpans: extras)
            let card = StoreFixtures.candidate(segment.id, payload: try CandidatePayload.encode(output))
            try store.candidates.insert(card)
            return (session, segment, card)
        }

        func year(_ year: Int) -> AnchorOut {
            AnchorOut(phrase: "in \(year)", relation: .absolute, targetText: nil, value: String(year))
        }
    }

    @Test func deletingFirstTellingRebuildsFromSurvivorsAndDeletingLastRemovesTheMemory() throws {
        let f = try Fixture()
        let a = try f.card("In 1996 Liana and I visited Juniperquay", title: "Juniperquay", people: ["Liana"],
                           place: "Juniperquay", anchors: [f.year(1996)], story: "Juniperquay holiday")
        let memory = try f.actions.acceptMemory(a.card).memory
        let story = try f.actions.createStory(title: "Juniperquay holiday", containing: [memory.id])
        let b = try f.card("In 2005 Mona and I visited Copperlake", title: "A day at Copperlake", people: ["Mona"],
                           place: "Copperlake", anchors: [f.year(2005)])
        _ = try f.actions.mergeCandidate(b.card, into: memory.id)
        try f.store.embeddings.upsert(memory: memory.id, model: "test", vector: [1, 2])
        try f.store.tags.tag(.memory, memory.id.rawValue, "family")
        try f.database.writer.write { db in
            try CuriosityItem(id: .init(), kind: .droppedThread, text: "Juniperquay?", payoffCount: 1,
                              status: .open, sourceMemoryID: nil, targetMemoryID: memory.id).insert(db)
        }

        try f.store.sessions.deleteSession(a.session)
        let survivor = try #require(try f.store.memories.fetch(memory.id))
        #expect(survivor.createdFromCandidateID == b.card.id)
        #expect(survivor.title == "A day at Copperlake")
        #expect(survivor.summaryQuote == b.segment.text)
        #expect(survivor.range.earliest?.year == 2005)
        #expect(survivor.range.evidenceText == "in 2005")
        #expect(try f.store.memories.anchors(of: memory.id).map(\.phrase) == ["in 2005"])
        #expect(try f.store.memories.people(of: memory.id).map(\.displayName) == ["Mona"])
        #expect(try f.store.memories.places(of: memory.id).map(\.nameText) == ["Copperlake"])
        #expect(try f.store.embeddings.vector(of: memory.id) == nil)
        #expect(try f.store.stories.story(id: story.id)?.title == nil)
        #expect(try f.store.candidates.fetch(a.card.id) == nil)
        #expect(try f.store.sessions.fetch(b.session) != nil)
        let index = try f.store.searchIndex()
        #expect(Search.run("Juniperquay", in: index)?.isEmpty == true)
        #expect(Search.run("Liana", in: index)?.isEmpty == true)
        #expect(Search.run("Copperlake", in: index)?.memories.map(\.id) == [memory.id])
        let packet = try ContextPacketBuilder.build(segment: b.segment, previous: [], people: [], memories: f.store.memories.allMemories(),
                                                    profileFreeText: nil, stage: "open", curiosity: f.store.curiosity.open(),
                                                    entities: f.store.entities.allEntities().map { ($0, nil) })
        #expect(try !String(decoding: packet.encodedJSON(), as: UTF8.self).contains("Juniperquay"))

        try f.store.sessions.deleteSession(b.session)
        #expect(try f.store.memories.fetch(memory.id) == nil)
        #expect(try f.store.stories.story(id: story.id) == nil)
        #expect(try f.store.tags.all().isEmpty)
        #expect(try f.store.curiosity.open().isEmpty)
    }

    @Test func deletingRetellingDropsItsDateButKeepsOwnersChoices() throws {
        let f = try Fixture()
        let a = try f.card("We took the ferry", title: "Ferry ride")
        let memory = try f.actions.acceptMemory(a.card).memory
        let b = try f.card("We sailed in 1997 with Bo", title: "Boat trip", people: ["Bo"], anchors: [f.year(1997)])
        _ = try f.actions.mergeCandidate(b.card, into: memory.id)
        let person = try #require(try f.store.memories.people(of: memory.id).first)
        try f.actions.linkPerson(person.id, to: memory.id, roleText: nil)
        try f.actions.renameMemory(memory.id, to: "Our own route")
        try f.store.memories.setHidden(memory.id, true)
        try f.store.memories.setExcluded(memory.id, true)
        #expect(try f.store.memories.fetch(memory.id)?.range.earliest?.year == 1997)

        try f.store.sessions.deleteSession(b.session)
        let kept = try #require(try f.store.memories.fetch(memory.id))
        #expect(kept.range == .unplaced)
        #expect(kept.title == "Our own route")
        #expect(kept.summaryQuote == a.segment.text && kept.createdFromCandidateID == a.card.id)
        #expect(kept.hiddenFromTimeline && kept.excludedFromAI)
        let link = try #require(try f.store.entities.links(of: kept.id).first?.link)
        #expect(link.origin == .confirmed && link.roleText == nil && link.personHandle == nil)
        #expect(try f.store.memories.anchors(of: kept.id).isEmpty)
    }

    @Test func tellingOrderWinsOverSegmentIndexAndContinuationsFollowTheirTelling() throws {
        let f = try Fixture()
        let a = try f.card("An old station", title: "Station")
        let memory = try f.actions.acceptMemory(a.card).memory
        let b = try f.card("Waiting on the platform", title: "Platform", prefix: ["A different scene"], continuation: "in the rain")
        let c = try f.card("A whistle", title: "Whistle")
        _ = try f.actions.mergeCandidate(b.card, into: memory.id)
        _ = try f.actions.mergeCandidate(c.card, into: memory.id)
        try f.actions.renameMemory(memory.id, to: "My own heading")
        try f.actions.setStatedRange(memory.id, .stated(year: 2001))
        try f.store.sessions.deleteSession(a.session)
        let spans = try f.store.memories.spans(of: memory.id)
        #expect(spans.map(\.order) == [0, 1, 2])
        #expect(spans.map(\.candidateID) == [b.card.id, nil, c.card.id])
        #expect(spans.map(\.continuesOrder) == [nil, 0, nil])
        let kept = try #require(try f.store.memories.fetch(memory.id))
        #expect(kept.title == "My own heading" && kept.range == .stated(year: 2001))
        #expect(kept.summaryQuote == b.segment.text)
        try f.store.sessions.deleteSession(b.session)
        #expect(try f.store.memories.spans(of: memory.id).map(\.segmentID) == [c.segment.id])
        #expect(try f.store.memories.fetch(memory.id)?.createdFromCandidateID == c.card.id)
    }

    @Test func candidateLessSurvivorKeepsItsExactAudioAndOnlyWordsInsideTheSpan() throws {
        let f = try Fixture()
        let a = try f.card("Delicate porcelain", title: "Porcelain")
        let memory = try f.actions.acceptMemory(a.card).memory
        let (session, segments) = try StoreFixtures.session(in: f.store.sessions, segments: ["before painted glass after"])
        let segment = segments[0]
        try f.database.writer.write { db in
            try MemorySpan(memoryID: memory.id, segmentID: segment.id, startMs: 500, endMs: 1400, order: 1, continuesOrder: 0).insert(db)
        }

        try f.store.sessions.deleteSession(a.session)
        let kept = try #require(try f.store.memories.fetch(memory.id))
        #expect(kept.createdFromCandidateID == nil && kept.excludedFromAI)
        #expect(kept.summaryQuote == "painted glass")
        let span = try #require(try f.store.memories.spans(of: memory.id).first)
        #expect(span.order == 0 && span.continuesOrder == nil && span.candidateID == nil)
        #expect(span.segmentID == segment.id && span.startMs == 500 && span.endMs == 1400)
        #expect(try f.store.sessions.segments(in: session) == [segment])
    }

    @Test func removingALaterAnchorAlsoRetiresItsBorrowedPlaceholder() throws {
        let f = try Fixture()
        let a = try f.card("We cycled together", title: "Cycling")
        let memory = try f.actions.acceptMemory(a.card).memory
        let anchor = AnchorOut(phrase: "before Cloverfield", relation: .before, targetText: "Cloverfield", value: nil)
        let b = try f.card("That was before Cloverfield", title: "Cloverfield", anchors: [anchor])
        _ = try f.actions.mergeCandidate(b.card, into: memory.id)
        #expect(try f.store.curiosity.open().contains { $0.text == "Cloverfield" })
        try f.store.sessions.deleteSession(b.session)
        #expect(try f.store.curiosity.open().isEmpty)
        #expect(try f.store.memories.allMemories().map(\.id) == [memory.id])
    }

    @Test func sharedPlaceKeepsItsSurvivingRecordingAndItsPrivacy() throws {
        let f = try Fixture()
        let a = try f.card("I saw the dunes at Marsh Bay", title: "Dunes", place: "Marsh Bay")
        let memory = try f.actions.acceptMemory(a.card).memory
        let bay = try #require(try f.store.memories.places(of: memory.id).first)
        let b = try f.card("I swam at Marsh Bay", title: "Swimming", place: "Marsh Bay")
        try f.store.sessions.setHidden(b.session, true)
        _ = try f.actions.mergeCandidate(b.card, into: memory.id)
        #expect(try f.store.entities.spans(of: bay.entityID).map(\.segmentID) == [a.segment.id])
        try f.store.sessions.deleteSession(a.session)
        #expect(try f.store.memories.fetch(memory.id)?.hiddenFromTimeline == true)
        #expect(try f.store.memories.places(of: memory.id).map(\.id) == [bay.id])
        #expect(try f.store.entities.spans(of: bay.entityID).map(\.segmentID) == [b.segment.id])
    }

    @Test func aDateInferredFromDeletedEvidenceIsWithdrawnWithoutChangingOtherDates() throws {
        let f = try Fixture()
        let a = try f.card("I graduated in 2004", title: "Graduation", anchors: [f.year(2004)])
        _ = try f.actions.acceptMemory(a.card)
        let b = try f.card("I moved before graduation", title: "Packing up", anchors: [
            AnchorOut(phrase: "before graduation", relation: .before, targetText: "graduation", value: nil)
        ])
        let dependent = try f.actions.acceptMemory(b.card).memory
        let c = try f.card("We saw a parade", title: "Parade")
        let other = try f.actions.acceptMemory(c.card).memory
        let date = TimeRange.year(1980, origin: .inferred, evidence: "an unrelated estimate")
        try f.store.memories.updateRange(other.id, date)
        #expect(try f.store.memories.fetch(dependent.id)?.range.origin == .inferred)

        try f.store.sessions.deleteSession(a.session)
        #expect(try f.store.memories.fetch(dependent.id)?.range == .unplaced)
        #expect(try f.store.memories.anchors(of: dependent.id).first?.targetID == nil)
        #expect(try f.store.memories.fetch(other.id)?.range == date)
    }

    @Test func callerRollbackRestoresBothTellingsAndAllTheirEvidence() throws {
        enum Failure: Error { case afterReconciliation }
        let f = try Fixture()
        let a = try f.card("In 1984 I met Bea", title: "Meeting Bea", people: ["Bea"], anchors: [f.year(1984)])
        let memory = try f.actions.acceptMemory(a.card).memory
        let b = try f.card("We met on the train", title: "By rail")
        _ = try f.actions.mergeCandidate(b.card, into: memory.id)
        let before = try #require(try f.store.memories.snapshot(of: memory.id))
        #expect(throws: Failure.afterReconciliation) {
            try f.database.writer.write { db in
                try RecordingReconciliation.removeTellings(of: a.session, in: db)
                throw Failure.afterReconciliation
            }
        }
        let after = try #require(try f.store.memories.snapshot(of: memory.id))
        #expect(before.memory == after.memory && before.spans == after.spans)
        #expect(before.links == after.links && before.anchors == after.anchors)
    }
}

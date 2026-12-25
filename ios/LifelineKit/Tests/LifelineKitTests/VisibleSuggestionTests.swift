import Testing
@testable import LifelineKit

@Test func hiddenRecordingKeepsItsOwnCardsButDropsOutOfEverydaySuggestions() throws {
    let store = ExtractionStore(try AppDatabase.inMemory())
    let (hidden, first) = try StoreFixtures.session(in: store.sessions)
    let (_, second) = try StoreFixtures.session(in: store.sessions)
    for segment in [first[0], second[0]] {
        try store.candidates.insert(StoreFixtures.candidate(segment.id))
        try store.people.insertMention(Mention(id: .init(), segmentID: segment.id, text: "Lee", status: .unresolved, personID: nil))
    }
    try store.sessions.setHidden(hidden, true)
    let original = try #require(store.candidates.pending(in: hidden).first)
    #expect(try store.candidates.visibleCandidate(original.id) == nil)
    #expect(try store.candidates.visiblePending().map(\.segmentID) == [second[0].id])
    #expect(try store.people.visibleUnresolvedMentions().map(\.segmentID) == [second[0].id])
    #expect(try store.people.mentions(in: first[0].id).count == 1)
    try store.sessions.setHidden(hidden, false)
    #expect(try store.candidates.visibleCandidate(original.id) != nil)
    #expect(try store.candidates.visiblePending().count == 2)
    #expect(try store.people.visibleUnresolvedMentions().count == 2)
}

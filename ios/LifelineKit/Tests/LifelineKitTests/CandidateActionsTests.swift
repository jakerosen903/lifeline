import Foundation
import Testing
@testable import LifelineKit

private struct Env {
    let store: ExtractionStore, actions: CandidateActions, session: SessionID, segment: Segment, words: [Word]
    init(text: String = "the garden had a pomegranate tree and my mother picked them in Fresno") throws {
        let db = try AppDatabase.inMemory()
        store = ExtractionStore(db)
        actions = CandidateActions(store: store)
        (session, _) = try StoreFixtures.session(in: store.sessions, segments: [text])
        segment = try store.sessions.segments(in: session)[0]
        words = try store.sessions.words(in: segment.id)
    }

    func memoryCandidate(people: [String] = ["my mother"], place: String? = nil, anchors: [AnchorOut] = [], span: WordSpan = WordSpan(startWord: 1, endWord: 3), ordinal: Int = 0) throws -> Candidate {
        let out = MemoryOut(ref: "m1", title: "The pomegranate tree", quote: "garden had a", segmentSpan: span, peopleRefs: people, placeText: place,
                            anchors: anchors, collectionHint: nil, chapterHint: nil, confidence: 0.9)
        let c = StoreFixtures.candidate(segment.id, ordinal: ordinal, kind: .memory, payload: try CandidatePayload.encode(out))
        try store.candidates.insert(c)
        return c
    }

    func mentionCandidate(_ text: String = "my mother", ordinal: Int = 1, relation: String? = nil) throws -> Candidate {
        let out = MentionOut(text: text, kind: .person, likelyAliasOfPersonID: nil, confidence: 0.8, relationText: relation)
        let c = StoreFixtures.candidate(segment.id, ordinal: ordinal, kind: .person, payload: try CandidatePayload.encode(out))
        try store.candidates.insert(c)
        return c
    }
}

@Test func acceptMemoryWritesSpanInMillisecondsFromWords() throws {
    let env = try Env()
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: []))
    let spans = try env.store.memories.spans(of: accepted.memory.id)
    #expect(spans.count == 1 && spans[0].startMs == env.words[1].startMs && spans[0].endMs == env.words[3].endMs && spans[0].order == 0)
    #expect(accepted.memory.summaryQuote == "garden had a" && accepted.memory.title == "The pomegranate tree" && accepted.memory.isUnplaced)
    #expect(try env.store.candidates.fetch(try #require(accepted.memory.createdFromCandidateID))?.status == .accepted)
}

private struct DateComparison {
    let env: Env
    let subject: MemoryRef
    let sibling: MemoryRef
    let siblingSession: SessionID
    let question: RelativeQuestion

    init(withAnchor: Bool = false) throws {
        let env = try Env()
        self.env = env
        let store = env.store
        func memory(_ title: String, _ range: TimeRange, _ segment: SegmentID) throws -> MemoryRef {
            let row = try StoreFixtures.memory(in: store.memories, candidates: store.candidates, segment: segment, title: title)
            try store.memories.updateRange(row.id, range)
            return MemoryRef(id: row.id, title: title, range: range, primarySpan: .init(segmentID: segment, startMs: 0, endMs: 1_000))
        }
        let (session, segments) = try StoreFixtures.session(in: store.sessions)
        siblingSession = session
        subject = try memory("The bear", .span(.firstOfYear(1996), .lastOfYear(2001), granularity: .year,
                                               origin: .inferred, evidence: "one of those summers"), env.segment.id)
        sibling = try memory("The wagon", .stated(year: 1998), segments[0].id)
        if withAnchor {
            try store.memories.insertAnchor(Anchor(id: .init(), memoryID: subject.id, phrase: "around the trip",
                                                   relation: .during, targetKind: .memory, targetID: sibling.id.rawValue,
                                                   targetText: sibling.title, value: nil, resolved: false))
        }
        let anchors = try store.memories.anchors(of: subject.id)
        let shown = RelativeQuestions.question(for: subject, anchors: anchors, placed: [sibling], siblings: [sibling], birthDate: nil, config: .default)
        question = try #require(shown)
    }

    func answer() throws {
        let choice = try #require(question.choices.first { $0.id == "before" })
        try env.actions.answer(question, with: choice)
    }
}

@Test func aDateAnswerCannotReplaceACorrectionOrUseAnOldComparisonYear() throws {
    let f = try DateComparison()
    let repo = f.env.store.memories
    try repo.updateRange(f.sibling.id, .stated(year: 2000))
    try f.answer()
    #expect(try repo.fetch(f.subject.id)?.range == f.subject.range)
    try repo.updateRange(f.sibling.id, f.sibling.range)
    try repo.updateRange(f.subject.id, .stated(year: 1997))
    try f.answer()
    #expect(try repo.fetch(f.subject.id)?.range == .stated(year: 1997))
}

@Test func hidingEitherSideOfADateQuestionPreventsAnAnswer() throws {
    let f = try DateComparison()
    let repo = f.env.store.memories
    for id in [f.subject.id, f.sibling.id] {
        try repo.setHidden(id, true)
        #expect(try !repo.memoriesForDateQuestions().map(\.id).contains(id))
        try f.answer()
        #expect(try repo.fetch(f.subject.id)?.range == f.subject.range)
        try repo.setHidden(id, false)
    }
    try f.env.store.sessions.setHidden(f.siblingSession, true)
    #expect(try repo.memoriesForDateQuestions().map(\.id) == [f.subject.id])
    try f.answer()
    #expect(try repo.fetch(f.subject.id)?.range == f.subject.range)
}

@Test func aRelativeAnchorSettlesOnlyWithAnUnchangedComparison() throws {
    let f = try DateComparison(withAnchor: true)
    let repo = f.env.store.memories
    try repo.updateTitle(f.sibling.id, "Another trip")
    try f.answer()
    #expect(try repo.anchors(of: f.subject.id).first?.resolved == false)
    #expect(try repo.fetch(f.subject.id)?.range == f.subject.range)
    try repo.updateTitle(f.sibling.id, f.sibling.title)
    try f.answer()
    #expect(try repo.anchors(of: f.subject.id).first?.resolved == true)
    #expect(try repo.fetch(f.subject.id)?.range.displayText == "before The wagon (1998)")
}

@Test func peopleRefMatchingAnAliasLinksWithoutAMention() throws {
    let env = try Env()
    let mom = try env.store.people.insertPerson(displayName: "Rosa")
    try env.store.people.addAlias("my mother", to: mom.id)
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: ["My Mother"]))
    #expect(accepted.newMentions.isEmpty)
    #expect(try env.store.memories.people(of: accepted.memory.id).map(\.id) == [mom.id])
    #expect(try env.store.people.mentions(status: .unresolved).isEmpty)
    // A relation phrase only one person holds is the owner's own words: no mark (rule 2).
    #expect(try env.store.entities.links(of: accepted.memory.id).map(\.link.origin) == [.said])
}

// Task 3: an unknown name no longer waits as a mention; Keep makes a person marked new.
@Test func unknownPeopleRefBecomesANewPerson() throws {
    let env = try Env()
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: ["my mother"]))
    #expect(accepted.newMentions.isEmpty)
    #expect(try env.store.people.mentions(status: .unresolved).isEmpty)
    #expect(try env.store.memories.people(of: accepted.memory.id).map(\.displayName) == ["my mother"])
    #expect(try env.store.entities.links(of: accepted.memory.id).map(\.link.origin) == [.new])
}

@Test func samePersonTwiceInOneSegmentLinksOnce() throws {
    let env = try Env()
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: ["my mother", "My mother"]))
    #expect(accepted.newMentions.isEmpty)
    #expect(try env.store.memories.people(of: accepted.memory.id).map(\.displayName) == ["my mother"])
    #expect(try env.store.people.people().filter { !$0.isOwner }.count == 1, "one new person for the two refs")
}

// The answers to "Who's this?" are tested on a group phrase: since Task 3 it is the only said
// name Keep leaves as a mention.
@Test func resolveExistingPersonLinksTheMemory() throws {
    let env = try Env()
    let rosa = try env.store.people.insertPerson(displayName: "Rosa")
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: ["our parents"]))
    _ = try env.actions.resolveMention(accepted.newMentions[0].id, to: .existing(rosa.id))
    #expect(try env.store.memories.people(of: accepted.memory.id).map(\.id) == [rosa.id])
    #expect(try env.store.people.mention(id: accepted.newMentions[0].id)?.status == .resolved)
}

@Test func notAPersonLinksNothing() throws {
    let env = try Env()
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: ["our parents"]))
    #expect(try env.actions.resolveMention(accepted.newMentions[0].id, to: .notAPerson) == nil)
    #expect(try env.store.memories.people(of: accepted.memory.id).isEmpty)
    #expect(try env.store.people.mention(id: accepted.newMentions[0].id)?.status == .notAPerson)
}

@Test func acceptTwiceIsRejected() throws {
    let env = try Env()
    let candidate = try env.memoryCandidate(people: [])
    _ = try env.actions.acceptMemory(candidate)
    #expect(throws: CandidateActions.Error.notPending) { try env.actions.acceptMemory(candidate) }
    #expect(try env.store.memories.memories(in: env.session).count == 1)
}

@Test func dismissMarksTheCandidate() throws {
    let env = try Env()
    let candidate = try env.memoryCandidate(people: [])
    try env.actions.dismiss(candidate)
    #expect(try env.store.candidates.fetch(candidate.id)?.status == .dismissed)
    #expect(throws: CandidateActions.Error.notPending) { try env.actions.acceptMemory(candidate) }
}

@Test func placeTextCreatesPlaceAndLink() throws {
    let env = try Env()
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: [], place: "Fresno"))
    #expect(try env.store.memories.places(of: accepted.memory.id).map(\.nameText) == ["Fresno"])
}

@Test func anchorsAreStoredUnresolved() throws {
    let env = try Env()
    let anchor = AnchorOut(phrase: "when I was six", relation: .age, targetText: nil, value: "6")
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: [], anchors: [anchor]))
    let stored = try env.store.memories.anchors(of: accepted.memory.id)
    #expect(stored.count == 1 && stored[0].phrase == "when I was six" && stored[0].relation == .age && !stored[0].resolved && stored[0].targetKind == .none)
}

@Test func acceptMentionCreatesTheMentionRowOnce() throws {
    let env = try Env()
    let candidate = try env.mentionCandidate("my mother")
    let mention = try env.actions.acceptMention(candidate)
    #expect(mention.text == "my mother" && mention.status == .unresolved)
    #expect(try env.store.candidates.fetch(candidate.id)?.status == .accepted)
    let again = try env.actions.acceptMention(candidate)
    #expect(again.id == mention.id)
    #expect(try env.store.people.mentions(status: .unresolved).count == 1)
}

@Test func resolvingAMentionCandidateLinksMemoriesFromTheSameSegment() throws {
    let env = try Env()
    let memory = try env.actions.acceptMemory(try env.memoryCandidate(people: ["our parents"], ordinal: 0))
    // The memory already queued "our parents"; the mention card for the same phrase reuses that row.
    let mention = try env.actions.acceptMention(try env.mentionCandidate("our parents", ordinal: 1))
    #expect(mention.id == memory.newMentions[0].id)
    _ = try env.actions.resolveMention(mention.id, to: .new(displayName: "Rosa"))
    #expect(try env.store.memories.people(of: memory.memory.id).map(\.displayName) == ["Rosa"])
}

@Test func wrongKindIsRejected() throws {
    let env = try Env()
    let mention = try env.mentionCandidate()
    #expect(throws: CandidateActions.Error.wrongKind) { try env.actions.acceptMemory(mention) }
    let memory = try env.memoryCandidate(people: [])
    #expect(throws: CandidateActions.Error.wrongKind) { try env.actions.acceptMention(memory) }
}

@Test func resolveNewReusesAKnownPerson() throws {
    let env = try Env()
    let rosa = try env.store.people.insertPerson(displayName: "Rosa")
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: ["our parents"]))
    let person = try #require(try env.actions.resolveMention(accepted.newMentions[0].id, to: .new(displayName: "rosa ")))
    #expect(person.id == rosa.id, "typing a name the app knows must not make a second person")
    #expect(try env.store.people.people().filter { !$0.isOwner }.count == 1)
}

// Task 3: an answer carries inside one recording only. It used to answer every recording.
@Test func resolvingOneMentionLeavesOtherRecordingsAlone() throws {
    let env = try Env()
    let other = try StoreFixtures.session(in: env.store.sessions, segments: ["my mother sang"])
    let later = Mention(id: .init(), segmentID: other.1[0].id, text: "My Mother", status: .unresolved, personID: nil)
    try env.store.people.insertMention(later)
    let mention = try env.actions.acceptMention(try env.mentionCandidate("my mother"))
    _ = try #require(try env.actions.resolveMention(mention.id, to: .new(displayName: "Rosa")))
    #expect(try env.store.people.mention(id: later.id)?.personID == nil)
    #expect(try env.store.people.mentions(status: .unresolved).map(\.id) == [later.id])
}

@Test func acceptMemoryWritesMemoryAndCandidateStatusTogether() throws {
    let env = try Env()
    // A span the words cannot satisfy fails inside the write; the candidate must stay pending.
    let candidate = try env.memoryCandidate(people: [], span: WordSpan(startWord: 0, endWord: 99))
    #expect(throws: CandidateActions.Error.emptySpan) { try env.actions.acceptMemory(candidate) }
    #expect(try env.store.candidates.fetch(candidate.id)?.status == .pending)
    #expect(try env.store.memories.memories(in: env.session).isEmpty)
}

@Test func resolvingAMentionSavesTheKinPhraseAsAnAlias() throws {
    let env = try Env(text: "my mom Marcel made dinner")
    let mention = try env.actions.acceptMention(try env.mentionCandidate("Marcel", relation: "my mom"))
    #expect(mention.relationText == "my mom")
    let person = try #require(try env.actions.resolveMention(mention.id, to: .new(displayName: "Marcelle")))
    #expect(try env.store.people.aliases(of: person.id).map(\.text).sorted() == ["Marcel", "Marcelle", "my mom"])
    #expect(try env.store.people.findPerson(matching: "my mom")?.id == person.id)
}

// Task 3: Keep writes no mention for a name, so the first row comes from a person card without the phrase.
@Test func chipAddsTheKinPhraseToTheRowWrittenWithoutIt() throws {
    let env = try Env(text: "the garden had a pomegranate tree and my sister Maya climbed it")
    let written = try env.actions.acceptMention(try env.mentionCandidate("Maya", ordinal: 3))
    #expect(written.text == "Maya" && written.relationText == nil, "the first card gave the name without the phrase")
    let mention = try env.actions.acceptMention(try env.mentionCandidate("Maya", ordinal: 1, relation: "my sister"))
    #expect(mention.id == written.id && mention.relationText == "my sister")
    #expect(try env.store.people.mention(id: written.id)?.relationText == "my sister")
    _ = try env.actions.acceptMention(try env.mentionCandidate("maya", ordinal: 2, relation: "my cousin"))
    #expect(try env.store.people.mention(id: written.id)?.relationText == "my sister", "a phrase already on the row is not overwritten")
    #expect(try env.store.people.mentions(in: env.segment.id).count == 1)
}

@Test func blankKinPhraseLeavesTheRowWithout() throws {
    let env = try Env(text: "the garden had a pomegranate tree and Maya climbed it")
    let written = try env.actions.acceptMention(try env.mentionCandidate("Maya", ordinal: 2))
    let mention = try env.actions.acceptMention(try env.mentionCandidate("Maya", ordinal: 1, relation: "   "))
    #expect(mention.relationText == nil)
    #expect(try env.store.people.mention(id: written.id)?.relationText == nil)
}

// Task 3: the name picks Marcel, but nothing the owner said ties "my mom" to him, so the link is a
// marked guess and the role phrase is not saved (a guess teaches no name).
@Test func peopleRefWithRoleAndNameIsAGuessAboutTheNamedPerson() throws {
    let env = try Env(text: "the garden had a pomegranate tree and my mom, Marcel, picked them")
    let marcel = try env.store.people.insertPerson(displayName: "Marcel")
    let accepted = try env.actions.acceptMemory(try env.memoryCandidate(people: ["my mom, Marcel"]))
    #expect(accepted.newMentions.isEmpty)
    #expect(try env.store.memories.people(of: accepted.memory.id).map(\.id) == [marcel.id])
    #expect(try env.store.entities.links(of: accepted.memory.id).map(\.link.origin) == [.assumed])
    #expect(try !env.store.people.aliases(of: marcel.id).map(\.text).contains("my mom"), "the role phrase waits for the owner's word")
}

@Test func dismissedCandidatesAndNotAPersonMentionsCanBeRestored() throws {
    let env = try Env()
    let memory = try env.memoryCandidate(people: [])
    try env.actions.dismiss(memory)
    #expect(try env.store.candidates.dismissed(in: env.session).map(\.id) == [memory.id])
    try env.actions.restore(memory)
    #expect(try env.store.candidates.fetch(memory.id)?.status == .pending)
    #expect(try env.store.candidates.dismissed(in: env.session).isEmpty)
    #expect(throws: CandidateActions.Error.notDismissed) { try env.actions.restore(memory) }

    let mentionCandidate = try env.mentionCandidate("Mr. Spitzig")
    let mention = try env.actions.acceptMention(mentionCandidate)
    _ = try env.actions.resolveMention(mention.id, to: .notAPerson)
    #expect(try env.store.people.mention(id: mention.id)?.status == .notAPerson)
    try env.actions.restoreMention(mention.id)
    #expect(try env.store.people.mention(id: mention.id)?.status == .unresolved)
}

@Test func withheldAndInventedCandidatesAreNotRestorable() throws {
    let env = try Env()
    let invented = try env.memoryCandidate(people: [])
    try env.store.candidates.setStatus(invented.id, .dismissed, rejection: "quote not in segment")
    #expect(try env.store.candidates.dismissed(in: env.session).isEmpty, "only what the owner dismissed is offered back")
    #expect(throws: CandidateActions.Error.notDismissed) { try env.actions.restore(invented) }
}

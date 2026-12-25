import Foundation
import Testing
@testable import LifelineKit

private func item(_ text: String, payoff: Int) -> CuriosityItem {
    CuriosityItem(id: .init(), kind: .unresolvedAnchor, text: text, payoffCount: payoff, status: .open, sourceMemoryID: nil, targetMemoryID: nil)
}
private let now = Date(timeIntervalSince1970: 1_800_000_000)

@Test func bankLoadsWithHouseFirstAndNoDuplicateIDs() throws {
    let bank = try PromptBank.load()
    #expect(bank.count >= 36)
    #expect(bank.first?.id == "house" && bank.first?.text == "Tell me about the house you grew up in.")
    #expect(Set(bank.map(\.id)).count == bank.count)
    #expect(bank.dropFirst().allSatisfy { $0.text.hasSuffix("?") && $0.text.filter { $0 == "?" }.count == 1 })
    #expect(!bank.contains { $0.text.lowercased().contains("what year") || $0.text.lowercased().contains("when were you born") }, "never a date question")
}

@Test func firstSessionOpensWithTheHouse() throws {
    let bank = try PromptBank.load()
    let opening = OpeningChooser.choose(curiosity: [], bank: bank, lastUsed: [:])
    #expect(opening.main.logID == "house")
    #expect(opening.alternates.map(\.logID) == bank[1...3].map(\.id))
}

@Test func usedPromptsRotateUntilTheBankIsExhausted() throws {
    let bank = try PromptBank.load()
    let afterOne = OpeningChooser.choose(curiosity: [], bank: bank, lastUsed: ["house": now])
    #expect(afterOne.main.logID == bank[1].id)
    var used: [String: Date] = [:]
    for (i, prompt) in bank.enumerated() { used[prompt.id] = now.addingTimeInterval(Double(i) * 86_400) }
    let exhausted = OpeningChooser.choose(curiosity: [], bank: bank, lastUsed: used)
    #expect(exhausted.main.logID == "house", "the least recently used comes back first")
}

@Test func relativeDateEvidenceNeverBecomesAnOpening() throws {
    let bank = try PromptBank.load()
    let clues = [item("Maya climbed it", payoff: 40), item("the move", payoff: 2)]
    let opening = OpeningChooser.choose(curiosity: clues, bank: bank, lastUsed: ["house": now])
    #expect(opening.main.logID == "meal")
    #expect(opening.main.text == "What’s a meal you can still taste when you think about it?")
    #expect(opening.alternates == bank[2...4].map(OpeningPrompt.scene))
}

@Test func legacyFragmentsCannotLeadEvenFromAMatchingPage() throws {
    let maya = SessionSubject(entityID: .init(), title: "Maya", isOwner: false)
    var clue = item("Maya climbed it?", payoff: 9)
    clue.entityID = maya.entityID
    let fragment = entityItem("Maya climbed it", entity: maya.entityID)
    let opening = OpeningChooser.choose(subject: maya, curiosity: [clue, fragment], bank: try PromptBank.load(), lastUsed: [:])
    #expect(opening.main == .subject(maya, text: "Tell me about Maya."))
}

@Test func alternatesNeverRepeatTheMain() throws {
    let bank = try PromptBank.load()
    for used in [[:], ["house": now], ["house": now, bank[1].id: now]] {
        let opening = OpeningChooser.choose(curiosity: [], bank: bank, lastUsed: used)
        #expect(!opening.alternates.map(\.logID).contains(opening.main.logID))
        #expect(Set(opening.alternates.map(\.logID)).count == 3)
    }
}

@Test func promptLogRecordsTheLatestUse() throws {
    let db = try AppDatabase.inMemory()
    let sessions = SessionRepository(db)
    let log = PromptLogRepository(db)
    let (a, _) = try StoreFixtures.session(in: sessions)
    let (b, _) = try StoreFixtures.session(in: sessions)
    try log.record(promptID: "house", session: a, at: now)
    try log.record(promptID: "house", session: b, at: now.addingTimeInterval(60))
    try log.record(promptID: "meal", session: b, at: now)
    let used = try log.lastUsed()
    #expect(used["house"] == now.addingTimeInterval(60) && used["meal"] == now)
}

// MARK: - A session about a subject

private func entityItem(_ text: String, entity: EntityID?, payoff: Int = 1, status: CuriosityStatus = .open) -> CuriosityItem {
    CuriosityItem(id: .init(), kind: .personWithoutMoment, text: text, payoffCount: payoff, status: status,
                  sourceMemoryID: nil, targetMemoryID: nil, entityID: entity)
}

@Test func aSubjectWithAnOpenSceneQuestionOpensWithIt() throws {
    let bank = try PromptBank.load()
    let maya = SessionSubject(entityID: .init(), title: "Maya", isOwner: false)
    let question = entityItem("Is there one time with Maya that stands out?", entity: maya.entityID)
    let other = entityItem("Is there one time with Sam that stands out?", entity: .init(), payoff: 9)
    let usedYesterday = ["curiosity:\(question.id.rawValue)": now.addingTimeInterval(-86_400)]
    let opening = OpeningChooser.choose(subject: maya, curiosity: [other, question], bank: bank, lastUsed: usedYesterday)
    #expect(opening.main == .curiosity(question, text: question.text), "only the selected page supplies a question")
}

@Test func aSubjectsDismissedOrAnsweredQuestionDoesNotLead() throws {
    let bank = try PromptBank.load()
    let maya = SessionSubject(entityID: .init(), title: "Maya", isOwner: false)
    let dismissed = entityItem("Is there one time with Maya that stands out?", entity: maya.entityID, status: .dismissed)
    let answered = entityItem("What was Maya like?", entity: maya.entityID, payoff: 5, status: .answered)
    let opening = OpeningChooser.choose(subject: maya, curiosity: [dismissed, answered], bank: bank, lastUsed: [:])
    #expect(opening.main == .subject(maya, text: "Tell me about Maya."))
}

@Test func aSubjectWithNoQuestionOpensWithItsTitle() throws {
    let bank = try PromptBank.load()
    let volvo = SessionSubject(entityID: .init(), title: "Dad's Volvo", isOwner: false)
    let opening = OpeningChooser.choose(subject: volvo, curiosity: [], bank: bank, lastUsed: [:])
    #expect(opening.main.text == "Tell me about Dad's Volvo.")
    #expect(opening.main.logID == "subject:\(volvo.entityID.rawValue)")
}

@Test func theOwnerAsSubjectOpensWithThemself() throws {
    let bank = try PromptBank.load()
    let owner = SessionSubject(entityID: .init(), title: "Ines", isOwner: true)
    let opening = OpeningChooser.choose(subject: owner, curiosity: [], bank: bank, lastUsed: [:])
    #expect(opening.main.text == "Tell me something about yourself.")
}

@Test func aSubjectKeepsTheSceneAlternates() throws {
    let bank = try PromptBank.load()
    let maya = SessionSubject(entityID: .init(), title: "Maya", isOwner: false)
    let opening = OpeningChooser.choose(subject: maya, curiosity: [], bank: bank, lastUsed: [:])
    #expect(opening.alternates == bank.prefix(3).map(OpeningPrompt.scene))
}

@Test func aSubjectsHigherPayoffQuestionLeads() throws {
    let bank = try PromptBank.load()
    let maya = SessionSubject(entityID: .init(), title: "Maya", isOwner: false)
    let small = entityItem("What was Maya like?", entity: maya.entityID, payoff: 1)
    let big = entityItem("Is there one time with Maya that stands out?", entity: maya.entityID, payoff: 4)
    let opening = OpeningChooser.choose(subject: maya, curiosity: [small, big], bank: bank, lastUsed: [:])
    #expect(opening.main == .curiosity(big, text: big.text))
}

@Test func aSubjectExcludedFromAIDoesNotNameItselfInTheOpening() throws {
    let bank = try PromptBank.load()
    let secret = SessionSubject(entityID: .init(), title: "Maya", isOwner: false, excludedFromAI: true)
    let opening = OpeningChooser.choose(subject: secret, curiosity: [], bank: bank, lastUsed: [:])
    #expect(!opening.main.text.contains("Maya"))
    #expect(opening.main == OpeningChooser.choose(curiosity: [], bank: bank, lastUsed: [:]).main, "the plain tab opening")
}

// MARK: - A session about a photo

@Test func aPhotoOpensWithTellMeAboutThisOne() throws {
    let bank = try PromptBank.load()
    let id = PhotoID()
    let openItem = item("graduation", payoff: 2)
    let opening = OpeningChooser.choose(photo: id, curiosity: [openItem], bank: bank, lastUsed: [:])
    #expect(opening.main == .photo(id, text: "Tell me about this one."))
    #expect(opening.main.logID == "photo")
    #expect(opening.alternates.count == 3)
    #expect(opening.alternates.allSatisfy { if case .scene = $0 { true } else { false } }, "no alternate is a curiosity item")
    #expect(opening.alternates.map(\.logID) == bank.prefix(3).map(\.id), "the first three scenes")
}

@Test func aPhotoWinsOverASubject() throws {
    let bank = try PromptBank.load()
    let maya = SessionSubject(entityID: EntityID(), title: "Maya", isOwner: false)
    let opening = OpeningChooser.choose(photo: PhotoID(), subject: maya, curiosity: [], bank: bank, lastUsed: [:])
    #expect(opening.main.logID == "photo")
}

// PB10: the opening goes to the interviewer's model, so a person from a contact is named by what the owner said.
@Test func aSubjectFromAContactOpensWithTheSaidNameOrPlainly() throws {
    let bank = try PromptBank.load()
    let robyn = SessionSubject(entityID: .init(), title: "Robyn Vale", isOwner: false, modelTitle: "Robyn")
    #expect(OpeningChooser.choose(subject: robyn, curiosity: [], bank: bank, lastUsed: [:]).main.text == "Tell me about Robyn.")
    #expect(SessionSubject.barLabel(robyn) == "Tell a story about Robyn Vale", "the screen still shows the page's name")
    let unnamed = SessionSubject(entityID: .init(), title: "Robyn Vale", isOwner: false, modelTitle: nil)
    let opening = OpeningChooser.choose(subject: unnamed, curiosity: [], bank: bank, lastUsed: [:])
    #expect(!opening.main.text.contains("Vale"))
    #expect(opening.main == OpeningChooser.choose(curiosity: [], bank: bank, lastUsed: [:]).main, "the plain tab opening")
}

import Foundation
import Testing
@testable import LifelineKit

private let now = Date(timeIntervalSince1970: 1_800_000_000)

@Test func bankLoadsWithHouseFirstAndNoDuplicateIDs() throws {
    let bank = try PromptBank.load()
    #expect(bank.count >= 36)
    #expect(bank.first?.id == "house" && bank.first?.text == "Tell me about the house you grew up in.")
    #expect(Set(bank.map(\.id)).count == bank.count)
    #expect(bank.dropFirst().allSatisfy { $0.text.hasSuffix("?") && $0.text.filter { $0 == "?" }.count == 1 })
    #expect(!bank.contains { $0.text.lowercased().contains("what year") || $0.text.lowercased().contains("when were you born") }, "never a date question")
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

private func draft(_ topic: StoryTopic = .scene, used: [String: Date] = [:],
                   muted: Set<String> = [], show: Bool = true) throws -> StoryDraft {
    try StoryDraft(topic: topic, bank: StoryQuestionBank.load(), lastUsed: used, muted: muted, showQuestion: show)
}

@Test func aTabCanStartSilentlyAndAQuestionIsOptional() throws {
    var story = try draft(show: false)
    #expect(story.opening == nil)
    story.anotherQuestion()
    #expect(story.opening?.id == "v2.scene.table")
    story.anotherQuestion()
    #expect(story.opening?.id == "v2.scene.street")
    story.useOwnStory()
    #expect(story.opening == nil)
    #expect(try draft().opening?.id == "v2.scene.table", "preview changes never commit history")
}

@Test func sceneQuestionsNeverUseDateCluesOrLegacyHistory() throws {
    var story = try draft(used: ["house": now, "photo": now, "scene.table": now])
    #expect(story.opening?.text == "When dinner was over, who stayed at the table?")
    while let opening = story.opening {
        #expect(opening.id.hasPrefix("v2.scene."))
        #expect(!opening.text.contains("Maya climbed it"))
        #expect(opening.text == opening.modelText)
        story.anotherQuestion()
    }
}

@Test func aPhotoWinsAndNeverChangesTheTopic() throws {
    let maya = SessionSubject(entityID: .init(), type: .person, title: "Maya", isOwner: false, modelTitle: "Maya")
    let photo = PhotoID()
    var story = try draft(StoryTopic(photo: photo, subject: maya), used: ["photo": now])
    for id in ["frame", "after", "noise", "why"] {
        #expect(story.opening?.id == "v2.photo." + id)
        story.anotherQuestion()
    }
    story.useOwnStory()
    #expect(story.topic == .photo(photo))
    #expect(story.opening == nil)
}

@Test func aPageKeepsItsTypeAndLocalNamesStayLocal() throws {
    for type in EntityType.allCases {
        let subject = SessionSubject(entityID: .init(), type: type, title: "Page title", isOwner: false, modelTitle: "Maya")
        var story = try draft(.subject(subject))
        var ids = Set<String>()
        while let opening = story.opening {
            #expect(opening.id.hasPrefix("v2." + type.rawValue + "."))
            #expect(ids.insert(opening.id).inserted)
            #expect(opening.modelText.isEmpty)
            #expect(!opening.text.contains("Page title"))
            if type == .person { #expect(opening.text.contains("Maya")) }
            story.anotherQuestion()
        }
        #expect(ids.count >= 2)
        story.anotherQuestion()
        #expect(!story.hasAnother && story.opening == nil)
        #expect(story.topic == .subject(subject))
    }
}

@Test func excludedAndUnknownPeopleGetNeutralPersonQuestions() throws {
    for excluded in [true, false] {
        let person = SessionSubject(entityID: .init(), type: .person, title: "Robyn Vale", isOwner: false,
                                    excludedFromAI: excluded, modelTitle: excluded ? "Robyn" : nil)
        let first = try #require(draft(.subject(person)).opening)
        #expect(first.text == "When did this person catch you off guard?")
        #expect(first.modelText.isEmpty)
    }
}

@Test func ownerGetsScenesWithoutBeingAskedAboutThemselfInThirdPerson() throws {
    let owner = SessionSubject(entityID: .init(), type: .person, title: "Ines", isOwner: true)
    let first = try #require(draft(.subject(owner)).opening)
    #expect(first.id == "v2.scene.table")
    #expect(first.modelText.isEmpty)
}

@Test func mutedQuestionsStayExcludedEvenWhenAllAreRecent() throws {
    let idea = SessionSubject(entityID: .init(), type: .idea, title: "Timing", isOwner: false)
    let used = ["v2.idea.came": now.addingTimeInterval(-3600), "v2.idea.day": now]
    var story = try draft(.subject(idea), used: used, muted: ["v2.idea.came"])
    #expect(story.opening?.id == "v2.idea.day")
    story.anotherQuestion()
    #expect(story.opening == nil)
    #expect(try draft(.subject(idea), muted: Set(used.keys)).opening == nil)
}

@Test func oldestUseBeatsVarietyAndRecentQuestionsAreALastResort() throws {
    let idea = SessionSubject(entityID: .init(), type: .idea, title: "Timing", isOwner: false)
    let weekAgo = now.addingTimeInterval(-7 * 86400)
    let earlier = now.addingTimeInterval(-19 * 86400)
    for (came, day, expected) in [(now, weekAgo, "day"), (earlier, weekAgo, "came"),
                                   (now, now.addingTimeInterval(-60), "day"), (now, now, "came")] {
        let story = try draft(.subject(idea), used: ["v2.idea.came": came, "v2.idea.day": day])
        #expect(story.opening?.id == "v2.idea." + expected)
    }
    #expect(try draft(.subject(idea), used: ["v2.idea.came": earlier]).opening?.id == "v2.idea.day")
}

@Test func differentMoveBreaksTiesThenFileOrderWins() throws {
    let bank = try StoryQuestionBank.load().filter { ["v2.scene.table", "v2.scene.job", "v2.scene.windows"].contains($0.id) }
    for date in [nil, now] {
        var story = StoryDraft(topic: .scene, bank: bank,
                               lastUsed: date.map { ["v2.scene.job": $0, "v2.scene.windows": $0] } ?? [:],
                               muted: [], showQuestion: true)
        #expect(story.opening?.id == "v2.scene.table")
        story.anotherQuestion()
        #expect(story.opening?.id == "v2.scene.windows")
        story.anotherQuestion()
        #expect(story.opening?.id == "v2.scene.job")
    }
}

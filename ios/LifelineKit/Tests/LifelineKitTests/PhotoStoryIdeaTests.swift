import Foundation
import Testing
@testable import LifelineKit

struct PhotoStoryIdeaTests {
    private func draft(_ idea: PhotoStoryIdea? = nil, topic: StoryTopic = .photo(.init()),
                       muted: Set<String> = [], used: [String: Date] = [:], show: Bool = true) throws -> StoryDraft {
        try StoryDraft(topic: topic, bank: StoryQuestionBank.load(), lastUsed: used, muted: muted,
                       showQuestion: show, photoIdea: idea)
    }

    @Test func browsingIdeasCyclesWithoutChoosingAQuestion() throws {
        var cue = PhotoStoryIdea.offCamera
        var texts = Set<String>()
        for idea in PhotoStoryIdea.allCases {
            #expect(cue == idea)
            #expect(texts.insert(cue.text).inserted)
            cue = cue.next
        }
        #expect(cue == .offCamera)
        let story = try draft(used: ["v2.photo.frame": .now])
        #expect(story.opening?.id == "v2.photo.after")
    }

    @Test func aChosenIdeaSetsOnlyTheFirstQuestion() throws {
        let pairs: [(PhotoStoryIdea, String)] = [(.offCamera, "frame"), (.place, "still"), (.ordinary, "detail")]
        for (idea, suffix) in pairs {
            let id = "v2.photo." + suffix
            var story = try draft(idea, used: [id: .now])
            #expect(story.opening?.id == id)
            story.anotherQuestion()
            #expect(story.opening?.id == (idea == .offCamera ? "v2.photo.after" : "v2.photo.frame"))
            while let opening = story.opening {
                #expect(opening.id != id)
                story.anotherQuestion()
            }
        }
    }

    @Test func anIdeaRespectsMutesFreeStoriesAndOtherTopics() throws {
        let muted = try draft(.place, muted: ["v2.photo.still"], used: ["v2.photo.frame": .now])
        #expect(muted.opening?.id == "v2.photo.after")
        var free = try draft(.place, show: false)
        free.onlyKnowPicture()
        #expect(free.opening == nil)
        free.anotherQuestion()
        #expect(free.opening?.id == "v2.photo.first")
        var scene = try draft(.ordinary, topic: .scene)
        scene.onlyKnowPicture()
        #expect(!scene.pictureOnly && scene.opening?.id == "v2.scene.table")
        scene.anotherQuestion()
        #expect(scene.opening?.id == "v2.scene.street")
    }

    @Test func unfamiliarPictureUsesOnlySafeQuestionsInOrderThenStops() throws {
        let photo = PhotoID()
        var story = try draft(.place, topic: .photo(photo), used: ["v2.photo.first": .now])
        let draftID = story.id
        story.onlyKnowPicture()
        #expect(story.pictureOnly && story.id == draftID && story.topic == .photo(photo))
        for suffix in ["first", "detail", "why"] {
            #expect(story.opening?.id == "v2.photo." + suffix)
            story.anotherQuestion()
        }
        #expect(story.opening == nil && !story.hasAnother)
    }

    @Test func switchingKeepsASafeQuestionAndNeverBringsBackSkippedOnes() throws {
        var story = try draft(.ordinary)
        story.onlyKnowPicture()
        story.onlyKnowPicture()
        #expect(story.opening?.id == "v2.photo.detail")
        story.anotherQuestion()
        #expect(story.opening?.id == "v2.photo.first")
        story.anotherQuestion()
        #expect(story.opening?.id == "v2.photo.why" && !story.hasAnother)

        var skipped = try draft(.ordinary, muted: ["v2.photo.first"])
        skipped.anotherQuestion()
        skipped.onlyKnowPicture()
        #expect(skipped.opening?.id == "v2.photo.why" && !skipped.hasAnother)
        let allSafe: Set<String> = ["v2.photo.first", "v2.photo.why", "v2.photo.detail"]
        var exhausted = try draft(.offCamera, muted: allSafe)
        exhausted.onlyKnowPicture()
        #expect(exhausted.opening == nil && !exhausted.hasAnother)
    }
}

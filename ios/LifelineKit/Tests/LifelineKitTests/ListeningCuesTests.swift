import Testing
@testable import LifelineKit

struct ListeningCuesTests {
    private func draft(_ topic: StoryTopic = .scene, show: Bool = true, muted: Set<String> = []) throws -> StoryDraft {
        try StoryDraft(topic: topic, bank: StoryQuestionBank.load(), lastUsed: [:], muted: muted, showQuestion: show)
    }

    private func recording(_ words: String? = nil) -> RecorderState {
        var state = RecorderState()
        state.capturePhase = .recording
        state.transcriptionState = .ready
        if let words {
            state.segments = [Segment(id: .init(), sessionID: .init(), index: 0, startMs: 100, endMs: 800,
                                      text: words, status: .localOnly)]
        }
        return state
    }

    @Test func aLongQuietDoesNotPickAQuestionOrRotateARequestedOne() throws {
        var cues = ListeningCues(draft: try draft(show: false))
        #expect(cues.showsOpening && !cues.canRequest)
        var state = recording()
        for seconds in [6, 30, 60] {
            state.lastWrittenMs = seconds * 1_000
            cues.observe(state)
            #expect(!cues.hasSpoken && cues.nudge == nil)
        }
        cues.request()
        let requested = try #require(cues.nudge)
        #expect(requested == "When dinner was over, who stayed at the table?")
        #expect(cues.canRequest && !cues.canShowOpening)
        state.lastWrittenMs += 30_000
        cues.observe(state)
        #expect(cues.nudge == requested)
        cues.putAway()
        #expect(cues.nudge == nil && !cues.showsOpening && !cues.canShowOpening)
    }

    @Test func aPreSpeechNudgeKeepsThePageAndLeavesTheOriginalDraftIntact() throws {
        let page = SessionSubject(entityID: .init(), type: .person, title: "Page", isOwner: false, modelTitle: "Maya")
        var story = try draft(.subject(page), muted: ["v2.person.ordinary"])
        let opening = story.opening
        var cues = ListeningCues(draft: story)
        cues.observe(recording())
        #expect(!cues.canChooseNeed)
        cues.request()
        #expect(cues.nudge == "What’s something you can hear Maya saying?")
        #expect(!cues.showsOpening && cues.canShowOpening)
        #expect(story.opening == opening)
        story.anotherQuestion()
        #expect(story.opening?.text == cues.nudge)
        cues.showOpening()
        #expect(cues.showsOpening && cues.nudge == nil)
    }

    @Test func pictureOnlyNeverIntroducesAPresumedFirsthandStory() throws {
        var story = try draft(.photo(.init()), muted: ["v2.photo.why"])
        story.onlyKnowPicture()
        #expect(story.opening?.id == "v2.photo.first")
        var cues = ListeningCues(draft: story)
        cues.observe(recording("I found this in a box."))
        #expect(!cues.canChooseNeed)
        cues.request(.tangent)
        #expect(cues.nudge == nil)
        cues.request()
        #expect(cues.nudge == "What’s a detail someone else might miss?")
        #expect(cues.canRequest)
        cues.putAway()
        #expect(!cues.canRequest)
        cues.request()
        #expect(cues.nudge == nil)
    }

    @Test func voiceActivityWithoutATranscriptStillCollapsesTheQuestion() throws {
        var cues = ListeningCues(draft: try draft())
        var state = recording()
        state.transcriptionState = .unavailable
        state.isSpeaking = true
        cues.observe(state)
        #expect(cues.hasSpoken && !cues.showsOpening && !cues.canRequest)
        cues.request()
        #expect(cues.nudge == nil)
        state.isSpeaking = false
        cues.observe(state)
        #expect(!cues.showsOpening && cues.canShowOpening)
        cues.showOpening()
        #expect(cues.showsOpening && !cues.canShowOpening)
        cues.request()
        #expect(cues.nudge == "What happened next?")
        cues.putAway()
        cues.request()
        #expect(cues.nudge == "What do you remember hearing?")
        state.isSpeaking = true
        cues.observe(state)
        #expect(cues.nudge == nil && !cues.showsOpening)
    }

    @Test func aLatePartialRevokesTheCueAndDoesNotCompleteAThought() throws {
        var cues = ListeningCues(draft: try draft())
        var state = recording("We called it our jukebox.")
        cues.observe(state)
        cues.request()
        #expect(cues.nudge != nil)
        state.partial = "The funny thing about"
        cues.observe(state)
        cues.request()
        #expect(cues.nudge == nil && !cues.canRequest)
        state.partial = ""
        state.spoken = "The funny thing about that cooler was"
        cues.observe(state)
        #expect(cues.canRequest && !cues.canChooseNeed)
        cues.request()
        #expect(cues.nudge == "Take your time.")
        #expect(!cues.canRequest(.automatic))
        state = recording(state.spoken)
        cues.observe(state)
        #expect(cues.nudge == "Take your time.")
        #expect(!cues.canRequest(.automatic) && !cues.canChooseNeed)
        cues.putAway()
        #expect(cues.canRequest(.automatic))
        state = recording("We used it as a stool.")
        cues.observe(state)
        #expect(cues.nudge == nil && cues.canChooseNeed)
    }

    @Test func aShortFinalizedUtteranceDoesNotWaitForASegment() throws {
        var cues = ListeningCues(draft: try draft())
        var state = recording()
        state.isSpeaking = true
        cues.observe(state)
        state.spoken = "I walked home."
        cues.observe(state)
        #expect(!cues.canRequest)
        state.isSpeaking = false
        cues.observe(state)
        #expect(cues.canRequest && !cues.showsOpening && cues.nudge == nil)
        cues.request()
        #expect(cues.nudge == "What happened next?")
        state.lastWrittenMs += 6_000
        cues.observe(state)
        #expect(cues.nudge == "What happened next?")
        state.isSpeaking = true
        cues.observe(state)
        #expect(cues.nudge == nil)
        state.isSpeaking = false
        cues.observe(state)
        state.spoken += " Please stop."
        cues.observe(state)
        #expect(cues.hasDeclined && cues.suppressed && !cues.canRequest && !cues.canShowOpening)
    }

    @Test func quotedDialogueAndAnUnfinishedPartialDoNotEndTheStory() throws {
        for text in ["I said, “Please stop.”", "“Please stop,” she said.", "“Please stop.”", "'No thanks.'"] {
            var cues = ListeningCues(draft: try draft())
            var state = recording()
            state.partial = "Please stop"
            cues.observe(state)
            #expect(!cues.hasDeclined && !cues.canRequest)
            state.spoken = text
            cues.observe(state)
            state.partial = ""
            cues.observe(state)
            #expect(!cues.hasDeclined && !cues.suppressed && cues.canRequest)
        }
    }

    @Test func automaticRotationAvoidsMutedRepeatedAndReservedAngles() throws {
        var story = try draft(.photo(.init()))
        story.anotherQuestion()
        #expect(story.opening?.move == "after")
        var cues = ListeningCues(draft: story, muted: ["v2.nudge.line"])
        cues.observe(recording("We called it our jukebox."))
        var previous: String?
        for _ in 0..<12 {
            cues.request()
            let current = try #require(cues.nudge)
            if previous == nil { #expect(current == "What do you remember hearing?") }
            #expect(previous != current)
            #expect(current != "Do any of the words come back to you?")
            #expect(current != "Is there one time you can picture?")
            #expect(current != "Which part comes back most clearly?")
            previous = current
        }
    }

    @Test func theNarratorCanNameTheKindOfHelp() throws {
        var cues = ListeningCues(draft: try draft(show: false))
        cues.observe(recording("Dad always packed a cooler."))
        cues.request(.routine)
        #expect(cues.nudge == "Is there one time you can picture?")
        #expect(!cues.canRequest(.routine))
        cues.request(.uncertain)
        #expect(cues.nudge == "Which part comes back most clearly?")
        cues.request(.tangent)
        #expect(cues.nudge == "What happened next?")
        var none = ListeningCues(draft: try draft(), bank: [])
        none.observe(recording("Dad always packed a cooler."))
        #expect(!none.canRequest && !none.canChooseNeed)
        none.request()
        #expect(none.nudge == nil)
    }

    @Test func showingTheOriginalQuestionResetsTheCurrentAngle() throws {
        var story = try draft(.photo(.init()))
        story.anotherQuestion()
        story.anotherQuestion()
        #expect(story.opening?.move == "sound")
        var cues = ListeningCues(draft: story)
        cues.observe(recording("I carried the radio outside."))
        cues.request()
        #expect(cues.nudge == "What happened next?")
        cues.showOpening()
        cues.request()
        #expect(cues.nudge == "Do any of the words come back to you?")
    }

    @Test func pauseInterruptionPlaybackAndDismissalClearHelpUntilAsked() throws {
        var cues = ListeningCues(draft: try draft())
        var state = recording("It was a very long drive.")
        cues.observe(state)
        for phase in [RecorderState.CapturePhase.paused, .interrupted] {
            cues.request()
            #expect(cues.nudge != nil)
            state.capturePhase = phase
            cues.observe(state)
            #expect(cues.nudge == nil && !cues.canRequest && !cues.canShowOpening)
            state.capturePhase = .recording
            cues.observe(state)
            #expect(cues.nudge == nil && !cues.showsOpening && cues.canRequest)
        }
        cues.request()
        state.speakingTurn = .init()
        cues.observe(state)
        #expect(cues.nudge == nil && !cues.canRequest)
        state.speakingTurn = nil
        cues.observe(state)
        cues.showOpening()
        cues.putAway()
        cues.observe(state)
        #expect(!cues.showsOpening && cues.nudge == nil)
    }

    @Test func stoppingDisclosureAndRefusalStayClosedDespiteLateEvents() throws {
        for phase in [RecorderState.CapturePhase.saving, .saved(.complete), .failed] {
            var cues = ListeningCues(draft: try draft())
            var state = recording()
            cues.observe(state)
            cues.request()
            state.capturePhase = phase
            cues.observe(state)
            cues.observe(recording())
            #expect(!cues.canRequest && !cues.canShowOpening && !cues.showsOpening && cues.nudge == nil)
        }
        for words in ["Can we leave that part alone?", "I don’t want to talk about it.", "Stop recording please.", nil] {
            var cues = ListeningCues(draft: try draft())
            cues.observe(recording())
            cues.request()
            if let words { cues.observe(recording(words)) } else { cues.suppress() }
            cues.observe(recording("She put the tapes away."))
            cues.showOpening()
            cues.request()
            #expect(cues.nudge == nil && !cues.showsOpening && !cues.canChooseNeed && !cues.canRequest)
        }
        #expect(!ListeningCues.isBoundary("We got off at the last bus stop."))
    }

    @Test func incompleteThoughtsStayOutOfAutomaticReplies() {
        for text in ["", "Well", "The cooler was", "Dad packed the car and", "That was the day…",
                     "I remember driving to", "Actually, I mean", "He opened the door —"] {
            #expect(ListeningCues.isFragment(text))
        }
        #expect(!ListeningCues.isFragment("We called it our jukebox."))
    }
}

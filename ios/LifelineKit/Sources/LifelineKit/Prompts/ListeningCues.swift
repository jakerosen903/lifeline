import Foundation

/// One screen's reading aids. No clock, log, model or voice queue participates.
/// Browsing a private copy preserves the opening chosen before recording.
public struct ListeningCues: Sendable {
    public enum Need: Sendable {
        case automatic, routine, uncertain, tangent
    }

    public private(set) var showsOpening: Bool
    public private(set) var hasSpoken = false
    public private(set) var hasDeclined = false
    public private(set) var suppressed = false
    public private(set) var nudge: String?
    private static let waitLine = "Take your time."
    private let opening: OpeningPrompt?
    private var alternatives: StoryDraft
    private var nudges: [StoryQuestion]
    private var lastMove: String?
    private var lastText: String?
    private var recording = false
    private var floorFree = false
    private var unfinished = false
    private var lastSegment: SegmentID?
    // RecorderState.spoken appends finals from short utterances until a segment closes.
    // Track the current utterance without retaining a second copy of its text.
    private var wasSpeaking = false
    private var finalBytes = 0
    private var utteranceStart = 0

    public init(draft: StoryDraft, muted: Set<String> = [],
                bank: [StoryQuestion] = (try? StoryQuestionBank.load()) ?? []) {
        alternatives = draft
        opening = draft.opening
        showsOpening = true // A free story has the initial "Start wherever you like" line.
        lastMove = draft.opening?.move
        lastText = draft.opening?.text
        nudges = bank.filter { $0.scope == .nudge && !muted.contains($0.id) }
    }

    public var canShowOpening: Bool { recording && !suppressed && opening != nil && !showsOpening }

    public var canRequest: Bool {
        nudge != nil || canRequest(.automatic)
    }

    public var canChooseNeed: Bool {
        canRequest(.routine) || canRequest(.uncertain) || canRequest(.tangent)
    }

    public func canRequest(_ need: Need) -> Bool {
        guard recording, floorFree, !suppressed else { return false }
        if unfinished { return need == .automatic && nudge != Self.waitLine }
        if !hasSpoken || alternatives.pictureOnly { return need == .automatic && alternatives.hasAnother }
        return candidate(need) != nil
    }

    /// Only a tap can reveal words. A late partial can take a previously requested cue away.
    public mutating func observe(_ state: RecorderState) {
        recording = state.capturePhase == .recording
        let wasFree = floorFree
        let hearing = state.isSpeaking || !state.partial.isEmpty
        floorFree = !hearing && state.speakingTurn == nil
        let count = state.spoken.utf8.count
        if state.isSpeaking && !wasSpeaking { utteranceStart = finalBytes }
        if count < finalBytes { utteranceStart = 0 }
        let newFinal = count > finalBytes
        let closed = state.segments.last
        let newSegment = closed?.id != lastSegment
        if hearing || newFinal || newSegment {
            if !hasSpoken { putAway() }
            hasSpoken = true
            // Moving already-final words into a segment is not fresh speech.
            if hearing || newFinal || finalBytes == 0 { nudge = nil }
        }
        if state.isSpeaking || state.transcriptionState == .unavailable { unfinished = false }
        if newSegment, let closed {
            lastSegment = closed.id
            checkWords(closed.text, state: state)
        } else if floorFree, newFinal || !wasFree, count > utteranceStart {
            // A short utterance may never close a segment. Its finalized words must
            // neither lock the nudge control nor let a direct refusal go unnoticed.
            let words = String(decoding: state.spoken.utf8.dropFirst(utteranceStart), as: UTF8.self)
            checkWords(words, state: state)
        }
        finalBytes = count
        wasSpeaking = state.isSpeaking
        if state.speakingTurn != nil { nudge = nil }
        switch state.capturePhase {
        case .paused, .interrupted: putAway()
        case .saving, .saved, .failed: suppress()
        case .preparing, .recording: break
        }
    }

    private mutating func checkWords(_ text: String, state: RecorderState) {
        if Self.isBoundary(text) {
            hasDeclined = true
            suppress()
        }
        unfinished = !state.isSpeaking && state.transcriptionState != .unavailable
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && Self.isFragment(text)
    }

    public mutating func showOpening() {
        guard canShowOpening, let opening else { return }
        nudge = nil
        lastMove = opening.move
        lastText = opening.text
        showsOpening = true
    }

    public mutating func putAway() {
        showsOpening = false
        nudge = nil
    }

    /// A refusal, serious disclosure or ending is final for this story, including after resume.
    public mutating func suppress() {
        suppressed = true
        putAway()
    }

    public mutating func request(_ need: Need = .automatic) {
        guard canRequest(need) else { return }
        putAway()
        if unfinished {
            nudge = Self.waitLine
        } else if !hasSpoken || alternatives.pictureOnly {
            // Keep the draft's exclusions, name policy and safe photo angles even after speech.
            alternatives.anotherQuestion()
            if let cue = alternatives.opening {
                lastMove = cue.move
                lastText = cue.text
                nudge = cue.text
            }
        } else if let index = candidate(need) {
            let cue = nudges.remove(at: index)
            nudges.append(cue)
            lastMove = cue.move
            lastText = cue.text
            nudge = cue.text
        }
    }

    /// Only the storyteller can ask for the habit or uncertainty angle.
    private func candidate(_ need: Need) -> Int? {
        nudges.firstIndex { cue in
            guard cue.move != lastMove && cue.text != lastText else { return false }
            switch need {
            case .automatic: return cue.move != "routine" && cue.move != "choice"
            case .routine: return cue.id == "v2.nudge.repeated"
            case .uncertain: return cue.id == "v2.nudge.uncertain"
            case .tangent: return cue.id == "v2.nudge.next"
            }
        }
    }

    /// Conservative cues shared by the listener and the on-screen request. A pause alone
    /// cannot complete "The funny thing about that cooler was…".
    static func isFragment(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = TurnText.tokens(trimmed)
        guard words.count >= 3, let last = words.last else { return true }
        if ["...", "…", ",", ":", "-", "–", "—"].contains(where: { trimmed.hasSuffix($0) }) { return true }
        if words.suffix(2) == ["i", "mean"] || words.suffix(2) == ["no", "wait"] { return true }
        return ["after", "and", "as", "because", "before", "but", "if", "or", "so", "that", "then", "when",
                "while", "which", "who", "a", "an", "the", "at", "for", "from", "in", "into", "of", "on",
                "to", "with", "is", "was", "were", "i", "he", "she", "we", "they", "um", "uh"].contains(last)
    }

    /// Recognize a narrow set of explicit requests in a closed utterance. A passing
    /// mention of "stop" in a story and the more general Quiet control are different.
    static func isBoundary(_ text: String) -> Bool {
        // Tokenization strips quotes. Preserve the distinction between a quoted line
        // of dialogue and a command the storyteller is giving us.
        if let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first,
           "“‘«\"'".contains(first) { return false }
        var words = TurnText.tokens(text)[...]
        if words.first == "please" { words = words.dropFirst() }
        if words.last == "please" { words = words.dropLast() }
        if words.starts(with: ["can", "we"]) || words.starts(with: ["can", "you"]) { words = words.dropFirst(2) }
        switch words.joined(separator: " ") {
        case "stop", "stop now", "stop recording", "i want to stop", "lets stop", "lets stop here",
             "no thanks", "no questions", "no more questions",
             "leave that alone", "leave that part alone", "lets leave that alone", "lets leave that part alone",
             "i dont want to talk about it", "i dont want to talk about that", "lets change the subject",
             "change the subject", "lets not go there", "dont ask me about that", "id rather not",
             "id rather not talk about that", "lets talk about something else":
            return true
        default:
            return false
        }
    }
}

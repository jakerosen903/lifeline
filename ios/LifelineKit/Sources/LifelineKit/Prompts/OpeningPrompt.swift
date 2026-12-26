import Foundation

/// The question the user selected, frozen before microphone setup.
public struct OpeningPrompt: Equatable, Sendable {
    public let id: String
    public let text: String
    public let move: String
    public let modelText: String
}

/// One starting point per draft. There is no entry point for memory titles or unresolved dates.
public enum StoryTopic: Equatable, Sendable {
    case scene
    case subject(SessionSubject)
    case photo(PhotoID)

    public init(photo: PhotoID? = nil, subject: SessionSubject? = nil) {
        if let photo { self = .photo(photo) }
        else if let subject { self = .subject(subject) }
        else { self = .scene }
    }

    var scope: QuestionScope {
        switch self {
        case .scene: .scene
        case .photo: .photo
        case .subject(let subject):
            switch subject.type {
            case .person: subject.isOwner ? .scene : .person
            case .place: .place
            case .thing: .thing
            case .idea: .idea
            }
        }
    }

    fileprivate func opening(for question: StoryQuestion) -> OpeningPrompt {
        let name: String?
        let modelText: String
        if case .subject(let subject) = self {
            name = subject.excludedFromAI ? nil : subject.modelTitle
            modelText = ""
        } else {
            name = nil
            modelText = question.text
        }
        return OpeningPrompt(id: question.id, text: question.rendered(name: name), move: question.move, modelText: modelText)
    }
}

/// Browsing is entirely in memory. Discarding a draft leaves no history.
public struct StoryDraft: Identifiable, Sendable {
    public let id = UUID()
    public let topic: StoryTopic
    public private(set) var opening: OpeningPrompt?
    public private(set) var pictureOnly = false
    private var remaining: [StoryQuestion]
    private let lastUsed: [String: Date]

    public init(topic: StoryTopic, bank: [StoryQuestion], lastUsed: [String: Date],
                muted: Set<String>, showQuestion: Bool, photoIdea: PhotoStoryIdea? = nil) {
        self.topic = topic
        self.lastUsed = lastUsed
        remaining = bank.filter { $0.scope == topic.scope && !muted.contains($0.id) }
        guard showQuestion else { return }
        if case .photo = topic, let photoIdea,
           let index = remaining.firstIndex(where: { $0.id == photoIdea.questionID }) {
            opening = topic.opening(for: remaining.remove(at: index))
        } else {
            anotherQuestion()
        }
    }

    public var hasAnother: Bool { !remaining.isEmpty }

    public mutating func useOwnStory() { opening = nil }

    /// For inherited or unfamiliar pictures, ask only what the person can see or chose.
    /// Filter the remaining pool so this cannot reintroduce a skipped or muted question.
    public mutating func onlyKnowPicture() {
        guard case .photo = topic, !pictureOnly else { return }
        pictureOnly = true
        let safe = ["v2.photo.first", "v2.photo.detail", "v2.photo.why"]
        remaining = safe.compactMap { id in remaining.first { $0.id == id } }
        if let opening, !safe.contains(opening.id) { anotherQuestion() }
    }

    public mutating func anotherQuestion() {
        if pictureOnly {
            opening = remaining.isEmpty ? nil : topic.opening(for: remaining.removeFirst())
            return
        }
        // Never used first, then oldest use. This puts everything used in the last
        // seven days behind every fresh question, even when all but one are recent.
        // min keeps file order for ties, with a different angle preferred on equal use.
        let previous = opening?.move
        guard let index = remaining.indices.min(by: { a, b in
            let lhs = remaining[a], rhs = remaining[b]
            let left = lastUsed[lhs.id] ?? .distantPast
            let right = lastUsed[rhs.id] ?? .distantPast
            if left != right { return left < right }
            return lhs.move != previous && rhs.move == previous
        }) else {
            opening = nil
            return
        }
        opening = topic.opening(for: remaining.remove(at: index))
    }
}

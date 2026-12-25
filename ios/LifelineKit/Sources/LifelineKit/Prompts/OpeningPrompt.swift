import Foundation

/// What a session opens with: a question from the owner's own open threads, or a scene prompt.
public enum OpeningPrompt: Equatable, Sendable {
    case curiosity(CuriosityItem, text: String)
    case scene(ScenePrompt)
    /// A session about a page: it asks about the subject and nothing else.
    case subject(SessionSubject, text: String)
    /// A session about one photo: it asks about that photo and nothing else.
    case photo(PhotoID, text: String)

    public var text: String {
        switch self {
        case .curiosity(_, let text): text
        case .scene(let prompt): prompt.text
        case .subject(_, let text): text
        case .photo(_, let text): text
        }
    }

    /// What the prompt log records.
    public var logID: String {
        switch self {
        case .curiosity(let item, _): "curiosity:\(item.id.rawValue)"
        case .scene(let prompt): prompt.id
        case .subject(let subject, _): "subject:\(subject.entityID.rawValue)"
        case .photo: "photo"
        }
    }
}

public struct Opening: Equatable, Sendable {
    public var main: OpeningPrompt
    public var alternates: [OpeningPrompt]

    public init(main: OpeningPrompt, alternates: [OpeningPrompt]) { self.main = main; self.alternates = alternates }
}

/// A photo or a page is an explicit topic choice. General sessions and
/// quiet follow-ups rotate through authored scenes. Relative date clues
/// and memory titles are never interview questions.
public enum OpeningChooser {
    public static let photoOpeningText = "Tell me about this one."

    public static func choose(photo: PhotoID? = nil, subject: SessionSubject? = nil, curiosity: [CuriosityItem], bank: [ScenePrompt], lastUsed: [String: Date],
                              alternateCount: Int = 3) -> Opening {
        let scenes = orderedScenes(bank, lastUsed: lastUsed)
        if let photo {
            return Opening(main: .photo(photo, text: photoOpeningText), alternates: scenes.prefix(alternateCount).map(OpeningPrompt.scene))
        }
        // A subject with no name the model may hear (PB10) gets the plain tab opening, as one kept from the AI does.
        if let subject, !subject.excludedFromAI, let subjectOpening = subject.openingText {
            let main = curiosity
                .filter {
                    $0.status == .open && $0.kind.isEntityQuestion && $0.entityID == subject.entityID
                        && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
                }
                .min { a, b in a.payoffCount != b.payoffCount ? a.payoffCount > b.payoffCount : a.text < b.text }
                .map { OpeningPrompt.curiosity($0, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
                ?? .subject(subject, text: subjectOpening)
            return Opening(main: main, alternates: scenes.prefix(alternateCount).map(OpeningPrompt.scene))
        }
        guard let first = scenes.first else {
            return Opening(main: .scene(ScenePrompt(id: "house", text: "Tell me about the house you grew up in.")), alternates: [])
        }
        return Opening(main: .scene(first), alternates: scenes.dropFirst().prefix(alternateCount).map(OpeningPrompt.scene))
    }

    /// Never used first, in bank order; then by oldest use.
    static func orderedScenes(_ bank: [ScenePrompt], lastUsed: [String: Date]) -> [ScenePrompt] {
        bank.enumerated().sorted { a, b in
            switch (lastUsed[a.element.id], lastUsed[b.element.id]) {
            case (nil, nil): return a.offset < b.offset
            case (nil, _?): return true
            case (_?, nil): return false
            case (let x?, let y?): return x != y ? x < y : a.offset < b.offset
            }
        }.map(\.element)
    }
}

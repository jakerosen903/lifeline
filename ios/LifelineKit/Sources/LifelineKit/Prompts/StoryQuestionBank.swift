import Foundation

public enum QuestionScope: String, CaseIterable, Sendable {
    case scene, photo, person, place, thing, idea, nudge

    /// Only these three scopes have a name slot.
    fileprivate var unnamedSubject: String? {
        switch self {
        case .person: "this person"
        case .place: "this place"
        case .thing: "this object"
        case .scene, .photo, .idea, .nudge: nil
        }
    }
}

public struct StoryQuestion: Identifiable, Equatable, Sendable {
    /// A versioned template ID shared by every use, including uses on different pages.
    public let id: String
    public let scope: QuestionScope
    public let move: String
    public let text: String

    /// For display only. Supply the selected page's local name, or nil if uncertain.
    public func rendered(name: String?) -> String {
        guard let fallback = scope.unnamedSubject else { return text }
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usable = !name.isEmpty && name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        return text.replacingOccurrences(of: "{name}", with: usable ? name : fallback, options: .literal)
    }
}

public enum StoryQuestionBank {
    public enum Error: Swift.Error, Equatable {
        case missingBank
        case invalidHeader
        case invalidRow(line: Int)
        case missingScope
    }

    private static let bundled = Result {
        guard let url = Bundle.module.url(forResource: "prompts.v2", withExtension: "tsv", subdirectory: "Prompts") else {
            throw Error.missingBank
        }
        return try parse(String(contentsOf: url, encoding: .utf8))
    }

    public static func load() throws -> [StoryQuestion] {
        try bundled.get()
    }

    /// Keep the editor's order for ties. Reject a broken bank as a unit so a bad
    /// row cannot silently change the meaning of a previously muted question.
    static func parse(_ tsv: String) throws -> [StoryQuestion] {
        let lines = tsv.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
        guard lines.first == "id\tscope\tmove\ttext" else { throw Error.invalidHeader }
        var questions = [StoryQuestion]()
        var ids = Set<String>()
        var texts = Set<String>()
        for (index, line) in lines.enumerated().dropFirst() {
            if line.isEmpty && index == lines.count - 1 { break }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            let error = Error.invalidRow(line: index + 1)
            guard fields.count == 4, let scope = QuestionScope(rawValue: fields[1]) else { throw error }
            let (id, move, text) = (fields[0], fields[2], fields[3])
            let token = /[a-z][a-z0-9_-]*/
            guard id.hasPrefix(scope.rawValue + "."),
                  id.dropFirst(scope.rawValue.count + 1).wholeMatch(of: token) != nil,
                  move.wholeMatch(of: token) != nil,
                  ids.insert(id).inserted else { throw error }

            let normalized = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .folding(options: .caseInsensitive, locale: nil)
            let parts = text.components(separatedBy: "{name}")
            guard !normalized.isEmpty, text == text.trimmingCharacters(in: .whitespacesAndNewlines),
                  text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  texts.insert(normalized).inserted,
                  parts.count == (scope.unnamedSubject == nil ? 1 : 2),
                  parts.allSatisfy({ !$0.contains("{") && !$0.contains("}") }) else { throw error }
            questions.append(StoryQuestion(id: "v2." + id, scope: scope, move: move, text: text))
        }
        guard Set(questions.map(\.scope)) == Set(QuestionScope.allCases) else { throw Error.missingScope }
        return questions
    }
}

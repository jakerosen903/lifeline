import Foundation

/// What the app does with the model's reply, after the client-side checks.
public enum CheckedTurn: Equatable, Sendable {
    case speak(TurnKind, String)
    /// The person asked about the app: speak the fixed copy, never the model's text.
    case aboutApp
    case none
    /// The turn failed a check. It is never repaired. The reason is for the log.
    case dropped(String)
}

/// Drops any reply that is too long or adds a detail the person did not say.
public enum TurnChecks {
    public static func validate(_ reply: InterviewerReply, sessionWords: [String], maxWords: Int = 20) -> CheckedTurn {
        if reply.askedAboutApp { return .aboutApp }
        let text = reply.text ?? ""
        if reply.kind == .none { return text.isEmpty ? .none : .dropped("text with none") }
        guard !text.isEmpty else { return .dropped("empty") }

        let words = Self.dashSeparated(text).split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count > maxWords { return .dropped("too long") }

        let said = Set(TurnText.tokens(sessionWords.joined(separator: " ")).map(canonical))
        for token in countedTokens(text.split(whereSeparator: \.isWhitespace).map(String.init)) where !said.contains(canonical(token)) {
            return .dropped("not said: \(token)")
        }
        return .speak(reply.kind == .reflection ? .reflection : .question, text)
    }

    /// Settle in permits a brief echo of this thought. A model question, invented detail or
    /// reply about the app can still carry a safety check, but never goes to the voice.
    static func reflection(_ reply: InterviewerReply, newest: String, sessionWords: [String]) -> CheckedTurn {
        let checked = validate(reply, sessionWords: sessionWords, maxWords: 6)
        switch checked {
        case .speak(.reflection, let text):
            let words = TurnText.tokens(text)
            let source = TurnText.tokens(newest)
            // A literal excerpt can change the meaning if it leaves out a negation or doubt.
            // Skip the reflection on qualified thoughts, even if the model kept those words.
            guard qualifiers.isDisjoint(with: source) else { return .dropped("qualified thought") }
            guard (2...6).contains(words.count), !text.contains("?"),
                  source.indices.contains(where: { source[$0...].starts(with: words) })
            else { return .dropped("not a short echo") }
            return checked
        case .none, .dropped:
            return checked
        case .speak, .aboutApp:
            return .dropped("only reflections are spoken")
        }
    }

    private static let qualifiers: Set<String> = [
        "not", "never", "no", "none", "neither", "nor", "nothing", "nobody", "without", "hardly",
        "isnt", "arent", "wasnt", "werent", "dont", "doesnt", "didnt", "cant", "cannot", "wont",
        "couldnt", "wouldnt", "shouldnt", "havent", "hadnt", "hasnt", "mustnt", "aint",
        "if", "unless", "maybe", "perhaps", "may", "mayve", "might", "mightve", "could", "couldve",
        "probably", "possibly", "unsure", "uncertain",
        "think", "thought", "guess", "suppose", "seems", "doubt"
    ]

    /// A dash joins two words for the count: an em or en dash, or a hyphen between letters.
    private static func dashSeparated(_ text: String) -> String {
        text.replacingOccurrences(of: "[\u{2014}\u{2013}]|(?<=\\p{L})-(?=\\p{L})", with: " ", options: .regularExpression)
    }

    /// The digit form of a number word from the closed set, so "three" and "3" match. Any other token is unchanged.
    /// "one" is left out: it is far more often a pronoun ("the one you mentioned") than a count.
    private static let numberWords: [String: String] = [
        "zero": "0", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7",
        "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14",
        "fifteen": "15", "sixteen": "16", "seventeen": "17", "eighteen": "18", "nineteen": "19", "twenty": "20",
        "thirty": "30", "forty": "40", "fifty": "50", "sixty": "60", "seventy": "70", "eighty": "80", "ninety": "90",
        "hundred": "100", "thousand": "1000",
    ]

    private static func canonical(_ token: String) -> String { numberWords[token] ?? token }

    /// Tokens of the words that carry a detail: a capitalized piece that does not open a sentence and is not "I"
    /// or a form of it, any piece with a digit, and any number word from the closed set. A word is cut into pieces at
    /// anything but a letter, digit or apostrophe, so "garden,Maya" and "ex-Navy" are checked piece by piece.
    /// Known gap, accepted: a later sentence may open with a name the person never said.
    private static func countedTokens(_ words: [String]) -> [String] {
        var counted: [String] = []
        var opensSentence = true
        for word in words {
            let pieces = word.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "\u{2019}") }).map(String.init)
            for (index, piece) in pieces.enumerated() {
                let tokens = TurnText.tokens(piece)
                if tokens.contains(where: { $0.contains(where: \.isNumber) || numberWords[$0] != nil }) {
                    counted += tokens
                } else if !(index == 0 && opensSentence), !isI(piece), let first = piece.first(where: \.isLetter), first.isUppercase {
                    counted += tokens
                }
            }
            opensSentence = endsSentence(word)
        }
        return counted
    }

    private static let closers = CharacterSet(charactersIn: "\"')]\u{201D}\u{2019}")
    private static let iForms: Set<String> = ["I", "I'm", "I've", "I'd", "I'll"]
    private static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "st", "mt", "jr", "sr"]

    /// A word ends a sentence with `.`, `?` or `!`, unless the full stop is an abbreviation's or an initial's.
    private static func endsSentence(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: closers)
        guard let last = trimmed.last, ".?!".contains(last) else { return false }
        guard last == "." else { return true }
        let stem = trimmed.dropLast().trimmingCharacters(in: CharacterSet.letters.inverted)
        if abbreviations.contains(stem.lowercased()) { return false }
        return !(stem.count == 1 && stem.first!.isUppercase)
    }

    private static func isI(_ word: String) -> Bool {
        iForms.contains(word.replacingOccurrences(of: "\u{2019}", with: "'"))
    }
}

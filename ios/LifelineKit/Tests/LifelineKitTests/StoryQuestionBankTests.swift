import Foundation
import Testing
@testable import LifelineKit

struct StoryQuestionBankTests {
    private let fixture = """
    id\tscope\tmove\ttext
    scene.table\tscene\troutine\tWho stayed?
    photo.frame\tphoto\tedge\tWhat happened nearby?
    person.laugh\tperson\tplay\tWhen did {name} catch you off guard?
    place.sound\tplace\tsound\tWhat did {name} sound like?
    thing.where\tthing\tplace\tWhere did you keep {name}?
    idea.day\tidea\tafter\tWhat changed?
    nudge.next\tnudge\tafter\tWhat happened next?
    """

    @Test func bundledQuestionsKeepTheirOrderAndHaveStableTemplateIDs() throws {
        let questions = try StoryQuestionBank.load()
        #expect(questions.count == 54)
        #expect(Set(questions.map(\.scope)) == Set(QuestionScope.allCases))
        #expect(Set(questions.map(\.id)).count == questions.count)
        #expect(questions.allSatisfy { $0.id.hasPrefix("v2.\($0.scope.rawValue).") })
        #expect(questions.allSatisfy { $0.text.hasSuffix("?") && $0.text.filter { $0 == "?" }.count == 1 })
        #expect(questions.first?.id == "v2.scene.table")
        #expect(questions.first?.move == "routine")
        #expect(questions.first?.text == "When dinner was over, who stayed at the table?")
        #expect(questions.first { $0.scope == .photo }?.id == "v2.photo.frame")
        #expect(questions.first { $0.scope == .person }?.rendered(name: "Maya") == "When did Maya catch you off guard?")
    }

    @Test func aNameIsLocalAndInsertedOnlyOnce() throws {
        let questions = try StoryQuestionBank.parse(fixture)
        let person = try #require(questions.first { $0.scope == .person })
        #expect(person.rendered(name: "  Zoë $1 {name}  ") == "When did Zoë $1 {name} catch you off guard?")
        #expect(person.text == "When did {name} catch you off guard?")
        #expect(person.id == "v2.person.laugh")
        for question in questions where [.scene, .photo, .idea, .nudge].contains(question.scope) {
            #expect(question.rendered(name: "Maya climbed it") == question.text)
        }
    }

    @Test func missingAndMultilineNamesKeepTheirSubject() throws {
        let questions = try StoryQuestionBank.parse(fixture)
        #expect(questions.first { $0.scope == .person }?.rendered(name: nil) == "When did this person catch you off guard?")
        #expect(questions.first { $0.scope == .place }?.rendered(name: "  ") == "What did this place sound like?")
        #expect(questions.first { $0.scope == .thing }?.rendered(name: "A\nB") == "Where did you keep this object?")
    }

    @Test func acceptsWindowsLineEndingsAndOneFinalNewline() throws {
        let windows = (fixture + "\n").replacingOccurrences(of: "\n", with: "\r\n")
        let expected = try StoryQuestionBank.parse(fixture)
        #expect(try StoryQuestionBank.parse(windows) == expected)
    }

    @Test func requiresExactHeaderAndAllScopes() {
        #expect(throws: StoryQuestionBank.Error.invalidHeader) {
            try StoryQuestionBank.parse(fixture.replacingOccurrences(of: "move\ttext", with: "text\tmove"))
        }
        #expect(throws: StoryQuestionBank.Error.missingScope) {
            try StoryQuestionBank.parse(fixture.split(separator: "\n").dropLast().joined(separator: "\n"))
        }
    }

    @Test(arguments: [
        "scene.more\tscene\tplay",
        "scene.more\tscene\tplay\tWhat else?\textra",
        "unknown.more\tunknown\tplay\tWhat else?",
        "photo.more\tscene\tplay\tWhat else?",
        "scene.table\tscene\tplay\tWhat else?",
        "scene.2bad\tscene\tplay\tWhat else?",
        "scene.more\tscene\tbad move\tWhat else?",
        "scene.more\tscene\t\tWhat else?",
        "scene.more\tscene\tplay\t",
        "scene.more\tscene\tplay\t What else?",
        "scene.more\tscene\tplay\tWHO   stayED?",
        "scene.more\tscene\tplay\tWhat\u{2028}else?",
        "scene.more\tscene\tplay\tWhat about {name}?",
        "person.more\tperson\tplay\tWhat else?",
        "person.more\tperson\tplay\tWhat about {name} and {name}?",
        "person.more\tperson\tplay\tWhat about {name} and {title}?",
        "person.more\tperson\tplay\tWhat about {{name}}?"
    ])
    func rejectsMalformedRowsWithoutReturningAPartialBank(row: String) {
        #expect(throws: StoryQuestionBank.Error.invalidRow(line: 9)) {
            try StoryQuestionBank.parse(fixture + "\n" + row)
        }
    }
}

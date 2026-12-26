import LifelineKit
import SwiftUI

/// Previewing a question never starts a recording. Only Record passes the draft back.
struct StoryQuestionSheet: View {
    let home: HomeViewModel
    @State var draft: StoryDraft
    @AccessibilityFocusState private var readingQuestion: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Label(home.deps.processesNewStories(about: home.context) ? "Quick story" : "Quick story · Local only",
                          systemImage: "waveform")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                    Text(draft.opening?.text ?? "Start wherever you like.")
                        .titleStyle()
                        .accessibilityIdentifier("question.preview")
                        .accessibilityFocused($readingQuestion)
                        .onChange(of: draft.opening?.id) { readingQuestion = true }
                    QuestionActions(draft: draft, log: home.deps.promptLog,
                                    another: { draft.anotherQuestion() }, ownStory: { draft.useOwnStory() })
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .safeAreaInset(edge: .bottom) {
                Button { home.recordStory(draft) } label: {
                    Label("Record a story", systemImage: "mic.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.olive)
                .padding()
                .accessibilityIdentifier("question.record")
            }
            .linenBackground()
            .navigationTitle("A starting point")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("question.cancel")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct QuestionActions: View {
    let draft: StoryDraft
    let log: PromptLogRepository
    let another: () -> Void
    let ownStory: () -> Void
    @State private var muteFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if draft.hasAnother {
                    Button(action: another) {
                        Label(draft.opening == nil ? "Give me a question" : "Another question",
                              systemImage: "arrow.triangle.2.circlepath")
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("question.another")
                }
                if let opening = draft.opening {
                    Menu {
                        Button("Don’t suggest this again", systemImage: "eye.slash") {
                            do {
                                try log.mute(promptID: opening.id)
                                another()
                            } catch {
                                muteFailed = true
                            }
                        }
                        .accessibilityIdentifier("question.mute")
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Question options")
                    .accessibilityIdentifier("question.options")
                }
            }
            if draft.opening != nil {
                Button(action: ownStory) {
                    Text("I have my own story").frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("question.own")
            }
        }
        .font(.subheadline.weight(.medium))
        .tint(Theme.oliveText)
        .alert("Couldn’t hide this question", isPresented: $muteFailed) {
            Button("OK", role: .cancel) {}
        }
    }
}

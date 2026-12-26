import AVFoundation
import LifelineKit
import SwiftUI

/// Previewing a question never starts a recording. Only Record passes the draft back.
struct StoryQuestionSheet: View {
    let home: HomeViewModel
    let kind: SessionKind
    @State var draft: StoryDraft
    @State private var reader = QuestionReader()
    @Environment(\.scenePhase) private var phase
    private var title: String {
        let kindLabel = kind == .settleIn ? "Settle in" : "Quick story"
        return home.deps.allowsProcessing ? kindLabel : kindLabel + " · Local only"
    }
    @AccessibilityFocusState private var readingQuestion: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Label(title, systemImage: kind == .settleIn ? "leaf" : "waveform")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryText)
                    Text(draft.opening?.text ?? "Start wherever you like.")
                        .titleStyle()
                        .accessibilityIdentifier("question.preview")
                        .accessibilityFocused($readingQuestion)
                        .onChange(of: draft.opening?.id) {
                            reader.stop()
                            readingQuestion = true
                        }
                    if kind == .settleIn, let opening = draft.opening {
                        Button {
                            if reader.isReading { reader.stop() } else { reader.read(opening.text) }
                        } label: {
                            Label(reader.isReading ? "Stop reading" : "Read aloud",
                                  systemImage: reader.isReading ? "stop.fill" : "speaker.wave.2")
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .tint(Theme.oliveText)
                        .accessibilityIdentifier("question.readAloud")
                    }
                    QuestionActions(draft: draft, log: home.deps.promptLog,
                                    another: { draft.anotherQuestion() }, ownStory: { draft.useOwnStory() })
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    reader.stop()
                    home.recordStory(draft)
                } label: {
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
        .onDisappear { reader.stop() }
        .onChange(of: phase) { if phase != .active { reader.stop() } }
    }
}

/// Preview playback is independent of the capture session. It never enters a story or its transcript.
@MainActor @Observable
private final class QuestionReader: NSObject, AVSpeechSynthesizerDelegate {
    private var current: ObjectIdentifier?
    private let voice = AVSpeechSynthesizer()
    var isReading: Bool { current != nil }

    func read(_ text: String) {
        SegmentPlayer.stopActivePlayback()
        voice.usesApplicationAudioSession = false
        voice.delegate = self
        let utterance = AVSpeechUtterance(string: text)
        current = ObjectIdentifier(utterance)
        voice.speak(utterance)
    }

    func stop() {
        guard isReading else { return }
        current = nil
        voice.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished(ObjectIdentifier(utterance))
    }

    nonisolated private func finished(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            if self?.current == id { self?.current = nil }
        }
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

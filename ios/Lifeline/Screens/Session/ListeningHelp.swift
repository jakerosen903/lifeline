import LifelineKit
import SwiftUI

/// A question appears only as the chosen opening or a response to a tap.
/// Accessibility focus moves once to requested words, never to the clock or a partial.
struct ListeningHelp: View {
    let model: SessionViewModel
    @AccessibilityFocusState private var focused: String?

    private var cues: ListeningCues { model.cues }
    private var displayed: String? {
        cues.nudge ?? (cues.showsOpening ? model.prompt : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let text = displayed {
                Text(text)
                    .font(.system(.title, design: .serif))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(cues.nudge == nil ? "session.prompt" : "session.cue")
                    .accessibilityFocused($focused, equals: text)
                    .id(text)
                if model.isRecording, cues.nudge != nil || model.hasOpening {
                    Button(action: model.putAway) {
                        Label("Put question away", systemImage: "chevron.up")
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("session.putAway")
                }
            }
            if model.isRecording, cues.canShowOpening {
                Button(action: model.showQuestion) {
                    Label("Show question", systemImage: "text.bubble")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("session.showQuestion")
            }
            if model.isRecording, cues.canRequest(.automatic) || cues.canChooseNeed {
                HStack(spacing: 12) {
                    if cues.canRequest(.automatic) {
                        Button { model.requestCue() } label: {
                            Label(cues.nudge == nil ? "Give me a nudge" : "Another angle",
                                  systemImage: "lightbulb")
                                .padding(.horizontal, 14)
                                .frame(minHeight: 46)
                                .background(Theme.sand, in: RoundedRectangle(cornerRadius: 14))
                        }
                        .accessibilityIdentifier("session.nudge")
                    }
                    if cues.canChooseNeed { needsMenu }
                }
            }
            if model.isRecording, !model.heavy, model.arc.stage == .open {
                Text(listeningCopy)
                    .font(.system(.body, design: .serif))
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("session.listenCopy")
            } else if model.isPaused, !model.isStopping {
                Text("Resume when you’re ready, or finish here.")
                    .font(.system(.title2, design: .serif))
                    .foregroundStyle(Theme.ink)
            }
        }
        .font(.subheadline.weight(.semibold))
        .tint(Theme.oliveText)
        .onChange(of: displayed) { _, words in
            focused = words
        }
    }

    private var listeningCopy: String {
        if model.kind == .settleIn, model.interviewerRuns, model.deps.allowsProcessing, !model.isQuiet {
            return "Take your time. Lifeline may reflect a few words back to you."
        }
        return "Take your time. There’s no need to fill the silence."
    }

    private var needsMenu: some View {
        Menu {
            if cues.canRequest(.routine) {
                Button("It happened often") { model.requestCue(.routine) }
                    .accessibilityIdentifier("session.routine")
            }
            if cues.canRequest(.uncertain) {
                Button("I’m not sure what I remember") { model.requestCue(.uncertain) }
                    .accessibilityIdentifier("session.uncertain")
            }
            if cues.canRequest(.tangent) {
                Button("I lost my place") { model.requestCue(.tangent) }
                    .accessibilityIdentifier("session.tangent")
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.title2).frame(width: 44, height: 44)
        }
        .accessibilityLabel("Choose a nudge")
        .accessibilityIdentifier("session.moreNudges")
    }
}

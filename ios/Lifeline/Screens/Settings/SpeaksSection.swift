import LifelineKit
import SwiftUI

/// "Lifeline speaks" (M8), on by default. Off gives the listen-only session. A session reads it
/// once, when it starts, so a change applies to the next session.
enum LifelineSpeaks {
    static let key = "lifeline.speaks"
    static let defaultValue = true
    static var isOn: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? defaultValue }
}

/// The "Voice" section: the switch, and, while it is on, a hint when the voice Lifeline would use is a compact one.
struct SpeaksSection: View {
    @AppStorage(LifelineSpeaks.key) private var speaks = LifelineSpeaks.defaultValue
    @State private var onlyCompact = false

    var body: some View {
        Section {
            Toggle("Lifeline speaks", isOn: $speaks)
                .accessibilityIdentifier("settings.speaks")
            if speaks && onlyCompact {
                Text("A more natural voice can be downloaded in iOS Settings → Accessibility → Spoken Content → Voices.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("settings.voiceHint")
            }
        } header: {
            Text("Voice")
        } footer: {
            Text("Quick stories have no spoken questions. With AI on, Settle in can reflect a few words back once. Turn off voice to record in silence. Changes apply to your next recording.")
        }
        .onChange(of: speaks, initial: true) { _, enabled in
            guard enabled else { return }
            AVSpeechVoiceOutput.prepareVoice { compact in
                Task { @MainActor in onlyCompact = compact }
            }
        }
    }
}

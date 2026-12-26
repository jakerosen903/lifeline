import LifelineKit
import SwiftUI

/// Voice, story processing, profile and backup controls.
struct SettingsScreen: View {
    let deps: Dependencies
    /// True while a session is live or unlanded; export and restore wait for it (M6).
    var isSessionLive: () -> Bool = { false }
    @Environment(\.dismiss) private var dismiss
    @State private var hasHiddenQuestions = false
    @State private var questionError = false
    @State private var backup: BackupViewModel?

    var body: some View {
        NavigationStack {
            Form {
                AboutYouFields(viewModel: AboutYouViewModel(profile: deps.profile, mode: .settings) {
                    // A new birthday can place every age-anchored memory.
                    _ = try? ResolverRunner(store: deps.extractionStore).run()
                    dismiss()
                })

                if let ai = deps.storyAI {
                    StoryAISection(ai: ai)
                }

                Section {
                    NavigationLink {
                        StoryPrivacyScreen()
                    } label: {
                        Label("Privacy and AI", systemImage: "hand.raised")
                    }
                    .accessibilityIdentifier("settings.privacy")
                }

                SpeaksSection()

                if hasHiddenQuestions || questionError {
                    Section("Story questions") {
                        Button("Show hidden questions again") {
                            do {
                                try deps.promptLog.resetMutes()
                                hasHiddenQuestions = false
                                questionError = false
                            } catch { questionError = true }
                        }
                        .accessibilityIdentifier("settings.resetQuestions")
                        if questionError { Text("Couldn’t update hidden questions. Try again.") }
                    }
                }

                if let backup {
                    YourCopySection(viewModel: backup)
                }
            }
            .scrollContentBackground(.hidden)
            .linenBackground()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") { dismiss() }.accessibilityIdentifier("settings.done")
            }
            .onAppear {
                do { hasHiddenQuestions = try !deps.promptLog.mutedIDs().isEmpty }
                catch { questionError = true }
                deps.storyAI?.refresh()
                if backup == nil { backup = BackupViewModel(deps: deps, isSessionLive: isSessionLive) }
            }
        }
    }
}

private struct StoryPrivacyScreen: View {
    var body: some View {
        List {
            Section("On this iPhone") {
                Text("Lifeline records audio and makes transcripts on this iPhone. You can record and listen without an AI account.")
                    .accessibilityIdentifier("privacy.recording")
                Text("Lifeline uses photos you choose for your stories. If you allow Contacts access, Lifeline matches names and pictures on this iPhone.")
            }
            Section("When you choose AI") {
                Text("Lifeline sends eligible transcript text to Anthropic to suggest memories. The text can include names and other personal details you said. Lifeline leaves out audio, photos, your profile and your address book.")
                Text("Lifeline keeps your API key in Keychain. Anthropic receives it with each request and may charge your account. Anthropic’s data retention terms apply to what you send.")
                    .accessibilityIdentifier("privacy.anthropic")
                Text("Turn off AI for new recordings or remove the key in Settings. Stopping processing prevents further requests. It can’t recall text already sent.")
            }
            Section("Your copies") {
                Text("Your device backup may include transcripts. Lifeline excludes its recording and photo folders from device backups.")
                Text("Delete a recording in Sessions. Hiding it only removes it from the timeline. Exports can include hidden recordings. Delete any copies you saved to Files separately.")
            }
        }
        .scrollContentBackground(.hidden)
        .linenBackground()
        .navigationTitle("Privacy and AI")
        .navigationBarTitleDisplayMode(.inline)
    }
}

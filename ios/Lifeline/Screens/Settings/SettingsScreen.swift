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

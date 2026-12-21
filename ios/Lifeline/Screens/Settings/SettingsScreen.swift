import LifelineKit
import SwiftUI

/// Voice, on-device processing, profile and backup controls.
struct SettingsScreen: View {
    let deps: Dependencies
    /// True while a session is live or unlanded; export and restore wait for it (M6).
    var isSessionLive: () -> Bool = { false }
    @Environment(\.dismiss) private var dismiss
    @State private var hasLegacyKey = false
    @State private var keyError: String?
    @State private var confirmRemoval = false
    @State private var backup: BackupViewModel?

    var body: some View {
        NavigationStack {
            Form {
                AboutYouFields(viewModel: AboutYouViewModel(profile: deps.profile, mode: .settings) {
                    // A new birthday can place every age-anchored memory.
                    _ = try? ResolverRunner(store: deps.extractionStore).run()
                    dismiss()
                })

                if !deps.allowsProcessing {
                    Section("Story processing") {
                        Label("Local only", systemImage: "iphone")
                            .accessibilityIdentifier("settings.localOnly")
                        Text("Your iPhone can transcribe recordings when speech recognition is available. Lifeline won’t send new or saved stories to AI.")
                            .font(.footnote)
                        if hasLegacyKey {
                            Button("Remove old API key", role: .destructive) { confirmRemoval = true }
                                .accessibilityIdentifier("settings.apiKeyRemove")
                                .confirmationDialog("Remove the unused key from this iPhone?", isPresented: $confirmRemoval, titleVisibility: .visible) {
                                    Button("Remove key", role: .destructive) { removeKey() }
                                }
                        }
                        if let keyError { Text(keyError).font(.footnote) }
                    }
                }

                SpeaksSection()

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
                if !deps.allowsProcessing {
                    do { hasLegacyKey = try deps.secrets.read(.anthropicAPIKey) != nil }
                    catch { keyError = "Couldn’t check for an old API key. Try opening Settings again." }
                }
                if backup == nil { backup = BackupViewModel(deps: deps, isSessionLive: isSessionLive) }
            }
        }
    }

    private func removeKey() {
        do {
            try deps.secrets.delete(.anthropicAPIKey)
            hasLegacyKey = false
            keyError = nil
        } catch {
            keyError = "Couldn’t remove the old key. Try again."
        }
    }
}

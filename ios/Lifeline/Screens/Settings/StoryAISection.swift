import SwiftUI

/// A saved key lets the person request suggestions once or turn them on for new stories.
struct StoryAISection: View {
    @Bindable var ai: StoryAI
    @State private var key = ""
    @State private var replacingKey = false
    @State private var confirmRemoval = false
    @State private var keyError: String?
    @State private var confirmProcessing = false
    @State private var countToProcess = 0

    var body: some View {
        Section("Story processing") {
            Toggle("Use AI for new recordings", isOn: $ai.enabled)
                .tint(Theme.olive)
                .disabled(!ai.hasKey)
                .accessibilityIdentifier("settings.aiEnabled")
            VStack(alignment: .leading, spacing: 6) {
                if !ai.enabled {
                    Label("Local only for new recordings", systemImage: "iphone")
                        .font(.subheadline.weight(.medium))
                        .accessibilityIdentifier("settings.localOnly")
                }
                Text("When this is on, Lifeline sends each new transcript to Anthropic after you tap Finish. Anthropic suggests memories. Audio and photos stay on your iPhone.")
                    .font(.footnote)
            }
            .foregroundStyle(Theme.secondaryText)
            keyControls
            if let keyError {
                Text(keyError).font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier("settings.apiKeyError")
            }
        }

        Section {
            if ai.isBusy {
                HStack(spacing: 12) {
                    ProgressView().tint(Theme.olive)
                        .accessibilityLabel("Processing recordings")
                        .accessibilityIdentifier("settings.aiProgress")
                    Text(ai.status ?? "Processing recordings…")
                        .font(.subheadline)
                        .accessibilityIdentifier("settings.aiStatus")
                }
                Button("Stop processing") { ai.stop() }
                    .accessibilityIdentifier("settings.stopProcessing")
            } else {
                Text(skippedSummary)
                    .accessibilityIdentifier("settings.skippedCount")
            }
            Button("Process skipped recordings") {
                ai.refresh()
                guard canProcess else { return }
                countToProcess = ai.skippedCount
                confirmProcessing = true
            }
            .disabled(!canProcess)
            .accessibilityIdentifier("settings.processSkipped")
            .confirmationDialog(confirmationTitle, isPresented: $confirmProcessing, titleVisibility: .visible) {
                Button("Process recordings") { ai.processSkipped() }
                    .accessibilityIdentifier("settings.confirmProcessSkipped")
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Anthropic will use these transcripts to suggest memories. Audio and photos stay on your iPhone. This won’t change the setting for new recordings.")
            }
            if !ai.isBusy, let status = ai.status {
                Text(status).font(.subheadline)
                    .accessibilityIdentifier("settings.aiStatus")
            }
        } header: {
            Text("Skipped recordings")
        } footer: {
            Text("You can process saved transcripts once, even when AI for new recordings is off. Lifeline skips hidden recordings and those you excluded from AI.")
        }
    }

    @ViewBuilder private var keyControls: some View {
        if ai.hasKey && !replacingKey {
            Label("Anthropic API key saved", systemImage: "key.fill")
                .font(.subheadline)
                .foregroundStyle(Theme.oliveText)
            Button("Replace API key") {
                keyError = nil
                replacingKey = true
            }
            .disabled(ai.isBusy)
            .accessibilityIdentifier("settings.apiKeyReplace")
            Button("Remove API key", role: .destructive) { confirmRemoval = true }
                .disabled(ai.isBusy)
                .accessibilityIdentifier("settings.apiKeyRemove")
                .confirmationDialog("Remove the Anthropic API key from this iPhone?", isPresented: $confirmRemoval, titleVisibility: .visible) {
                    Button("Remove key", role: .destructive) {
                        do {
                            try ai.removeKey()
                            keyError = nil
                        } catch { keyError = "Couldn’t remove the key. Try again." }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This turns off AI for new recordings. It can’t recall transcripts already sent.")
                }
        } else {
            if !ai.hasKey {
                Text("Save an Anthropic API key to use either option. Saving a key keeps AI off until you choose to use it.")
                    .font(.footnote).foregroundStyle(Theme.secondaryText)
            }
            SecureField("Anthropic API key", text: $key)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .privacySensitive()
                .accessibilityIdentifier("settings.apiKey")
                .onSubmit { saveKey() }
            Button("Save API key") { saveKey() }
                .disabled(ai.isBusy || trimmedKey.isEmpty)
                .accessibilityIdentifier("settings.apiKeySave")
            if replacingKey {
                Button("Cancel", role: .cancel) { clearKeyEntry() }
            }
        }
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canProcess: Bool { ai.hasKey && !replacingKey && !ai.isBusy && ai.skippedCount > 0 }

    private var skippedSummary: String {
        switch ai.skippedCount {
        case 0: "No skipped recordings are ready to process."
        case 1: "1 skipped recording is ready to process."
        default: "\(ai.skippedCount) skipped recordings are ready to process."
        }
    }

    private var confirmationTitle: String {
        countToProcess == 1 ? "Send 1 skipped transcript to Anthropic?" : "Send \(countToProcess) skipped transcripts to Anthropic?"
    }

    private func saveKey() {
        guard !ai.isBusy, !trimmedKey.isEmpty else { return }
        do {
            try ai.saveKey(trimmedKey)
            clearKeyEntry()
        } catch { keyError = "Couldn’t save the key. Check your Anthropic API key and try again." }
    }

    private func clearKeyEntry() {
        key = ""
        replacingKey = false
        keyError = nil
    }
}

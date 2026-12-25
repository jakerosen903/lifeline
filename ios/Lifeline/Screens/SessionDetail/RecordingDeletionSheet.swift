import LifelineKit
import SwiftUI

/// Finish and Sessions both close their parent only after the confirmation sheet is gone.
struct RecordingDeletionSheet: ViewModifier {
    @Binding var isPresented: Bool
    let session: Session
    let deps: Dependencies
    let onDeleted: () -> Void
    @State private var deleted: (id: SessionID, complete: Bool)?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: {
            guard let deleted else { return }
            self.deleted = nil
            NotificationCenter.default.post(name: .recordingDeleted, object: deleted.id,
                                            userInfo: ["cleanupPending": !deleted.complete])
            onDeleted()
        }) {
            DeletionConfirmation(session: session, deps: deps) { id, complete in
                deleted = (id, complete)
                isPresented = false
            }
        }
    }
}

private struct DeletionConfirmation: View {
    let session: Session
    let deps: Dependencies
    let onDeleted: (SessionID, Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum Phase {
        case loading
        case ready(RecordingDeletion.Preview, duration: Int?, photoWarning: String?)
        case deleting
        case failed(String)
    }

    @State private var phase = Phase.loading
    @State private var attempt = 0

    private var isDeleting: Bool {
        if case .deleting = phase { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch phase {
                    case .loading:
                        ProgressView("Checking this recording…")
                    case .ready(let preview, let duration, let photoWarning):
                        confirmation(preview, duration: duration, photoWarning: photoWarning)
                    case .deleting:
                        ProgressView("Deleting recording…")
                    case .failed(let message):
                        Text(message).foregroundStyle(Theme.ink).accessibilityIdentifier("recording.delete.error")
                        Button("Try again") { attempt += 1 }
                            .buttonStyle(.bordered).tint(Theme.oliveOnFill).controlSize(.large)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .linenBackground()
            .navigationTitle("Delete recording?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isDeleting)
                        .accessibilityIdentifier("recording.delete.cancel")
                }
            }
        }
        .interactiveDismissDisabled(isDeleting)
        .task(id: attempt) { await loadPreview() }
    }

    @ViewBuilder
    private func confirmation(_ preview: RecordingDeletion.Preview, duration: Int?, photoWarning: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(preview.date, format: .dateTime.month(.wide).day().year().hour().minute())
                .font(.system(.title2, design: .serif)).foregroundStyle(Theme.ink)
                .accessibilityIdentifier("recording.delete.date")
            Text(duration.map { "Duration \(Format.duration(ms: $0))" } ?? "Duration unavailable")
                .monospacedDigit().foregroundStyle(Theme.secondaryText)
                .accessibilityIdentifier("recording.delete.duration")
        }
        Text(summary(preview, photoWarning: photoWarning))
            .foregroundStyle(Theme.ink)
            .accessibilityIdentifier("recording.delete.summary")
        if preview.survivingMemories > 0 {
            Text(preview.survivingMemories == 1
                 ? "1 memory will stay, along with its tellings from other recordings."
                 : "\(preview.survivingMemories) memories and their tellings from other recordings will stay.")
                .foregroundStyle(Theme.ink)
                .accessibilityIdentifier("recording.delete.survivors")
        }
        Text("This won’t remove backups you’ve already exported or clips you’ve shared.")
            .foregroundStyle(Theme.secondaryText)
            .accessibilityIdentifier("recording.delete.warning")
        Button(role: .destructive) {
            guard case .ready = phase else { return }
            phase = .deleting
            Task { await delete(preview) }
        } label: {
            Text("Delete recording").font(.headline).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .accessibilityIdentifier("recording.delete.confirm")
    }

    private func summary(_ preview: RecordingDeletion.Preview, photoWarning: String?) -> String {
        var items = ["this recording"]
        if preview.segments > 0 {
            items.append(preview.segments == 1 ? "1 transcript section" : "\(preview.segments) transcript sections")
        }
        if preview.removedMemories > 0 {
            items.append(preview.removedMemories == 1 ? "1 memory" : "\(preview.removedMemories) memories")
        }
        if preview.segments > 0 { items.append("any suggestions from this recording") }
        let message = "Lifeline will delete \(items.formatted(.list(type: .and))). This cannot be undone."
        return [message, photoWarning].compactMap { $0 }.joined(separator: " ")
    }

    private func loadPreview() async {
        phase = .loading
        do {
            let (preview, duration, warning) = try await Task.detached(priority: .userInitiated) { [session, deps] in
                let preview = try deps.recordingDeletion.preview(session.id)
                let duration = preview.durationMs ?? (try? SegmentPlayer.durationMs(at: deps.audioURL(for: session)))
                var photoNotes: [String] = []
                if preview.removedPhotos == 1 && preview.removesSubjectPhoto {
                    photoNotes.append("Its photo goes too.")
                } else if preview.removedPhotos > 0 {
                    photoNotes.append(preview.removedPhotos == 1 ? "1 photo will also be deleted." : "\(preview.removedPhotos) photos will also be deleted.")
                }
                if preview.survivingPhotos > 0 {
                    photoNotes.append(preview.survivingPhotos == 1 ? "1 photo is used elsewhere and will stay." : "\(preview.survivingPhotos) photos are used elsewhere and will stay.")
                }
                return (preview, duration, photoNotes.joined(separator: " "))
            }.value
            guard !Task.isCancelled else { return }
            phase = .ready(preview, duration: duration, photoWarning: warning.isEmpty ? nil : warning)
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? "Couldn’t check this recording. Try again.")
        }
    }

    private func delete(_ preview: RecordingDeletion.Preview) async {
        SegmentPlayer.stopActivePlayback()
        await deps.worker?.cancel(session: preview.id)
        do {
            let complete = try await Task.detached(priority: .userInitiated) { [service = deps.recordingDeletion] in
                try service.delete(preview)
            }.value
            onDeleted(preview.id, complete)
        } catch {
            await deps.worker?.allowRetry(session: preview.id)
            phase = .failed((error as? LocalizedError)?.errorDescription ?? "Couldn’t delete this recording. Try again.")
        }
    }
}

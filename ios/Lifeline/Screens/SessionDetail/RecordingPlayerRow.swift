import LifelineKit
import SwiftUI

/// The original recording comes first, including when there are no moments. The screen owns
/// the player so scrolling the controls offscreen doesn't stop a long story.
struct RecordingPlayerRow: View {
    let session: Session
    let hasTranscript: Bool
    let player: SegmentPlayer
    let deps: Dependencies
    /// Only Finish shows a success headline. Both screens call out partial or unreadable files.
    var landingHeadline: String?
    /// A search match cues the scrubber. Only a tap on Play activates audio output.
    var startMs: Milliseconds = 0

    private struct Recording: Sendable {
        let url: URL
        let duration: Milliseconds
        let recovered: Bool
    }

    @State private var recording: Recording?
    @State private var unavailable = false
    @State private var attempt = 0
    @State private var pausedAt: Milliseconds = 0
    @State private var playbackFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let recording {
                let partial = recording.recovered || session.audioOutcome == .partial
                if recording.recovered {
                    headline("Recovered part of your recording.")
                } else if partial {
                    headline("Only part of this recording was saved.")
                } else if let landingHeadline {
                    headline(landingHeadline)
                }
                if landingHeadline != nil {
                    Text(session.startedAt, format: .dateTime.month(.wide).day().year().hour().minute())
                        .font(.subheadline).foregroundStyle(Theme.secondaryText)
                }
                controls(recording, partial: partial)
                if !hasTranscript {
                    Text("You can listen now. No transcript is available.")
                        .font(.subheadline).foregroundStyle(Theme.secondaryText)
                        .accessibilityIdentifier("recording.noTranscript")
                } else if session.transcriptionUnavailable == true {
                    Text("The transcript may be incomplete.")
                        .font(.subheadline).foregroundStyle(Theme.secondaryText)
                }
            } else if unavailable {
                headline("We couldn’t verify this recording.")
                Text("You can try again now or come back to this recording in Sessions.")
                    .font(.subheadline).foregroundStyle(Theme.secondaryText)
                Button("Try again") { unavailable = false; attempt += 1 }
                    .buttonStyle(.bordered).tint(Theme.oliveOnFill).controlSize(.large)
                    .accessibilityIdentifier("recording.retry")
            } else {
                ProgressView("Checking the recording…")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: attempt) { await checkRecording() }
    }

    @ViewBuilder
    private func headline(_ text: String) -> some View {
        if landingHeadline != nil {
            Text(text).titleStyle().accessibilityIdentifier("landing.headline")
        } else {
            Text(text).font(.headline).foregroundStyle(Theme.ink)
                .accessibilityIdentifier("recording.status")
        }
    }

    private func controls(_ recording: Recording, partial: Bool) -> some View {
        let playing = player.isPlayingRecording
        let label: String
        if playing { label = "Pause recording" }
        else if pausedAt > 0 && pausedAt == startMs { label = "Play from \(Format.duration(ms: pausedAt))" }
        else if pausedAt > 0 && pausedAt < recording.duration { label = "Resume recording" }
        else { label = partial ? "Play saved part" : "Play full recording" }
        return VStack(alignment: .leading, spacing: 0) {
            Button { toggle(recording) } label: {
                Label(label, systemImage: playing ? "pause.circle.fill" : "play.circle.fill")
                    .font(.headline).multilineTextAlignment(.leading)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.borderless).tint(Theme.oliveText)
            .accessibilityIdentifier("recording.play")
            RecordingScrubber(player: player, duration: recording.duration, pausedAt: $pausedAt)
            if playbackFailed {
                Text("Couldn’t play the recording. Please try again.")
                    .font(.subheadline).foregroundStyle(Theme.ochreText).padding(.top, 8)
                    .accessibilityIdentifier("recording.error")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Theme.sand, in: RoundedRectangle(cornerRadius: 16))
    }

    private func toggle(_ recording: Recording) {
        if player.isPlayingRecording {
            pausedAt = player.positionMs
            player.stop()
            return
        }
        do {
            try deps.activatePlayback()
            try player.playRecording(url: recording.url, fromMs: pausedAt)
            pausedAt = 0
            playbackFailed = false
        } catch {
            playbackFailed = true
        }
    }

    private func checkRecording() async {
        guard recording == nil, !unavailable else { return }
        let result = await Task.detached(priority: .userInitiated) { [session, deps] () -> Recording? in
            guard let url = try? deps.audioURL(for: session),
                  let duration = try? SegmentPlayer.durationMs(at: url) else { return nil }
            let recovered = session.endedAt == nil || (try? SessionArc.decode(session.stageLog))?.contains { $0.reason == "crash" } == true
            if recovered && session.endedAt != nil && session.audioOutcome == nil {
                // A metadata write failure must not take away the playable original.
                try? deps.sessions.recordRecoveredDuration(duration, for: session.id)
            }
            return Recording(url: url, duration: duration, recovered: recovered)
        }.value
        guard !Task.isCancelled else { return }
        if let result, startMs > 0, startMs < result.duration { pausedAt = startMs }
        recording = result
        unavailable = result == nil
    }
}

private struct RecordingScrubber: View {
    let player: SegmentPlayer
    let duration: Milliseconds
    @Binding var pausedAt: Milliseconds

    private var position: Milliseconds { player.isPlayingRecording ? player.recordingPositionMs : pausedAt }

    var body: some View {
        let elapsed = Format.duration(ms: position)
        let total = Format.duration(ms: duration)
        VStack(spacing: 0) {
            Slider(value: Binding(get: { Double(position) }, set: { value in
                let target = Int(value.rounded())
                if player.isPlayingRecording {
                    player.seekRecording(toMs: target)
                } else {
                    pausedAt = target
                }
            }), in: 0...Double(duration))
            .tint(Theme.olive)
            .accessibilityLabel("Recording position")
            .accessibilityValue("\(elapsed) of \(total)")
            .accessibilityIdentifier("recording.seek")
            HStack {
                Text(elapsed)
                Spacer()
                Text(total)
            }
            .font(.footnote.monospacedDigit()).foregroundStyle(Theme.secondaryText)
            .accessibilityHidden(true)
        }
    }
}

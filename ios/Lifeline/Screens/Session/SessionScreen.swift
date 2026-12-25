import LifelineKit
import SwiftUI

/// R2 Listen (default) and R3 Transcript & memories, one segmented control apart. Below them
/// the offers of the moment (a disclosure card, the wrap-up, the next question), then Pause and
/// Finish. Nothing about time appears for a quick story.
struct SessionScreen: View {
    @Bindable var viewModel: SessionViewModel
    let onEnded: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Picker("View", selection: $viewModel.view) {
                Text("Listen").tag(SessionViewModel.ViewMode.listen)
                Text("Transcript & memories").tag(SessionViewModel.ViewMode.review)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .accessibilityIdentifier("session.view")
            switch viewModel.view {
            case .listen: listenView
            case .review: reviewView
            }
            offers
            footer
        }
        .linenBackground()
        .interactiveDismissDisabled()
        .onChange(of: viewModel.landed) { if viewModel.landed { onEnded() } }
        .onChange(of: viewModel.recordingLabel) { AccessibilityNotification.Announcement(viewModel.recordingLabel).post() }
        .sheet(item: $viewModel.changing, onDismiss: { viewModel.cards.peopleChanged() }) { memory in
            ChangeSheet(memory: memory, deps: viewModel.deps) {}
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("You chose \(viewModel.kindText)")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("session.kind")
                if !viewModel.deps.allowsProcessing {
                    Text("Local only")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.oliveText)
                        .accessibilityIdentifier("session.localOnly")
                }
            }
            Spacer()
            if let line = viewModel.statusLine {
                Text(line).font(.subheadline).foregroundStyle(Theme.ochreText)
                    .accessibilityIdentifier("session.status")
            }
            ListeningIndicator(mode: indicatorMode)
                .accessibilityHidden(!viewModel.isRecording)
                .padding(.leading, 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
    }

    private var hasText: Bool {
        !viewModel.state.segments.isEmpty || !viewModel.state.spoken.isEmpty || !viewModel.state.partial.isEmpty
    }

    private var indicatorMode: ListeningIndicator.Mode {
        if !viewModel.isRecording { return .paused }
        return viewModel.state.isSpeaking ? .speaking : .quiet
    }

    // MARK: - Listen (R2)

    private var listenView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                sessionPhoto
                promptCard(compact: false, chips: hasText)
                if let turn = viewModel.latestTurn {
                    // A cut turn is marked in the transcripts; here it would change while the person speaks.
                    TurnLine(turn: turn, font: .system(.headline, design: .serif), identifier: "session.turn", marksCutOff: false)
                }
                if viewModel.interviewerRuns { quietControl }
                if viewModel.isRecording {
                    Text(viewModel.interviewerRuns
                         ? "Take your time. Pauses are fine. I'll stay quiet while you talk."
                         : "Take your time. Pauses are fine. I'm only listening.")
                        .accessibilityIdentifier("session.listenCopy")
                        .font(.system(.body, design: .serif))
                        .foregroundStyle(Theme.secondaryText)
                    if viewModel.deps.allowsProcessing {
                        Text(viewModel.countText)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.oliveText)
                            .accessibilityIdentifier("session.count")
                    }
                    Text("The screen can lock. Recording keeps going.")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }

    /// A photo session keeps its photo above the question, in both views.
    @ViewBuilder private var sessionPhoto: some View {
        if let photo = viewModel.photo { SessionPhoto(photo: photo, cache: viewModel.deps.photoImages) }
    }

    /// One tap makes the interviewer quiet for the session; one tap asks it back (spec M8, "Quiet, by tap").
    private var quietControl: some View {
        Button { viewModel.toggleQuiet() } label: {
            Label(viewModel.isQuiet ? "Ask me again" : "Quiet",
                  systemImage: viewModel.isQuiet ? "text.bubble" : "speaker.slash")
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(Theme.sand))
                .foregroundStyle(Theme.ink)
        }
        .buttonStyle(.plain)
        .accessibilityHint(viewModel.isQuiet ? "Lifeline may ask you questions again." : "Lifeline stops asking questions for this session.")
        .accessibilityIdentifier("session.quiet")
    }

    // MARK: - Transcript & memories (R3)

    private var reviewView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    sessionPhoto
                    promptCard(compact: hasText)
                    ForEach(viewModel.transcript) { item in
                        switch item {
                        case .segment(let segment):
                            Text(segment.text)
                                .font(.system(.title3, design: .serif))
                                .foregroundStyle(Theme.ink)
                                .accessibilityIdentifier("session.segment")
                                .id(segment.id)
                        case .turn(let turn):
                            TurnLine(turn: turn, identifier: "transcript.turn")
                        }
                    }
                    liveText
                    CardStack(cards: viewModel.visibleCards, handler: viewModel.cards,
                              onAccept: { viewModel.accept($0) }, onChange: { viewModel.change($0) }, onDismiss: { viewModel.dismiss($0) },
                              onResolve: { viewModel.resolve($0, $1) }, onUndo: { viewModel.undo() },
                              onSameStory: { viewModel.sameStory($0, into: $1) }, onUndoMerge: { viewModel.undoMerge() }, onUndoKeptClose: { viewModel.undoKeptClose() },
                              onFollowUp: { viewModel.followUp($0, $1, as: $2) },
                              onResolveFollowUp: { viewModel.resolveFollowUp($0, $1, $2) },
                              onDeclineFollowUp: { viewModel.declineFollowUp($0, $1) },
                              onKeptDone: { viewModel.keptDone($0) })
                        .padding(.top, 8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .onChange(of: viewModel.state.segments.count) {
                withAnimation { proxy.scrollTo("live", anchor: .bottom) }
            }
            .onChange(of: viewModel.visibleCards.map(\.id)) {
                if let last = viewModel.visibleCards.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
    }

    /// The prompt stays on screen so the person can think about what to say next. In the review
    /// view it shrinks once words arrive, leaving room for the transcript.
    private func promptCard(compact: Bool, chips: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if compact {
                Text(viewModel.prompt)
                    .font(.system(.headline, design: .serif))
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("session.prompt")
            } else {
                Text(viewModel.prompt).titleStyle().accessibilityIdentifier("session.prompt")
                if chips {
                    FlowLayout(spacing: 6) {
                        ForEach(Array(viewModel.alternates.enumerated()), id: \.offset) { index, text in
                            Button { viewModel.swapIn(alternate: index) } label: {
                                // A whole prompt: two lines rather than cut short in a narrow row.
                                Text(text).font(.caption).lineLimit(2).multilineTextAlignment(.leading)
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(Capsule().fill(Theme.sand))
                                    .foregroundStyle(Theme.ink)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("session.alternate")
                        }
                    }
                } else {
                    ForEach(Array(viewModel.alternates.enumerated()), id: \.offset) { index, text in
                        Button { viewModel.swapIn(alternate: index) } label: {
                            Text(text).font(.footnote).foregroundStyle(Theme.secondaryText).multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("session.alternate")
                    }
                }
            }
        }
        .animation(.default, value: compact)
        .animation(.default, value: chips)
    }

    /// Final words waiting for their segment, then the utterance in progress. Nothing vanishes
    /// between a final and the pause that closes the segment.
    @ViewBuilder
    private var liveText: some View {
        let state = viewModel.state
        if !state.spoken.isEmpty || !state.partial.isEmpty {
            (Text(state.spoken).foregroundStyle(Theme.ink)
                + Text(state.spoken.isEmpty || state.partial.isEmpty ? "" : " ")
                + Text(state.partial).foregroundStyle(Theme.secondaryText))
                .font(.system(.title3, design: .serif))
                .accessibilityIdentifier("session.live")
                .id("live")
        } else {
            Color.clear.frame(height: 1).id("live")
        }
    }

    // MARK: - Offers of the moment

    @ViewBuilder
    private var offers: some View {
        VStack(spacing: 12) {
            if let disclosure = viewModel.disclosure {
                DisclosureCard(text: disclosure, crisisLine: viewModel.crisisLine) { viewModel.dismissDisclosure() }
            }
            if viewModel.wrapUpOffered {
                WrapUpBanner(onFinish: { Task { await viewModel.finish() } }, onKeepGoing: { viewModel.keepGoing() })
            }
            if let next = viewModel.nextPrompt {
                NextPromptOffer(text: next.text, onTake: { viewModel.takeNextPrompt() }, onLater: { viewModel.declineNextPrompt() })
            }
        }
        .padding(.horizontal, 24)
        .animation(.default, value: viewModel.wrapUpOffered)
        .animation(.default, value: viewModel.nextPrompt?.logID)
        .animation(.default, value: viewModel.disclosure)
    }

    @ViewBuilder
    private var footer: some View {
        Label(viewModel.recordingLabel, systemImage: viewModel.isRecording ? "record.circle" : "pause.circle")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(viewModel.isRecording ? Theme.ochreText : Theme.ink)
            .padding(.horizontal, 24)
            .accessibilityIdentifier("session.recording")
        if let startError = viewModel.startError {
            VStack(spacing: 12) {
                Text(startError).foregroundStyle(.red).accessibilityIdentifier("session.startError")
                Button("Close") { onEnded() }.accessibilityIdentifier("session.close")
            }
            .padding(24)
        } else if viewModel.canCancel {
            Button("Cancel") { Task { await viewModel.finish(cancelIfEmpty: true) } }
                .frame(minHeight: 44)
                .padding()
                .accessibilityIdentifier("session.cancel")
        } else {
            HStack(spacing: 12) {
                Button {
                    Task { if viewModel.isPaused { await viewModel.resume() } else { await viewModel.pause() } }
                } label: {
                    Label(viewModel.isPaused ? "Resume" : "Pause", systemImage: viewModel.isPaused ? "play.fill" : "pause.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.sand))
                        .foregroundStyle(Theme.ink)
                }
                .disabled(!viewModel.canFinish)
                .accessibilityIdentifier("session.pause")
                Button {
                    Task { await viewModel.finish() }
                } label: {
                    Text(viewModel.isStopping ? "Finishing…" : "Finish")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.olive))
                        .foregroundStyle(.white)
                }
                .disabled(!viewModel.canFinish)
                .accessibilityIdentifier("session.finish")
            }
            .padding(24)
        }
    }
}

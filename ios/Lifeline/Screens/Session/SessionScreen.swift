import LifelineKit
import SwiftUI

/// Only the middle scrolls. Capture state, time, transcript access and transport stay in reach.
struct SessionScreen: View {
    @Bindable var viewModel: SessionViewModel
    let onEnded: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var expandedPhoto = false
    @State private var reviewing = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if viewModel.view == .listen {
                listenView
            } else {
                reviewView
            }
            footer
        }
        .linenBackground()
        .interactiveDismissDisabled()
        .onChange(of: viewModel.landed) { if viewModel.landed { onEnded() } }
        .onChange(of: scenePhase) { if scenePhase == .background { viewModel.putAway() } }
        .onChange(of: viewModel.recordingLabel) { AccessibilityNotification.Announcement(viewModel.recordingLabel).post() }
        .sheet(item: $viewModel.changing, onDismiss: { viewModel.cards.peopleChanged() }) { memory in
            ChangeSheet(memory: memory, deps: viewModel.deps) {}
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            ListeningIndicator(mode: indicatorMode)
                .accessibilityHidden(!viewModel.isRecording)
            Text(viewModel.recordingLabel)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(viewModel.isRecording ? Theme.ochreText : Theme.ink)
                .accessibilityIdentifier("session.recording")
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text(Format.duration(ms: viewModel.elapsedMs))
                .font(.headline.monospacedDigit())
                .foregroundStyle(Theme.ink)
                .fixedSize()
                .accessibilityIdentifier("session.elapsed")
            let listening = viewModel.view == .listen
            Button {
                if listening {
                    viewModel.putAway()
                    reviewing = false
                }
                viewModel.view = listening ? .review : .listen
            } label: {
                Label(listening ? "Transcript" : "Listen", systemImage: listening ? "text.alignleft" : "waveform")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .background(Theme.sand, in: Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.oliveText)
            .accessibilityIdentifier(listening ? "session.transcript" : "session.listen")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private var context: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("You chose \(viewModel.kindText)")
                .accessibilityIdentifier("session.kind")
            if !viewModel.deps.allowsProcessing {
                Text("Local only")
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.oliveText)
                    .accessibilityIdentifier("session.localOnly")
            }
            if let line = viewModel.statusLine {
                Text(line).font(.subheadline).foregroundStyle(Theme.ochreText)
                    .accessibilityIdentifier("session.status")
            }
        }
        .font(.subheadline)
        .foregroundStyle(Theme.secondaryText)
    }

    private var indicatorMode: ListeningIndicator.Mode {
        if !viewModel.isRecording { return .paused }
        return viewModel.state.isSpeaking ? .speaking : .quiet
    }

    private var listenView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    context.id("top")
                    offers
                    sessionPhoto
                    ListeningHelp(model: viewModel)
                    if let turn = viewModel.latestTurn {
                        TurnLine(turn: turn, font: .system(.headline, design: .serif), identifier: "session.turn", marksCutOff: false)
                    }
                    if viewModel.interviewerRuns { quietControl }
                    if viewModel.isRecording {
                        Text("The screen can lock. Recording keeps going.")
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
            .onChange(of: viewModel.disclosure) { if viewModel.disclosure != nil { proxy.scrollTo("top") } }
            .onChange(of: viewModel.wrapUpOffered) { if viewModel.wrapUpOffered { proxy.scrollTo("top") } }
        }
    }

    @ViewBuilder private var sessionPhoto: some View {
        if let photo = viewModel.photo, viewModel.state.sessionID != nil {
            let compact = viewModel.cues.hasSpoken && !expandedPhoto
            SessionPhoto(photo: photo, cache: viewModel.deps.photoImages, maxHeight: compact ? 112 : 220)
                .contentShape(Rectangle())
                .onTapGesture { if viewModel.cues.hasSpoken { expandedPhoto.toggle() } }
                .overlay(alignment: .bottomTrailing) {
                    if viewModel.cues.hasSpoken {
                        Button { expandedPhoto.toggle() } label: {
                            Image(systemName: compact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
                                .frame(width: 44, height: 44)
                                .background(.regularMaterial, in: Circle())
                        }
                        .tint(Theme.oliveText)
                        .accessibilityLabel(compact ? "Enlarge photo" : "Make photo smaller")
                        .accessibilityIdentifier("session.expandPhoto")
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: compact)
        }
    }

    /// Quiet cuts current playback. Fixed safety responses are still available.
    private var quietControl: some View {
        Button { viewModel.toggleQuiet() } label: {
            Label(viewModel.isQuiet ? "Resume voice" : "Quiet",
                  systemImage: viewModel.isQuiet ? "text.bubble" : "speaker.slash")
                .font(.subheadline)
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background(Capsule().fill(Theme.sand))
                .foregroundStyle(Theme.ink)
        }
        .buttonStyle(.plain)
        .accessibilityHint(viewModel.isQuiet ? "Allows spoken responses again." : "Pauses spoken responses. Recording continues.")
        .accessibilityIdentifier("session.quiet")
    }

    // MARK: - Transcript

    private var reviewView: some View {
        ScrollViewReader { proxy in
            if viewModel.deps.allowsProcessing {
                Button { reviewing.toggle() } label: {
                    Label(reviewing ? "Hide suggestions" : "Review memories",
                          systemImage: reviewing ? "chevron.up" : "chevron.down")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .tint(Theme.oliveText)
                .accessibilityIdentifier("session.reviewMemories")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    context.id("top")
                    offers
                    sessionPhoto
                    if viewModel.transcript.isEmpty {
                        Text(viewModel.state.transcriptionState == .unavailable
                             ? "There’s no live transcript. You can still save the recording."
                             : "Your words will appear here.")
                            .foregroundStyle(Theme.secondaryText)
                    }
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
                    if reviewing {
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
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .onChange(of: viewModel.state.segments.count) {
                guard !reviewing, !viewModel.heavy, !viewModel.wrapUpOffered else { return }
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo("live", anchor: .bottom) }
            }
            .onChange(of: reviewing ? viewModel.visibleCards.map(\.id) : []) {
                guard reviewing, !viewModel.heavy, !viewModel.wrapUpOffered else { return }
                if let last = viewModel.visibleCards.last {
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            .onChange(of: viewModel.disclosure) { if viewModel.disclosure != nil { proxy.scrollTo("top") } }
            .onChange(of: viewModel.wrapUpOffered) { if viewModel.wrapUpOffered { proxy.scrollTo("top") } }
        }
    }

    /// Final words waiting for their segment, then the utterance in progress. Nothing vanishes
    /// between a final and the pause that closes the segment.
    @ViewBuilder
    private var liveText: some View {
        let state = viewModel.state
        if !state.spoken.isEmpty || !state.partial.isEmpty {
            let spoken = Text(state.spoken).foregroundStyle(Theme.ink)
            let separator = state.spoken.isEmpty || state.partial.isEmpty ? "" : " "
            let partial = Text(state.partial).foregroundStyle(Theme.secondaryText)
            Text("\(spoken)\(separator)\(partial)")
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
        if viewModel.disclosure != nil || viewModel.wrapUpOffered {
            if let disclosure = viewModel.disclosure {
                DisclosureCard(text: disclosure, crisisLine: viewModel.crisisLine) { viewModel.dismissDisclosure() }
            }
            if viewModel.wrapUpOffered {
                WrapUpBanner(onFinish: { Task { await viewModel.finish() } }, onKeepGoing: { viewModel.keepGoing() })
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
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
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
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
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

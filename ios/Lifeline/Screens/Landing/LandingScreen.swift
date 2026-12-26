import LifelineKit
import SwiftUI

/// Finish lets the person hear the original and leave without reviewing any moments.
struct LandingScreen: View {
    let viewModel: LandingViewModel
    /// Called once with whether the person chose "Tell another".
    let onClose: (Bool) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !viewModel.disclosures.isEmpty {
                        SavedDisclosureCard(ids: viewModel.disclosures, deps: viewModel.deps, refresh: viewModel.refresh)
                    } else if let line = viewModel.crisisLine {
                        Link(destination: URL(string: "tel:\(line.number)")!) {
                            Label("If you need to talk to someone now: \(line.label), call or text \(line.number).", systemImage: "phone")
                                .font(.subheadline.weight(.semibold))
                                .multilineTextAlignment(.leading)
                        }
                        .tint(Theme.oliveText)
                        .accessibilityIdentifier("landing.crisisLine")
                    }
                    RecordingPlayerRow(session: viewModel.session, hasTranscript: viewModel.hasTranscript,
                                       player: viewModel.player, deps: viewModel.deps, landingHeadline: viewModel.headline)
                    StoryProcessingStatus(state: viewModel.processingState)
                    if viewModel.disclosures.isEmpty {
                        PhotoCard(viewModel: viewModel.photoCard, cache: viewModel.deps.photoImages)
                    }
                    if viewModel.disclosures.isEmpty, let guesses = viewModel.guesses {
                        Text(guesses).font(.subheadline).foregroundStyle(Theme.secondaryText)
                            .accessibilityIdentifier("landing.guesses")
                    }
                    if viewModel.disclosures.isEmpty && !viewModel.rows.isEmpty {
                        Text(viewModel.isFirst && !viewModel.heavy ? "Here it is, in your voice." : "A few moments from this recording.")
                            .font(.system(.body, design: .serif)).foregroundStyle(Theme.secondaryText)
                    }
                    if viewModel.stillSorting != nil {
                        Text("Sorting them is still going on in the background. You don't have to do anything now.")
                            .font(.footnote).foregroundStyle(Theme.secondaryText)
                    }
                    if viewModel.disclosures.isEmpty {
                        ForEach(viewModel.rows) { row in
                            momentRow(row)
                        }
                        if let more = viewModel.moreText {
                            Text(more).font(.footnote).foregroundStyle(Theme.secondaryText)
                        }
                    }
                    if let sorting = viewModel.stillSorting {
                        Label(sorting, systemImage: "arrow.triangle.2.circlepath")
                            .font(.footnote).foregroundStyle(Theme.ochreText)
                            .accessibilityIdentifier("landing.stillSorting")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Before you go").font(.caption.weight(.semibold)).foregroundStyle(Theme.oliveText)
                        Text(viewModel.closingLine)
                            .font(.system(.body, design: .serif)).foregroundStyle(Theme.ink)
                            .accessibilityIdentifier("landing.closing")
                        if viewModel.heavy {
                            Text("If you ever want to talk to a person, I can show you who to call.")
                                .font(.footnote).foregroundStyle(Theme.secondaryText)
                        }
                    }
                    .padding(.top, 8)
                    choices
                    if let error = viewModel.error {
                        Text(error).foregroundStyle(.red).accessibilityIdentifier("landing.error")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PersonMoveNoticeSlot(notice: viewModel.personMove, onUndo: viewModel.undoPersonMove)
            }
            .animation(.default, value: viewModel.personMove.text)
            .linenBackground()
            .photoErrorSlot(viewModel.photoCard.error)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { viewModel.doneForNow() }
                        .tint(Theme.olive)
                        .accessibilityIdentifier("landing.done")
                }
            }
            .navigationDestination(isPresented: Binding(get: { reviewing }, set: { reviewing = $0 })) {
                SessionDetailScreen(session: viewModel.session, deps: viewModel.deps, onDeleted: viewModel.recordingDeleted)
            }
        }
        .interactiveDismissDisabled()
        // The contacts prompt shows over the landing, never before it: on appear, when a kept moment first names a person,
        // or when sorting ends and the landing is known to be quiet (PB36).
        .task(id: "\(viewModel.keptPeople)|\(viewModel.isQuietForContacts)") { await viewModel.askForContactsIfDue() }
        // Moments kept on the review page hold the photo now; the poll may have stopped, so read again.
        .onChange(of: viewModel.processingState) { viewModel.refresh() }
        .onChange(of: reviewing) { if !reviewing { viewModel.refresh() } }
        .onChange(of: viewModel.finished) { if let another = viewModel.finished { onClose(another) } }
        .onDisappear { viewModel.stop() }
        .modifier(RecordingDeletionSheet(isPresented: $confirmingDelete, session: viewModel.session,
                                         deps: viewModel.deps, onDeleted: viewModel.recordingDeleted))
    }

    @State private var reviewing = false
    @State private var confirmingDelete = false

    private func momentRow(_ row: LandingRow) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { viewModel.toggle(row) } label: {
                Image(systemName: viewModel.isPlaying(row) ? "stop.circle.fill" : "play.circle.fill")
                    .font(.title)
                    .foregroundStyle(Theme.olive)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(viewModel.isPlaying(row) ? "Stop playing \(row.title)" : "Play \(row.title)")
            .accessibilityIdentifier("landing.play")
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(row.title).font(.system(.headline, design: .serif)).foregroundStyle(Theme.ink)
                    if !row.isKept {
                        Text("possible").font(.caption2.weight(.semibold)).foregroundStyle(Theme.ochreText)
                    }
                }
                Text("“\(row.quote)”").font(.system(.subheadline, design: .serif)).foregroundStyle(Theme.secondaryText).lineLimit(3)
                PersonChipRow(items: viewModel.people[row.id] ?? [], deps: viewModel.deps, onDone: viewModel.personSheetDone)
                    .padding(.top, 6)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.sand))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("landing.row")
    }

    private var choices: some View {
        VStack(spacing: 12) {
            if viewModel.isFirst && !viewModel.heavy {
                Button { viewModel.tellAnother() } label: {
                    Text("Tell another").font(.headline).frame(maxWidth: .infinity).padding()
                        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.olive)).foregroundStyle(.white)
                }
                .accessibilityIdentifier("landing.tellAnother")
            }
            if viewModel.hasTranscript {
                Button(viewModel.rows.isEmpty || !viewModel.disclosures.isEmpty ? "View transcript" : "Review these moments") {
                    viewModel.player.stop()
                    reviewing = true
                }
                .buttonStyle(.bordered)
                .tint(Theme.oliveOnFill)
                .accessibilityIdentifier("landing.review")
            }
            HStack(spacing: 20) {
                Button("Hide from the timeline") { viewModel.hideRecording() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("landing.hide")
                if viewModel.canDelete {
                    Button("Delete recording…", role: .destructive) {
                        viewModel.player.stop()
                        confirmingDelete = true
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("landing.delete")
                }
            }
            .font(.footnote)
        }
        .padding(.top, 8)
    }
}

/// Playback and Done remain available throughout extraction.
struct StoryProcessingStatus: View {
    let state: StoryAI.State?

    @ViewBuilder var body: some View {
        switch state {
        case .waiting, .processing:
            HStack(spacing: 14) {
                ProgressView().tint(Theme.oliveText).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(state == .waiting ? "Waiting to process this story…" : "Finding moments in your story…")
                        .font(.headline).foregroundStyle(Theme.ink)
                    Text("You can listen now or come back to review AI suggestions in Sessions.")
                        .font(.subheadline).foregroundStyle(Theme.secondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Theme.sand, in: RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("landing.processing")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .font(.subheadline).foregroundStyle(Theme.ochreText)
                .accessibilityIdentifier("landing.processingError")
        case .finished:
            Label("AI review complete", systemImage: "checkmark.circle")
                .font(.subheadline.weight(.medium)).foregroundStyle(Theme.oliveText)
                .accessibilityIdentifier("landing.processed")
        case nil: EmptyView()
        }
    }
}

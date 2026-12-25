import LifelineKit
import SwiftUI

/// The Event canvas: when, the title, where and with whom, the owner's voice and words, the
/// people in it, and the evidence behind the range. Tapping the range opens the refine card.
struct MemoryScreen: View {
    let viewModel: MemoryViewModel
    let deps: Dependencies
    let onChange: () -> Void
    @State private var refining = false
    @State private var tellingWhen = false
    @Environment(\.dismiss) private var dismiss
    @Environment(HomeViewModel.self) private var home: HomeViewModel?
    @State private var changing = false
    @State private var whoIsThis: Mention?
    @State private var addingPhoto = false
    /// The photo open in the viewer.
    @State private var viewing: PlacedPhoto?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !viewModel.memory.isMoment {
                    // A fact, feeling or goal has no "when" to show or ask about (M7).
                    Text(viewModel.memory.kind.cardLabel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.oliveText)
                        .accessibilityIdentifier("memory.kind")
                } else {
                Button { refining = true } label: {
                    HStack(spacing: 8) {
                        Text([viewModel.rangeText, viewModel.ageText].compactMap { $0 }.joined(separator: " · "))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.ochreText)
                        if viewModel.memory.range.isFromPhoto {
                            Text("from a photo").font(.footnote).foregroundStyle(Theme.secondaryText)
                        }
                        if let chapter = viewModel.chapterTitle {
                            Text("· \(chapter)").font(.subheadline).foregroundStyle(Theme.secondaryText)
                        }
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondaryText)
                    }
                }
                .accessibilityIdentifier("memory.range")
                }

                Text(viewModel.memory.title).titleStyle()

                if !viewModel.checkThis.isEmpty {
                    FlowLayout(spacing: 8) {
                        ForEach(viewModel.checkThis, id: \.label) { tag in
                            Button {
                                if let mention = viewModel.mention(for: tag) { whoIsThis = mention } else { refining = true }
                            } label: { CheckThisTag(tag: tag) }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                if let place = viewModel.place {
                    Text(place.nameText).font(.subheadline).foregroundStyle(Theme.secondaryText)
                }
                PersonChipRow(items: viewModel.personLinks.map(PersonChipRow.Item.init(link:)), deps: deps) { outcome in
                    viewModel.personSheetDone(outcome)
                    if case .unchanged = outcome {} else { onChange() }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("In your voice").font(.caption.weight(.semibold)).foregroundStyle(Theme.oliveText)
                    // Every telling, first first; a retelling shows the words it was kept under (M4.1).
                    ForEach(viewModel.spans, id: \.span.order) { telling in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Button { viewModel.togglePlayback(of: telling.span) } label: {
                                    Label(viewModel.isPlaying(telling.span) ? "Stop" : "Play",
                                          systemImage: viewModel.isPlaying(telling.span) ? "stop.circle.fill" : "play.circle.fill")
                                        .font(.title3)
                                }
                                .tint(Theme.oliveText)
                                .accessibilityIdentifier("memory.play")
                                Spacer()
                                Text("recorded " + telling.session.startedAt.formatted(.dateTime.month().day().year())).font(.caption).foregroundStyle(Theme.secondaryText)
                                if telling.span.order > 0 {
                                    Menu {
                                        Button("Separate this telling", systemImage: "arrow.triangle.branch") { viewModel.separate(order: telling.span.order); onChange() }
                                            .accessibilityIdentifier("telling.separate")
                                    } label: {
                                        Image(systemName: "ellipsis.circle").foregroundStyle(Theme.secondaryText)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityIdentifier("telling.more")
                                }
                            }
                            if telling.span.order == 0 {
                                Text("“\(viewModel.memory.summaryQuote)”")
                                    .font(.system(.body, design: .serif))
                                    .foregroundStyle(Theme.ink)
                            } else if let title = telling.span.titleText {
                                Text("also told as: “\(title)”")
                                    .font(.system(.body, design: .serif))
                                    .foregroundStyle(Theme.ink)
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("memory.span")
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 18).fill(Theme.sand))

                // Decision 13: a memory has no header, so one photo is already a row. No photo, no frame.
                if let line = viewModel.shelf.addingLine { PhotoAddingLine(text: line) }
                if !viewModel.shelf.photos.isEmpty {
                    PhotoRow(photos: viewModel.shelf.photos, label: viewModel.photoLabel, cache: deps.photoImages,
                             onOpen: { viewing = $0 },
                             onMove: { id, index in Task { await viewModel.movePhoto(id, to: index); onChange() } })
                }

                if !viewModel.entities.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(viewModel.memory.isMoment ? "In this memory" : "About").font(.caption.weight(.semibold)).foregroundStyle(Theme.oliveText)
                        FlowLayout(spacing: 6) {
                            ForEach(viewModel.entities) { entity in
                                NavigationLink {
                                    EntityScreen(viewModel: EntityViewModel(entity: entity, deps: deps)) { viewModel.refresh(); onChange() }
                                } label: {
                                    Text(entity.title).font(.caption).padding(.horizontal, 10).padding(.vertical, 5)
                                        .background(Capsule().fill(Theme.linen)).foregroundStyle(Theme.ink)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("memory.entity")
                            }
                        }
                    }
                }

                if viewModel.memory.isMoment, let evidence = viewModel.evidence {
                    Text("you said: “\(evidence)”")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryText)
                        .accessibilityIdentifier("memory.evidence")
                }

                if let error = viewModel.error {
                    Text(error).foregroundStyle(.red).accessibilityIdentifier("memory.error")
                }
            }
            .padding(24)
        }
        .linenBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Change…") { changing = true }.accessibilityIdentifier("memory.change")
            Menu {
                AddPhotoButton(isAdding: viewModel.shelf.isAdding, identifier: "memory.addPhoto") {
                    viewModel.clearPhotoError(); addingPhoto = true
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("More")
                .accessibilityIdentifier("memory.more")
        }
        .addPhotoFlow(isPresented: $addingPhoto, deps: deps, shelf: viewModel.shelf,
                      onFile: { file, assetID in await viewModel.addPhoto(fileAt: file, assetLocalID: assetID); onChange() },
                      onError: { viewModel.photoFailed($0) })
        .photoViewerSheet(item: $viewing, home: home) { placed, tellStory in
            PhotoViewer(photo: placed, label: viewModel.photoLabel, canMakeCover: !placed.isCover, cache: deps.photoImages,
                        onMakeCover: { await viewModel.makeCover(placed.id); onChange() },
                        onRemove: { await viewModel.removePhoto(placed.id); onChange() },
                        onTellStory: tellStory)
        }
        .photoErrorSlot(viewModel.photoError)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PersonMoveNoticeSlot(notice: viewModel.personMove) { if viewModel.undoPersonMove() { onChange() } }
        }
        .animation(.default, value: viewModel.personMove.text)
        .sheet(isPresented: $changing, onDismiss: { viewModel.refresh(); onChange() }) {
            ChangeSheet(memory: viewModel.memory, deps: deps) {}
        }
        .sheet(item: $whoIsThis, onDismiss: { viewModel.refresh(); onChange() }) { mention in
            let handler = CardHandler(deps: deps)
            let card = Card(mention)
            WhoIsThisCard(text: mention.text, people: handler.peopleChoices(for: mention.text)) { choice in
                if handler.resolve(card, choice) { whoIsThis = nil }
            }
            .padding(24)
            .presentationDetents([.medium, .large])
            .presentationBackground(Theme.linen)
        }
        .sheet(isPresented: $refining, onDismiss: { viewModel.refresh(); onChange(); if tellingWhen { } }) {
            ScrollView {
                RefineCard(title: viewModel.memory.title, bestGuess: viewModel.rangeText, question: viewModel.question,
                           onChoose: { viewModel.answer($0); refining = false }, onKeep: { refining = false },
                           onTellMeWhen: { refining = false; tellingWhen = true })
                    .padding(24)
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(Theme.linen)
        }
        .sheet(isPresented: $tellingWhen, onDismiss: { viewModel.refresh(); onChange() }) {
            TellMeWhenSheet(title: viewModel.memory.title, birthDate: viewModel.birthDate) { viewModel.setStated($0) }
        }
        .onChange(of: viewModel.isGone) { if viewModel.isGone { onChange(); dismiss() } }
        // Stopping the current clip alone would let the next continuation start over the microphone.
        .onChange(of: home?.presented != nil) { _, covered in if covered { viewModel.stop() } }
        .onDisappear { viewModel.stop(); viewModel.clearPhotoError() }
    }
}

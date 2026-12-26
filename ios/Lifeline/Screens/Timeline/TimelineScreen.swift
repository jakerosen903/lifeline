import LifelineKit
import SwiftUI

/// Your story so far. The Timeline tab's root: waiting cards, the spine of dated moments,
/// collections, the shelf and the one open question. Facts, feelings and goals live on You.
struct TimelineScreen: View {
    let viewModel: TimelineViewModel
    @State private var showSettings = false
    @State private var openMemory: MemoryRow?
    @State private var collectionTarget: MemoryRow?
    @State private var dateTarget: MemoryRow?
    @State private var collectionTitle = ""
    @State private var renameTarget: StoryRow?
    @State private var storyTitle = ""
    @State private var splitTarget: StoryRow?
    @State private var moveTarget: MemoryRow?
    @State private var chapterTarget: MemoryRow?
    @State private var openChapter: ChapterSheetViewModel?
    @State private var lifeMap: LifeMapViewModel?
    /// The list row to scroll to the top: a story just opened, so its members show above the record bar.
    @State private var scrollTarget: StoryScrollTarget?
    /// Where the list's rows can be seen, for the card's frame (`ScreenArea`).
    @State private var screenArea = ScreenArea()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A story's row id in the list it sits in: the spine keys rows by `SpineRow.id`, the shelf by story.
    private enum StoryScrollTarget: Equatable {
        case spine(String)
        case shelf(StoryID)
    }

    private var rowActions: MemoryRowActions {
        MemoryRowActions(open: { openMemory = $0 },
                         addToCollection: { collectionTarget = $0 },
                         addDate: { dateTarget = $0 },
                         hide: { viewModel.hide($0.id) },
                         setExcluded: { viewModel.setExcluded($0.id, $1) },
                         delete: { viewModel.deleteTarget = $0 },
                         moveToStory: { moveTarget = $0 },
                         takeOutOfStory: { viewModel.takeOutOfStory($0.id) },
                         addToChapter: { chapterTarget = $0 },
                         takeOutOfChapter: { viewModel.takeOutOfChapter($0.id) },
                         openChapter: { row in row.chapterID.map { openChapter = viewModel.chapterSheet(for: $0) } })
    }

    private var storyActions: StoryRowActions {
        StoryRowActions(rename: { storyTitle = $0.story.title ?? ""; renameTarget = $0 }, split: { splitTarget = $0 })
    }

    var body: some View {
        timelineList
            .scrollContentBackground(.hidden)
            .linenBackground()
            .navigationTitle("Your story so far")
            .storyDialogs(rename: $renameTarget, title: $storyTitle, split: $splitTarget, move: $moveTarget, viewModel: viewModel)
            .chapterSheets(open: $openChapter, lifeMap: $lifeMap, viewModel: viewModel)
            .navigationDestination(item: Binding(get: { viewModel.openedEntity }, set: { viewModel.openedEntity = $0 })) { entity in
                EntityScreen(viewModel: EntityViewModel(entity: entity, deps: viewModel.deps)) { viewModel.refresh() }
            }
            .navigationDestination(item: $openMemory) { row in
                MemoryScreen(viewModel: MemoryViewModel(memory: row.memory, deps: viewModel.deps), deps: viewModel.deps) { viewModel.refresh() }
            }
            .toolbar {
                NavigationLink("Sessions") { SessionsScreen(viewModel: viewModel.home) }
                    .accessibilityIdentifier("timeline.sessions")
                Menu {
                    Button("Chapters", systemImage: "books.vertical") { lifeMap = viewModel.lifeMap() }
                        .accessibilityIdentifier("timeline.chapters")
                    Toggle("Show hidden memories", isOn: Binding(get: { viewModel.showHidden }, set: { viewModel.showHidden = $0 }))
                        .accessibilityIdentifier("timeline.showHidden")
                    if !viewModel.allTags.isEmpty {
                        Menu {
                            Button("Everything") { viewModel.tagFilter = nil }
                            ForEach(viewModel.allTags, id: \.self) { tag in
                                Button { viewModel.tagFilter = tag } label: {
                                    if viewModel.tagFilter == tag { Label(tag, systemImage: "checkmark") } else { Text(tag) }
                                }
                            }
                        } label: { Label(viewModel.tagFilter.map { "Showing \($0)" } ?? "Filter by tag", systemImage: viewModel.tagFilter == nil ? "tag" : "tag.fill") }
                            .accessibilityIdentifier("timeline.tagFilter")
                    }
                } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("timeline.more")
            }
            .sheet(isPresented: $showSettings, onDismiss: { viewModel.refresh() }) {
                SettingsScreen(deps: viewModel.deps, isSessionLive: { viewModel.home.presented != nil })
            }
            .sheet(item: Binding(get: { viewModel.changing }, set: { viewModel.changing = $0 }), onDismiss: { viewModel.cards.peopleChanged() }) { memory in
                ChangeSheet(memory: memory, deps: viewModel.deps, includeHidden: viewModel.showHidden) { viewModel.refresh() }
            }
            .sheet(item: $dateTarget, onDismiss: { viewModel.refresh() }) { row in
                TellMeWhenSheet(title: row.memory.title, birthDate: try? viewModel.deps.extractionStore.profile.ownerBirthDate()) { viewModel.setStated(row.id, $0) }
            }
            .sheet(item: $chapterTarget, onDismiss: { viewModel.refresh() }) { row in
                AddToChapterSheet(chapters: viewModel.namedChapters, currentChapter: row.chapterID,
                                  onPick: { viewModel.addToChapter(row.id, chapter: $0) },
                                  onAddNamed: { viewModel.addToChapter(row.id, named: $0) })
            }
            .confirmationDialog("Delete this memory?", isPresented: Binding(get: { viewModel.deleteTarget != nil }, set: { if !$0 { viewModel.deleteTarget = nil } }),
                                titleVisibility: .visible, presenting: viewModel.deleteTarget) { row in
                Button("Delete “\(row.memory.title)”", role: .destructive) { viewModel.delete(row.id); viewModel.deleteTarget = nil }
                    .accessibilityIdentifier("row.confirmDelete")
                Button("Cancel", role: .cancel) { viewModel.deleteTarget = nil }
            } message: { _ in
                Text("The memory, its people and its dates go. Your recording stays in Sessions.")
            }
            .alert("Add to a collection", isPresented: Binding(get: { collectionTarget != nil }, set: { if !$0 { collectionTarget = nil } }), presenting: collectionTarget) { row in
                TextField("Collection name", text: $collectionTitle)
                Button("Add") {
                    viewModel.addToCollection(row.id, title: collectionTitle)
                    collectionTitle = ""
                    collectionTarget = nil
                }
                .disabled(collectionTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) { collectionTarget = nil }
            } message: { _ in
                Text(viewModel.existingCollectionTitles.isEmpty ? "In your own words." : "Existing: " + viewModel.existingCollectionTitles.joined(separator: ", "))
            }
            .onAppear { viewModel.refresh() }
            .onChange(of: viewModel.deps.storyAI?.disclosureRevision) { viewModel.refreshWaitingCards() }
    }

    /// The list, with the removal notice pinned above the record bar where You shows its notice.
    private var timelineList: some View {
        timelineRows
            .safeAreaInset(edge: .bottom, spacing: 0) { ChapterRemovedNotice(timeline: viewModel) }
    }

    private var timelineRows: some View {
        ScrollViewReader { proxy in
            List {
                summarySection
                sortingRow
                waitingSection
                spineSection
                collectionSections
                shelfAndQuestion
                footer
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { screenArea.frame = $0 }
            // The card's height changes only by its "During" line and the room above it; a point more for rounding.
            .background { DuringLineTallest { screenArea.slack = $0 + TimelineCardView.duringSpacingAbove + 1 } }
            // The card stays under the title while the list scrolls; the summary row scrolls away under it.
            .safeAreaInset(edge: .top, spacing: 0) { PinnedTimelineCard(timeline: viewModel) { lifeMap = viewModel.lifeMap() } }
            .onChange(of: scrollTarget) { _, target in
                guard let target else { return }
                scrollTarget = nil
                // On the next turn, once this update has put the opened story's member rows in the list.
                // No animation under Reduce Motion.
                Task { @MainActor in
                    withAnimation(reduceMotion ? nil : .default) {
                        switch target {
                        case .spine(let id): proxy.scrollTo(id, anchor: .top)
                        case .shelf(let id): proxy.scrollTo(id, anchor: .top)
                        }
                    }
                }
            }
        }
    }

    /// Opens or folds a story. An opened story scrolls to the top: its members appear under it, and
    /// near the bottom of the list they would otherwise appear under the record bar, out of sight.
    private func toggleStory(_ id: StoryID, rowID: StoryScrollTarget) {
        viewModel.toggleStory(id)
        if viewModel.expandedStories.contains(id) { scrollTarget = rowID }
    }

    @ViewBuilder private var sortingRow: some View {
        if viewModel.sortingLine != nil {
            SortingLine(status: viewModel.sorting, onOpenSettings: { showSettings = true }, onTryAgain: { viewModel.tryAgain() })
                .listRowBackground(Color.clear)
        }
    }

    /// A local recording has no automatic memory cards. Give it a way back to the player.
    private var latestRecording: HomeViewModel.Row? {
        guard !viewModel.deps.allowsProcessing, viewModel.tagFilter == nil else { return nil }
        return viewModel.home.rows.first { !$0.session.hiddenFromTimeline && $0.session.endedAt != nil }
    }

    @ViewBuilder private var summarySection: some View {
        Section {
            if let row = latestRecording {
                NavigationLink {
                    SessionDetailScreen(session: row.session, deps: viewModel.deps)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.isPhotoStory ? "Latest photo story" : "Latest recording")
                                .font(.system(.headline, design: .serif))
                            Text(row.session.startedAt, format: .dateTime.month().day().year().hour().minute())
                            Text(row.detail).foregroundStyle(Theme.secondaryText)
                        }
                        .font(.subheadline)
                        .padding(.vertical, 4)
                    } icon: {
                        Image(systemName: "waveform").foregroundStyle(Theme.oliveText)
                    }
                }
                .accessibilityIdentifier("timeline.latestRecording")
            }
            Button("Give me a question", systemImage: "questionmark.bubble") {
                viewModel.home.giveMeAQuestion()
            }
            .accessibilityIdentifier("timeline.questionPreview")
            if viewModel.deps.allowsProcessing || viewModel.memoryCount > 0 {
                Text(viewModel.summary).font(.subheadline).foregroundStyle(Theme.secondaryText)
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("timeline.summary")
            }
        }
    }

    @ViewBuilder private var waitingSection: some View {
        if !viewModel.waiting.isEmpty || !viewModel.pairs.isEmpty {
            Section {
                CardStack(cards: viewModel.waiting, handler: viewModel.cards,
                          onAccept: { viewModel.accept($0) }, onChange: { viewModel.change($0) }, onDismiss: { viewModel.dismiss($0) },
                          onResolve: { viewModel.resolve($0, $1) }, onUndo: { viewModel.undo() },
                          onSameStory: { viewModel.sameStory($0, into: $1) }, onUndoMerge: { viewModel.undoMerge() }, onUndoKeptClose: { viewModel.undoKeptClose() },
                          pairs: viewModel.pairs, onPair: { viewModel.answerPair($0, same: $1) }, onUndoPair: { viewModel.undoPair() },
                          onFollowUp: { viewModel.followUp($0, $1, as: $2) },
                          onResolveFollowUp: { viewModel.resolveFollowUp($0, $1, $2) },
                          onDeclineFollowUp: { viewModel.declineFollowUp($0, $1) },
                          onKeptDone: { viewModel.keptDone($0) },
                          onOpenEntity: { viewModel.open($0) }, hasPage: { viewModel.flow.hasPage($0) })
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            } header: {
                // The List lays the stack out as rows; an identifier on the stack would replace every card's own.
                Text("Waiting for you").accessibilityIdentifier("timeline.waiting")
            }
        }
    }

    /// One section of rows with no header, cards or separators: the rows touch, so the spine reads as one line.
    /// With nothing dated there is no section, and so no spine and no period.
    @ViewBuilder private var spineSection: some View {
        if !viewModel.spine.isEmpty {
            Section {
                ForEach(viewModel.spine) { row in
                    SpineRowView(row: row, isFirst: row.id == viewModel.spine.first?.id, isLast: row.id == viewModel.spine.last?.id,
                                 expanded: storyID(of: row).map { viewModel.expandedStories.contains($0) } ?? false,
                                 onToggleStory: { if let id = storyID(of: row) { toggleStory(id, rowID: .spine(row.id)) } },
                                 actions: rowActions, storyActions: storyActions,
                                 screenArea: screenArea, onScreenChange: { viewModel.setOnScreen(row.id, $0) })
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 12))
            }
        }
    }

    private func storyID(of row: SpineRow) -> StoryID? {
        if case .story(let story) = row.content { story.id } else { nil }
    }

    @ViewBuilder private var collectionSections: some View {
        ForEach(viewModel.collections) { collection in
            Section {
                ForEach(collection.members) { row in
                    MemoryRowView(row: row, actions: rowActions)
                }
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Collection").font(.caption).foregroundStyle(Theme.secondaryText)
                    Text(collection.collection.title).font(.system(.title3, design: .serif)).foregroundStyle(Theme.ink).textCase(nil)
                    Text(collection.span.isPlaced ? collection.span.displayText : "no dates yet").font(.caption).foregroundStyle(Theme.ochreText)
                }
                .accessibilityIdentifier("timeline.collection")
            }
        }
    }

    @ViewBuilder private var shelfAndQuestion: some View {
        if !viewModel.shelf.isEmpty || !viewModel.shelfStories.isEmpty {
            ShelfSection(title: "Somewhere in your story", memories: viewModel.shelf, actions: rowActions,
                         stories: viewModel.shelfStories, expanded: viewModel.expandedStories, onToggleStory: { toggleStory($0, rowID: .shelf($0)) },
                         storyActions: storyActions)
        }
        if let question = viewModel.question, let row = viewModel.questionRow {
            Section {
                RefineCard(title: row.memory.title, bestGuess: row.rangeText, question: question,
                           onChoose: { viewModel.answer($0) }, onKeep: { viewModel.keepForNow() },
                           onTellMeWhen: { dateTarget = row })
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            } header: {
                let n = viewModel.shelf.count + viewModel.floatingCount
                Text("\(n) \(n == 1 ? "memory" : "memories") waiting for a place").font(.caption).foregroundStyle(Theme.secondaryText).textCase(nil)
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if latestRecording == nil && viewModel.memoryCount == 0 && viewModel.waiting.isEmpty {
            ContentUnavailableView("Your story so far", systemImage: "book.closed",
                                   description: Text("Tap “Tell a story” to record something you remember."))
                .listRowBackground(Color.clear)
        }
        // A start error shows on the record bar instead, under the same identifier.
        if let error = viewModel.error ?? viewModel.cards.error ?? viewModel.home.error {
            Text(error).foregroundStyle(.red).accessibilityIdentifier("timeline.error")
        }
    }
}

/// The card over the screen's linen, so rows that scroll under it do not show through. It reads
/// `card` in its own body: a scroll that moves the frame redraws this view, not the list. With no
/// dated moment it holds nothing, and the inset has no height. A rotation or a size change lays it
/// out again from the same card.
private struct PinnedTimelineCard: View {
    let timeline: TimelineViewModel
    let onOpen: () -> Void

    var body: some View {
        if !timeline.card.isEmpty {
            TimelineCardView(card: timeline.card, onOpen: onOpen)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                // Not into the safe area: the title above must stay visible.
                .background(Theme.linen, ignoresSafeAreaEdges: [])
        }
    }
}

/// The story dialogs (M5), kept off the main body so the type-checker stays quick.
private struct StoryDialogs: ViewModifier {
    @Binding var renameTarget: StoryRow?
    @Binding var storyTitle: String
    @Binding var splitTarget: StoryRow?
    @Binding var moveTarget: MemoryRow?
    let viewModel: TimelineViewModel

    func body(content: Content) -> some View {
        content
    .alert("Rename this story", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }), presenting: renameTarget) { row in
        TextField("Story title", text: $storyTitle)
        Button("Rename") {
            viewModel.renameStory(row.id, title: storyTitle)
            renameTarget = nil
        }
        .disabled(storyTitle.trimmingCharacters(in: .whitespaces).isEmpty)
        Button("Cancel", role: .cancel) { renameTarget = nil }
    } message: { _ in
        Text("In your own words.")
    }
    .sheet(item: $splitTarget, onDismiss: { viewModel.refresh() }) { row in
        SplitStorySheet(row: row) { viewModel.splitStory(row.id, taking: $0) }
    }
    .sheet(item: $moveTarget, onDismiss: { viewModel.refresh() }) { row in
        MoveToStorySheet(stories: viewModel.otherStories(for: row)) { viewModel.moveToStory(row.id, story: $0) }
    }
    }
}

private extension View {
    func storyDialogs(rename: Binding<StoryRow?>, title: Binding<String>, split: Binding<StoryRow?>, move: Binding<MemoryRow?>, viewModel: TimelineViewModel) -> some View {
        modifier(StoryDialogs(renameTarget: rename, storyTitle: title, splitTarget: split, moveTarget: move, viewModel: viewModel))
    }
}

/// The chapter's sheet (from a tag) and the life map (from the "…" menu). Closing either reads the
/// Timeline again, so a rename or new years show on the tags.
private struct ChapterSheets: ViewModifier {
    @Binding var openChapter: ChapterSheetViewModel?
    @Binding var lifeMap: LifeMapViewModel?
    let viewModel: TimelineViewModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $openChapter, onDismiss: { viewModel.refresh() }) { ChapterSheet(viewModel: $0) }
            .sheet(item: $lifeMap, onDismiss: { viewModel.refresh() }) { LifeMapSheet(viewModel: $0, timeline: viewModel) }
    }
}

private extension View {
    func chapterSheets(open: Binding<ChapterSheetViewModel?>, lifeMap: Binding<LifeMapViewModel?>, viewModel: TimelineViewModel) -> some View {
        modifier(ChapterSheets(openChapter: open, lifeMap: lifeMap, viewModel: viewModel))
    }
}

import LifelineKit
import SwiftUI

/// One sheet owns selection, recovery and preview. Only a recording action requests audio.
struct PhotoStoryStartSheet: View {
    let viewModel: PhotoStoryStartViewModel
    let pickPhotoPath: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var confirmWithout = false
    @State private var zooming = false
    @AccessibilityFocusState private var readingQuestion: Bool
    @AccessibilityFocusState private var readingIdea: Bool

    private var pickerVisible: Bool {
        viewModel.start == .picker && !viewModel.isAdding && viewModel.preview == nil && viewModel.error == nil
    }

    var body: some View {
        NavigationStack {
            content
                .disabled(viewModel.isStarting)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(phase == .active ? 1 : 0)
                .linenBackground()
                .navigationTitle(viewModel.preview == nil ? "Choose a photo" : "Photo story")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            viewModel.close()
                            dismiss()
                        }
                        .disabled(viewModel.isStarting)
                    }
                    if pickerVisible {
                        ToolbarItem(placement: .primaryAction) {
                            Button("Favorites", systemImage: "heart") { Task { await viewModel.favorites() } }
                                .accessibilityIdentifier("photo.favorites")
                        }
                    }
                }
        }
        .interactiveDismissDisabled(pickerVisible || viewModel.isStarting)
        .confirmationDialog("Record without the photo?", isPresented: $confirmWithout, titleVisibility: .visible) {
            Button("Record without photo") { Task { await viewModel.record(withoutPhoto: true) } }
                .accessibilityIdentifier("photo.confirmWithout")
            Button("Cancel", role: .cancel) {}
        }
        .fullScreenCover(isPresented: $zooming) {
            if let preview = viewModel.preview {
                PhotoStoryZoom(image: preview.image)
                    .opacity(phase == .active ? 1 : 0)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let preview = viewModel.preview {
            previewScreen(preview)
        } else if viewModel.isAdding {
            VStack(spacing: 24) {
                PhotoAddingLine(text: "Loading preview…")
                changeButton
            }
        } else if let error = viewModel.error {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "photo.badge.exclamationmark").font(.largeTitle).foregroundStyle(Theme.ochreText)
                    Text(error).font(.body).accessibilityIdentifier("photo.error")
                    Button(action: viewModel.retry) {
                        Text("Retry").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent).tint(Theme.olive)
                        .accessibilityIdentifier("photo.retry")
                    changeButton
                    withoutButton
                    startError
                }
                .padding(24)
            }
        } else {
            switch viewModel.start {
            case .explain:
                PhotoAccessScreen { await viewModel.favorites(ask: true) }
                    .safeAreaInset(edge: .bottom) { changeButton.padding(.bottom) }
            case .grid(let heading):
                FavoritesGridScreen(heading: heading, viewModel: viewModel)
            case .picker:
                picker
            }
        }
    }

    private var picker: some View {
        VStack(spacing: 0) {
            if let notice = viewModel.notice {
                Text(notice).font(.subheadline).foregroundStyle(Theme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .accessibilityIdentifier("photo.notice")
            }
            ViewThatFits(in: .vertical) {
                ideaControls.fixedSize(horizontal: false, vertical: true)
                ScrollView { ideaControls }.frame(maxHeight: 190)
            }
            AllPhotosPicker(viewModel: viewModel, pickPhotoPath: pickPhotoPath)
                .frame(minHeight: 180)
        }
    }

    private var ideaControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(viewModel.idea.text)
                .font(.system(.title3, design: .serif))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("photo.idea")
                .accessibilityFocused($readingIdea)
                .onChange(of: viewModel.idea.text) { readingIdea = true }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { ideaButtons }.fixedSize()
                VStack(alignment: .leading) { ideaButtons }
            }
            .font(.subheadline.weight(.medium))
            .tint(Theme.oliveText)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var ideaButtons: some View {
        let selected = viewModel.chosenIdea != nil
        Button(action: viewModel.toggleIdea) {
            Label(selected ? "Idea selected" : "Use this idea", systemImage: selected ? "checkmark.circle.fill" : "circle")
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("photo.useIdea")
        Button(action: viewModel.anotherIdea) {
            Label("Another idea", systemImage: "arrow.triangle.2.circlepath")
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("photo.anotherIdea")
    }

    private func previewScreen(_ preview: PhotoStoryStartViewModel.Preview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Button { zooming = true } label: {
                    Image(uiImage: preview.image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 280)
                        .background(Theme.sand, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .padding(10)
                                .background(.regularMaterial, in: Circle())
                                .padding(10)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Enlarge photo")
                .accessibilityIdentifier("photo.preview")
                Text(preview.draft.opening?.text ?? "Start wherever you like.")
                    .font(.system(.title2, design: .serif))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("question.preview")
                    .accessibilityFocused($readingQuestion)
                    .onChange(of: preview.draft.opening?.id) { readingQuestion = true }
                VStack(alignment: .leading, spacing: 4) {
                    QuestionActions(draft: preview.draft, log: viewModel.deps.promptLog,
                                    another: viewModel.anotherQuestion, ownStory: viewModel.ownStory)
                    if !preview.draft.pictureOnly, preview.draft.opening != nil {
                        Button(action: viewModel.onlyKnowPicture) {
                            Text("I only know the picture").frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("photo.onlyPicture")
                    }
                    withoutButton
                }
                .font(.subheadline.weight(.medium))
                .tint(Theme.oliveText)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 4) {
                startError
                Button { Task { await viewModel.record() } } label: {
                    Label("Record a story", systemImage: "mic.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.olive)
                .accessibilityIdentifier("photo.record")
                changeButton
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .background(.regularMaterial)
        }
    }

    @ViewBuilder private var startError: some View {
        if let error = viewModel.startError {
            Text(error.message).font(.footnote).foregroundStyle(Theme.ink)
            if error == .microphoneDenied {
                Button { viewModel.deps.openSettings() } label: {
                    Text("Open Settings").frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("photo.micSettings")
            }
        }
    }

    private var changeButton: some View {
        Button(action: viewModel.changePhoto) {
            Label("Change photo", systemImage: "photo.on.rectangle").frame(minHeight: 44).contentShape(Rectangle())
        }
        .tint(Theme.oliveText)
        .accessibilityIdentifier("photo.change")
    }

    private var withoutButton: some View {
        Button { confirmWithout = true } label: {
            Text("Record without photo").frame(minHeight: 44).contentShape(Rectangle())
        }
        .foregroundStyle(Theme.secondaryText)
        .accessibilityIdentifier("photo.without")
    }
}

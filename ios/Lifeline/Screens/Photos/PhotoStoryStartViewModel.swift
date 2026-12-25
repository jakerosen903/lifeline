import Foundation
import LifelineKit
import PhotosUI
import SwiftUI
import UIKit

/// Loading and previewing a picture are separate from owning a recording.
/// Every selection has its own lifetime, including a slow iCloud handoff.
@MainActor
@Observable
final class PhotoStoryStartViewModel: Identifiable {
    enum Selection {
        case favorite(LibraryPhoto)
        case picker(PhotosPickerItem)
        case file(URL)
        case saved(Photo)
    }

    struct Preview {
        let image: UIImage
        let photo: Photo
        let staged: PhotoStoryDraft?
        var draft: StoryDraft
    }

    struct Recording {
        let photo: Photo?
        let staged: PhotoStoryDraft?
        let draft: StoryDraft
    }

    let id = UUID()
    let deps: Dependencies
    private(set) var start = PhotoStoryStart.initial
    private(set) var photos: [LibraryPhoto] = []
    private(set) var preview: Preview?
    private(set) var isAdding = false
    private(set) var isStarting = false
    private(set) var isCancelled = false
    private(set) var error: String?
    private(set) var notice: String?
    var startError: HomeViewModel.StartError?
    private(set) var idea = PhotoStoryIdea.offCamera
    private(set) var chosenIdea: PhotoStoryIdea?

    @ObservationIgnored private var thumbnails: [String: UIImage] = [:]
    @ObservationIgnored private var selection: Selection?
    @ObservationIgnored private var request: UUID?
    @ObservationIgnored private var loading: Task<Void, Never>?
    private let onRecord: (PhotoStoryStartViewModel, Recording) async -> Void
    private var source: any PhotoPickSource { deps.photoPickSource }
    private var library: PhotoLibrary { deps.photos }

    init(deps: Dependencies, onRecord: @escaping (PhotoStoryStartViewModel, Recording) async -> Void) {
        self.deps = deps
        self.onRecord = onRecord
    }

    func anotherIdea() {
        idea = idea.next
        chosenIdea = nil
    }

    func toggleIdea() { chosenIdea = chosenIdea == idea ? nil : idea }

    func favorites(ask: Bool = false) async {
        guard !isCancelled, !isStarting, !isAdding, preview == nil else { return }
        let token = UUID()
        request = token
        let access = ask ? await source.requestAccess() : source.access()
        guard request == token else { return }
        let allowed = access == .full || access == .limited
        let items = allowed ? await source.photos() : []
        guard request == token else { return }
        photos = items
        start = .favorites(access: access, photoCount: items.count)
        if start == .picker {
            notice = allowed ? "No photos to show here. Choose one below." : "You can still choose a photo below."
        }
    }

    /// A thumbnail that already arrived, or nil. No read and no wait, so a tile can show it while it is made.
    func cachedThumbnail(for photo: LibraryPhoto) -> UIImage? { thumbnails[photo.id] }

    /// The cached thumbnail, or one read now and cached. Nil (unreadable, or the tile left and its task was cancelled)
    /// is not cached, so the tile asks again the next time it appears. Two tiles asking at once both read; the second
    /// arrival only replaces an equal image, so there is no in-flight bookkeeping to leak on a cancel.
    func thumbnail(for photo: LibraryPhoto, side: CGFloat) async -> UIImage? {
        if let cached = thumbnails[photo.id] { return cached }
        guard let image = await source.thumbnail(for: photo, side: side) else { return nil }
        thumbnails[photo.id] = image
        return image
    }

    /// The sheet can disappear by swiping, closing or handing a draft to the recorder.
    func close(transferring id: UUID? = nil) {
        isCancelled = true
        releaseSelection(transferring: id)
    }

    func changePhoto() {
        guard !isStarting else { return }
        releaseSelection()
        photos = []
        notice = nil
        start = .picker
    }

    private func releaseSelection(transferring id: UUID? = nil) {
        request = nil
        loading?.cancel()
        loading = nil
        selection = nil
        if let staged = preview?.staged, staged.id != id {
            Task { [library] in await library.discardStory(staged) }
        }
        preview = nil
        isAdding = false
        error = nil
        startError = nil
    }

    func retry() {
        if let selection { select(selection) }
    }

    func select(_ choice: Selection) {
        guard !isCancelled, !isStarting, !isAdding, preview == nil else { return }
        let token = UUID()
        request = token
        selection = choice
        notice = nil
        error = nil
        isAdding = true
        loading = Task { await load(choice, token: token) }
    }

    private func load(_ choice: Selection, token: UUID) async {
        var staged: PhotoStoryDraft?
        defer {
            if request == token {
                isAdding = false
                loading = nil
            }
        }
        do {
            try Task.checkCancellation()
            let photo: Photo
            let url: URL
            if case .saved(let saved) = choice {
                photo = saved
                url = library.url(for: saved)
            } else {
                let prepared = try await stage(choice)
                staged = prepared
                photo = prepared.photo
                url = prepared.previewURL
            }
            try Task.checkCancellation()
            let image = try await Self.decode(url)
            guard request == token, !Task.isCancelled else { throw CancellationError() }
            selection = nil
            preview = Preview(image: image, photo: photo, staged: staged,
                              draft: deps.storyDraft(topic: .photo(photo.id), showQuestion: true, photoIdea: chosenIdea))
        } catch {
            if let staged { await library.discardStory(staged) }
            guard request == token, !Task.isCancelled else { return }
            self.error = "Couldn’t load this photo. If it’s in iCloud, check your connection and try again."
        }
    }

    private func stage(_ choice: Selection) async throws -> PhotoStoryDraft {
        switch choice {
        case .favorite(let item):
            let file = try await source.file(for: item)
            defer { try? FileManager.default.removeItem(at: file) }
            try Task.checkCancellation()
            return try await library.stageStory(fileAt: file, assetLocalID: item.id)
        case .picker(let item):
            guard let file = try await item.loadTransferable(type: PickedPhotoFile.self) else { throw PhotoImport.Error.unreadable }
            defer { try? FileManager.default.removeItem(at: file.url) }
            try Task.checkCancellation()
            return try await library.stageStory(fileAt: file.url, assetLocalID: item.itemIdentifier)
        case .file(let file):
            return try await library.stageStory(fileAt: file, assetLocalID: nil)
        case .saved:
            throw PhotoImport.Error.unreadable
        }
    }

    @concurrent private static func decode(_ url: URL) async throws -> UIImage {
        UIImage(cgImage: try PhotoStoryDraft.previewImage(at: url))
    }

    func anotherQuestion() { preview?.draft.anotherQuestion() }
    func ownStory() { preview?.draft.useOwnStory() }
    func onlyKnowPicture() { preview?.draft.onlyKnowPicture() }

    func record(withoutPhoto: Bool = false) async {
        guard !isCancelled, !isStarting, !isAdding else { return }
        let recording: Recording
        if withoutPhoto {
            recording = Recording(photo: nil, staged: nil, draft: deps.storyDraft(topic: .scene, showQuestion: false))
        } else if let preview {
            recording = Recording(photo: preview.photo, staged: preview.staged, draft: preview.draft)
        } else { return }
        startError = nil
        isStarting = true
        await onRecord(self, recording)
        if startError != nil { isStarting = false }
    }
}

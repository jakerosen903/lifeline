import Foundation
import LifelineKit

/// The library index and recording transcripts are separate. The query lives only in memory.
@MainActor
@Observable
final class SearchViewModel {
    enum Scope { case library, recordings }
    var scope = Scope.library {
        didSet {
            guard scope != oldValue else { return }
            index = .empty
            covers = [:]
            isLoaded = false
            results = nil
            refresh()
        }
    }
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            if scope == .recordings { refresh() } else { run() }
        }
    }
    private(set) var recordings: [RecordingHit]?
    var selectedRecording: (session: Session, startMs: Int)?
    /// Nil for the opening state: an empty query, one with no letter or digit, or no index yet.
    private(set) var results: SearchResults?
    /// Each person's cover photo, for the faces in the People group.
    private(set) var covers: [EntityID: Photo] = [:]
    /// The first read has come back. A query typed before it runs when it does (decision 22).
    private(set) var isLoaded = false
    /// The read failed. It holds the database's reason, never the query.
    private(set) var error: String?
    let deps: Dependencies

    private var index = SearchIndex.empty
    /// The number of the latest read: an older read that comes back later is dropped.
    private var latestRead = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    init(deps: Dependencies) {
        self.deps = deps
    }

    /// Drop excerpts immediately, including when another tab may change their visibility.
    func cancelRead() {
        task?.cancel()
        task = nil
        latestRead += 1
        recordings = nil
    }

    /// Re-read on appearance, edits and the return from a session cover.
    func refresh() {
        cancelRead()
        error = nil
        let read = latestRead
        if scope == .recordings {
            let sessions = deps.sessions, query = query
            task = Task.detached(priority: .userInitiated) { [weak self] in
                // Don't scan a long transcript for each letter in a burst of typing.
                if !query.isEmpty { try? await Task.sleep(for: .milliseconds(120)) }
                guard !Task.isCancelled else { return }
                let result = Result { try sessions.recordingHits(matching: query) }
                await self?.finishRecordings(read, result)
            }
            return
        }
        let store = deps.extractionStore
        // The index reads the `word` table, the largest in the archive: not on the main actor.
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result { (index: try store.searchIndex(), covers: try store.photos.covers(type: .person)) }
            await self?.finish(read, outcome)
        }
    }

    private func finishRecordings(_ read: Int, _ result: Result<[RecordingHit], any Error>) {
        guard read == latestRead else { return }
        switch result {
        case .success(let hits): recordings = hits
        case .failure: error = "Couldn’t search recordings. Try again."
        }
    }

    /// An excerpt can become private between the read and the tap. Recheck before navigating.
    func open(_ hit: RecordingHit) {
        guard scope == .recordings, recordings?.contains(where: { $0.id == hit.id && $0.segmentID == hit.segmentID }) == true else { return }
        task?.cancel()
        latestRead += 1
        let read = latestRead, sessions = deps.sessions
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try sessions.visibleRecording(for: hit) }
            await self?.finishOpening(read, hit, result)
        }
    }

    private func finishOpening(_ read: Int, _ hit: RecordingHit, _ result: Result<Session?, any Error>) {
        guard read == latestRead else { return }
        switch result {
        case .success(let session?):
            selectedRecording = (session, hit.startMs)
        case .success(nil):
            refresh()
        case .failure:
            recordings = nil
            error = "Couldn’t open this recording. Try again."
        }
    }

    private func finish(_ read: Int, _ outcome: Result<(index: SearchIndex, covers: [EntityID: Photo]), any Error>) {
        guard read == latestRead else { return }
        isLoaded = true
        switch outcome {
        case .success(let loaded):
            index = loaded.index
            covers = loaded.covers
            error = nil
            run()
        case .failure(let failure):
            error = "Could not search: \(failure.localizedDescription)"
        }
    }

    private func run() {
        results = isLoaded ? Search.run(query, in: index) : nil
    }
}

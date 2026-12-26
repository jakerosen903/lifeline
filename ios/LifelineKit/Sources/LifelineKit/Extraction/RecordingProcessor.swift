import Foundation

/// Processes one completed recording chosen by the app. Listing available recordings
/// never starts work, and a failed attempt leaves each unsent segment as it was.
public struct RecordingProcessor: Sendable {
    private let store: ExtractionStore
    private let service: any ExtractionService

    public init(store: ExtractionStore, service: any ExtractionService) {
        self.store = store
        self.service = service
    }

    public func eligibleSessions() throws -> [SessionID] {
        try store.sessions.recordingsToProcess()
    }

    public func isEligible(_ id: SessionID) throws -> Bool {
        try !store.sessions.segmentsToProcess(in: id).isEmpty
    }

    public func process(_ id: SessionID) async throws {
        try Task.checkCancellation()
        let queue = ExtractionQueue(session: id, service: service, store: store, stage: "landed")
        // Stay on the caller's task through the network and the final write. No background
        // drain or durable worker is allowed to pick up this recording later.
        for segment in try store.sessions.segmentsToProcess(in: id) {
            try Task.checkCancellation()
            try await queue.processSavedSegment(segment)
        }
    }
}

import Foundation
import LifelineKit
import Observation

/// Automatic processing is granted for new recordings only. An archive or a saved
/// API key never starts a request. The manual action authorizes exactly the list shown.
@MainActor
@Observable
final class StoryAI {
    enum State: Equatable {
        case waiting, processing(Flags), finished, failed(String)

        var isInProgress: Bool {
            switch self {
            case .waiting, .processing: true
            case .finished, .failed: false
            }
        }
    }

    private static let preference = "lifeline.processNewStoriesAfterFinish"
    private let secrets: any SecretStore
    private let processor: RecordingProcessor
    private let defaults: UserDefaults?
    private(set) var hasKey = false
    private var automatic = false
    private var skipped: [SessionID] = []
    private(set) var status: String?
    private(set) var states: [SessionID: State] = [:]
    private(set) var disclosureRevision = 0
    @ObservationIgnored private var pending: [SessionID] = []
    private var work: Task<Void, Never>?
    @ObservationIgnored var onUpdate: (() -> Void)?

    var skippedCount: Int { skipped.count }
    var isBusy: Bool { work != nil }
    var enabled: Bool {
        get { hasKey && automatic }
        set {
            automatic = newValue && hasKey
            defaults?.set(automatic, forKey: Self.preference)
            if !automatic { stop() }
        }
    }

    init(store: ExtractionStore, secrets: any SecretStore, service: any ExtractionService, defaults: UserDefaults? = nil) {
        self.secrets = secrets
        self.processor = RecordingProcessor(store: store, service: service)
        self.defaults = defaults
        hasKey = (try? secrets.read(.anthropicAPIKey)) != nil
        automatic = hasKey && defaults?.bool(forKey: Self.preference) == true
    }

    func refresh() {
        do {
            hasKey = try secrets.read(.anthropicAPIKey) != nil
            if !hasKey { enabled = false }
            skipped = try processor.eligibleSessions()
        } catch {
            skipped = []
            status = "Couldn’t check your recordings or API key. Reopen Settings to try again."
        }
    }

    func saveKey(_ key: String) throws {
        guard APIKeyFormat.looksValid(key) else { throw ExtractionError.noKey }
        try secrets.write(APIKeyFormat.normalized(key), for: .anthropicAPIKey)
        hasKey = true
        status = nil
    }

    func removeKey() throws {
        enabled = false
        try secrets.delete(.anthropicAPIKey)
        hasKey = false
        status = nil
    }

    func processSkipped() {
        guard hasKey, !isBusy, !skipped.isEmpty else { return }
        let confirmed = skipped
        refresh()
        guard hasKey, confirmed == skipped else {
            status = "Your recordings changed. Check the new count and try again."
            return
        }
        enqueue(confirmed)
    }

    /// Only reached through Finish, never through recovery or a return to the app.
    func finishedRecording(_ id: SessionID) {
        guard enabled else { return }
        do {
            if try processor.isEligible(id) { enqueue([id]) }
        } catch {
            states[id] = .failed("Couldn’t read this transcript. Try again in Settings.")
        }
    }

    private func enqueue(_ ids: [SessionID]) {
        for id in ids where states[id]?.isInProgress != true {
            pending.append(id)
            states[id] = .waiting
        }
        guard work == nil, !pending.isEmpty else { return }
        work = Task { await self.run() }
    }

    private func received(_ flags: Flags, for id: SessionID) {
        guard !Task.isCancelled, flags.isHeavy else { return }
        // Refresh the open recording immediately, even if later segments are slow.
        states[id] = .processing(flags)
        // Done may already have exposed suggestions from an earlier segment.
        if flags.seriousDisclosure { disclosureRevision += 1 }
    }

    private func run() async {
        guard !Task.isCancelled else { return }
        var completed = 0
        var attempted = 0
        var failures = 0
        while !pending.isEmpty {
            let id = pending.removeFirst()
            states[id] = .processing(.none)
            attempted += 1
            status = pending.isEmpty && attempted == 1
                ? "Finding moments in your recording…"
                : "Processing recording \(attempted) of \(attempted + pending.count)…"
            do {
                let processed = try await processor.process(id) { [weak self] flags in
                    await self?.received(flags, for: id)
                }
                guard !Task.isCancelled else { return }
                states[id] = processed ? .finished : nil
                if processed { completed += 1 }
            } catch {
                guard !Task.isCancelled else { return }
                let badKey = (error as? ExtractionError) == .unauthorized || (error as? ExtractionError) == .noKey
                let message = badKey
                    ? "AI for new recordings is off. Check your Anthropic API key in Settings. Your recording is saved."
                    : "Couldn’t finish finding moments. Your recording is saved. Retry in Settings."
                states[id] = .failed(message)
                failures += 1
                if badKey {
                    enabled = false
                    status = message
                    return
                }
            }
        }
        work = nil
        status = failures > 0 ? "Some recordings couldn’t be processed. You can retry the skipped ones."
            : completed == 0 ? "No recordings were still eligible."
            : completed == 1 ? "Processed one recording." : "Processed \(completed) recordings."
        refresh()
        // Open recordings observe their own state. Rebuild the whole timeline once per batch.
        onUpdate?()
    }

    func stop() {
        guard let work else { return }
        work.cancel()
        self.work = nil
        pending.removeAll()
        states = states.filter { !$0.value.isInProgress }
        status = "Processing stopped. You can finish skipped recordings later."
        refresh()
        onUpdate?()
    }
}

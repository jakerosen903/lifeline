import Foundation

/// One FIFO for speech startup, the buffered prefix, and live audio. The writer never waits for it.
/// A stalled analyzer may ignore cancellation, so Finish races a completion signal, not the task itself.
struct SpeechFeed: Sendable {
    enum Event: Sendable {
        case ready
        case result(TranscriptResult)
        case unavailable
    }

    private let queue: AsyncStream<AudioChunk>.Continuation
    private let worker: Task<Void, Never>
    private let completed: AsyncStream<Void>

    init(source: any AudioSource, transcriber: any Transcriber, deliver: @escaping @Sendable (Event) async -> Void) {
        // Cap the live backlog too, even if the analyzer accepts the format then stalls on a feed.
        let (audio, input) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingOldest(100))
        let (completion, done) = AsyncStream<Void>.makeStream()
        queue = input
        completed = completion
        worker = Task {
            defer { done.finish() }
            do {
                let results = try await transcriber.start(format: source.format)
                if Task.isCancelled { await transcriber.finish(); return }
                await deliver(.ready)
                let reader = Task {
                    for await result in results {
                        guard !Task.isCancelled else { return }
                        await deliver(.result(result))
                    }
                    if !Task.isCancelled { await deliver(.unavailable) }
                }
                await withTaskCancellationHandler {
                    for await chunk in audio {
                        guard !Task.isCancelled else { break }
                        await transcriber.feed(chunk)
                    }
                    await transcriber.finish()
                    await reader.value
                } onCancel: {
                    reader.cancel()
                }
            } catch {
                if !Task.isCancelled { await deliver(.unavailable) }
            }
        }
    }

    /// If any prefix would be lost, the whole live transcript is disabled for this session.
    func offer(_ chunk: AudioChunk, ready: Bool) -> Bool {
        guard ready || chunk.range.end <= 2_000, let copy = chunk.ownedCopy() else { return false }
        guard case .enqueued = queue.yield(copy) else { return false }
        return true
    }

    func cancel() {
        worker.cancel()
        queue.finish()
    }

    func finish(timeoutMs: Int) async -> Bool {
        queue.finish()
        let drained = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in completed {}
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
        if !drained { cancel() }
        return drained
    }
}

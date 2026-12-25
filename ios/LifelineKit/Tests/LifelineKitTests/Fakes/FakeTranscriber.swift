import AVFoundation
import Synchronization
@testable import LifelineKit

final class FakeTranscriber: Transcriber, Sendable {
    private let stream: AsyncStream<TranscriptResult>
    private let continuation: AsyncStream<TranscriptResult>.Continuation
    private let state = Mutex<(fed: [MsRange], finalizedThrough: [Milliseconds], finished: Bool)>(([], [], false))
    /// Results delivered when finish() is called, before the stream ends (late finals).
    let resultsOnFinish = Mutex<[TranscriptResult]>([])
    /// Simulates a finalize(through:) call that never returns.
    let finalizeDelay = Mutex<Duration?>(nil)

    private let startup: AsyncStream<Void>?
    private let finishing: AsyncStream<Void>?
    private let failStart: Bool

    init(startup: AsyncStream<Void>? = nil, finishing: AsyncStream<Void>? = nil, failStart: Bool = false) {
        self.startup = startup
        self.finishing = finishing
        self.failStart = failStart
        (stream, continuation) = AsyncStream.makeStream()
    }

    var fed: [MsRange] { state.withLock { $0.fed } }
    var finalizedThrough: [Milliseconds] { state.withLock { $0.finalizedThrough } }
    var finished: Bool { state.withLock { $0.finished } }

    func start(format: AVAudioFormat) async throws -> AsyncStream<TranscriptResult> {
        if let startup { for await _ in startup {} }
        if failStart { throw NSError(domain: "FakeTranscriber", code: 1) }
        return stream
    }
    func feed(_ chunk: AudioChunk) async {
        state.withLock { $0.fed.append(MsRange(start: chunk.startMs, end: chunk.startMs + chunk.durationMs)) }
    }
    func finalize(throughMs: Milliseconds) async {
        state.withLock { $0.finalizedThrough.append(throughMs) }
        if let delay = finalizeDelay.withLock({ $0 }) { try? await Task.sleep(for: delay) }
    }
    func finish() async {
        if let finishing { for await _ in finishing {} }
        state.withLock { $0.finished = true }
        for r in resultsOnFinish.withLock({ $0 }) { continuation.yield(r) }
        continuation.finish()
    }

    func push(_ result: TranscriptResult) { continuation.yield(result) }
    /// Simulates the framework ending the results stream on its own, before finish().
    func endResults() { continuation.finish() }
}

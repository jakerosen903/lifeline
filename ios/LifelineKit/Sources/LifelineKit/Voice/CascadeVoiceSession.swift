import AVFoundation

/// The cascade voice session: it listens, and it speaks a turn through `output` when asked.
/// One actor owns the file clock. Only written chunks reach the speech queue and the
/// segmenter. The app's own words never reach a segment: while a turn plays the
/// segmenter hears silence, and words that echo a turn are removed when a segment closes.
/// The person always wins: a partial with words the turn does not have cuts the turn. Requests
/// ("shh", "keep going") are heard in finals, in the person's words only.
public actor CascadeVoiceSession: VoiceSession {
    public struct Timing: Sendable {
        /// After asking the transcriber to finalize, close the segment once this long passes with no new final.
        public var finalizeGraceMs: Int
        /// Never wait longer than this for finals.
        public var finalizeTimeoutMs: Int
        public init(finalizeGraceMs: Int = 400, finalizeTimeoutMs: Int = 2_000) {
            self.finalizeGraceMs = finalizeGraceMs; self.finalizeTimeoutMs = finalizeTimeoutMs
        }
    }

    private let source: any AudioSource
    private let sink: any AudioSink
    private let transcriber: any Transcriber
    private let output: any VoiceOutput
    private let echo: EchoConfig
    private let timing: Timing
    private let log: @Sendable (String) -> Void

    private var segmenter: Segmenter
    private var pendingWords: [TranscribedWord] = []
    private var lastChunkEndMs: Milliseconds = 0
    public var capturedMs: Milliseconds { lastChunkEndMs }
    private var events: AsyncStream<VoiceEvent>.Continuation?
    private var sourceTask: Task<Void, Never>?
    /// Only a writer that opened a new file in this attempt can leave an empty container.
    private var freshFile: URL?
    private var framesWritten: AVAudioFramePosition = 0
    private var speech: SpeechFeed?
    private var speechReady = false
    private var awaitingResumeWrite = false
    private var writeFailed = false
    private var stopTask: Task<Void, Error>?
    private var segmentTask: Task<Void, Never>?
    private var closeWaiter: (segmentEndMs: Milliseconds, deadline: ContinuousClock.Instant, generation: Int, continuation: CheckedContinuation<Void, Never>)?
    private var waiterGeneration = 0
    private var isStopping = false
    private var isPaused = false
    /// From an audio interruption (a phone call) until capture resumes.
    private var isInterrupted = false
    private var graceTimer: Task<Void, Never>?

    /// The turn handed to `output`. `startMs` is nil until playback reports `started`.
    private var playing: (turn: SpokenTurn, startMs: Milliseconds?, task: Task<Void, Never>)?
    /// Every turn played this session. Kept to the end: a turn's echo can reach a segment that
    /// closes after the turn ended.
    private var played: [PlaybackWindow] = []
    /// Counts `say` calls, so one that waited while a turn was cut knows a newer one superseded it.
    private var sayGeneration = 0
    /// A request was heard in the utterance in progress. The utterance ends when the person
    /// pauses (`userPaused`), at a pause of the session and at an interruption.
    private var commandHeard = false
    /// The output's stop after a cut, while it runs. `say` waits for it, so a late stop cannot cut the next turn.
    private var stopping: Task<Void, Never>?

    public init(source: any AudioSource, sink: any AudioSink, transcriber: any Transcriber,
                output: any VoiceOutput = SilentVoiceOutput(), echo: EchoConfig = .init(),
                segmenter: SegmenterConfig = .init(), timing: Timing = .init(),
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.source = source
        self.sink = sink
        self.transcriber = transcriber
        self.output = output
        self.echo = echo
        self.segmenter = Segmenter(config: segmenter)
        self.timing = timing
        self.log = log
    }

    // MARK: VoiceSession

    public func start(writingTo audioURL: URL) async throws -> AsyncStream<VoiceEvent> {
        let (stream, continuation) = AsyncStream<VoiceEvent>.makeStream()
        events = continuation
        let chunks: AsyncStream<AudioSourceEvent>
        do {
            try Task.checkCancellation()
            let fresh = !FileManager.default.fileExists(atPath: audioURL.path)
            try await sink.open(url: audioURL, format: source.format)
            if fresh { freshFile = audioURL }
            try Task.checkCancellation()
            chunks = try await source.start()
            try Task.checkCancellation()
        } catch {
            await source.stop()
            try? await closeFile()
            continuation.finish()
            events = nil
            throw error
        }
        speech = SpeechFeed(source: source, transcriber: transcriber) { [weak self] event in
            await self?.handleSpeech(event)
        }
        sourceTask = Task { [weak self] in
            for await event in chunks { await self?.handle(event) }
        }
        return stream
    }

    private func closeFile() async throws {
        defer {
            // A microphone startup failure can leave a nonempty M4A header. Never infer an
            // empty recording from a failed media probe or an absent transcript.
            if framesWritten == 0, let freshFile, sink is AudioFileWriter {
                try? FileManager.default.removeItem(at: freshFile)
            }
            freshFile = nil
        }
        try await sink.close()
    }

    public func stop() async throws {
        if let stopTask { return try await stopTask.value }
        isStopping = true
        let task = Task { try await self.finish() }
        stopTask = task
        try await task.value
    }

    /// Stop the input, drain every queued write and close the file before waiting for any last words.
    private func finish() async throws {
        defer {
            events?.finish()
            events = nil
        }
        await cutTurn()
        await waitForOutputStop()
        await source.stop()
        await sourceTask?.value
        var closeError: Error?
        do { try await closeFile() } catch { closeError = error }
        emit(.captureEnded(throughMs: lastChunkEndMs))
        if let speech, !(await speech.finish(timeoutMs: timing.finalizeTimeoutMs)) {
            disableSpeech()
        }
        speech = nil
        resumeCloseWaiter()
        await segmentTask?.value
        var closing: [MsRange] = []
        for event in segmenter.flush(atMs: lastChunkEndMs) {
            if case .segmentEnded(let range) = event { closing.append(range) } else { closeSegments([event]) }
        }
        for range in closing {
            emit(.userPaused(afterMs: range.end))
            emit(.segmentClosed(takeSegment(range)))
        }
        if let first = pendingWords.first, let last = pendingWords.last {
            // Words after the last closed segment: a short closing remark, or late finals. Keep them.
            emit(.segmentClosed(takeSegment(MsRange(start: first.range.start, end: max(last.range.end, lastChunkEndMs)))))
        }
        if let closeError { throw closeError }
    }

    /// Closes the thought in progress (the transcriber is asked to finalize) and stops capture.
    /// The source keeps its frame count, so the chunk after `resume` continues the file clock.
    public func pause() async throws {
        guard !isPaused, !isStopping else { return }
        isPaused = true
        commandHeard = false
        await cutTurn()
        await source.pause()
        closeSegments(segmenter.flush(atMs: lastChunkEndMs))
        log("paused at \(lastChunkEndMs) ms")
        emit(.paused)
    }

    public func resume() async throws {
        guard (isPaused || isInterrupted), !isStopping, !writeFailed else { return }
        let wasPaused = isPaused
        let wasInterrupted = isInterrupted
        awaitingResumeWrite = true
        isPaused = false
        isInterrupted = false
        do {
            try await source.resume()
        } catch {
            isPaused = wasPaused
            isInterrupted = wasInterrupted
            throw error
        }
    }

    @discardableResult
    public func say(_ turn: SpokenTurn) async -> Bool {
        guard canSpeak else {
            log("say dropped (paused, interrupted or stopped)")
            return false
        }
        sayGeneration += 1
        let generation = sayGeneration
        await cutTurn()
        await waitForOutputStop()
        // While the last turn was cut, a pause, an interruption, stop or a newer `say` may have come.
        // `cutTurn` leaves `playing` nil and only a newer `say` sets it, so with no newer `say` nothing plays.
        guard canSpeak, generation == sayGeneration else {
            log("say dropped (superseded, paused, interrupted or stopped)")
            return false
        }
        let playback = output.play(turn.text)
        let task = Task { [weak self] in
            for await event in playback { await self?.handle(event, of: turn.id) }
            await self?.playbackEnded(turn.id)
        }
        playing = (turn, nil, task)
        return true
    }

    private var canSpeak: Bool {
        events != nil && speech != nil && !isPaused && !isInterrupted && !isStopping && !writeFailed && !awaitingResumeWrite
    }

    public func acknowledge() async { log("acknowledge (no-op)") }

    /// The person spoke over the app.
    public func interrupt() async {
        log("interrupt")
        await cutTurn()
    }

    // MARK: Source events

    private func handle(_ event: AudioSourceEvent) async {
        guard !writeFailed else { return }
        switch event {
        case .chunk(let input):
            guard input.buffer.frameLength > 0 else { return }
            let endFrame = framesWritten + AVAudioFramePosition(input.buffer.frameLength)
            let endMs = Int((Double(endFrame) * 1_000 / source.format.sampleRate).rounded())
            let chunk = AudioChunk(buffer: input.buffer, startMs: lastChunkEndMs, durationMs: endMs - lastChunkEndMs,
                                   levelDb: input.levelDb)
            do {
                try await sink.write(chunk)
            } catch {
                writeFailed = true
                emit(.failed("Recording stopped. Checking what was saved…"))
                // Closing waits for this very reader, so schedule it and return. The same stop task
                // reports a failed close to the recorder, even if no screen is listening right now.
                Task { try? await self.stop() }
                return
            }
            let first = framesWritten == 0
            framesWritten = endFrame
            lastChunkEndMs = endMs
            if first {
                emit(.firstWrite(throughMs: endMs))
                if speechReady { emit(.transcriptionReady) }
            }
            if awaitingResumeWrite, !isPaused, !isInterrupted {
                awaitingResumeWrite = false
                emit(.resumed)
            }
            if let speech, !speech.offer(chunk, ready: speechReady) { disableSpeech() }
            if chunk.startMs / 5_000 != (chunk.startMs - chunk.durationMs) / 5_000 {
                log("level \(Int(chunk.levelDb)) dBFS at \(chunk.startMs) ms, pending words \(pendingWords.count)")
            }
            // The app's own voice must not open a segment or end a pause.
            let level = playing?.startMs != nil ? -Float.infinity : chunk.levelDb
            let changes = segmenter.observe(levelDb: level, startMs: chunk.startMs, durationMs: chunk.durationMs)
            closeSegments(changes)
        case .interrupted:
            isInterrupted = true
            commandHeard = false
            await cutTurn()
            closeSegments(segmenter.flush(atMs: lastChunkEndMs))
            emit(.interrupted)
        case .resumed:
            guard !isPaused else { return }
            isInterrupted = false
            awaitingResumeWrite = true
        }
    }

    /// Emit pauses and interruptions immediately. Only transcript delivery waits for final words.
    private func closeSegments(_ segmenterEvents: [SegmenterEvent]) {
        for event in segmenterEvents {
            switch event {
            case .speechStarted(let ms):
                log("speech started at \(ms) ms")
                emit(.speechStarted(atMs: ms))
            case .pauseObserved(let ms):
                log("pause \(ms)")
            case .abandoned(let range):
                log("abandoned blip \(range.start)-\(range.end) ms")
                commandHeard = false
                emit(.userPaused(afterMs: range.end))
            case .segmentEnded(let range):
                commandHeard = false
                emit(.userPaused(afterMs: range.end))
                // Final words may arrive late. Keep segment order without blocking a single write.
                let previous = segmentTask
                segmentTask = Task { [weak self] in
                    await previous?.value
                    await self?.close(range)
                }
            }
        }
    }

    private func close(_ range: MsRange) async {
        if speechReady, speech != nil {
            let transcriber = self.transcriber
            let finalizing = Task { await transcriber.finalize(throughMs: range.end) }
            await waitForFinals(throughMs: range.end)
            finalizing.cancel()
        }
        let segment = takeSegment(range)
        log("segment \(segment.range.start)-\(segment.range.end) ms, \(segment.words.count) words")
        emit(.segmentClosed(segment))
    }

    /// Every unclaimed word that starts before the segment's end belongs to it. Words that start
    /// later are held for the next segment. Words that echo a turn the app spoke are dropped.
    /// A segment widens its start to contain a straggler (a word after the previous segment's end,
    /// or from an abandoned short blip), so every stored word starts inside its segment's range
    /// and nothing the owner said is lost.
    private func takeSegment(_ range: MsRange) -> SegmentTranscript {
        let (claimed, held) = pendingWords.stablePartition { $0.range.start < range.end }
        pendingWords = held
        let inside = EchoFilter.personsWords(claimed, windows: playbackWindows, config: echo)
        var range = range
        if let earliest = inside.map(\.range.start).min() { range.start = min(range.start, earliest) }
        return SegmentTranscript(range: range, text: inside.map(\.text).joined(separator: " "), words: inside)
    }

    /// The played turns, and the one playing now up to the newest chunk.
    private var playbackWindows: [PlaybackWindow] {
        guard let playing, let start = playing.startMs else { return played }
        return played + [PlaybackWindow(range: MsRange(start: start, end: lastChunkEndMs), text: playing.turn.text)]
    }

    // MARK: Playback

    /// Each turn is stamped with the end of the newest chunk, the file clock's "now".
    private func handle(_ event: PlaybackEvent, of id: InterviewerTurnID) {
        guard let current = playing, current.turn.id == id else { return }   // a cut turn reports late
        switch event {
        case .started:
            guard current.startMs == nil else { return }
            playing?.startMs = lastChunkEndMs
            log("turn started at \(lastChunkEndMs) ms")
            emit(.turnStarted(id, atMs: lastChunkEndMs))
        case .finished(let completed):
            endTurn(interrupted: !completed)
        }
    }

    /// A playback stream that ends without `finished` still ends the turn.
    private func playbackEnded(_ id: InterviewerTurnID) {
        guard playing?.turn.id == id else { return }
        endTurn(interrupted: true)
    }

    /// Stops the turn that is playing, if any. The turn ends first, so a late report from the
    /// output finds no turn. A cut turn is not resumed.
    private func cutTurn() async {
        guard endPlayingTurn() else { return }
        await stopOutput().value
    }

    /// Stops `output` after any stop already running, and returns the task.
    @discardableResult
    private func stopOutput() -> Task<Void, Never> {
        let output = self.output
        let previous = stopping
        let task = Task { await previous?.value; await output.stop() }
        stopping = task
        return task
    }

    /// Returns once no stop of `output` is running.
    private func waitForOutputStop() async {
        while let pending = stopping {
            await pending.value
            if stopping == pending { stopping = nil }
        }
    }

    /// The first half of `cutTurn`: the turn ends, and the segmenter hears real levels again at
    /// once. The caller stops `output` when this returns true.
    private func endPlayingTurn() -> Bool {
        guard let current = playing else { return false }
        current.task.cancel()
        endTurn(interrupted: true)
        return true
    }

    /// Every accepted turn ends once. A turn cut before playback began has no window, and its end
    /// comes with no start, so the caller knows it was not heard.
    private func endTurn(interrupted: Bool) {
        guard let current = playing else { return }
        playing = nil
        if let start = current.startMs {
            played.append(PlaybackWindow(range: MsRange(start: start, end: lastChunkEndMs), text: current.turn.text))
        }
        log("turn ended at \(lastChunkEndMs) ms\(interrupted ? ", interrupted" : "")")
        emit(.turnEnded(current.turn.id, atMs: lastChunkEndMs, interrupted: interrupted))
    }

    // MARK: Transcriber results

    private func handleSpeech(_ event: SpeechFeed.Event) {
        guard speech != nil else { return }  // a late result from a timed-out worker
        switch event {
        case .ready:
            speechReady = true
            if framesWritten > 0 { emit(.transcriptionReady) }
        case .unavailable:
            if !isStopping || !speechReady { disableSpeech() }
        case .result(let result):
            guard !writeFailed || result.range.end <= lastChunkEndMs else { return }
            handle(result)
        }
    }

    private func disableSpeech() {
        guard let speech else { return }
        speech.cancel()
        self.speech = nil
        speechReady = false
        resumeCloseWaiter()
        if endPlayingTurn() { stopOutput() }
        emit(.transcriptionUnavailable)
    }

    private func handle(_ result: TranscriptResult) {
        guard result.isFinal else {
            handlePartial(result)
            return
        }
        pendingWords.append(contentsOf: result.words)
        log("final \(result.words.count) words \(result.range.start)-\(result.range.end) ms")
        emit(.transcriptFinal(result))
        if let waiter = closeWaiter {
            if result.range.end >= waiter.segmentEndMs {
                resumeCloseWaiter()
            } else {
                restartGraceTimer()
            }
        }
        hearCommand(in: result)
    }

    /// Inside a turn's echo window a partial is the person's only when it has `bargeInWords` words
    /// the turn does not have. It then cuts the turn and is emitted. Any other partial there is
    /// the app's own voice, or too little to tell: it is dropped, so it does not hold the floor.
    /// Outside the window every partial is emitted. Partials carry no requests: a partial grows
    /// word by word, so "let me talk about my mother" passes through "let me talk".
    private func handlePartial(_ partial: TranscriptResult) {
        if let window = echoWindow(for: partial) {
            guard EchoFilter.nonMatchingCount(partial.text, turnText: window.text) >= echo.bargeInWords else { return }
            log("barge-in at \(lastChunkEndMs) ms")
            // The output stops in the background: the person's words reach the caller at once.
            if endPlayingTurn() { stopOutput() }
        }
        emit(.transcriptPartial(partial.text))
    }

    /// The turn whose echo `partial` can carry: the partial arrives, or its audio starts, before
    /// `padMs` after the turn's end, and its audio does not end before the turn's start minus
    /// `padMs`. The audio test catches an echo the transcriber reports late.
    private func echoWindow(for partial: TranscriptResult) -> PlaybackWindow? {
        playbackWindows.last { window in
            let low = window.range.start - echo.padMs, high = window.range.end + echo.padMs
            return lastChunkEndMs <= high || (partial.range.start <= high && partial.range.end >= low)
        }
    }

    /// A request in the person's words of a final: at most one per utterance, after the final's
    /// event. "Quiet" also cuts a turn that plays; it is emitted first, so the caller is quiet
    /// before it hears that the turn ended.
    private func hearCommand(in final: TranscriptResult) {
        guard !commandHeard else { return }
        let persons = EchoFilter.personsWords(final.words, windows: playbackWindows, config: echo)
        guard let command = QuietMatcher.command(in: persons.map(\.text).joined(separator: " ")) else { return }
        commandHeard = true
        log("heard \(command)")
        emit(.heard(command))
        if command == .quiet, endPlayingTurn() { stopOutput() }
    }

    private func waitForFinals(throughMs: Milliseconds) async {
        if pendingWords.contains(where: { $0.range.end >= throughMs }) { return }
        waiterGeneration += 1
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            closeWaiter = (throughMs, .now + .milliseconds(timing.finalizeTimeoutMs), waiterGeneration, continuation)
            restartGraceTimer()
        }
    }

    private func restartGraceTimer() {
        graceTimer?.cancel()
        guard let waiter = closeWaiter else { return }
        let wait = min(.milliseconds(timing.finalizeGraceMs), waiter.deadline - .now)
        let generation = waiter.generation
        graceTimer = Task { [weak self] in
            try? await Task.sleep(for: max(wait, .zero))
            guard !Task.isCancelled else { return }
            await self?.resumeCloseWaiter(ifGeneration: generation)
        }
    }

    /// A stale timer (from an earlier waiter) must not close a newer segment early.
    private func resumeCloseWaiter(ifGeneration generation: Int? = nil) {
        if let generation, closeWaiter?.generation != generation { return }
        graceTimer?.cancel()
        graceTimer = nil
        closeWaiter?.continuation.resume()
        closeWaiter = nil
    }

    private func emit(_ event: VoiceEvent) {
        events?.yield(event)
    }
}

private extension Array {
    /// Splits into (matching, rest), both in original order.
    func stablePartition(_ belongs: (Element) -> Bool) -> ([Element], [Element]) {
        var yes: [Element] = [], no: [Element] = []
        for e in self { if belongs(e) { yes.append(e) } else { no.append(e) } }
        return (yes, no)
    }
}

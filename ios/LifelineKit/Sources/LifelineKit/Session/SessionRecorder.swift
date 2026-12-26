import Foundation

/// What a session screen shows. Published on `states` after every change.
public struct RecorderState: Equatable, Sendable {
    public enum CapturePhase: Equatable, Sendable {
        case preparing, recording, paused, interrupted, saving, saved(AudioOutcome), failed
    }
    public enum TranscriptionState: Equatable, Sendable {
        case preparing, ready, unavailable
    }
    public var capturePhase: CapturePhase = .preparing
    public var transcriptionState: TranscriptionState = .preparing
    /// File time at the first write and at close, independent of transcription and of wall time.
    public var lastWrittenMs: Milliseconds = 0
    public var sessionID: SessionID?
    public var startedAt: Date?
    /// The utterance in progress, revised as the transcriber listens.
    public var partial: String = ""
    /// Final text since the last closed segment. Shown so words do not vanish between finals.
    public var spoken: String = ""
    /// True from speech start to the pause that ends it; drives the listening indicator.
    public var isSpeaking = false
    public var segments: [Segment] = []
    /// What the interviewer said, in file order. A turn's `endMs` is nil while it plays.
    public var turns: [InterviewerTurn] = []
    /// The turn playing now.
    public var speakingTurn: InterviewerTurnID?
    public var isInterrupted: Bool { capturePhase == .interrupted }
    public var isPaused: Bool { capturePhase == .paused }
    public var canSpeak: Bool { capturePhase == .recording && transcriptionState == .ready }
    public var error: String?
    public init() {}
}

/// What happens around the recorder: a stored segment goes to extraction, every voice event
/// reaches the interviewer, and once the session has ended the caller may let sorting finish in
/// the background. Finishing never waits for it.
public struct RecorderHooks: Sendable {
    public var onSegmentStored: @Sendable (SegmentID) -> Void
    public var onVoiceEvent: @Sendable (VoiceEvent) -> Void
    public var onStopped: @Sendable () -> Void

    public init(onSegmentStored: @escaping @Sendable (SegmentID) -> Void = { _ in },
                onVoiceEvent: @escaping @Sendable (VoiceEvent) -> Void = { _ in },
                onStopped: @escaping @Sendable () -> Void = {}) {
        self.onSegmentStored = onSegmentStored
        self.onVoiceEvent = onVoiceEvent
        self.onStopped = onStopped
    }
}

/// A turn the interviewer wants spoken. The recorder gives it an id and stores it once it starts.
public struct TurnDraft: Hashable, Sendable {
    public var kind: TurnKind
    public var source: TurnSource
    public var text: String
    public init(kind: TurnKind, source: TurnSource, text: String) {
        self.kind = kind; self.source = source; self.text = text
    }
}

/// Turns voice events into database rows. The session row is written before capture starts,
/// so a crash leaves a session with `endedAt == nil` that the next launch can recover.
public actor SessionRecorder {
    public private(set) var state = RecorderState() {
        didSet { stateContinuation.yield(state) }
    }
    public nonisolated let states: AsyncStream<RecorderState>
    private let stateContinuation: AsyncStream<RecorderState>.Continuation

    private let voice: any VoiceSession
    private let sessions: SessionRepository
    private let turns: InterviewerTurnRepository
    private let audioURL: @Sendable (SessionID) throws -> URL
    private let now: @Sendable () -> Date
    private let verify: @Sendable (URL) throws -> Milliseconds
    private let localOnly: Bool
    private let hooks: RecorderHooks
    private var session: Session?
    private var stagedPhoto: PhotoStoryDraft?
    private var recordingURL: URL?
    private var startup: Task<Void, Error>?
    private var stopping: Task<Void, Error>?
    private var writeFailed = false
    private var emptyCapture = false
    private var eventTask: Task<Void, Never>?
    /// Turns handed to the voice that have not started yet. A dropped turn never starts, so it gets no row.
    private var drafts: [InterviewerTurnID: TurnDraft] = [:]

    public init(voice: any VoiceSession, sessions: SessionRepository, turns: InterviewerTurnRepository,
                audioURL: @escaping @Sendable (SessionID) throws -> URL,
                now: @escaping @Sendable () -> Date = Date.init,
                verify: @escaping @Sendable (URL) throws -> Milliseconds = SegmentPlayer.durationMs(at:),
                localOnly: Bool = true,
                hooks: RecorderHooks = RecorderHooks()) {
        self.voice = voice
        self.sessions = sessions
        self.turns = turns
        self.audioURL = audioURL
        self.now = now
        self.verify = verify
        self.localOnly = localOnly
        self.hooks = hooks
        (states, stateContinuation) = AsyncStream.makeStream()
    }

    /// Inserts the session row before capture. A failed start leaves any bytes available for recovery.
    /// The caller may choose the id so collaborators (the extraction queue) can be built first.
    @discardableResult
    public func start(id: SessionID = SessionID(), kind: SessionKind = .quick,
                      subject: EntityID? = nil, subjectPhoto: PhotoID? = nil,
                      startedFrom: SessionOrigin = .tab, stagedPhoto: PhotoStoryDraft? = nil) async throws -> SessionID {
        precondition(session == nil, "SessionRecorder is single-use")
        let url = try audioURL(id)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw AudioFileWriter.Error.writerFailed("file already exists")
        }
        var row = Session(id: id, startedAt: now(), endedAt: nil, audioPath: url.lastPathComponent,
                          stageLog: "[]", landingChoiceMade: false, kind: kind,
                          subjectEntityID: subject, subjectPhotoID: subjectPhoto, startedFrom: startedFrom)
        if let stagedPhoto {
            // The photo and session become visible together, before capture can write a byte.
            row = try stagedPhoto.commit(row, in: sessions)
            self.stagedPhoto = stagedPhoto
        } else {
            try sessions.insert(row)
        }
        session = row
        recordingURL = url
        state.sessionID = id
        let task = Task {
            do {
                let events = try await voice.start(writingTo: url)
                observe(events)
            } catch {
                let empty = try discardEmptyAttempt(id, url: url)
                if Task.isCancelled, empty { return }
                state.capturePhase = .failed
                throw error
            }
        }
        startup = task
        try await task.value
        return id
    }

    private func observe(_ events: AsyncStream<VoiceEvent>) {
        eventTask = Task { [weak self] in
            for await event in events { await self?.handle(event) }
        }
    }

    /// The voice owns container cleanup. A failed probe alone is never a reason to delete bytes.
    private func discardEmptyAttempt(_ id: SessionID, url: URL) throws -> Bool {
        guard state.startedAt == nil, state.lastWrittenMs == 0, state.segments.isEmpty else { return false }
        if FileManager.default.fileExists(atPath: url.path) {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, values.fileSize == 0 else { return false }
            try FileManager.default.removeItem(at: url)
        }
        if let stagedPhoto {
            try stagedPhoto.deleteEmptySession(id, in: sessions)
            self.stagedPhoto = nil
        } else {
            try sessions.delete(id)
        }
        session = nil
        state = RecorderState()
        return true
    }

    /// Stops capture, stores the closing words and marks the session ended. It returns as soon as
    /// that is done: sorting what was said is the caller's background work. Safe to call twice.
    public func stop(cancelIfEmpty: Bool = false) async throws {
        if let stopping { return try await stopping.value }
        guard session != nil else { return }
        state.capturePhase = .saving
        // Break a cancellable wait in voice.start. Once it hands us a stream, drain it normally
        // so a first write that raced Cancel is never discarded.
        if cancelIfEmpty, eventTask == nil { startup?.cancel() }
        let task = Task {
            do {
                try await startup?.value
                try await finish(cancelIfEmpty: cancelIfEmpty)
            } catch {
                state.capturePhase = .failed
                throw error
            }
        }
        stopping = task
        try await task.value
    }

    private func finish(cancelIfEmpty: Bool) async throws {
        guard let row = session, let url = recordingURL else { return }
        var closeFailed = false
        do { try await voice.stop() } catch { closeFailed = true }
        await eventTask?.value
        // A write racing a tap on Cancel still belongs to the person.
        if cancelIfEmpty || writeFailed || closeFailed || emptyCapture, try discardEmptyAttempt(row.id, url: url) {
            if !cancelIfEmpty { throw SegmentPlayer.PlaybackError.noAudio }
            return
        }
        let duration = try verify(url)
        guard duration > 0 else { throw SegmentPlayer.PlaybackError.noAudio }
        // Allow for rounding and a codec frame at either end.
        let partial = writeFailed || closeFailed || state.lastWrittenMs > duration + 100
        let outcome: AudioOutcome = partial ? .partial : .complete
        let endedAt = now()
        try sessions.markEnded(row.id, at: endedAt, audioOutcome: outcome, durationMs: duration,
                               transcriptionUnavailable: state.transcriptionState != .ready)
        session?.endedAt = endedAt
        state.capturePhase = .saved(outcome)
        hooks.onStopped()
    }

    /// The arc's stage log, written whenever it changes so a crash keeps the story of the session.
    public func record(stageLog: String) throws {
        guard var row = session else { return }
        row.stageLog = stageLog
        try sessions.updateStageLog(row.id, stageLog)
        session = row
    }

    /// Polled by the live timer only. No transcript or per-buffer UI events are needed.
    public var capturedMs: Milliseconds {
        get async { await voice.capturedMs }
    }

    public func pause() async throws {
        guard state.capturePhase == .recording, stopping == nil else { return }
        try await voice.pause()
    }

    public func resume() async throws {
        guard state.isPaused || state.isInterrupted, stopping == nil else { return }
        try await voice.resume()
    }

    /// Cuts the turn that is playing, if any: the person asked for quiet. The voice reports its end, interrupted.
    public func interruptTurn(ifPlaying id: InterviewerTurnID? = nil) async {
        guard let row = session, row.endedAt == nil else { return }
        if let id, state.speakingTurn != id { return }
        await voice.interrupt()
    }

    /// Hands the turn to the voice. Its row is written when the voice reports that it started,
    /// so a turn dropped while paused leaves no row, and a crash mid-turn leaves one with no end.
    /// Returns false when the session has ended or the voice refused the turn.
    @discardableResult
    public func speak(_ draft: TurnDraft) async -> Bool {
        guard state.canSpeak, stopping == nil else { return false }
        let id = InterviewerTurnID()
        drafts[id] = draft
        let accepted = await voice.say(SpokenTurn(id: id, text: draft.text))
        if !accepted { drafts[id] = nil }
        return accepted
    }

    /// After a crash, the landing checks the original even if no transcript reached the store.
    public nonisolated static func recoverUnfinishedSessions(_ repo: SessionRepository, now: Date = .now) throws -> [Session] {
        try repo.endInterruptedRecordings(at: now)
    }

    private func handle(_ event: VoiceEvent) {
        switch event {
        case .firstWrite(let throughMs):
            state.lastWrittenMs = throughMs
            state.startedAt = now()
            if stopping == nil, state.capturePhase == .preparing { state.capturePhase = .recording }
        case .captureEnded(let throughMs):
            state.lastWrittenMs = throughMs
            emptyCapture = throughMs == 0
        case .transcriptionReady:
            if state.transcriptionState != .unavailable { state.transcriptionState = .ready }
        case .transcriptionUnavailable:
            state.transcriptionState = .unavailable
            state.partial = ""
        case .speechStarted:
            state.isSpeaking = true
        case .transcriptPartial(let text):
            state.partial = text
        case .transcriptFinal(let result):
            state.spoken = [state.spoken, result.text].filter { !$0.isEmpty }.joined(separator: " ")
            state.partial = ""
        case .userPaused:
            state.isSpeaking = false
        case .segmentClosed(let transcript):
            store(transcript)
            state.partial = ""
            state.spoken = ""
        case .interrupted:
            if stopping == nil, !state.isPaused { state.capturePhase = .interrupted }
            state.isSpeaking = false
        case .paused:
            if stopping == nil { state.capturePhase = .paused }
            state.isSpeaking = false
        case .resumed:
            // A short utterance abandoned on pause may never get a final. Only its
            // provisional words are stale. Keep finalized speech and accept late finals.
            state.partial = ""
            if stopping == nil { state.capturePhase = .recording }
        case .failed(let message):
            writeFailed = true
            if stopping == nil { state.capturePhase = .failed }
            state.error = message
        case .turnStarted(let id, let startMs):
            storeTurn(id, startMs: startMs)
        case .turnEnded(let id, let endMs, let interrupted):
            endTurn(id, endMs: endMs, interrupted: interrupted)
        case .heard:
            break   // the interviewer loop acts on commands; the recorder stores nothing for them
        }
        hooks.onVoiceEvent(event)
    }

    private func storeTurn(_ id: InterviewerTurnID, startMs: Milliseconds) {
        guard let session, let draft = drafts.removeValue(forKey: id) else { return }
        let turn = InterviewerTurn(id: id, sessionID: session.id, kind: draft.kind, source: draft.source, text: draft.text,
                                   startMs: startMs, endMs: nil, interrupted: false)
        do {
            try turns.insert(turn)
            state.turns.append(turn)
            state.speakingTurn = id
        } catch {
            state.error = "could not save a turn: \(error)"
        }
    }

    /// A turn cut before it started has no row: its end is ignored.
    private func endTurn(_ id: InterviewerTurnID, endMs: Milliseconds, interrupted: Bool) {
        drafts[id] = nil
        guard let index = state.turns.firstIndex(where: { $0.id == id }) else { return }
        do {
            try turns.end(id, atMs: endMs, interrupted: interrupted)
            state.turns[index].endMs = endMs
            state.turns[index].interrupted = interrupted
        } catch {
            state.error = "could not end a turn: \(error)"
        }
        if state.speakingTurn == id { state.speakingTurn = nil }
    }

    /// A segment with no words (noise, music) is not worth a row.
    private func store(_ transcript: SegmentTranscript) {
        guard let session, !transcript.words.isEmpty else { return }
        let segment = Segment(id: .init(), sessionID: session.id, index: state.segments.count,
                              startMs: transcript.range.start, endMs: transcript.range.end,
                              text: transcript.text, status: localOnly ? .localOnly : .pending)
        let words = transcript.words.enumerated().map { i, w in
            Word(segmentID: segment.id, index: i, text: w.text, startMs: w.range.start, endMs: w.range.end)
        }
        do {
            try sessions.insert(segment, words: words)
            state.segments.append(segment)
            hooks.onSegmentStored(segment.id)
        } catch {
            state.transcriptionState = .unavailable
            state.error = "Some of the transcript could not be saved."
        }
    }
}

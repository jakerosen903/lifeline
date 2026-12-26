import Foundation
import LifelineKit

/// The live session. Owns the recorder, the extraction queue, the card queue, the arc and, when
/// "Lifeline speaks" is on, the interviewer loop. Off, the session only listens: there is no loop and no turn.
/// A pause leaves the current question alone. Settle in still offers a wrap-up at the planned length.
@MainActor
@Observable
final class SessionViewModel: Identifiable {
    enum ViewMode: Hashable { case listen, review }

    let id = UUID()
    let kind: SessionKind
    private(set) var state = RecorderState()
    private(set) var transcriberStatus: TranscriberAvailability?
    private(set) var isStopping = false
    /// True once the arc ended; the screen then leaves for the landing.
    private(set) var landed = false
    private(set) var startError: String?
    private(set) var stopError: String?
    private(set) var extractionStatus: String?
    private(set) var cues: ListeningCues
    private(set) var elapsedMs: Milliseconds = 0
    private let opening: OpeningPrompt?
    private(set) var arc: SessionArc { didSet { snapshot.stage = arc.stage } }
    /// The question and the stage, as the interviewer's context reads them off the main actor.
    private let snapshot: SessionSnapshot
    /// The wrap-up banner (settle in only).
    private(set) var wrapUpOffered = false
    /// The fixed words shown once after a disclosure.
    private(set) var disclosure: String?
    /// True while the interviewer loop runs: the Quiet control shows only then.
    private(set) var interviewerRuns = false
    /// The loop's own quiet flag, by tap or by voice.
    private(set) var isQuiet = false
    var view: ViewMode = .listen
    var changing: Memory?
    /// The card queue and what a tap does to it, shared with the session detail and the timeline.
    let flow: CardFlow
    var cards: CardHandler { flow.handler }
    var cardQueue: CardQueue { flow.queue }

    let deps: Dependencies
    /// The page this session is about, if it started from one.
    let subject: SessionSubject?
    /// The photo this session is about, if it started from one. It stays on the session screen.
    let photo: Photo?
    private var recorder: SessionRecorder?
    private var queue: ExtractionQueue?
    /// Everything the interviewer loop hears, in order. Finished when the session ends.
    private var interviewer: AsyncStream<InterviewerInput>.Continuation?
    private var pendingInputs: AsyncStream<InterviewerInput>?
    private var captureStart: ContinuousClock.Instant?
    private var observation: Task<Void, Never>?
    private var cardObservation: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var interviewerObservation: Task<Void, Never>?

    init(deps: Dependencies, kind: SessionKind, subject: SessionSubject?, photo: Photo?, draft: StoryDraft) {
        self.deps = deps
        self.subject = subject
        self.photo = photo
        self.kind = kind
        flow = CardFlow(deps: deps)
        cues = ListeningCues(draft: draft, muted: (try? deps.promptLog.mutedIDs()) ?? [])
        let arc = SessionArc(kind: kind, config: deps.arcConfig, startedAt: .now)
        opening = draft.opening
        self.arc = arc
        snapshot = SessionSnapshot(opening: draft.opening?.modelText ?? "", stage: arc.stage)
    }

    var prompt: String { opening?.text ?? "Start wherever you like." }
    var hasOpening: Bool { opening != nil }

    func requestCue(_ need: ListeningCues.Need = .automatic) {
        guard isRecording, arc.stage == .open, view == .listen else { return }
        guard cues.canRequest(need) else { return }
        hideReflection()
        interviewer?.yield(.requestedCue)
        cues.request(need)
    }

    func showQuestion() {
        guard isRecording, arc.stage == .open, view == .listen else { return }
        guard cues.canShowOpening else { return }
        hideReflection()
        interviewer?.yield(.requestedCue)
        cues.showOpening()
    }

    func putAway() { cues.putAway() }

    var kindText: String {
        if photo != nil { return "a story about a photo" }
        return kind == .quick ? "a quick story" : "settling in"
    }
    var heavy: Bool { arc.heavy }
    var presentDanger: Bool { arc.presentDanger }
    var crisisLine: CrisisLine { FixedResponses.crisisLine() }

    var startedAt: Date { state.startedAt ?? .now }
    var recordingLabel: String {
        if startError != nil { return "Recording stopped" }
        if isStopping { return "Saving recording…" }
        switch state.capturePhase {
        case .preparing: return "Preparing microphone…"
        case .recording: return state.transcriptionState == .unavailable ? "Recording · Transcription unavailable" : "Recording"
        case .paused: return "Paused"
        case .interrupted: return "Interrupted · Recording paused"
        case .saving: return "Saving recording…"
        case .saved(.complete): return "Recording saved"
        case .saved(.partial): return "Only part of this recording was saved"
        case .failed: return "Recording stopped"
        }
    }
    var isRecording: Bool { state.capturePhase == .recording && !isStopping && startError == nil }
    var canCancel: Bool { state.startedAt == nil && !isStopping && startError == nil }
    var canFinish: Bool { !isStopping && state.startedAt != nil && (isRecording || isPaused) }
    var visibleCards: [Card] { cardQueue.cards }
    /// A reflection belongs to one pause. Keep it in the transcript when the moment has passed.
    private var hiddenReflection: InterviewerTurnID?
    var latestTurn: InterviewerTurn? {
        guard let turn = state.turns.last, turn.kind != .opening else { return nil }
        guard turn.kind == .reflection else { return turn }
        guard isRecording, !isQuiet, !cues.suppressed, !turn.interrupted, hiddenReflection != turn.id else { return nil }
        return turn
    }

    private func hideReflection() {
        if let turn = state.turns.last, turn.kind == .reflection { hiddenReflection = turn.id }
    }
    /// Screen-only cues and the preview are never part of the transcript.
    var transcript: [TranscriptItem] {
        TranscriptItem.merge(segments: state.segments, turns: state.turns.filter { $0.kind != .opening })
    }
    var isPaused: Bool { state.isPaused || state.isInterrupted }

    /// The recording label owns interruptions and unavailable speech. Never leave a stale download hint.
    var statusLine: String? {
        if startError != nil { return nil }
        if let error = state.error ?? stopError ?? cards.error { return error }
        if state.transcriptionState == .unavailable { return nil }
        if transcriberStatus == .needsDownload { return "Getting the speech model ready…" }
        if transcriberStatus == .unsupportedLocale { return "On-device transcription is not available for your language." }
        return extractionStatus
    }

    // MARK: - Lifecycle

    /// Starts the recorder. A failure is shown on the session screen, not thrown past it.
    func start(stagedPhoto: PhotoStoryDraft? = nil) async {
        let (statuses, statusContinuation) = AsyncStream<TranscriberAvailability>.makeStream()
        let sessionID = SessionID()
        let queue = deps.makeExtractionQueue(for: sessionID)
        // Read once: a change in Settings applies to the next session.
        let speaks = deps.speaks()
        let (inputs, interviewer) = AsyncStream<InterviewerInput>.makeStream()
        let recorder = deps.makeRecorder(speaks: speaks, onStatus: { status in statusContinuation.yield(status) }, queue: queue,
                                         interviewer: { interviewer.yield($0) })
        self.recorder = recorder
        self.queue = queue
        // Off: no loop reads the stream, so it is finished now and every yield to it is dropped.
        if speaks {
            self.interviewer = interviewer
            pendingInputs = inputs
        } else { interviewer.finish() }
        observation = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await s in recorder.states { await self?.apply(s) } }
                group.addTask { for await status in statuses { await self?.apply(status) } }
            }
        }
        if let queue {
            cardObservation = Task { [weak self] in
                for await event in queue.events { self?.apply(event) }
            }
        }
        do {
            // Rule: a session with a photo started from it; one with a subject, on a page; none, on a tab.
            try await recorder.start(id: sessionID, kind: kind, subject: subject?.entityID, subjectPhoto: photo?.id,
                                     startedFrom: photo != nil ? .photo : (subject == nil ? .tab : .page), stagedPhoto: stagedPhoto)
        } catch {
            startError = "Could not start recording: \(error.localizedDescription)"
            observation?.cancel()
            cardObservation?.cancel()
            interviewer.finish()
            self.interviewer = nil
            self.recorder = nil
        }
        // Successful commits have already moved the file. Earlier failures can leave the draft here.
        if let stagedPhoto { await deps.photos.discardStory(stagedPhoto) }
    }

    /// Start the clock on the first confirmed write, and the voice only when it can hear an interruption.
    private func startWhenReady() {
        guard !isStopping, state.capturePhase == .recording, let sessionID = state.sessionID, let recorder else { return }
        if captureStart == nil {
            captureStart = .now
            arc = SessionArc(kind: kind, config: deps.arcConfig, startedAt: startedAt)
            persistLog()
            if let opening { try? deps.promptLog.record(promptID: opening.id, session: sessionID) }
            elapsedMs = state.lastWrittenMs
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, self != nil else { return }
                    let ms = await recorder.capturedMs
                    guard !Task.isCancelled else { return }
                    self?.elapsedMs = ms
                    self?.tick()
                }
            }
        }
        if state.canSpeak, let inputs = pendingInputs, let captureStart {
            pendingInputs = nil
            startInterviewer(inputs: inputs, recorder: recorder, session: sessionID, captureStart: captureStart)
        }
    }

    /// The loop hears the session's inputs in order, and the Quiet control follows its state.
    private func startInterviewer(inputs: AsyncStream<InterviewerInput>, recorder: SessionRecorder, session: SessionID,
                                  captureStart: ContinuousClock.Instant) {
        // Without a service only the arc’s fixed answers can be spoken.
        let loop = InterviewerLoop(kind: kind, config: deps.arcConfig,
                                   service: deps.interviewer,
                                   context: deps.makeInterviewerContext(for: session, snapshot: snapshot),
                                   speak: { await recorder.speak($0) },
                                   cut: { await recorder.interruptTurn() },
                                   now: { ContinuousClock.now - captureStart },
                                   sleep: { try? await Task.sleep(for: $0) },
                                   // Every line starts "[interviewer]"; the device run reads them from the console.
                                   log: { print($0) })
        // Ends once the stream is finished at the end of the session and its last inputs are delivered.
        Task { [weak self] in
            for await input in inputs {
                await input.deliver(to: loop)
                if case .voice(.heard(.keepGoing)) = input { self?.heardKeepGoing() }
            }
        }
        interviewerObservation = Task { [weak self] in
            for await state in loop.states {
                self?.isQuiet = state.isQuiet
                if state.isQuiet { self?.hideReflection() }
                if state.suppressesCues { self?.cues.suppress() }
            }
        }
        interviewerRuns = true
    }

    /// Finish: stops capture, writes the row, returns at once. Sorting carries on behind the landing.
    func finish(cancelIfEmpty: Bool = false) async {
        guard let recorder, !isStopping else { return }
        isStopping = true
        cues.suppress()
        if captureStart != nil { apply(arc.apply(.finish, now: .now)) }
        ticker?.cancel()
        interviewerObservation?.cancel()
        interviewerRuns = false
        do { try await recorder.stop(cancelIfEmpty: cancelIfEmpty) }
        catch {
            startError = "We couldn’t verify this recording. Close this screen and reopen Lifeline to check for recoverable audio."
        }
        // The loop heard `ended` with the effect above; no voice event follows the stop.
        interviewer?.finish()
        if captureStart != nil { persistLog() }
        await queue?.finish()
        observation?.cancel()
        cardObservation?.cancel()
        state = await recorder.state
        landed = startError == nil
    }

    func pause() async {
        guard let recorder else { return }
        stopError = nil
        cues.putAway()
        do {
            try await recorder.pause()
            elapsedMs = await recorder.capturedMs
        } catch { stopError = error.localizedDescription }
    }

    func resume() async {
        guard let recorder else { return }
        stopError = nil
        do { try await recorder.resume() } catch { stopError = error.localizedDescription }
    }

    func keepGoing() {
        wrapUpOffered = false
        apply(arc.apply(.keepGoing, now: .now))
        interviewer?.yield(.keepGoing)
    }

    /// "Keep going" by voice counts only while the wrap-up is offered, as the banner's button does.
    private func heardKeepGoing() {
        guard wrapUpOffered, !isStopping else { return }
        keepGoing()
    }

    /// The Quiet control: "Quiet" makes the interviewer quiet for the session and cuts the turn playing,
    /// of any kind, as "shh" does. Resume voice allows responses again. Quiet goes on the ordered stream before
    /// the cut, so the loop is quiet before the turn's end reaches it.
    func toggleQuiet() {
        let quiet = !isQuiet
        interviewer?.yield(.quiet(quiet))
        guard quiet, let recorder else { return }
        Task { await recorder.interruptTurn() }
    }

    func dismissDisclosure() { disclosure = nil }

    // MARK: - Cards

    /// Every memory action first closes the open kept card, as if "Done" was tapped (CardFlow).
    func accept(_ card: Card) { _ = flow.accept(card) }
    func change(_ card: Card) {
        if let memory = flow.change(card) { changing = memory }
    }
    func dismiss(_ card: Card) { _ = flow.dismiss(card) }
    func undo() { _ = flow.undo() }
    func undoMerge() { _ = flow.undoMerge() }
    func undoKeptClose() { _ = flow.undoKeptClose() }
    /// "Same story": the card joins an earlier memory; its follow-ups follow as if it were kept.
    func sameStory(_ card: Card, into targets: [MemoryID]) { _ = flow.sameStory(card, into: targets) }
    func resolve(_ card: Card, _ choice: MentionChoice) { _ = flow.resolve(card, choice) }

    // MARK: - Kept cards

    /// A hint, thing, place or idea chip: accepted as heard or as the type chosen. Never leaves
    /// the session for the entity's page.
    func followUp(_ kept: KeptCard, _ card: Card, as type: EntityType?) { _ = flow.followUp(kept, card, as: type) }
    /// A person chip answered in its "Who's this?" sheet.
    func resolveFollowUp(_ kept: KeptCard, _ card: Card, _ choice: MentionChoice) { _ = flow.resolveFollowUp(kept, card, choice) }
    /// "Not any of these" on an entity chip.
    func declineFollowUp(_ kept: KeptCard, _ card: Card) { _ = flow.declineFollowUp(kept, card) }
    /// "Done": unanswered hints and entities are dismissed, unanswered people wait in People.
    func keptDone(_ kept: KeptCard) { flow.keptDone(kept) }

    // MARK: - The arc

    private func tick() {
        guard !isStopping else { return }
        apply(arc.apply(.tick(elapsed: .seconds(Date.now.timeIntervalSince(startedAt))), now: .now))
    }

    private func apply(_ effect: ArcEffect?) {
        persistLog()
        if arc.stage != .open { cues.suppress() }
        if let effect { interviewer?.yield(.arc(effect, stage: arc.stage)) }
        switch effect {
        case .offerWrapUp:
            wrapUpOffered = true
        case .showDisclosureCard:
            disclosure = (try? FixedResponses.disclosure()) ?? ""
        case .land:
            if !isStopping { Task { await finish() } }
        case nil:
            break
        }
    }

    private var lastPersistedLogCount = 0
    private func persistLog() {
        guard arc.log.count != lastPersistedLogCount, let recorder, let json = try? SessionArc.encode(arc.log) else { return }
        lastPersistedLogCount = arc.log.count
        Task { try? await recorder.record(stageLog: json) }
    }

    // MARK: - Events

    private func apply(_ s: RecorderState) {
        // A correction can arrive after the segment closes, without another speech start.
        let priorBytes = state.spoken.utf8.count
        state = s
        let declined = cues.hasDeclined
        cues.observe(s)
        if !declined, cues.hasDeclined { interviewer?.yield(.declinedTopic) }
        if s.capturePhase != .recording || s.isSpeaking || !s.partial.isEmpty {
            hideReflection()
        } else if s.spoken.utf8.count > priorBytes, let turn = s.turns.last, turn.kind == .reflection {
            // Live finals can include the app's own words until the segment is saved.
            let words = String(decoding: s.spoken.utf8.dropFirst(priorBytes), as: UTF8.self)
            if s.speakingTurn != turn.id || EchoFilter.nonMatchingCount(words, turnText: turn.text) > 0 {
                hideReflection()
            }
        }
        if s.capturePhase == .failed, s.error != nil, !isStopping {
            Task { await finish() }
        }
        if s.transcriptionState == .unavailable {
            // Invalidate language even if the recorder published its state before the voice hook.
            // Keep consuming late safety results until Finish so they can still hide screen cues.
            pendingInputs = nil
            interviewer?.yield(.voice(.transcriptionUnavailable))
            interviewer?.finish()
            interviewer = nil
            interviewerRuns = false
        }
        startWhenReady()
    }

    private func apply(_ status: TranscriberAvailability) { transcriberStatus = status }

    private func apply(_ event: ExtractionEvent) {
        flow.apply(event)
        switch event {
        case .failed(_, let error):
            switch error {
            case .noKey: extractionStatus = nil
            case .unauthorized: extractionStatus = "The key in Settings was not accepted"
            case .network, .server, .rateLimited: extractionStatus = "Not sorting right now"
            default: break
            }
        case .candidates(_, let segment):
            extractionStatus = nil
            // After the segment's flags, which the queue reports first: a success with none means clean flags.
            interviewer?.yield(.extracted(segment))
        case .flags(let flags, let segment):
            if flags.wantsToChangeSubject { cues.suppress() }
            interviewer?.yield(.flags(flags, segment: segment))
            apply(arc.apply(.flags(flags), now: .now))
        case .skipped:
            break
        }
    }
}

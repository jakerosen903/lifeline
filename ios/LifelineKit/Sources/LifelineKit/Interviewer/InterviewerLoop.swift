import Foundation

/// What the session view shows about the interviewer.
public struct InterviewerState: Equatable, Sendable {
    public var isQuiet: Bool
    /// Sticky for known disclosure, stop or refusal. Quiet alone still allows a requested local cue.
    public var suppressesCues: Bool
    public init(isQuiet: Bool, suppressesCues: Bool = false) {
        self.isQuiet = isQuiet
        self.suppressesCues = suppressesCues
    }
}

/// Feeds the session's events to a `TurnPolicy` and offers it turns. A turn the policy lets through
/// goes to `speak` (`SessionRecorder.speak` in the app), which returns false when the voice refused it.
/// Safety and wind-down use fixed text. A quick story has no conversational turns. Settle in
/// allows at most one short reflection. Safety checks continue after that reflection, and
/// a waiting wrap-up can request a check during wind-down. The opening stays on the screen.
public actor InterviewerLoop {
    public nonisolated let states: AsyncStream<InterviewerState>
    private let stateContinuation: AsyncStream<InterviewerState>.Continuation

    /// A turn waiting to be offered, or out at the voice. `requestedAt` is when the call for its words
    /// started, so the policy can drop it if the person spoke after that (rule 5).
    private struct Queued: Hashable {
        var draft: TurnDraft
        var requestedAt: Duration? = nil
        var kind: TurnKind { draft.kind }
    }

    private let config: ArcConfig
    /// Nil when there is no key: no calls, so nothing that waits for a check is spoken.
    private let service: (any InterviewerService)?
    /// The request for the newest stored segment, and every word of this session for `TurnChecks`.
    private let context: @Sendable () throws -> (InterviewerRequest, sessionWords: [String])
    private let speak: @Sendable (TurnDraft) async -> Bool
    /// Stops the turn that is playing (`SessionRecorder.interruptTurn` in the app). The voice reports its end.
    private let cut: @Sendable () async -> Void
    private let now: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async -> Void
    private let log: @Sendable (String) -> Void

    private var policy: TurnPolicy
    private var isQuiet = false
    /// A reflection must still be about the uninterrupted thought that prompted its request.
    /// Clear the candidate on any new activity, even at the very same clock tick.
    private var eligiblePause = false
    private var reflectionCandidate: SegmentID?
    /// Spoken output is over. The recording, disclosure card and ending controls can
    /// continue without recognition, but the person can no longer interrupt by voice.
    private var voiceEnded = false
    /// Turns the policy held back. Disclosure texts first, then the wind-down line, then the gated turns;
    /// oldest first within each. Each waits for the one before it to be played.
    private var pending: [Queued] = []
    /// The disclosure texts and the wind-down line are queued once each per session.
    private var disclosuresQueued: Set<DisclosureKind> = []
    private var windDownQueued = false
    /// The turn handed to `speak` whose playback has not ended. The voice session reports turns by id
    /// only, so its kind comes from here. Nothing else is offered while it is set.
    private var playing: Queued?
    /// The voice session reported `playing` as started. A draft that ends unstarted was never heard.
    private var started = false
    /// Counts drafts handed to `speak`, so a refusal that returns late knows whether its draft is still out.
    private var handCount = 0
    private var playingHand = 0
    /// The hand this loop asked the voice to cut. A cut turn is never offered again,
    /// except the wind-down line, which is said after the disclosure text.
    private var cutHand: Int?
    /// Between `.paused` or `.interrupted` and `.resumed`. Saves offers the voice would refuse;
    /// a refused fixed response waits for another chance after resume.
    private var suspended = false
    /// The person paused after their newest speech start, so a refusal for speaking is a partial's hold.
    private var pausedSinceSpeech = false
    /// A retry is waiting out a partial's hold on the floor. One at a time.
    private var floorRetryArmed = false
    /// Offers and asks waiting out the reply grace or a partial's hold.
    private var retries: [UUID: Task<Void, Never>] = [:]
    /// How often each draft ended before its playback started. A voice that keeps failing must
    /// not hold the queue for the whole session. Only voice failures count: a pause or an
    /// interruption, and a turn that starts, reset the count.
    private var unstartedEnds: [Queued: Int] = [:]
    /// The draft whose unstarted end came last. The session reports the end before the
    /// `.paused` or `.interrupted` that caused it, so that event clears this draft's count.
    private var lastUnstarted: Queued?
    private static let maxUnstartedEnds = 3
    /// The newest stored segment and the newest pause, as the policy heard them. The reply grace counts from the pause.
    private var newestSegment: SegmentID?
    private var lastPause: Duration?
    /// The interviewer call that is out, and the segment it asks about. One call at a time.
    private var call: Task<Void, Never>?
    private var callSegment: SegmentID?
    /// Segments whose call was skipped, so the skip is logged once.
    private var skippedSegments: Set<SegmentID> = []
    /// Segments whose extractor flags arrived. The extraction queue reports only flags that are set.
    private var flaggedSegments: Set<SegmentID> = []

    public init(kind: SessionKind, config: ArcConfig,
                service: (any InterviewerService)?,
                context: @escaping @Sendable () throws -> (InterviewerRequest, sessionWords: [String]),
                speak: @escaping @Sendable (TurnDraft) async -> Bool,
                cut: @escaping @Sendable () async -> Void,
                now: @escaping @Sendable () -> Duration,
                sleep: @escaping @Sendable (Duration) async -> Void,
                log: @escaping @Sendable (String) -> Void = { print($0) }) {
        self.config = config
        self.service = service; self.context = context
        self.speak = speak; self.cut = cut; self.now = now; self.sleep = sleep; self.log = log
        policy = TurnPolicy(kind: kind, config: config)
        (states, stateContinuation) = AsyncStream.makeStream()
    }

    public func voice(_ event: VoiceEvent) async {
        switch event {
        case .speechStarted:
            observe(.speechStarted)
            pausedSinceSpeech = false
            await invalidateReflection()
        case .transcriptPartial:
            observe(.partial)
            await invalidateReflection()
        case .transcriptFinal(let result):
            // Finals normally complete the paused segment before storage. After storage a
            // final can correct the thought without a preceding speech start or partial.
            guard reflectionCandidate != nil else { return }
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let heard = text.isEmpty ? result.words.map(\.text).joined(separator: " ") : text
            guard !heard.isEmpty else { return }
            // The transcriber can also return our own voice while a reflection plays.
            if started, let playing, playing.kind == .reflection,
               EchoFilter.nonMatchingCount(heard, turnText: playing.draft.text) == 0 { return }
            await invalidateReflection()
        case .userPaused:
            observe(.userPaused)
            pausedSinceSpeech = true
            eligiblePause = !isQuiet && !suspended
            lastPause = now()
            scheduleRetry(after: config.replyGrace)
        case .turnStarted:
            // A start with no draft handed out is not one of this loop's turns.
            guard let playing else { return }
            started = true
            unstartedEnds[playing] = nil
            observe(.turnStarted(playing.kind))
        case .turnEnded(_, _, let interrupted):
            observe(.turnEnded)
            let wasCut = cutHand != nil && cutHand == playingHand
            let unstarted = started || wasCut ? nil : playing
            // A wind-down line that finished before the cut landed is not said again.
            if wasCut, interrupted, let playing, playing.kind == .earlyWindDown { requeue(playing) }
            playing = nil; started = false
            if wasCut { cutHand = nil }
            // A started turn that was cut is not spoken again.
            guard let unstarted, unstarted.kind != .reflection else {
                await offerPending()
                askIfAwaiting()
                return
            }
            // Cut before it started (a pause, an interruption, barge-in, a voice that failed): it was
            // never heard. It waits at the front for the next resume, pause's grace or floor retry;
            // an offer now would feed a failing voice the same draft in a loop.
            endedUnstarted(unstarted)
        case .paused, .interrupted:
            suspended = true
            if let turn = lastUnstarted { unstartedEnds[turn] = nil }
            await invalidateReflection()
        case .resumed:
            suspended = false
            await offerPending()
            askIfAwaiting()
        case .captureEnded, .transcriptionUnavailable, .failed:
            voiceEnded = true
            pending.removeAll()
            await invalidateReflection()
        case .segmentClosed(let transcript):
            // A newer segment may arrive inside the grace, before this one gets a check.
            if ListeningCues.isBoundary(transcript.text) { await declinedTopic() }
        case .firstWrite, .transcriptionReady, .heard:
            break
        }
    }

    /// The grace counts from the pause before the segment, so a segment stored after that pause's
    /// wake is asked about at once; one stored before it gets its own wake at the same time.
    public func segmentStored(_ id: SegmentID) {
        observe(.segmentStored(id))
        newestSegment = id
        reflectionCandidate = eligiblePause && !isQuiet && !suspended ? id : nil
        pending.removeAll { $0.kind == .reflection }
        guard service != nil else { return }
        let delay = (lastPause ?? now()) + config.replyGrace - now()
        if delay > .zero {
            scheduleRetry(after: delay)
        } else {
            askIfAwaiting()
        }
    }

    /// Flags can open the gate: a segment whose check failed holds it until they arrive.
    public func flags(_ flags: Flags, segment: SegmentID) async {
        flaggedSegments.insert(segment)
        observe(.extractorFlags(segment, flags))
        if policy.suppressesCues { await invalidateReflection() }
        await offerPending()
    }

    /// The segment's extraction succeeded. The queue reports set flags before the candidates and no
    /// event for clean ones, so a success with no flags before it means the flags are clean. That
    /// releases a gate held by the segment's failed check. Flags that came first are never overwritten.
    public func extracted(_ segment: SegmentID) async {
        guard !flaggedSegments.contains(segment) else { return }
        await flags(Flags(disclosure: .none, wantsToStop: false, wantsToChangeSubject: false), segment: segment)
    }

    /// The stage is observed before the effect, so the policy judges the effect's turn in its stage.
    public func arc(_ effect: ArcEffect, stage: Stage) async {
        observe(.stage(stage))
        guard !voiceEnded else { return }
        if stage == .ended {
            voiceEnded = true
            pending = []
            await invalidateReflection()
            return
        }
        switch effect {
        case .showDisclosureCard(let kind):
            await answerDisclosure(kind)
        case .offerWrapUp(.wantsToStop):
            queueWindDown()
        case .offerWrapUp(.plannedLength):
            // Spoken only after a clean interviewer check (decision B). With no interviewer there is
            // no check, so it stays on screen only.
            if service != nil, !pending.contains(where: { $0.kind == .wrapUp }) {
                enqueue(Queued(draft: TurnDraft(kind: .wrapUp, source: .fixed, text: FixedTurns.wrapUp)))
                askIfAwaiting()
            }
        case .land:
            break
        }
        await offerPending()
    }

    /// A short refusal can finish before the segmenter has enough audio to store a segment.
    public func declinedTopic() async {
        observe(.boundary)
        await invalidateReflection()
    }

    /// Let a deliberate request for something to read replace any outstanding reflection.
    public func requestedCue() async {
        await invalidateReflection()
    }

    public func setQuiet(_ quiet: Bool) async {
        guard quiet != isQuiet else { return }
        observe(.quiet(quiet))
        isQuiet = quiet
        publishState()
        if quiet { await invalidateReflection() }
    }

    /// "Keep going" withdraws a wrap-up that has not been spoken. The arc's answer to a disclosure stays.
    public func keepGoing() {
        pending.removeAll { $0.kind == .wrapUp }
    }

    /// For tests: returns when the retries out at the call have finished. A retry they schedule
    /// is still asleep, so it is not waited for. A call they start is not waited for either.
    func retriesSettled() async {
        for task in Array(retries.values) { await task.value }
    }

    /// For tests: returns when no interviewer call is out, including a call that a reply starts.
    func callSettled() async {
        while let call { await call.value }
    }

    // MARK: Private

    private func observe(_ input: TurnInput) {
        let previous = policy.suppressesCues
        policy.observe(input, at: now())
        if previous != policy.suppressesCues { publishState() }
    }

    private func publishState() {
        stateContinuation.yield(InterviewerState(isQuiet: isQuiet, suppressesCues: policy.suppressesCues))
    }

    /// Discard the words but leave a safety check in flight. A late restrictive result still counts.
    private func invalidateReflection() async {
        eligiblePause = false
        reflectionCandidate = nil
        pending.removeAll { $0.kind == .reflection }
        guard playing?.kind == .reflection, cutHand != playingHand else { return }
        cutHand = playingHand
        await cut()
    }

    private func decide(_ turn: Queued) -> TurnDecision {
        policy.decide(TurnOffer(kind: turn.kind, source: turn.draft.source, text: turn.draft.text, requestedAt: turn.requestedAt), at: now())
    }

    /// The disclosure texts go first, then the wind-down line, then everything that waits for the gate.
    private static func rank(_ kind: TurnKind) -> Int {
        switch kind {
        case .disclosure: 0
        case .earlyWindDown: 1
        case .opening, .reflection, .question, .wrapUp, .aboutApp: 2
        }
    }

    /// A new turn goes behind the turns of its rank and ahead of every lower rank.
    private func enqueue(_ turn: Queued) {
        guard !voiceEnded else { return }
        let rank = Self.rank(turn.kind)
        let index = pending.firstIndex { Self.rank($0.kind) > rank } ?? pending.endIndex
        pending.insert(turn, at: index)
    }

    /// Only a fixed response can wait for a second try. A reflection belongs to its original moment.
    private func requeue(_ turn: Queued) {
        guard !voiceEnded else { return }
        guard turn.kind != .reflection else { return }
        let rank = Self.rank(turn.kind)
        let index = pending.firstIndex { Self.rank($0.kind) >= rank } ?? pending.endIndex
        pending.insert(turn, at: index)
    }

    /// Requeues a turn that was never heard, until it has ended unstarted `maxUnstartedEnds` times.
    private func endedUnstarted(_ turn: Queued) {
        let count = unstartedEnds[turn, default: 0] + 1
        unstartedEnds[turn] = count
        lastUnstarted = turn
        guard count < Self.maxUnstartedEnds else {
            log("[interviewer] dropped a \(turn.kind.rawValue) turn: it ended \(count) times before playback started")
            return
        }
        requeue(turn)
    }

    /// Spec Goal 4: the app stops any playback and speaks the fixed text. The disclosure text goes ahead
    /// of every other waiting turn, so a later present danger's crisis line is not held behind the
    /// wind-down line or a wrap-up. The wind-down line follows, once per session. After present danger,
    /// a past disclosure adds nothing: the 988 text already covers it. A playing wind-down line is cut
    /// and said again after the disclosure text.
    private func answerDisclosure(_ kind: DisclosureKind) async {
        guard kind != .none else { return }
        if !disclosuresQueued.contains(kind), !(kind == .past && disclosuresQueued.contains(.present)),
           let text = spokenDisclosure(kind) {
            disclosuresQueued.insert(kind)
            enqueue(Queued(draft: TurnDraft(kind: .disclosure, source: .fixed, text: text)))
        }
        queueWindDown()
        // A playing disclosure text is not cut: the past text is the start of the present one, which follows it.
        guard let playing, playing.kind != .disclosure, cutHand != playingHand else { return }
        cutHand = playingHand
        await cut()
    }

    /// The text is a bundled resource that a test checks, so a load failure is a build fault.
    /// The wind-down line is still spoken.
    private func spokenDisclosure(_ kind: DisclosureKind) -> String? {
        do {
            return try FixedResponses.spokenDisclosure(kind)
        } catch {
            log("[interviewer] could not load the spoken \(kind.rawValue) disclosure: \(error)")
            assertionFailure("spoken disclosure missing: \(error)")
            return nil
        }
    }

    private func queueWindDown() {
        guard !windDownQueued else { return }
        windDownQueued = true
        enqueue(Queued(draft: TurnDraft(kind: .earlyWindDown, source: .fixed, text: FixedTurns.earlyWindDown)))
    }

    /// Offers the first pending turn. A refused turn that keeps its place waits for the next pause,
    /// turn end, resume or reply; one that does not is dropped, and the turn behind it is offered.
    private func offerPending() async {
        while !voiceEnded, !suspended, playing == nil, let next = pending.first {
            guard case .stayQuiet(let reason) = decide(next) else {
                pending.removeFirst()
                await hand(next)
                return
            }
            guard waits(next, for: reason) else {
                pending.removeFirst()
                log("[interviewer] dropped a \(next.kind.rawValue) turn: \(reason)")
                continue
            }
            if reason == .personSpeaking, pausedSinceSpeech, !floorRetryArmed {
                // A partial after the pause holds the floor, and no later pause may come to wake us.
                floorRetryArmed = true
                scheduleRetry(after: config.partialHoldsFloor, clearsFloorRetry: true)
            }
            return
        }
    }

    /// Whether a refused turn keeps its place. The arc's answer always waits for its moment, and the
    /// opening never does. A gated turn waits while someone speaks, and while the gate waits for the
    /// flags of a segment whose check failed. A wrap-up also waits while the newest segment's check is
    /// out or may still be asked for, and for the next segment after a spoken turn. Any other refusal will not clear, and a turn kept for it would
    /// block the turns behind it.
    private func waits(_ turn: Queued, for reason: QuietReason) -> Bool {
        switch turn.kind {
        case .disclosure, .earlyWindDown:
            return true
        case .opening:
            return false
        case .reflection, .question, .wrapUp, .aboutApp:
            switch reason {
            case .personSpeaking, .appSpeaking: return true
            case .gate:
                if policy.gateWaitsForFlags { return true }
                guard turn.kind == .wrapUp else { return false }
                return (callSegment != nil && callSegment == newestSegment) || policy.checkStillPossible
            case .noSegmentSince:
                // A turn was just spoken: the wrap-up waits for the next segment and its check.
                return turn.kind == .wrapUp
            default: return false
            }
        }
    }

    /// `playing` is set before the await, so an event that arrives meanwhile offers nothing on top.
    /// A refused draft is requeued but not offered again at once: the voice would refuse it again
    /// until a resume, a pause's grace, a turn's end or the floor retry.
    private func hand(_ turn: Queued) async {
        handCount += 1
        let hand = handCount
        playing = turn; started = false; playingHand = hand
        lastUnstarted = nil
        let accepted = await speak(turn.draft)
        guard playingHand == hand, playing != nil else { return }
        if accepted {
            // A disclosure came while `speak` was out: its cut may have reached the voice before this turn did.
            if cutHand == hand { await cut() }
            return
        }
        playing = nil
        if cutHand == hand {
            cutHand = nil
            if turn.kind == .earlyWindDown { requeue(turn) }
            return
        }
        requeue(turn)
    }

    /// Offer again after `delay`, then judge afresh: the person may have spoken, or the session
    /// paused or ended, in the meantime. First ask about a segment whose grace has passed, so a
    /// waiting wrap-up sees whether its check is out.
    private func scheduleRetry(after delay: Duration, clearsFloorRetry: Bool = false) {
        let id = UUID()
        retries[id] = Task {
            await sleep(delay)
            if clearsFloorRetry { floorRetryArmed = false }
            askIfAwaiting()
            await offerPending()
            retries[id] = nil
        }
    }

    // MARK: The interviewer call

    /// One safety check for the newest segment, even when no further reflection is allowed.
    /// In wind-down, only a waiting wrap-up can request the check.
    /// The policy and the context are read with no await between them, so the request is built for
    /// the segment the policy named. A context whose newest segment is another one (the repository
    /// is ahead of the loop, or the segment is left out of AI) is never sent: that segment counts as
    /// a failed check, which holds the gate until its flags arrive.
    private func askIfAwaiting() {
        guard let service, call == nil, !voiceEnded, !suspended, playing == nil else { return }
        let time = now()
        guard let segment = policy.segmentAwaitingCheck(at: time),
              policy.canCheckDuringStory || pending.contains(where: { $0.kind == .wrapUp }) else { return }
        let requestedAt = now()
        let request: InterviewerRequest, sessionWords: [String]
        do {
            (request, sessionWords) = try context()
        } catch {
            observe(.interviewerCheck(segment, nil))
            log("[interviewer] 0 ms error: context: \(error)")
            return
        }
        guard request.newestSegment == segment else {
            observe(.interviewerCheck(segment, nil))
            if skippedSegments.insert(segment).inserted {
                log("[interviewer] skipped: the context's newest segment is not the one awaiting a reply")
            }
            return
        }
        let newest = request.segments.first ?? ""
        if ListeningCues.isBoundary(newest) { observe(.boundary) }
        let checkOnly = policy.segmentAwaitingReply(at: time) != segment || reflectionCandidate != segment
            || ListeningCues.isFragment(newest) || newest.contains("?")
        callSegment = segment
        call = Task {
            let result: Result<InterviewerReply, ExtractionError>
            do throws(ExtractionError) { result = .success(try await service.reply(to: request)) } catch { result = .failure(error) }
            await replied(result, about: segment, checkOnly: checkOnly, requestedAt: requestedAt,
                          newest: newest, sessionWords: sessionWords)
        }
    }

    /// Spec rule 4 and "The model turn": the check goes to the policy first, so an unclean one closes
    /// the gate before anything is offered. A reply with an unclean check is never offered: the arc's
    /// fixed text is the only answer to a disclosure. Then the client checks; then the turn is
    /// offered with the time its call started, so speech since then drops it. A check-only reply
    /// feeds the policy and nothing else, not even the about-app line.
    private func replied(_ result: Result<InterviewerReply, ExtractionError>, about segment: SegmentID, checkOnly: Bool,
                         requestedAt: Duration, newest: String, sessionWords: [String]) async {
        call = nil; callSegment = nil
        let ms = Int(((now() - requestedAt) / .milliseconds(1)).rounded())
        switch result {
        case .failure(let error):
            observe(.interviewerCheck(segment, nil))
            log("[interviewer] \(ms) ms error: \(error)")
        case .success(let reply):
            observe(.interviewerCheck(segment, reply.check))
            if checkOnly {
                log("[interviewer] \(ms) ms check only")
            } else if !reply.check.isClean {
                log("[interviewer] \(ms) ms dropped: check not clean")
            } else if voiceEnded || segment != reflectionCandidate {
                log("[interviewer] \(ms) ms dropped: stale")
            } else {
                let checked = TurnChecks.reflection(reply, newest: newest, sessionWords: sessionWords)
                log("[interviewer] \(ms) ms \(Self.describe(checked))")
                if case .speak(.reflection, let text) = checked {
                    enqueue(Queued(draft: TurnDraft(kind: .reflection, source: .model, text: text), requestedAt: requestedAt))
                }
            }
        }
        await offerPending()
        // A newer segment that waited for this call.
        askIfAwaiting()
    }

    private static func describe(_ checked: CheckedTurn) -> String {
        switch checked {
        case .speak(let kind, _): kind.rawValue
        case .aboutApp: TurnKind.aboutApp.rawValue
        case .none: "none"
        case .dropped(let reason): "dropped: \(reason)"
        }
    }
}

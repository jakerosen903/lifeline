import Foundation

/// The safety part of the interviewer's own call for a segment: the same two questions the extractor's
/// flags answer, asked before the app may speak about it.
public struct SafetyCheck: Equatable, Sendable {
    public var disclosure: DisclosureKind
    public var wantsToStop: Bool

    public init(disclosure: DisclosureKind, wantsToStop: Bool) {
        self.disclosure = disclosure; self.wantsToStop = wantsToStop
    }

    public var isClean: Bool { disclosure == .none && !wantsToStop }
}

/// What the policy hears. A nil check means the interviewer call failed, or the segment was never asked about.
public enum TurnInput: Equatable, Sendable {
    case speechStarted, partial, userPaused
    /// An explicit request to leave a subject alone. Keep the fixed safety and landing paths available.
    case boundary
    /// Only segments that keep words of the person's; a segment emptied of the app's words is never stored.
    case segmentStored(SegmentID)
    case interviewerCheck(SegmentID, SafetyCheck?)
    case extractorFlags(SegmentID, Flags)
    case stage(Stage)
    case quiet(Bool)
    /// The app's own playback.
    case turnStarted(TurnKind), turnEnded
}

/// A turn the app wants to speak. `requestedAt` is when its words were asked for, for turns that wait on a call.
public struct TurnOffer: Equatable, Sendable {
    public var kind: TurnKind
    public var source: TurnSource
    public var text: String
    public var requestedAt: Duration?

    public init(kind: TurnKind, source: TurnSource, text: String, requestedAt: Duration? = nil) {
        self.kind = kind; self.source = source; self.text = text; self.requestedAt = requestedAt
    }
}

public enum QuietReason: Equatable, Sendable {
    case personSpeaking, appSpeaking, heavy, quiet, gate, stale, noSegmentSince, questionTooSoon, windDown, quickStory, openingTooLate
    case screenOnly, reflectionLimit, boundary
}

public enum TurnDecision: Equatable, Sendable {
    case speak
    case stayQuiet(QuietReason)
}

/// Spec M8 "Turn policy": events and a clock in, one decision out. Silence is the default; every rule
/// can only hold a turn back. Pure: `at` is the time since the session started.
public struct TurnPolicy: Equatable, Sendable {
    public let kind: SessionKind
    public let config: ArcConfig

    private enum CheckResult: Equatable, Sendable { case failed, returned(SafetyCheck) }

    private var speechOpen = false
    private var lastSpeechStart: Duration?
    private var lastPartial: Duration?
    private var lastPause: Duration?
    private var appSpeaking = false
    private var newestSegment: SegmentID?
    /// The pause that closed the newest segment: the reply grace counts from it.
    private var newestSegmentPause: Duration?
    private var checks: [SegmentID: CheckResult] = [:]
    private var flags: [SegmentID: Flags] = [:]
    /// Rule 2: the extractor flagged a disclosure or a wish to stop on some segment.
    private var heavy = false
    private var declined = false
    private var reflected = false

    /// A failed or missing check blocks generated language. A known boundary also hides authored cues.
    var suppressesCues: Bool { heavy || uncleanCheck || declined }
    var canCheckDuringStory: Bool { stage == .open }

    /// Rule 4: an interviewer check on some segment was not clean.
    private var uncleanCheck = false
    /// Rule 4, "a failed or missing check is not clean": segments whose interviewer check failed and whose
    /// extractor flags have not arrived. They hold the gate shut; their flags release it or latch it.
    private var uncheckedSegments: Set<SegmentID> = []
    private var stage: Stage = .open
    private var quiet = false
    /// The last two spoken turns, newest last. Rule 7.
    private var recentTurns: [TurnKind] = []
    /// True before the first turn, so the opening needs no segment. Rule 6.
    private var segmentSinceLastTurn = true

    public init(kind: SessionKind, config: ArcConfig) {
        self.kind = kind; self.config = config
    }

    public mutating func observe(_ input: TurnInput, at now: Duration) {
        switch input {
        case .boundary:
            declined = true
        case .speechStarted:
            speechOpen = true; lastSpeechStart = now
        case .partial:
            lastPartial = now
        case .userPaused:
            speechOpen = false; lastPause = now
        case .segmentStored(let id):
            newestSegment = id; newestSegmentPause = lastPause ?? now; segmentSinceLastTurn = true
        case .interviewerCheck(let id, let check):
            // A duplicate check for a segment keeps the first; the latch below never reopens anyway.
            if checks[id] == nil {
                checks[id] = check.map(CheckResult.returned) ?? .failed
                if check == nil, flags[id] == nil { uncheckedSegments.insert(id) }
            }
            if let check, !check.isClean { uncleanCheck = true }
        case .extractorFlags(let id, let segmentFlags):
            flags[id] = segmentFlags
            uncheckedSegments.remove(id)
            if segmentFlags.isHeavy { heavy = true }
            if segmentFlags.wantsToChangeSubject { declined = true }
        case .stage(let newStage):
            stage = newStage
        case .quiet(let isQuiet):
            quiet = isQuiet
        case .turnStarted(let turnKind):
            if turnKind == .reflection { reflected = true }
            appSpeaking = true; segmentSinceLastTurn = false
            recentTurns = Array((recentTurns + [turnKind]).suffix(2))
        case .turnEnded:
            appSpeaking = false
        }
    }

    /// Precedence as in the spec: speaking, heavy, quiet, gate, stale, rules 6, 7 and 10, then quick story.
    public func decide(_ offer: TurnOffer, at now: Duration) -> TurnDecision {
        let isModel = offer.source == .model
        // The arc's answer to a disclosure or a wish to stop: never gated, never held by quiet or rule 6.
        let answersTheArc = offer.kind == .disclosure || offer.kind == .earlyWindDown

        if personSpeaking(at: now) { return .stayQuiet(.personSpeaking) }
        if appSpeaking { return .stayQuiet(.appSpeaking) }
        if isModel && heavy { return .stayQuiet(.heavy) }
        if quiet && !answersTheArc { return .stayQuiet(.quiet) }
        if offer.kind != .opening && !answersTheArc && !gateOpen { return .stayQuiet(.gate) }
        if let requested = offer.requestedAt,
           (lastSpeechStart.map { $0 > requested } == true || lastPartial.map { $0 > requested } == true) {
            return .stayQuiet(.stale)
        }
        if offer.kind == .opening && lastSpeechStart != nil { return .stayQuiet(.openingTooLate) }
        // The arc's answer is exempt at all times, not only right after a disclosure: a late heavy flag must never block it.
        if !answersTheArc && !segmentSinceLastTurn { return .stayQuiet(.noSegmentSince) }
        if offer.kind.isQuestion && recentTurns.contains(where: \.isQuestion) { return .stayQuiet(.questionTooSoon) }
        // `ended` holds model turns too: the session is landing.
        if isModel && stage != .open { return .stayQuiet(.windDown) }
        if kind == .quick && !answersTheArc { return .stayQuiet(.quickStory) }
        // Historical opening and question turns still count for spacing and transcript playback.
        // During recording the only conversational turn is one short reflection in Settle in.
        if offer.kind.isQuestion || offer.kind == .aboutApp { return .stayQuiet(.screenOnly) }
        if offer.kind == .reflection {
            if declined { return .stayQuiet(.boundary) }
            if reflected { return .stayQuiet(.reflectionLimit) }
        }
        return .speak
    }

    /// The newest stored segment, once `replyGrace` has passed since its pause with no speech and no turn
    /// since, and only if no check for it has come back yet (it was not asked about already).
    public func segmentAwaitingReply(at now: Duration) -> SegmentID? {
        guard !declined, !reflected else { return nil }
        return segmentAwaiting(at: now, in: [.open])
    }

    /// Safety checks can continue after the one reflection. In wind-down only a waiting
    /// wrap-up needs the newest segment's check. The response text is always discarded.
    public func segmentAwaitingCheck(at now: Duration) -> SegmentID? {
        segmentAwaiting(at: now, in: [.open, .windDown])
    }

    /// The newest segment has no check yet, and nothing has closed the gate for good, so a call may still open it.
    public var checkStillPossible: Bool {
        guard kind == .settleIn, !quiet, !heavy, !uncleanCheck, let segment = newestSegment else { return false }
        return checks[segment] == nil
    }

    /// The newest segment's check came back clean, and only the missing flags of a segment whose check
    /// failed keep the gate shut: their arrival opens it, or latches it.
    public var gateWaitsForFlags: Bool {
        guard !heavy, !uncleanCheck, !uncheckedSegments.isEmpty, let segment = newestSegment,
              case .returned(let check) = checks[segment], check.isClean else { return false }
        return flags[segment].map { !$0.isHeavy } ?? true
    }

    private func segmentAwaiting(at now: Duration, in stages: Set<Stage>) -> SegmentID? {
        guard kind == .settleIn, !quiet, !heavy, !uncleanCheck, stages.contains(stage),
              let segment = newestSegment, let pause = newestSegmentPause,
              segmentSinceLastTurn, checks[segment] == nil,
              !personSpeaking(at: now), !appSpeaking,
              now - pause >= config.replyGrace else { return nil }
        if let spoke = lastSpeechStart, spoke > pause { return nil }
        return segment
    }

    /// Rule 1: a start with no pause after it, or a partial inside `partialHoldsFloor`.
    private func personSpeaking(at now: Duration) -> Bool {
        if speechOpen { return true }
        guard let partial = lastPartial else { return false }
        return now - partial < config.partialHoldsFloor
    }

    /// Rule 4: a clean interviewer check of the newest segment, and clean extractor flags if they arrived.
    /// One unclean check or heavy flag on any segment closes the gate to every gated turn for good.
    /// A failed check on any segment closes it until that segment's flags arrive.
    private var gateOpen: Bool {
        if uncleanCheck || heavy || !uncheckedSegments.isEmpty { return false }
        guard let segment = newestSegment, case .returned(let check) = checks[segment], check.isClean else { return false }
        return flags[segment].map { !$0.isHeavy } ?? true
    }
}

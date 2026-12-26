import Foundation
import LifelineKit

@MainActor
@Observable
final class HomeViewModel {
    struct Row: Identifiable {
        let session: Session
        let segmentCount: Int
        /// A transcript can start late or end early. Only the file tells us how long a recording is.
        var detail: String {
            let moments = segmentCount == 0 ? "No transcript" : segmentCount == 1 ? "1 moment" : "\(segmentCount) moments"
            let duration = session.verifiedDurationMs.map { Format.duration(ms: $0) }
            return [duration, session.audioOutcome == .partial ? "Partial recording" : nil, moments]
                .compactMap { $0 }.joined(separator: " · ")
        }
        /// Segments of this recording still to be sorted (M6).
        var pendingCount = 0
        /// The session was about a photo; its list name says so.
        var isPhotoStory: Bool { session.startedFrom == .photo }
        var id: SessionID { session.id }
    }

    /// What the full-screen cover shows: the live session, then its landing, in the same cover.
    enum Presented: Identifiable {
        case session(SessionViewModel)
        case landing(LandingViewModel)
        var id: UUID {
            switch self {
            case .session(let vm): vm.id
            case .landing(let vm): vm.id
            }
        }
    }

    private(set) var rows: [Row] = []
    /// The sessions list could not load. Cleared by the next load that works.
    private(set) var error: String?
    /// The last Start failed (microphone or audio). Shown on the record bar; cleared by the next Start
    /// and when the page on screen changes.
    private(set) var startError: StartError? {
        didSet { if startError == nil { retryDraft = nil } }
    }
    private var retryDraft: QuestionPreview?
    /// Why the last Start failed. A refused microphone is told apart so the bar can offer Settings.
    enum StartError: Equatable {
        case microphoneDenied
        case audio(String)

        var message: String {
            switch self {
            case .microphoneDenied: "Lifeline needs the microphone to record. Allow it in Settings."
            case .audio(let detail): "Could not start audio: \(detail)"
            }
        }
    }
    var presented: Presented? {
        didSet { if presented == nil, oldValue != nil { coverClosings += 1 } }
    }
    /// Counts the times the session or landing cover closed. A page under the cover gets no
    /// `onAppear` when it closes, so a page on screen watches this to read what the session added.
    private(set) var coverClosings = 0
    /// The page on screen; nil on a tab root. A session started now is about it.
    private(set) var context: SessionSubject?
    /// The screen that set `context`. Pushing and popping can report the new screen's appearance
    /// before the old one's disappearance, so a screen that leaves clears only what it set itself.
    private var contextScreen: UUID?
    /// The subject of the session that just ended, for "Tell another". Nil after a kill, where a resumed
    /// landing has no known subject.
    private var lastSubject: SessionSubject?
    /// The session that just ended was about a photo: "Tell another" then asks for a new photo (plan decision 11).
    private(set) var lastWasPhoto = false
    /// "Tell a story about a photo" while its sheet is up.
    var photoStart: PhotoStoryStartViewModel?
    /// Only the explicit Record action can hand a selection to the session cover.
    private var confirmedPhotoStory: PhotoStoryStartViewModel.Recording?
    /// The sheet last shown, kept past its dismissal so a close with no photo can cancel a copy still on its way.
    private var shownPhotoStart: PhotoStoryStartViewModel?
    /// "Tell another" after a photo session: the entry opens again once the landing's cover has closed.
    private var opensPhotoStartWhenCoverCloses = false
    /// Called after a session ends, so the timeline can refresh.
    var onSessionEnded: (() -> Void)?
    var activeSession: SessionViewModel? {
        if case .session(let vm) = presented { return vm }
        return nil
    }
    let deps: Dependencies

    init(deps: Dependencies) {
        self.deps = deps
        refresh()
    }

    func refresh() {
        do {
            let allowsProcessing = deps.allowsProcessing
            rows = try deps.sessions.listSessions().map { session in
                let segments = try deps.sessions.segments(in: session.id)
                return Row(session: session, segmentCount: segments.count,
                           pendingCount: allowsProcessing ? segments.filter { $0.status == .pending }.count : 0)
            }
            error = nil
        } catch {
            self.error = "Could not load sessions: \(error.localizedDescription)"
        }
    }

    private var isStarting = false
    struct QuestionPreview: Identifiable {
        let kind: SessionKind
        let draft: StoryDraft
        var id: UUID { draft.id }
    }

    var questionPreview: QuestionPreview?
    private var queuedStory: QuestionPreview?

    func giveMeAQuestion() {
        preview(kind: .quick, subject: context)
    }

    private func preview(kind: SessionKind, subject: SessionSubject?) {
        guard !isStarting, presented == nil, questionPreview == nil, photoStart == nil else { return }
        startError = nil
        questionPreview = QuestionPreview(kind: kind,
            draft: deps.storyDraft(topic: StoryTopic(subject: subject), showQuestion: true))
    }

    func recordStory(_ draft: StoryDraft) {
        guard let preview = questionPreview, preview.id == draft.id else { return }
        queuedStory = QuestionPreview(kind: preview.kind, draft: draft)
        questionPreview = nil
    }

    /// A swipe or Cancel leaves no queued story and never asks for microphone access.
    func questionPreviewClosed() {
        guard let story = queuedStory else { return }
        queuedStory = nil
        Task { await beginPreview(story) }
    }

    private func beginPreview(_ preview: QuestionPreview) async {
        let subject: SessionSubject?
        if case .subject(let page) = preview.draft.topic { subject = page } else { subject = nil }
        await begin(kind: preview.kind, subject: subject, draft: preview.draft)
    }

    /// Asks for the microphone, activates audio, presents the session screen, then starts the
    /// recorder inside it so the owner sees the speech-model download and any start error.
    /// A second tap while starting or recording does nothing. The subject is fixed by the caller: a page
    /// change while the microphone prompt is up does not change this session.
    func startSession(kind: SessionKind = .quick, subject: SessionSubject?) async {
        if kind == .settleIn {
            preview(kind: kind, subject: subject)
        } else {
            await begin(kind: kind, subject: subject)
        }
    }

    private func prepareAudio() async -> StartError? {
        guard await deps.requestMicrophone() else { return .microphoneDenied }
        do {
            SegmentPlayer.stopActivePlayback()
            try deps.activateAudio()
            return nil
        } catch {
            return .audio(error.localizedDescription)
        }
    }

    private func begin(kind: SessionKind, subject: SessionSubject?, draft: StoryDraft? = nil) async {
        guard !isStarting, presented == nil, photoStart == nil, questionPreview == nil else { return }
        isStarting = true
        defer { isStarting = false }
        startError = nil
        if let error = await prepareAudio() {
            retryDraft = draft.map { QuestionPreview(kind: kind, draft: $0) }
            startError = error
            return
        }
        let story = draft ?? deps.storyDraft(topic: StoryTopic(subject: subject),
                                             showQuestion: subject != nil || kind == .settleIn)
        let vm = SessionViewModel(deps: deps, kind: kind, subject: subject, photo: nil, draft: story)
        presented = .session(vm)
        await vm.start()
    }

    /// Saved photos and new selections both wait in preview until the person taps Record.
    func tellAboutAPhoto(_ saved: Photo? = nil) {
        guard !isStarting, presented == nil, photoStart == nil, questionPreview == nil else { return }
        startError = nil
        let start = PhotoStoryStartViewModel(deps: deps) { [weak self] owner, recording in
            guard let self, self.photoStart === owner, !self.isStarting else { return }
            self.isStarting = true
            let error = await self.prepareAudio()
            guard self.photoStart === owner, !owner.isCancelled else {
                if error == nil { self.deps.deactivateAudio() }
                self.isStarting = false
                return
            }
            if let error {
                owner.startError = error
                self.isStarting = false
                return
            }
            self.confirmedPhotoStory = recording
            self.photoStart = nil
        }
        shownPhotoStart = start
        if let saved { start.select(.saved(saved)) }
        photoStart = start
    }

    /// A dismissal without a confirmed recording discards just this sheet’s draft.
    func photoStartClosed() {
        let recording = confirmedPhotoStory
        confirmedPhotoStory = nil
        shownPhotoStart?.close(transferring: recording?.staged?.id)
        shownPhotoStart = nil
        guard let recording else { return }
        let vm = SessionViewModel(deps: deps, kind: .quick, subject: nil, photo: recording.photo, draft: recording.draft)
        presented = .session(vm)
        Task {
            defer { isStarting = false }
            await vm.start(stagedPhoto: recording.staged)
        }
    }

    /// The session or landing cover has gone. Swapping the session for its landing also passes here, with nothing pending.
    func coverClosed() {
        guard opensPhotoStartWhenCoverCloses else { return }
        opensPhotoStartWhenCoverCloses = false
        tellAboutAPhoto()
    }

    /// A start from the bar: about the page on screen.
    func startSession(kind: SessionKind = .quick) async {
        await startSession(kind: kind, subject: context)
    }

    /// A screen comes into view and names what a session started now would be about (nil: nothing).
    func show(_ subject: SessionSubject?, from screen: UUID) {
        context = subject
        contextScreen = screen
        startError = nil
    }

    /// A screen leaves view. The context goes only if that screen set it.
    func leave(_ screen: UUID) {
        guard contextScreen == screen else { return }
        context = nil
        contextScreen = nil
        startError = nil
    }

    /// Finish opens the recording even if transcription or sorting never started.
    /// The timeline refreshes last, so it reads the landed state and the cover's final state.
    func sessionEnded() {
        let ended = activeSession
        lastSubject = ended?.subject
        lastWasPhoto = ended?.photo != nil
        deps.deactivateAudio()
        if let ended, let id = ended.state.sessionID, let session = try? deps.sessions.fetch(id),
           session.endedAt != nil, !session.landingChoiceMade, !session.hiddenFromTimeline {
            presented = .landing(LandingViewModel(session: session, heavy: ended.heavy, presentDanger: ended.presentDanger, deps: deps))
        } else {
            // A failed close must remain recoverable on next launch.
            presented = nil
        }
        refresh()
        onSessionEnded?()
    }

    /// A resumed landing (after a kill) has no known subject, so its "Tell another" starts on the tab.
    func present(landing: LandingViewModel) {
        lastSubject = nil
        lastWasPhoto = false
        presented = .landing(landing)
    }

    /// The bar's action for a start error: Settings when the microphone is refused, otherwise try again.
    func startErrorTapped() async {
        if startError == .microphoneDenied {
            deps.openSettings()
        } else if let retryDraft {
            await beginPreview(retryDraft)
        } else {
            await startSession(kind: .quick)
        }
    }

    /// The person moved to another tab: an old start error no longer belongs on the bar.
    func tabChanged() { startError = nil }

    /// "Another" is about the same subject as the session that just ended, and starts from the same page
    /// (a tab-started session stays on the tab). The page under the cover may already have left, so the
    /// subject comes from `lastSubject`, not `context`. After a photo session it asks for a new photo, once the
    /// cover has gone, so the sheet never presents over a leaving cover.
    func landingClosed(tellAnother: Bool) {
        opensPhotoStartWhenCoverCloses = tellAnother && lastWasPhoto
        presented = nil
        refresh()
        if tellAnother, !lastWasPhoto { Task { await startSession(kind: .quick, subject: lastSubject) } }
    }
}

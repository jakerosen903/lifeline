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
    private var retryDraft: StoryDraft?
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
    /// The photo the sheet stored; its session starts once the sheet has closed.
    private var chosenPhoto: Photo?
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
    var questionPreview: StoryDraft?
    private var queuedStory: StoryDraft?

    func giveMeAQuestion() {
        guard !isStarting, presented == nil, questionPreview == nil, photoStart == nil else { return }
        startError = nil
        questionPreview = deps.storyDraft(topic: StoryTopic(subject: context), showQuestion: true)
    }

    func recordStory(_ draft: StoryDraft) {
        guard questionPreview?.id == draft.id else { return }
        queuedStory = draft
        questionPreview = nil
    }

    /// A swipe or Cancel leaves no queued story and never asks for microphone access.
    func questionPreviewClosed() {
        guard let draft = queuedStory else { return }
        queuedStory = nil
        Task { await beginPreview(draft) }
    }

    private func beginPreview(_ draft: StoryDraft) async {
        let subject: SessionSubject?
        if case .subject(let page) = draft.topic { subject = page } else { subject = nil }
        await begin(kind: .quick, subject: subject, photo: nil, draft: draft)
    }

    /// Asks for the microphone, activates audio, presents the session screen, then starts the
    /// recorder inside it so the owner sees the speech-model download and any start error.
    /// A second tap while starting or recording does nothing. The subject is fixed by the caller: a page
    /// change while the microphone prompt is up does not change this session.
    func startSession(kind: SessionKind = .quick, subject: SessionSubject?) async {
        await begin(kind: kind, subject: subject, photo: nil)
    }

    /// A session about one photo, from the viewer once it has closed. It shares the guards and the
    /// microphone path of `startSession`; it is a quick story with no subject page.
    func startPhotoSession(_ photo: Photo) async {
        await begin(kind: .quick, subject: nil, photo: photo)
    }

    private func begin(kind: SessionKind, subject: SessionSubject?, photo: Photo?, draft: StoryDraft? = nil) async {
        guard !isStarting, activeSession == nil else { return }
        isStarting = true
        defer { isStarting = false }
        startError = nil
        guard await deps.requestMicrophone() else {
            startError = .microphoneDenied
            return
        }
        do {
            SegmentPlayer.stopActivePlayback()
            try deps.activateAudio()
        } catch {
            retryDraft = draft
            startError = .audio(error.localizedDescription)
            return
        }
        let story = draft ?? deps.storyDraft(topic: StoryTopic(photo: photo?.id, subject: subject),
                                            showQuestion: subject != nil || photo != nil || kind == .settleIn)
        let vm = SessionViewModel(deps: deps, kind: kind, subject: subject, photo: photo, draft: story)
        presented = .session(vm)
        await vm.start()
    }

    /// "Tell a story about a photo": the sheet that explains, asks, and shows the grid or the picker. A tap while a
    /// session is starting or recording does nothing, as for every start.
    func tellAboutAPhoto() {
        guard !isStarting, activeSession == nil, photoStart == nil else { return }
        startError = nil
        let start = PhotoStoryStartViewModel(source: deps.photoPickSource, library: deps.photos) { [weak self] start, photo in
            // A cancelled sheet stores nothing (`cancel()`); this guard is the backstop for a store already under way.
            guard let self, self.photoStart === start else { return }
            self.chosenPhoto = photo
            self.photoStart = nil
        }
        shownPhotoStart = start
        photoStart = start
    }

    /// The sheet has gone: now the session can present its cover. The photo was stored with no link while the sheet
    /// was up, and nothing can sweep it before the session row points at it: the sweep runs at launch and before a
    /// copy in Settings, a sheet that cannot be open under this one, and from here to the row there is no tap but the
    /// microphone prompt. If the microphone is refused, no row is made and the next sweep rightly removes the photo.
    func photoStartClosed() {
        defer { shownPhotoStart = nil }
        guard let photo = chosenPhoto else {
            shownPhotoStart?.cancel()
            return
        }
        chosenPhoto = nil
        Task { await startPhotoSession(photo) }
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

import Foundation
import LifelineKit
import UIKit
import Synchronization

/// The composition root. Everything the screens need, wired once at launch.
/// The live beta has no AI services. Only the UI harness supplies scripted processing.
struct Dependencies {
    let sessions: SessionRepository
    let profile: ProfileRepository
    let audioRoot: URL
    /// "Lifeline speaks", read once when a session starts. Under `-uiTesting`, on only with `-uiTesting-speaks`.
    let speaks: @Sendable () -> Bool
    /// `speaks` on: voice processing and the system voice. Off: today's listen-only session.
    let makeVoiceSession: @Sendable (_ speaks: Bool, _ onStatus: @escaping @Sendable (TranscriberAvailability) -> Void) -> any VoiceSession
    let activateAudio: @Sendable () throws -> Void
    let activatePlayback: @Sendable () throws -> Void
    let deactivateAudio: @Sendable () -> Void
    let requestMicrophone: @Sendable () async -> Bool
    /// Opens this app's page in system Settings. Under `-uiTesting` it does nothing, so the test stays in the app.
    let openSettings: @Sendable () -> Void
    /// Settings can remove a key left by an older version. It never enables processing.
    let secrets: any SecretStore
    struct Processing: Sendable {
        let extraction: any ExtractionService
        let interviewer: any InterviewerService
        let worker: SortingWorker
        let duplicates: DuplicatePass
    }
    let processing: Processing?
    var allowsProcessing: Bool { processing != nil }
    var worker: SortingWorker? { processing?.worker }
    var interviewer: (any InterviewerService)? { processing?.interviewer }
    var duplicates: DuplicatePass? { processing?.duplicates }
    /// The open database, for a consistent backup copy (M6).
    let database: AppDatabase
    var recordingDeletion: RecordingDeletion { RecordingDeletion(database: database, root: audioRoot) }
    let extractionStore: ExtractionStore
    let actions: CandidateActions
    let promptLog: PromptLogRepository
    /// The arc's numbers: short under `-uiTesting`.
    let arcConfig: ArcConfig
    /// Which of `count` lines leads the You page: at random in the app, the first under `-uiTesting` (S3 decision 9).
    let pickLead: @Sendable (_ count: Int) -> Int
    let matcher: MemoryMatcher
    /// What is still sorting, for the status line (M6).
    let reporter: SortingReporter
    /// The photo files and their rows (S4): adds a picked photo, removes one, sets a cover.
    let photos: PhotoLibrary
    /// Decoded photos for display, shared by every screen so each image decodes once.
    let photoImages: PhotoImageCache
    /// The phone's contacts: the system's in the app; under `-uiTesting` a scripted one, so no test touches `CNContactStore`.
    let contacts: any ContactsDirectory
    /// The contacts' names in memory, for every name guess. Empty until the launch check fills it after the first screen.
    let contactsCache: ContactsCache
    /// Link, unlink, copy a picture, the check of linked contacts, and the look again after access.
    let contactLinks: ContactLinkActions
    /// Under `-uiTesting-pickPhoto <path>`: "Add a photo" adds this file without the picker (decision 22), and
    /// "Choose a photo" offers it as the selection for a new story.
    var pickPhotoPath: String? = nil
    /// Under `-uiTesting-pickPhotos <path>,<path>`: "Add a photo" adds these files in order without the picker (part 4).
    var pickPhotoList: [String]? = nil
    /// The files "Add a photo" adds without the picker: the list, else the one file; nil shows the picker.
    var addPhotoPaths: [String]? { pickPhotoList ?? pickPhotoPath.map { [$0] } }
    /// Under `-uiTesting-slowPhotoFile`: each of those files waits three seconds before it is added, as an iCloud
    /// download can, so a test can see the page while photos are added.
    var addPhotoDelay: Duration? = nil
    /// The photo library for "Tell a story about a photo": PhotoKit in the app, generated photos under `-uiTesting`.
    var photoPickSource: any PhotoPickSource = LibraryPhotoPickSource()
    /// Under `-uiTesting-restoreFrom <path>`: Restore stages this file without the picker.
    var restoreFromPath: String? = nil
    /// UI tests save a copy in Documents without driving the system Files picker.
    var savesExportWithoutPicker = false
    /// Under `-uiTesting`: the contacts search shows a plain stand-in for `ContactAccessButton`, which a UI test cannot drive.
    var contactAccessButtonStandIn = false
    /// What the launch repair joined, in one sentence for the person, or nil when it joined nothing. The shell shows it once.
    var launchNotice: String? = nil

    /// "1.0 (12)": the marketing version and the build, for the backup manifest.
    static var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }

    func sortingStatus() -> SortingStatus {
        guard allowsProcessing else { return .empty }
        return (try? SortingStatus.current(store: extractionStore, reporter: reporter, hasKey: true)) ?? .empty
    }

    /// If the bank or preferences are unavailable, leave the story open.
    func storyDraft(topic: StoryTopic, showQuestion: Bool, photoIdea: PhotoStoryIdea? = nil) -> StoryDraft {
        do {
            return try StoryDraft(topic: topic, bank: StoryQuestionBank.load(), lastUsed: promptLog.lastUsed(),
                                  muted: promptLog.mutedIDs(), showQuestion: showQuestion, photoIdea: photoIdea)
        } catch {
            return StoryDraft(topic: topic, bank: [], lastUsed: [:], muted: [], showQuestion: false)
        }
    }

    func audioURL(for id: SessionID) throws -> URL {
        try AudioLocation.url(for: id, under: audioRoot)
    }

    func audioURL(for session: Session) throws -> URL {
        try AudioLocation.directory(under: audioRoot).appending(path: session.audioPath)
    }

    func audioURL(for telling: Telling) throws -> URL {
        try AudioLocation.directory(under: audioRoot).appending(path: telling.audioPath)
    }

    /// The interviewer's context, read from the store at call time: this session's segments not excluded
    /// from AI, the turns spoken so far, and the question and stage on screen. The segments' text is also
    /// returned as the session's words, which the client checks a reply against; it is not sent.
    func makeInterviewerContext(for session: SessionID, snapshot: SessionSnapshot) -> @Sendable () throws -> (InterviewerRequest, sessionWords: [String]) {
        let sessions = sessions, memories = extractionStore.memories, turns = InterviewerTurnRepository(database)
        // A small synchronous GRDB read on the loop's actor, on purpose: the loop reads its policy and the context with no await between.
        return {
            let segments = try sessions.segments(in: session).filter { $0.status != .localOnly }
            let excluded = try memories.excludedSegmentIDs(in: session)
            let request = InterviewerContext.build(session: session, segments: segments, excluded: excluded, opening: snapshot.opening,
                                                   stage: snapshot.stage, turns: try turns.turns(in: session))
            return (request, sessionWords: segments.filter { !excluded.contains($0.id) }.map(\.text))
        }
    }

    /// The one way the app makes `PersonLinkActions`: its preview runs Keep's guess, which must see the contacts.
    func personLinkActions() -> PersonLinkActions {
        var actions = PersonLinkActions(store: extractionStore)
        let cache = contactsCache
        actions.contactsForGuess = { cache.forGuess }
        return actions
    }

    /// The one way the app makes `PersonMergeActions`: "Same as another person…" and the grid's drag both use it.
    func personMergeActions() -> PersonMergeActions {
        PersonMergeActions(store: extractionStore)
    }

    /// Keep's actions, guessing against `cache`. Both compositions build `actions` with it.
    private static func candidateActions(store: ExtractionStore, matcher: MemoryMatcher, cache: ContactsCache) -> CandidateActions {
        var actions = CandidateActions(store: store, matcher: matcher)
        actions.contactsForGuess = { cache.forGuess }
        return actions
    }

    /// What a "New" chip says about the contacts (PB1). `held` is `heldContactIdentifiers()`, read once per screen read.
    func contactsSeen(saidName: String?, held: Set<String>) -> PersonChipLine.ContactsSeen {
        .of(saidName: saidName, access: contacts.access(), cards: contactsCache.cards, held: held)
    }

    /// The contacts a person holds: they are not free for a new name.
    func heldContactIdentifiers() -> Set<String> {
        Set(((try? extractionStore.people.linkedPersons()) ?? []).compactMap(\.contactIdentifier))
    }

    func makeExtractionQueue(for session: SessionID) -> ExtractionQueue? {
        guard let processing else { return nil }
        return ExtractionQueue(session: session, service: processing.extraction, store: extractionStore, matcher: matcher, reporter: reporter, log: { print("[extract] \($0)") })
    }

    /// Only the scripted test harness supplies a queue. Local recordings can still play fixed prompts.
    func makeRecorder(speaks: Bool, onStatus: @escaping @Sendable (TranscriberAvailability) -> Void, queue: ExtractionQueue?,
                      interviewer: @escaping @Sendable (InterviewerInput) -> Void) -> SessionRecorder {
        SessionRecorder(voice: makeVoiceSession(speaks, onStatus), sessions: sessions, turns: InterviewerTurnRepository(database), audioURL: { try audioURL(for: $0) },
                        localOnly: queue == nil,
                        hooks: RecorderHooks(onSegmentStored: { id in
                            interviewer(.segmentStored(id))
                            if let queue { Task { await queue.enqueue(id) } }
                        }, onVoiceEvent: { interviewer(.voice($0)) },
                        onStopped: { if let queue { Task { await queue.drain() } } }))
    }

    static func live() throws -> Dependencies {
        if LifelineSpeaks.isOn { AVSpeechVoiceOutput.prepareVoice() }
        let root = try AudioLocation.defaultRoot()
        // A restore the person staged is applied now, before anything opens the database (M6).
        if try Backup.applyPendingRestore(root: root, safetyCopyDirectory: try Backup.safetyCopyDirectory()) { print("[backup] restored a copy at launch") }
        // Remove temporary archives left behind if the app quit during export.
        Backup.removeTemporaryExports()
        // So does a picked photo's full-resolution copy (with its EXIF and GPS) that a kill left mid-import.
        PickedPhotoCopy.removeLeftovers()
        let db = try AppDatabase.open(at: root.appending(path: "Lifeline/lifeline.sqlite"))
        sweepPhotos(root: root, db: db)
        let sessions = SessionRepository(db)
        try sessions.retirePendingProcessing()
        let pauseLog = PauseLog(url: root.appending(path: "Lifeline/pauses.log"))
        let store = ExtractionStore(db)
        let launchNotice = repairArchive(store)
        let matcher = MemoryMatcher(store: store, embedder: NLSentenceEmbedder())
        let contactsCache = ContactsCache()
        let actions = candidateActions(store: store, matcher: matcher, cache: contactsCache)
        let reporter = SortingReporter()
        let library = PhotoLibrary(root: root, photos: store.photos)
        let contacts = SystemContactsDirectory()
        return Dependencies(
            sessions: sessions,
            profile: ProfileRepository(db),
            audioRoot: root,
            speaks: { LifelineSpeaks.isOn },
            makeVoiceSession: { speaks, onStatus in
                // The system voice plays on the capture engine, so echo cancellation hears it.
                let source = AVAudioEngineSource(voiceProcessing: speaks)
                return CascadeVoiceSession(
                    source: source,
                    sink: AudioFileWriter(),
                    transcriber: SpeechAnalyzerTranscriber(onStatus: onStatus, log: { print("[speech] \($0)") }),
                    output: speaks ? AVSpeechVoiceOutput(source: source) : SilentVoiceOutput(),
                    log: { line in
                        print("[voice] \(line)")
                        Task { await pauseLog.record(line) }
                    })
            },
            activateAudio: { try AudioSessionConfigurator.activateForRecording() },
            activatePlayback: { try AudioSessionConfigurator.activateForPlayback() },
            deactivateAudio: { AudioSessionConfigurator.deactivate() },
            requestMicrophone: { await AudioSessionConfigurator.requestMicrophoneAccess() },
            openSettings: {
                Task { @MainActor in
                    if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
                }
            },
            secrets: KeychainSecretStore(),
            processing: nil,
            database: db,
            extractionStore: store,
            actions: actions,
            promptLog: PromptLogRepository(db),
            arcConfig: .default,
            pickLead: { Int.random(in: 0..<$0) },
            matcher: matcher,
            reporter: reporter,
            photos: library,
            photoImages: PhotoImageCache(library: library),
            contacts: contacts,
            contactsCache: contactsCache,
            contactLinks: ContactLinkActions(store: store, photos: library, directory: contacts),
            launchNotice: launchNotice)
    }

    /// Repairs what earlier versions left in the archive (audit A1 and A2), before any screen reads it. A second run
    /// finds nothing, so every launch can call it. A failure must not keep the person out of their archive: the
    /// step that failed is logged and changes nothing, and the next launch tries it again. The notice still says
    /// what the other steps joined, so a change to the person's stories is never silent.
    private static func repairArchive(_ store: ExtractionStore) -> String? {
        let report = ArchiveRepair.run(store)
        // Counts only: a title or a name never goes to the log.
        if report.notice != nil || report.removedChapters > 0 {
            print("[repair] joined \(report.joinedStories.count) story titles, \(report.joinedEntities.count) names and "
                  + "\(report.joinedCollections.count) collection titles; removed \(report.removedChapters) empty chapters")
        }
        for failure in report.failures { print("[repair] \(failure.step.rawValue) failed: \(failure.message)") }
        return report.notice
    }

    /// Fresh temp database, scripted voice and extraction, in-memory secrets with a fake key.
    /// Selected by the `-uiTesting` launch argument.
    static func uiTesting() throws -> Dependencies {
        // `-uiTesting-db <dir>` reuses one directory across a terminate and relaunch (crash-resume tests).
        let args = CommandLine.arguments
        let root: URL
        if let i = args.firstIndex(of: "-uiTesting-db"), i + 1 < args.count {
            root = URL(fileURLWithPath: args[i + 1])
        } else {
            root = FileManager.default.temporaryDirectory.appending(path: "lifeline-ui-\(UUID().uuidString)")
        }
        if try Backup.applyPendingRestore(root: root, safetyCopyDirectory: try Backup.safetyCopyDirectory()) { print("[backup] restored a copy at launch") }
        let db = try AppDatabase.open(at: root.appending(path: "Lifeline/lifeline.sqlite"))
        sweepPhotos(root: root, db: db)
        let store = ExtractionStore(db)
        // Use the same local-only path as live, even with a simulated legacy key in storage.
        let localOnly = args.contains("-uiTesting-localOnly") || args.contains("-uiTesting-noKey")
        // The silence test waits 30 seconds, and the angle test opens three menus.
        // Allow time for UI automation on a slow simulator before the automatic landing.
        let longPause = args.contains("-uiTesting-longPause")
        let longPauseSeconds = 120
        var testArc = ArcConfig.uiTesting
        if longPause { testArc.recordingLimit = .seconds(longPauseSeconds) }
        if localOnly { try store.sessions.retirePendingProcessing() }
        let secrets = InMemorySecretStore(args.contains("-uiTesting-noKey") ? [:] : [.anthropicAPIKey: "sk-ant-api03-" + String(repeating: "x", count: 40)])
        let scripted = ScriptedExtractionService(delayMs: args.contains("-uiTesting-slowExtract") ? 4_000 : 200, heavy: args.contains("-uiTesting-heavy"),
                                                 facts: args.contains("-uiTesting-fact"), entities: args.contains("-uiTesting-entities"), followUps: args.contains("-uiTesting-followUps"),
                                                 twoRobyns: args.contains("-uiTesting-twoRobyns"))
        // Word-overlap vectors under test: deterministic, and enough for the scripted retelling
        // to be retrieved into the packet so the scripted extractor can name it.
        let matcher = MemoryMatcher(store: store, embedder: HashingEmbedder())
        let contactsCache = ContactsCache()
        let actions = candidateActions(store: store, matcher: matcher, cache: contactsCache)
        let reconcile = ScriptedReconcileService()
        let reporter = SortingReporter()
        // Every UI test starts from the default "Lifeline speaks"; a test that turns it off must not leave it off.
        UserDefaults.standard.removeObject(forKey: LifelineSpeaks.key)
        // Each UI test starts with the contacts prompt not yet shown, so the landing's one ask is repeatable.
        UserDefaults.standard.removeObject(forKey: ContactsAccessPrompt.askedKey)
        let library = PhotoLibrary(root: root, photos: store.photos)
        // `-uiTesting-contacts <full|limited|notAsked|denied>`: the scripted contacts and their access. Never `CNContactStore`.
        let contacts = try UITestSeed.contactsDirectory(arguments: args, folder: root.appending(path: "scripted-contacts"))
        let processing = localOnly ? nil : Processing(
            extraction: scripted,
            interviewer: ScriptedInterviewerService(disclosureOn: []),
            worker: SortingWorker(store: store, service: scripted, matcher: matcher, reporter: reporter),
            duplicates: DuplicatePass(store: store, matcher: matcher, reconcile: reconcile, actions: actions, reporter: reporter, log: { line in
                print(line)
                // UI tests cannot see the app's console; the pass leaves its lines next to the test database.
                let url = root.appending(path: "duplicates.log")
                if let data = (line + "\n").data(using: .utf8) {
                    if let handle = try? FileHandle(forWritingTo: url) { handle.seekToEndOfFile(); handle.write(data); try? handle.close() }
                    else { try? data.write(to: url) }
                }
            }))
        let failFirstActivation = Mutex(args.contains("-uiTesting-failFirstActivation"))
        var deps = Dependencies(
            sessions: SessionRepository(db),
            profile: ProfileRepository(db),
            audioRoot: root,
            // The scripted voice "speaks" for 150 ms a word; tests that do not ask for it keep the listen-only session.
            speaks: { args.contains("-uiTesting-speaks") && LifelineSpeaks.isOn },
            makeVoiceSession: { _, onStatus in
                onStatus(.ready)
                if longPause {
                    return ScriptedVoiceSession(script: Array(ScriptedVoiceSession.sampleScript.prefix(1)),
                                                minimumDurationMs: longPauseSeconds * 1_000)
                }
                if args.contains("-uiTesting-noTranscript") { return ScriptedVoiceSession(script: []) }
                if args.contains("-uiTesting-loseRecognition") {
                    return ScriptedVoiceSession(script: Array(ScriptedVoiceSession.sampleScript.prefix(2)),
                                                loseRecognitionAfterScript: true)
                }
                // `-uiTesting-slow`: a segment every few seconds, for tests that act between segments.
                if args.contains("-uiTesting-followUps") { return ScriptedVoiceSession(script: ScriptedVoiceSession.followUpScript, intervalMs: 800) }
                if args.contains("-uiTesting-entities") { return ScriptedVoiceSession(script: ScriptedVoiceSession.entityScript, intervalMs: 800) }
                // `-uiTesting-twoRobyns`: one line with two people named Robyn (PC-d).
                if args.contains("-uiTesting-twoRobyns") { return ScriptedVoiceSession(script: ScriptedVoiceSession.twoRobynsScript, intervalMs: 800) }
                return ScriptedVoiceSession(intervalMs: args.contains("-uiTesting-slow") ? 2_500 : 800)
            },
            activateAudio: {
                let shouldFail = failFirstActivation.withLock { pending in
                    defer { pending = false }
                    return pending
                }
                if shouldFail { throw CocoaError(.fileWriteUnknown) }
            },
            activatePlayback: {},
            deactivateAudio: {},
            // `-uiTesting-denyMicrophone`: the person said no. `-uiTesting-slowMicrophone`: the answer takes five seconds,
            // for a test that taps Start again while the first start waits.
            requestMicrophone: {
                if args.contains("-uiTesting-slowMicrophone") { try? await Task.sleep(for: .seconds(5)) }
                return !args.contains("-uiTesting-denyMicrophone")
            },
            openSettings: {},
            secrets: secrets,
            processing: processing,
            database: db,
            extractionStore: store,
            actions: actions,
            promptLog: PromptLogRepository(db),
            arcConfig: testArc,
            pickLead: { _ in 0 },
            matcher: matcher,
            reporter: reporter,
            photos: library,
            photoImages: PhotoImageCache(library: library),
            contacts: contacts,
            contactsCache: contactsCache,
            contactLinks: ContactLinkActions(store: store, photos: library, directory: contacts))
        if let i = args.firstIndex(of: "-uiTesting-restoreFrom"), i + 1 < args.count { deps.restoreFromPath = args[i + 1] }
        deps.savesExportWithoutPicker = true
        deps.contactAccessButtonStandIn = true
        if let i = args.firstIndex(of: "-uiTesting-pickPhoto"), i + 1 < args.count { deps.pickPhotoPath = args[i + 1] }
        if args.contains("-uiTesting-slowPhotoFile") { deps.addPhotoDelay = .seconds(3) }
        if let i = args.firstIndex(of: "-uiTesting-pickPhotos"), i + 1 < args.count {
            deps.pickPhotoList = args[i + 1].split(separator: ",").map(String.init)
        }
        let photoAccess = args.firstIndex(of: "-uiTesting-photoAccess").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        deps.photoPickSource = try ScriptedPhotoPickSource(mode: photoAccess, slowFile: args.contains("-uiTesting-slowPhotoFile"),
                                                           folder: root.appending(path: "scripted-photos"))
        if args.contains("-uiTesting-seed") { try UITestSeed.write(sessions: deps.sessions, store: store) }
        if args.contains("-uiTesting-seedPerson") { try UITestSeed.writePersonOnly(store: store) }
        if args.contains("-uiTesting-seedPeople") { try UITestSeed.writePeople(store: store, profile: deps.profile, sessions: deps.sessions) }
        if args.contains("-uiTesting-seedContactLink") { try UITestSeed.linkLenaToAContact(store: store, links: deps.contactLinks) }
        if args.contains("-uiTesting-seedPhotos") {
            try UITestSeed.writePhotos(store: store, profile: deps.profile, sessions: deps.sessions, library: deps.photos)
        }
        if args.contains("-uiTesting-seedThings") {
            try UITestSeed.writeThings(store: store, profile: deps.profile, sessions: deps.sessions, library: deps.photos,
                                       photosDirectory: try PhotoLocation.directory(under: root), undatedOnly: args.contains("-uiTesting-thingsUndatedOnly"))
        }
        if args.contains("-uiTesting-seedPhotoStory") {
            let landing = args.firstIndex(of: "-uiTesting-photoStoryLanding").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            try UITestSeed.writePhotoStory(store: store, profile: deps.profile, sessions: deps.sessions, library: deps.photos,
                                           unlanded: landing.flatMap(UITestSeed.PhotoStoryLanding.init(rawValue:)),
                                           withGuess: args.contains("-uiTesting-photoStoryGuess"),
                                           assumedName: args.contains("-uiTesting-photoStoryAssumedName"))
        }
        if args.contains("-uiTesting-seedPortrait") { try UITestSeed.writePortrait(store: store, profile: deps.profile, sessions: deps.sessions) }
        if args.contains("-uiTesting-seedTaggedMoment") { try UITestSeed.tagOneMoment(store: store) }
        if args.contains("-uiTesting-noOwner") { try UITestSeed.writeProfileWithoutOwner(profile: deps.profile, store: store) }
        if args.contains("-uiTesting-seedDuplicates") { try UITestSeed.writeDuplicates(store: store, profile: deps.profile, sessions: deps.sessions) }
        if args.contains("-uiTesting-seedSpine") { try UITestSeed.writeSpine(store: store, profile: deps.profile, sessions: deps.sessions) }
        if args.contains("-uiTesting-seedSearch") { try UITestSeed.writeSearch(store: store, profile: deps.profile, sessions: deps.sessions) }
        // `-uiTesting-guessesLanding`: the guesses session's landing is still open at launch.
        if args.contains("-uiTesting-seedGuesses") {
            try UITestSeed.writeGuesses(store: store, profile: deps.profile, sessions: deps.sessions,
                                        landingOpen: args.contains("-uiTesting-guessesLanding"))
        }
        // After the seeds: a seed stands for what an earlier version left behind.
        deps.launchNotice = repairArchive(store)
        return deps
    }

    /// Decision 10: files and rows a kill left behind go now, after the database opens and before any screen can
    /// add a photo (the sweep is not serialised with `add`). A failed sweep is logged and never stops launch:
    /// whatever it left, the next launch tries again.
    private static func sweepPhotos(root: URL, db: AppDatabase) {
        do { try PhotoLibrary.discardAbandonedStories(root: root) }
        catch { print("[photos] Could not clear abandoned photo previews.") }
        do {
            let swept = try PhotoLibrary.sweep(root: root, photos: PhotoRepository(db))
            if swept.rows + swept.files > 0 { print("[photos] sweep removed \(swept.rows) rows and \(swept.files) files") }
        } catch {
            print("[photos] sweep failed: \(error)")
        }
    }
}

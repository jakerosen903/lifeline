import LifelineKit
import SwiftUI

@main
struct LifelineApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
        .onChange(of: scenePhase) { _, phase in
            // Back in the foreground with moments still waiting: sorting starts again (M6). Not while a
            // session is live or landing: its own queue is sorting those segments.
            guard phase == .active, let deps = model.deps, model.home?.presented == nil, !deps.sortingStatus().pending.isEmpty else { return }
            deps.worker?.requestStart()
        }
    }
}

/// Holds the dependencies, the timeline (and through it the one live session or landing), and
/// whether first open is done. At launch: unlanded sessions resume at their landing, and the
/// sorting worker picks up whatever was left pending.
@MainActor
@Observable
final class AppModel {
    private(set) var deletionPending = false
    private(set) var retryingDeletion = false

    func recordingDeleted(cleanupPending: Bool) {
        deletionPending = cleanupPending
        home?.refresh()
        timeline?.refresh()
    }

    func retryDeletion() async {
        guard let deps, !retryingDeletion else { return }
        retryingDeletion = true
        let cleanup = deps.recordingDeletion
        deletionPending = await Task.detached(priority: .utility) { !cleanup.retryPending() }.value
        retryingDeletion = false
    }
    private(set) var deps: Dependencies?
    /// The one live session or landing. Owned here so any tab can start a session.
    private(set) var home: HomeViewModel?
    private(set) var timeline: TimelineViewModel?
    private(set) var loadError: String?
    private(set) var hasProfile = false
    /// What the launch repair did, said once by the shell.
    private(set) var notice = ShellNotice(nil)
    /// The check of linked contacts; made when the first screen shows, never on the launch path before it.
    @ObservationIgnored private var contactsCheck: ContactsCheck?
    @ObservationIgnored private var contactsObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var checkRequestObserver: (any NSObjectProtocol)?

    init() {
        do {
            #if DEBUG
            let deps = CommandLine.arguments.contains("-uiTesting") ? try Dependencies.uiTesting() : try Dependencies.live()
            #else
            let deps = try Dependencies.live()
            #endif
            self.deps = deps
            deletionPending = !deps.recordingDeletion.retryPending()
            notice = ShellNotice(deps.launchNotice)
            hasProfile = try deps.profile.fetch() != nil
            // Sessions and Timeline must see the recovery metadata on their first read.
            let crashed = try SessionRecorder.recoverUnfinishedSessions(deps.sessions)
            let home = HomeViewModel(deps: deps)
            self.home = home
            let timeline = TimelineViewModel(deps: deps, home: home)
            self.timeline = timeline
            home.onSessionEnded = { [weak timeline] in timeline?.refresh() }
            deps.storyAI?.onUpdate = { [weak timeline, weak home] in
                home?.refresh()
                timeline?.refresh()
            }
            if let session = try deps.sessions.unlandedSessions().first {
                if crashed.contains(where: { $0.id == session.id }) { print("[lifeline] resuming a session cut short") }
                home.present(landing: LandingViewModel(resuming: session, deps: deps))
            }
            guard deps.allowsProcessing else { return }
            // Off the main actor: the backfill loads the embedding model and walks every memory.
            Task.detached(priority: .utility) {
                print("[matching] \(NLSentenceEmbedder.availability)")
                // Memories kept before M4.1 get their vectors once; idempotent.
                do {
                    let n = try deps.matcher.backfill()
                    print("[matching] backfill embedded \(n) earlier memories")
                } catch {
                    print("[matching] backfill failed: \(error)")
                }
                await deps.worker?.start()
                // Then the duplicate pass: pairs the reconciler calls the same wait as cards.
                await deps.duplicates?.run()
            }
        } catch {
            loadError = "Lifeline could not open its storage: \(error.localizedDescription)"
        }
    }

    func profileSaved() { hasProfile = true }

    /// After the first screen shows: the contacts are read and the linked ones checked, off the main thread, and
    /// again each time the system says contacts changed (the notice comes only while the app runs, so the launch
    /// check is required). Scripted contacts post no notice. A failure is logged inside the check.
    func firstScreenShown() {
        guard let deps, contactsCheck == nil else { return }
        let check = ContactsCheck(deps: deps)
        contactsCheck = check
        Task.detached(priority: .utility) { await check.request() }
        // A screen asks for a check now (access given on a person's page); scripted contacts too.
        checkRequestObserver = NotificationCenter.default.addObserver(forName: ContactsCheck.requested, object: nil, queue: nil) { _ in
            Task.detached(priority: .utility) { await check.request() }
        }
        guard deps.contacts is SystemContactsDirectory else { return }
        contactsObserver = NotificationCenter.default.addObserver(forName: SystemContactsDirectory.didChange, object: nil, queue: nil) { _ in
            Task.detached(priority: .utility) { await check.request() }
        }
    }
}

struct RootView: View {
    let model: AppModel

    var body: some View {
        content.task { model.firstScreenShown() }
    }

    @ViewBuilder private var content: some View {
        if let deps = model.deps, model.timeline != nil, let home = model.home {
            if model.hasProfile {
                SectionsScreen(model: model)
            } else {
                FirstOpenScreen(deps: deps,
                                onStart: { kind in model.profileSaved(); Task { await home.startSession(kind: kind) } },
                                onProfileSaved: { model.profileSaved() })
            }
        } else {
            ContentUnavailableView("Something is wrong", systemImage: "exclamationmark.triangle",
                                   description: Text(model.loadError ?? ""))
        }
    }
}

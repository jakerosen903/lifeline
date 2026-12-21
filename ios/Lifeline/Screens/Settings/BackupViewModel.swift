import Foundation
import LifelineKit

/// "Your copy": export everything to one file, restore from one at the next launch (M6).
@MainActor
@Observable
final class BackupViewModel {
    private(set) var progressText: String?
    /// Files resets its presentation binding before reporting the outcome.
    /// Keep the archive alive until that outcome arrives.
    var showingExporter = false
    private(set) var pendingExport: BackupExport?
    private(set) var rescueWarning: String?
    private(set) var savedRescueCopy = false
    private(set) var lastExport: BackupExport.Receipt?
    /// The copy the person picked, waiting on "Replace everything…?".
    var confirming: (url: URL, manifest: BackupManifest)?
    private(set) var relaunchText: String?
    private(set) var error: String?
    private let deps: Dependencies
    private let isSessionLive: () -> Bool

    init(deps: Dependencies, isSessionLive: @escaping () -> Bool) {
        self.deps = deps
        self.isSessionLive = isSessionLive
        lastExport = BackupExport.lastReceipt(under: deps.audioRoot)
    }

    var lastExportText: String? {
        guard let lastExport else { return nil }
        let size = ByteCountFormatter.string(fromByteCount: lastExport.bytes, countStyle: .file)
        return "Last export · \(lastExport.at.formatted(.relative(presentation: .named))), \(size)"
    }

    var summaryText: String? {
        guard let m = confirming?.manifest else { return nil }
        let recordings = m.sessions == 1 ? "1 recording" : "\(m.sessions) recordings"
        let memories = m.memories == 1 ? "1 memory" : "\(m.memories) memories"
        return "\(recordings), \(memories), from \(m.createdAt.formatted(date: .abbreviated, time: .omitted))"
    }

    static let liveSessionText = "Finish your recording first"

    var canStart: Bool {
        progressText == nil && pendingExport == nil && confirming == nil && relaunchText == nil
    }

    /// Build the archive off the main actor, then ask where to save it.
    func export() {
        guard canStart else { return }
        guard !isSessionLive() else { error = Self.liveSessionText; return }
        error = nil
        savedRescueCopy = false
        progressText = "Copying your memories…"
        let root = deps.audioRoot, database = deps.database, photos = deps.photos
        Task.detached(priority: .userInitiated) { [weak self] in
            await Self.sweepPhotos(photos)
            do {
                let archive = try BackupExport(root: root, appVersion: Dependencies.appVersion, database: database) { line in
                    Task { @MainActor in
                        if let self, self.progressText != nil { self.progressText = line }
                    }
                }
                await self?.prepared(archive)
            } catch {
                await MainActor.run { self?.progressText = nil; self?.error = "Could not make a copy. \(error.localizedDescription)" }
            }
        }
    }

    private func prepared(_ archive: BackupExport) {
        progressText = nil
        pendingExport = archive
        if archive.isComplete {
            saveExport()
            return
        }
        let audio = archive.unreadableAudio
        let photos = archive.unreadablePhotos
        var missing: [String] = []
        if audio > 0 { missing.append(audio == 1 ? "1 recording" : "\(audio) recordings") }
        if photos > 0 { missing.append(photos == 1 ? "1 photo" : "\(photos) photos") }
        rescueWarning = "Lifeline couldn’t read \(missing.formatted(.list(type: .and))). A rescue copy saves what’s available. It’s incomplete and can’t replace your library."
    }

    func confirmRescueCopy() {
        guard rescueWarning != nil else { return }
        rescueWarning = nil
        saveExport()
    }

    private func saveExport() {
        guard let archive = pendingExport else { return }
        guard deps.savesExportWithoutPicker else { showingExporter = true; return }
        // The UI harness substitutes only the destination picker, after any rescue confirmation.
        progressText = "Saving your copy…"
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let destination = try Backup.safetyCopyDirectory().appending(path: "\(UUID().uuidString)-\(archive.file.lastPathComponent)")
                try FileManager.default.copyItem(at: archive.file, to: destination)
                await self?.finishExport(.success(destination))
            } catch {
                await self?.finishExport(.failure(error))
            }
        }
    }

    func finishExport(_ result: Result<URL, any Error>?) {
        guard let pendingExport else { return }
        self.pendingExport = nil
        rescueWarning = nil
        progressText = nil
        showingExporter = false
        do {
            if let receipt = try pendingExport.finish(result) {
                lastExport = receipt
            } else if case .success = result, !pendingExport.isComplete {
                savedRescueCopy = true
            }
        } catch {
            if case .success = result, pendingExport.isComplete {
                self.error = "Lifeline couldn’t record the export date. Check Files for the saved archive."
            } else {
                self.error = "Could not save the archive. \(error.localizedDescription)"
            }
        }
    }

    /// The person picked a file (or the test named one): copy it and read what is inside off
    /// the main actor (an archive can hold hours of audio), then ask.
    func chose(_ url: URL) {
        guard canStart else { return }
        guard !isSessionLive() else { error = Self.liveSessionText; return }
        savedRescueCopy = false
        error = nil
        progressText = "Reading the copy…"
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let local = FileManager.default.temporaryDirectory.appending(path: "restore-\(UUID().uuidString).lifeline")
                try? FileManager.default.removeItem(at: local)
                try FileManager.default.copyItem(at: url, to: local)
                let manifest = try Backup.inspect(local)
                await MainActor.run { self?.progressText = nil; self?.confirming = (local, manifest); self?.error = nil }
            } catch {
                await MainActor.run { self?.progressText = nil; self?.error = "That is not a Lifeline copy: \(error.localizedDescription)" }
            }
        }
    }

    /// Under `-uiTesting-restoreFrom`, Restore skips the picker.
    var testRestorePath: String? { deps.restoreFromPath }

    /// Unpacks and writes the safety copy off the main actor; the screen says what is happening.
    func confirmRestore() {
        guard let confirming else { return }
        self.confirming = nil
        progressText = "Checking the copy and saving your current archive…"
        let root = deps.audioRoot, database = deps.database, photos = deps.photos
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { try? FileManager.default.removeItem(at: confirming.url) }
            // The safety copy is a copy too.
            await Self.sweepPhotos(photos)
            do {
                _ = try Backup.stage(confirming.url, root: root, appVersion: Dependencies.appVersion, database: database,
                                     safetyCopyDirectory: try Backup.safetyCopyDirectory())
                await MainActor.run {
                    self?.progressText = nil
                    self?.relaunchText = "Your copy is ready. Close Lifeline and open it again to finish."
                    self?.error = nil
                }
            } catch Backup.Error.newerSchema {
                await MainActor.run { self?.progressText = nil; self?.error = "This copy was made by a newer version of Lifeline." }
            } catch {
                await MainActor.run { self?.progressText = nil; self?.error = "Could not restore this copy. \(error.localizedDescription)" }
            }
        }
    }

    /// A photo whose page was deleted in this run waits for the launch sweep; a copy made before then must not carry it.
    /// The library's sweep is serialised with its adds. A failure is logged and does not stop the copy: the launch sweep
    /// still runs.
    private nonisolated static func sweepPhotos(_ photos: PhotoLibrary) async {
        do {
            let swept = try await photos.sweep()
            if swept.rows + swept.files > 0 { print("[photos] sweep before a copy removed \(swept.rows) rows and \(swept.files) files") }
        } catch {
            print("[photos] sweep before a copy failed: \(error)")
        }
    }

    func cancelRestore() {
        if let url = confirming?.url { try? FileManager.default.removeItem(at: url) }
        confirming = nil
    }
}

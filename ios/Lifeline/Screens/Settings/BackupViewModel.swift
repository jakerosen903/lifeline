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
        progressText = "Copying your memories…"
        let root = deps.audioRoot, database = deps.database, photos = deps.photos
        let skipPicker = deps.savesExportWithoutPicker
        Task.detached(priority: .userInitiated) { [weak self] in
            await Self.sweepPhotos(photos)
            do {
                let archive = try BackupExport(root: root, appVersion: Dependencies.appVersion, database: database) { line in
                    Task { @MainActor in
                        if let self, self.progressText != nil { self.progressText = line }
                    }
                }
                // UI tests save a real second file in Documents without driving the system picker.
                var saved: URL?
                if skipPicker {
                    let destination = try Backup.safetyCopyDirectory().appending(path: "Lifeline-\(UUID().uuidString).lifeline")
                    try FileManager.default.copyItem(at: archive.file, to: destination)
                    saved = destination
                }
                await MainActor.run {
                    guard let self else { return }
                    self.progressText = nil
                    self.pendingExport = archive
                    if let saved { self.finishExport(.success(saved)) }
                    else { self.showingExporter = true }
                }
            } catch {
                await MainActor.run { self?.progressText = nil; self?.error = "Could not make a copy: \(error.localizedDescription)" }
            }
        }
    }

    func finishExport(_ result: Result<URL, any Error>?) {
        guard let pendingExport else { return }
        self.pendingExport = nil
        showingExporter = false
        do {
            if let receipt = try pendingExport.finish(result) { lastExport = receipt }
        } catch {
            if case .success = result {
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
        progressText = "Saving a copy of what is on the phone…"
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
                await MainActor.run { self?.progressText = nil; self?.error = "Could not restore: \(error.localizedDescription)" }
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

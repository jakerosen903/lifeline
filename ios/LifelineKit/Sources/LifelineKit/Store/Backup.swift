import Foundation
import GRDB
import ZIPFoundation

/// What a `.lifeline` file says about itself.
public struct BackupManifest: Codable, Sendable, Equatable {
    public var appVersion: String
    public var schemaVersion: String
    public var createdAt: Date
    public var sessions: Int
    public var memories: Int
    public var audioFiles: Int
    public var audioBytes: Int64
    /// Nil in a copy an older build wrote (before photos); 0 when there were none.
    public var photoFiles: Int?
    public var photoBytes: Int64?
    /// Present on rescue copies. Always probe the actual files again before a restore.
    public var unreadableAudio: Int?
    public var unreadablePhotos: Int?

    public init(appVersion: String, schemaVersion: String, createdAt: Date, sessions: Int, memories: Int, audioFiles: Int, audioBytes: Int64,
                photoFiles: Int? = nil, photoBytes: Int64? = nil) {
        self.appVersion = appVersion; self.schemaVersion = schemaVersion; self.createdAt = createdAt
        self.sessions = sessions; self.memories = memories; self.audioFiles = audioFiles; self.audioBytes = audioBytes
        self.photoFiles = photoFiles; self.photoBytes = photoBytes
    }
}

/// One file that holds everything (M6): the database (checkpointed, copied through GRDB's backup
/// API so a live write cannot tear it), the audio, the photos (S4), the pause log and a manifest. The API key is
/// never in it. A restore is staged, a safety copy of the phone's current archive is written
/// first, and the swap happens at the next launch before the database opens.
public enum Backup {
    public struct IncompleteMedia: LocalizedError, Equatable {
        public enum Source: Sendable { case selectedCopy, currentArchive }
        public let unreadableAudio: Int
        public let unreadablePhotos: Int
        public let source: Source

        init(unreadableAudio: Int, unreadablePhotos: Int, source: Source = .selectedCopy) {
            self.unreadableAudio = unreadableAudio
            self.unreadablePhotos = unreadablePhotos
            self.source = source
        }

        public var errorDescription: String? {
            var items: [String] = []
            if unreadableAudio > 0 { items.append(unreadableAudio == 1 ? "1 recording" : "\(unreadableAudio) recordings") }
            if unreadablePhotos > 0 { items.append(unreadablePhotos == 1 ? "1 photo" : "\(unreadablePhotos) photos") }
            let verb = unreadableAudio + unreadablePhotos == 1 ? "is" : "are"
            if source == .currentArchive {
                return "\(items.joined(separator: " and ")) in your current archive \(verb) missing or unreadable. Lifeline couldn’t make a complete safety copy. Nothing was replaced."
            }
            return "\(items.joined(separator: " and ")) \(verb) missing or unreadable. Your current archive is unchanged."
        }
    }

    public enum Error: Swift.Error, Equatable {
        case newerSchema(String)
        case notAnArchive
        case incomplete
    }

    static let databaseName = "lifeline.sqlite"
    static let manifestName = "manifest.json"
    static let pausesName = "pauses.log"
    static let audioDirectory = "audio"
    static let photosDirectory = PhotoLocation.directoryName
    static let stagingName = "Lifeline-restore-staging"
    static let markerName = "Lifeline-restore-pending.json"
    static let replacedName = "Lifeline-replaced"

    public static func defaultFileName(now: Date = .now) -> String {
        "Lifeline-\(Self.day(now)).lifeline"
    }

    private static let restorePrefix = "restore-"
    private static let restoreSuffix = ".lifeline"

    /// At launch, discard abandoned database snapshots, pending exports, copies made for
    /// restore and the temporary files left by the old share sheet. Each can hold the whole library.
    @discardableResult
    public static func removeTemporaryExports(in directory: URL = FileManager.default.temporaryDirectory) -> Int {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        var removed = 0
        let prefix = "lifeline-export-"
        for name in names {
            let item = directory.appending(path: name)
            let workFolder = name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
            let oldExport = name.hasPrefix("Lifeline-") && name.hasSuffix(".lifeline")
            let restoreCopy = name.hasPrefix(restorePrefix) && name.hasSuffix(restoreSuffix)
                && UUID(uuidString: String(name.dropFirst(restorePrefix.count).dropLast(restoreSuffix.count))) != nil
                && (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            guard workFolder || oldExport || restoreCopy else { continue }
            if (try? fm.removeItem(at: item)) != nil { removed += 1 }
        }
        return removed
    }

    /// Safety copies live in the app's Documents directory. Callers pass it to
    /// `stage` and `applyPendingRestore`; tests pass their own folder instead.
    public static func safetyCopyDirectory(fileManager: FileManager = .default) throws -> URL {
        try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    }

    // MARK: - Export

    /// Writes the archive. `database` is the open database when the app has one (its connection
    /// does the consistent copy); otherwise the file is opened read-write for the copy.
    @discardableResult
    public static func export(root: URL, appVersion: String, to destination: URL, database: AppDatabase? = nil,
                              progress: @Sendable (String) -> Void = { _ in }) throws -> BackupManifest {
        try export(appDirectory: AudioLocation.rootDirectory(under: root), appVersion: appVersion,
                   to: .file(destination), database: database, progress: progress).manifest
    }

    private enum ExportDestination {
        case file(URL)
        case safetyCopy(in: URL, stem: String)
    }

    /// The archive is written beside `destination` under a temporary name and moved into place
    /// when complete, so a half-written file never looks like a copy.
    private static func export(appDirectory appDir: URL, appVersion: String, to output: ExportDestination,
                               database: AppDatabase?, progress: @Sendable (String) -> Void = { _ in }) throws -> (file: URL, manifest: BackupManifest) {
        ArchiveAccess.lock.lock()
        defer { ArchiveAccess.lock.unlock() }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appending(path: "lifeline-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        progress("Copying your memories…")
        let dbCopy = work.appending(path: databaseName)
        let (sessions, memories) = try copyDatabase(from: appDir.appending(path: databaseName), to: dbCopy, database: database)

        progress("Checking recordings and photos…")
        let inventory = try BackupValidation.inspect(database: dbCopy, media: appDir)
        let audio = inventory.audio
        let audioFiles = audio.count
        var audioBytes: Int64 = 0
        let audioDir = appDir.appending(path: audioDirectory)
        for name in audio {
            audioBytes += Int64(try audioDir.appending(path: name).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        var photoBytes: Int64 = 0
        let photosDir = appDir.appending(path: photosDirectory)
        let photos = inventory.photos
        for name in photos {
            photoBytes += Int64(try photosDir.appending(path: name).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        // Whole seconds: the manifest round-trips through ISO 8601 and must compare equal after.
        let created = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down))
        var manifest = BackupManifest(appVersion: appVersion, schemaVersion: try schemaVersion(of: dbCopy), createdAt: created,
                                      sessions: sessions, memories: memories, audioFiles: audioFiles, audioBytes: audioBytes,
                                      photoFiles: photos.count, photoBytes: photoBytes)
        let destination: URL
        switch output {
        case .file(let url):
            destination = url
            if !inventory.isComplete {
                manifest.unreadableAudio = inventory.unreadableAudio
                manifest.unreadablePhotos = inventory.unreadablePhotos
            }
        case .safetyCopy(let directory, let stem):
            // A rescue copy cannot restore the library. Reject it before reserving
            // a name so retries at launch never accumulate unusable copies.
            guard inventory.isComplete else {
                throw IncompleteMedia(unreadableAudio: inventory.unreadableAudio, unreadablePhotos: inventory.unreadablePhotos,
                                      source: .currentArchive)
            }
            destination = try reserveFreeName(in: directory, stem: stem)
        }
        defer { if case .safetyCopy = output { releaseIfEmpty(destination) } }

        progress(audioFiles == 1 ? "Packing 1 recording…" : "Packing \(audioFiles) recordings…")
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Its own partial name: two exports into one folder (two restores in the same second) never share it.
        let partial = destination.deletingLastPathComponent().appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        do {
            let archive = try Archive(url: partial, accessMode: .create)
            try archive.addEntry(with: databaseName, fileURL: dbCopy, compressionMethod: .deflate)
            for name in audio {
                try archive.addEntry(with: "\(audioDirectory)/\(name)", fileURL: audioDir.appending(path: name), compressionMethod: .none)
            }
            // Photos are already JPEG: stored, not deflated.
            for name in photos {
                try archive.addEntry(with: "\(photosDirectory)/\(name)", fileURL: photosDir.appending(path: name), compressionMethod: .none)
            }
            let pauses = appDir.appending(path: pausesName)
            if fm.fileExists(atPath: pauses.path) { try archive.addEntry(with: pausesName, fileURL: pauses, compressionMethod: .deflate) }
            let manifestData = try JSONEncoder.manifest.encode(manifest)
            try archive.addEntry(with: manifestName, type: .file, uncompressedSize: Int64(manifestData.count), compressionMethod: .deflate) { position, size in
                manifestData.subdata(in: Int(position)..<Int(position) + size)
            }
            // One rename replaces a reserved placeholder or an older file: the name is never free in between.
            guard rename(partial.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        // The audio directory stays out of the phone's cloud backup on purpose; so does every copy of it.
        try AudioLocation.applyBackupExclusion(to: destination)
        return (destination, manifest)
    }

    /// Takes a name in `directory` that is not taken: `<stem>.lifeline`, then `<stem>-2.lifeline`, …
    /// The name is claimed with an exclusive create of an empty placeholder, so two writers in
    /// the same second never pick the same one; the export then renames over the placeholder.
    static func reserveFreeName(in directory: URL, stem: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var n = 1
        while true {
            let candidate = directory.appending(path: n == 1 ? "\(stem).lifeline" : "\(stem)-\(n).lifeline")
            do {
                try Data().write(to: candidate, options: .withoutOverwriting)
                return candidate
            } catch CocoaError.fileWriteFileExists {
                n += 1
            }
        }
    }

    /// A reserved name whose export failed: the empty placeholder goes; a written copy stays.
    private static func releaseIfEmpty(_ reserved: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: reserved.path)[.size] as? Int) ?? nil
        if size == 0 { try? FileManager.default.removeItem(at: reserved) }
    }

    /// The manifest, without unpacking anything else.
    public static func inspect(_ archive: URL) throws -> BackupManifest {
        guard let zip = try? Archive(url: archive, accessMode: .read), let entry = zip[manifestName],
              entry.type == .file, entry.uncompressedSize <= 64 * 1024 else { throw Error.notAnArchive }
        var data = Data()
        _ = try zip.extract(entry) { data.append($0) }
        do { return try JSONDecoder.manifest.decode(BackupManifest.self, from: data) } catch { throw Error.notAnArchive }
    }

    /// Entry names, for tests and for the Settings summary.
    public static func entryNames(of archive: URL) throws -> [String] {
        guard let zip = try? Archive(url: archive, accessMode: .read) else { throw Error.notAnArchive }
        return zip.map(\.path)
    }

    // MARK: - Restore

    /// Owns just the private copy while Settings asks for confirmation. The selected
    /// file in Files and any staged library have separate lifetimes.
    public final class RestoreSelection: Sendable {
        public let manifest: BackupManifest
        private let file: URL

        public init(copying source: URL, in directory: URL = FileManager.default.temporaryDirectory) throws {
            guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw Backup.Error.notAnArchive
            }
            let local = directory.appending(path: "\(restorePrefix)\(UUID().uuidString)\(restoreSuffix)")
            do {
                try FileManager.default.copyItem(at: source, to: local)
                manifest = try Backup.inspect(local)
                file = local
            } catch {
                try? FileManager.default.removeItem(at: local)
                throw error
            }
        }

        public func stage(root: URL, appVersion: String, database: AppDatabase, safetyCopyDirectory: URL) throws {
            try withExtendedLifetime(self) {
                _ = try Backup.stage(file, root: root, appVersion: appVersion, database: database,
                                     safetyCopyDirectory: safetyCopyDirectory)
            }
        }

        deinit { try? FileManager.default.removeItem(at: file) }
    }

    /// Unpacks to a staging directory, checks the schema, writes the safety copy, leaves the marker.
    @discardableResult
    public static func stage(_ archive: URL, root: URL, appVersion: String, database: AppDatabase? = nil, safetyCopyDirectory: URL) throws -> PendingRestore {
        ArchiveAccess.lock.lock()
        defer { ArchiveAccess.lock.unlock() }
        let fm = FileManager.default
        let manifest = try inspect(archive)
        guard !Migrations.isNewer(manifest.schemaVersion, than: Migrations.currentSchemaVersion) else { throw Error.newerSchema(manifest.schemaVersion) }
        let staging = root.appending(path: stagingName, directoryHint: .isDirectory)
        let marker = root.appending(path: markerName)
        // An earlier staged copy is replaced: its marker goes first, so a stage that fails below
        // can never leave a marker that points at a partial or unchecked copy.
        try? fm.removeItem(at: marker)
        try? fm.removeItem(at: staging)
        let safety: URL
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try unpack(archive, into: staging)
            // Never import another device's export receipt, even from a hand-edited archive.
            let receipt = staging.appending(path: BackupExport.receiptName)
            if fm.fileExists(atPath: receipt.path) { try fm.removeItem(at: receipt) }
            // The unpacked recordings and photos wait here until the next launch; the phone's cloud backup must not
            // carry them. Only these two folders are flagged, as they are for good after the swap. The staging folder
            // itself is never flagged: it becomes the app's folder, and a flag on it could strand the database out of
            // the cloud backup if a kill came between the swap and a clear.
            for name in [audioDirectory, photosDirectory] {
                let folder = staging.appending(path: name, directoryHint: .isDirectory)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try AudioLocation.applyBackupExclusion(to: folder)
            }
            try validateStagedArchive(staging, manifest: manifest)
            try? fm.removeItem(at: staging.appending(path: manifestName))

            // Dated to the second and never overwritten: a second restore the same day keeps the first copy.
            let output = ExportDestination.safetyCopy(in: safetyCopyDirectory, stem: "Lifeline-before-restore-\(stamp(.now))")
            safety = try export(appDirectory: AudioLocation.rootDirectory(under: root), appVersion: appVersion,
                                to: output, database: database).file
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }

        // The marker is written last: it exists only when the stage is complete and checked.
        try JSONEncoder.manifest.encode(manifest).write(to: marker, options: .atomic)
        return PendingRestore(manifest: manifest, safetyCopy: safety)
    }

    private static func validateStagedArchive(_ staging: URL, manifest: BackupManifest) throws {
        let database = staging.appending(path: databaseName)
        guard FileManager.default.fileExists(atPath: database.path) else { throw Error.incomplete }
        let inventory = try BackupValidation.inspect(database: database, media: staging, manifest: manifest)
        guard inventory.isComplete else {
            throw IncompleteMedia(unreadableAudio: inventory.unreadableAudio, unreadablePhotos: inventory.unreadablePhotos)
        }
    }

    /// Restore only files in Lifeline's archive layout. Validate and extract the same entries.
    /// Never follow a link, import a sidecar database, or let one entry overwrite another.
    private static func unpack(_ file: URL, into staging: URL) throws {
        let zip = try Archive(url: file, accessMode: .read)
        let top = [databaseName, manifestName, pausesName, BackupExport.receiptName]
        var names = Set<String>()
        for entry in zip {
            let path = entry.path
            if entry.type == .directory, path == "\(audioDirectory)/" || path == "\(photosDirectory)/" { continue }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            let media = parts.count == 2 && (parts[0] == audioDirectory || parts[0] == photosDirectory)
                && !parts[1].isEmpty && !parts[1].hasPrefix(".")
            guard entry.type == .file, top.contains(path) || media,
                  !path.contains("\\"), !path.utf8.contains(0), names.insert(path.lowercased()).inserted
            else { throw Error.notAnArchive }
            let checksum = try zip.extract(entry, to: staging.appending(path: path))
            guard checksum == entry.checksum else { throw Error.incomplete }
        }
    }

    /// At launch, before the database opens: swaps the staged copy in, once. Whatever the phone
    /// held at that moment (including anything done after "Replace") is zipped into Documents
    /// before its directory goes, so a restore is never the move that loses a recording. A crash
    /// between the steps is picked up on the next launch: a moved-aside archive is saved, a
    /// finished swap is only tidied. Returns whether a restore was applied.
    @discardableResult
    public static func applyPendingRestore(root: URL, safetyCopyDirectory: URL) throws -> Bool {
        let fm = FileManager.default
        let marker = root.appending(path: markerName)
        let staging = root.appending(path: stagingName, directoryHint: .isDirectory)
        let current = AudioLocation.rootDirectory(under: root)
        let replaced = root.appending(path: replacedName, directoryHint: .isDirectory)
        guard fm.fileExists(atPath: marker.path) else {
            // No restore pending: a leftover stage is noise; a leftover moved-aside archive is data.
            try? fm.removeItem(at: staging)
            preserveAll(under: root, safetyCopyDirectory: safetyCopyDirectory)
            return false
        }
        do {
            // An older build may have staged this copy without checking media.
            // Even a checked file can go missing between staging and launch.
            let manifest = try JSONDecoder.manifest.decode(BackupManifest.self, from: Data(contentsOf: marker))
            try validateStagedArchive(staging, manifest: manifest)
        } catch {
            // If a crash already moved the original aside, avoid opening an
            // empty library or removing the only surviving copy.
            guard fm.fileExists(atPath: current.appending(path: databaseName).path) else { throw error }
            try? fm.removeItem(at: marker)
            try? fm.removeItem(at: staging)
            preserveAll(under: root, safetyCopyDirectory: safetyCopyDirectory)
            return false
        }
        if fm.fileExists(atPath: current.path) {
            // A previous attempt that crashed after moving the old archive aside left it here: keep it first.
            preserveAll(under: root, safetyCopyDirectory: safetyCopyDirectory)
            // An earlier launch that could not save its moved-aside archive (a full phone) left it
            // in place: this one goes beside it under its own name, so the swap never meets "file exists".
            let aside = fm.fileExists(atPath: replaced.path)
                ? root.appending(path: "\(replacedName)-\(UUID().uuidString)", directoryHint: .isDirectory) : replaced
            try fm.moveItem(at: current, to: aside)
        }
        try fm.moveItem(at: staging, to: current)
        let audio = current.appending(path: audioDirectory, directoryHint: .isDirectory)
        try fm.createDirectory(at: audio, withIntermediateDirectories: true)
        try AudioLocation.applyBackupExclusion(to: audio)
        // The same for photos: a copy from before photos has no folder, and the phone's cloud backup must never carry it.
        let photos = current.appending(path: photosDirectory, directoryHint: .isDirectory)
        try fm.createDirectory(at: photos, withIntermediateDirectories: true)
        try AudioLocation.applyBackupExclusion(to: photos)
        try? fm.removeItem(at: marker)
        preserveAll(under: root, safetyCopyDirectory: safetyCopyDirectory)
        return true
    }

    /// Every moved-aside archive under `root` (`Lifeline-replaced`, and `Lifeline-replaced-<id>`
    /// when an earlier one could not be saved yet), each saved or left for the next launch.
    private static func preserveAll(under root: URL, safetyCopyDirectory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names.sorted() where name == replacedName || name.hasPrefix(replacedName + "-") {
            preserve(root.appending(path: name, directoryHint: .isDirectory), safetyCopyDirectory: safetyCopyDirectory)
        }
    }

    /// Zips a moved-aside archive into Documents and removes the directory. A failure (a full
    /// phone, say) never throws: the directory stays where it is and the next launch tries
    /// again, so a restore cannot lock the person out of the app.
    private static func preserve(_ directory: URL, safetyCopyDirectory: URL) {
        let fm = FileManager.default
        // A missing database is no proof that the folder contains no recordings.
        guard fm.fileExists(atPath: directory.appending(path: databaseName).path) else { return }
        do {
            let output = ExportDestination.safetyCopy(in: safetyCopyDirectory, stem: "Lifeline-replaced-\(stamp(.now))")
            _ = try export(appDirectory: directory, appVersion: "replaced", to: output, database: nil)
            try fm.removeItem(at: directory)
        } catch {
            print("[backup] could not save the replaced archive yet: \(error)")
        }
    }

    /// Tests: an archive with its manifest changed.
    public static func rewritingManifest(of archive: URL, _ change: (inout BackupManifest) -> Void) throws -> URL {
        var manifest = try inspect(archive)
        change(&manifest)
        let fm = FileManager.default
        let out = archive.deletingLastPathComponent().appending(path: "rewritten-\(UUID().uuidString).lifeline")
        try fm.copyItem(at: archive, to: out)
        let zip = try Archive(url: out, accessMode: .update)
        if let entry = zip[manifestName] { try zip.remove(entry) }
        let data = try JSONEncoder.manifest.encode(manifest)
        try zip.addEntry(with: manifestName, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate) { position, size in
            data.subdata(in: Int(position)..<Int(position) + size)
        }
        return out
    }

    // MARK: - Helpers

    /// A consistent copy: WAL checkpointed into it, through the backup API, never a file copy.
    private static func copyDatabase(from source: URL, to destination: URL, database: AppDatabase?) throws -> (sessions: Int, memories: Int) {
        let target = try DatabaseQueue(path: destination.path)
        if let database {
            try database.writer.backup(to: target)
        } else {
            let opened = try DatabaseQueue(path: source.path)
            try opened.backup(to: target)
        }
        // An interrupted deletion may have left files beside the database. Do not pack
        // those files, or unused pages containing old text, into a portable copy.
        try target.writeWithoutTransaction { db in
            if try db.tableExists("recording_cleanup"),
               try Int.fetchOne(db, sql: "SELECT 1 FROM recording_cleanup LIMIT 1") != nil {
                throw RecordingDeletion.Failure.cleanupPending
            }
            try db.execute(sql: "VACUUM")
        }
        return try target.read { db in
            (try Int.fetchOne(db, sql: "select count(*) from session") ?? 0,
             try Int.fetchOne(db, sql: "select count(*) from memory where created_from_candidate_id is not null") ?? 0)
        }
    }

    private static func schemaVersion(of database: URL) throws -> String {
        let queue = try DatabaseQueue(path: database.path)
        let applied = try queue.read { try String.fetchAll($0, sql: "select identifier from grdb_migrations") }
        return Migrations.versions.last { applied.contains($0) } ?? "v0"
    }

    /// "2026-10-24-093015": the day, then the time to the second.
    static func stamp(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02d-%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    static func day(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

private extension JSONEncoder {
    static var manifest: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }
}

private extension JSONDecoder {
    static var manifest: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

import Foundation
import GRDB

/// The files behind the photos: adds a downscaled copy, removes it, and sweeps what a kill leaves behind.
/// Each public method runs as one actor call with no suspension point, so two adds never interleave
/// between the file and the row.
public actor PhotoLibrary {
    private let root: URL
    private let photos: PhotoRepository
    private let directory: URL
    private let writeCopy: @Sendable (_ source: URL, _ destination: URL) throws -> (width: Int, height: Int)

    public init(root: URL, photos: PhotoRepository) {
        self.init(root: root, photos: photos, writeCopy: { try PhotoImport.writeDownscaled(from: $0, to: $1) })
    }

    /// `writeCopy` is the write step; a test makes it fail part way.
    init(root: URL, photos: PhotoRepository, writeCopy: @escaping @Sendable (URL, URL) throws -> (width: Int, height: Int)) {
        self.root = root; self.photos = photos; self.writeCopy = writeCopy
        self.directory = PhotoLocation.path(under: root)
    }

    /// Same photo already stored (decision 7): links it, and writes its file again if that file is missing, so
    /// picking a photo again repairs one that does not show. Otherwise: writes `.<id>.partial`, renames it to
    /// `<id>.jpg`, then inserts the row and link. A kill after the rename leaves a file with no row; the sweep removes it.
    public func add(fileAt source: URL, assetLocalID: String?, to subject: PhotoSubject, now: Date = .now) throws -> Photo {
        try importPhoto(fileAt: source, assetLocalID: assetLocalID, now: now, link: subject).photo
    }

    /// `add` for a photo the caller records as its own copy (the contact's picture). Only a new photo runs
    /// `recordNew`, in the transaction that inserts the row and its link, so a kill or a throw leaves no row,
    /// no link and no record. A stored photo with the same bytes is linked and `recordNew` does not run: the
    /// caller never claims the owner's photo. Returns whether the photo is new.
    func addRecordingNew(fileAt source: URL, to subject: PhotoSubject, now: Date = .now,
                         recordNew: @escaping @Sendable (Database, PhotoID) throws -> Void) throws -> (photo: Photo, isNew: Bool) {
        try importPhoto(fileAt: source, assetLocalID: nil, now: now, link: subject, recordNew: recordNew)
    }

    /// Deletes the file of a photo whose row is already gone. A file that will not delete waits for the next sweep.
    func removeFile(of gone: Photo) {
        ArchiveAccess.lock.lock()
        defer { ArchiveAccess.lock.unlock() }
        try? FileManager.default.removeItem(at: url(for: gone))
    }

    /// The import of `add` with no link: the photo waits for a home (a session row that points at it, or a later link).
    /// Same photo already stored: returns it, writes a missing file again, adds no link. A photo that never gets a home
    /// goes at the next sweep.
    public func store(fileAt source: URL, assetLocalID: String?, now: Date = .now) throws -> Photo {
        try importPhoto(fileAt: source, assetLocalID: assetLocalID, now: now, link: nil).photo
    }

    /// A private preview keeps its own copy even when the archive knows the same picture.
    /// Until Record, picking again cannot create a row, repair a file or change an existing link.
    public func stageStory(fileAt source: URL, assetLocalID: String?) throws -> PhotoStoryDraft {
        try Task.checkCancellation()
        let hash = try PhotoImport.sha256(of: source)
        let existing = try photos.photo(sha256: hash)
        let id = UUID()
        let folder = try PhotoStoryDraft.directory(under: root)
        let preview = folder.appending(path: "\(id.uuidString).jpg")
        do {
            let size = try writeCopy(source, preview)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: preview.path)
            #endif
            try Task.checkCancellation()
            let photo = try existing ?? Self.preparedPhoto(id: PhotoID(), assetLocalID: assetLocalID, sha256: hash,
                                                         metadata: PhotoImport.metadata(of: source), size: size, now: .now)
            return PhotoStoryDraft(id: id, photo: photo, previewURL: preview, root: root, photos: photos, existing: existing != nil)
        } catch {
            try? FileManager.default.removeItem(at: preview)
            throw error
        }
    }

    public func discardStory(_ draft: PhotoStoryDraft) {
        draft.discard(under: root)
    }

    /// Launch only, before the first picker or recording can start.
    public nonisolated static func discardAbandonedStories(root: URL) throws {
        let folder = try PhotoStoryDraft.directory(under: root, create: false)
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return }
        for name in try fm.contentsOfDirectory(atPath: folder.path)
        where name.hasSuffix(".jpg") && UUID(uuidString: String(name.dropLast(4))) != nil {
            _ = deleteIfPresent(folder.appending(path: name))
        }
    }

    /// The session lets go of its photo; when nothing else holds the photo, its row and then its file go.
    public func removeFromStory(_ session: SessionID) throws {
        ArchiveAccess.lock.lock()
        defer { ArchiveAccess.lock.unlock() }
        guard let gone = try photos.letGo(of: session) else { return }
        // As in `remove`: a file that will not delete is a file with no row, and the next sweep takes it.
        try? FileManager.default.removeItem(at: directory.appending(path: gone.fileName))
    }

    private func importPhoto(fileAt source: URL, assetLocalID: String?, now: Date, link subject: PhotoSubject?,
                             recordNew: (@Sendable (Database, PhotoID) throws -> Void)? = nil) throws -> (photo: Photo, isNew: Bool) {
        let sha256 = try PhotoImport.sha256(of: source)
        if let stored = try photos.photo(sha256: sha256) {
            if !FileManager.default.fileExists(atPath: url(for: stored).path) { _ = try writeFile(from: source, named: stored.fileName) }
            if let subject { try photos.link(stored.id, to: subject) }
            return (stored, false)
        }
        let metadata = try PhotoImport.metadata(of: source)
        let id = PhotoID()
        let fileName = Self.fileName(for: id)
        let size = try writeFile(from: source, named: fileName)
        let photo = Self.preparedPhoto(id: id, assetLocalID: assetLocalID, sha256: sha256, metadata: metadata, size: size, now: now)
        do {
            if let subject {
                try photos.insert(photo, linkingTo: subject, alsoWriting: { db in try recordNew?(db, photo.id) })
            } else {
                try photos.insert(photo)
            }
        } catch {
            try? FileManager.default.removeItem(at: url(for: photo))
            throw error
        }
        return (photo, true)
    }

    private static func preparedPhoto(id: PhotoID, assetLocalID: String?, sha256: String, metadata: PhotoImport.Metadata,
                                      size: (width: Int, height: Int), now: Date) -> Photo {
        Photo(id: id, fileName: fileName(for: id), assetLocalID: assetLocalID,
              takenAt: metadata.takenAt, takenOrigin: metadata.takenAt == nil ? nil : .exif,
              lat: metadata.lat, lon: metadata.lon, locationOrigin: metadata.lat == nil ? nil : .exif,
              sha256: sha256, pixelWidth: size.width, pixelHeight: size.height, addedAt: now)
    }

    /// Writes the downscaled copy to `.<name>.partial`, then renames it to `<name>`. A failure leaves no partial file.
    private func writeFile(from source: URL, named fileName: String) throws -> (width: Int, height: Int) {
        let folder = try PhotoLocation.directory(under: root)
        let partial = folder.appending(path: ".\(fileName.dropLast(4)).partial")
        do {
            let size = try writeCopy(source, partial)
            try FileManager.default.moveItem(at: partial, to: folder.appending(path: fileName))
            return size
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    /// Unlinks; when no page is left, deletes the row, then the file.
    public func remove(_ photo: PhotoID, from subject: PhotoSubject) throws {
        ArchiveAccess.lock.lock()
        defer { ArchiveAccess.lock.unlock() }
        guard let gone = try photos.unlink(photo, from: subject) else { return }
        // The row is already gone. A file that will not delete is a file with no row: the next sweep takes it.
        try? FileManager.default.removeItem(at: directory.appending(path: gone.fileName))
    }

    public func setCover(_ photo: PhotoID, of subject: PhotoSubject) throws {
        try photos.setCover(photo, of: subject)
    }

    public func reorder(_ photos: [PhotoID], of subject: PhotoSubject) throws {
        try self.photos.reorder(photos, of: subject)
    }

    public nonisolated func url(for photo: Photo) -> URL { directory.appending(path: photo.fileName) }

    public struct Swept: Sendable, Equatable {
        public var rows: Int
        public var files: Int
        public init(rows: Int, files: Int) { self.rows = rows; self.files = files }
    }

    /// The sweep below, as one actor call with no suspension point, so it never runs between an add's file and its row.
    /// Settings runs it before every copy is made (an export, or the safety copy before a restore is staged), so a
    /// photo whose page was deleted in this run does not travel in the copy.
    @discardableResult
    public func sweep() throws -> Swept {
        try Self.sweep(root: root, photos: photos)
    }

    /// Decision 10: unlinked rows and their files; files with no row; `.partial` files. Never a row whose file is missing.
    /// Only `.jpg` and `.partial` names are the library's own; anything else in the folder stays.
    /// It runs at launch, before any `add` can run, and through the actor's `sweep()` before a copy is made. This static
    /// form is not serialised with `add`: a sweep during an add could remove the new file before its row exists, so any
    /// call after launch must go through the actor.
    @discardableResult
    public static func sweep(root: URL, photos: PhotoRepository) throws -> Swept {
        ArchiveAccess.lock.lock()
        defer { ArchiveAccess.lock.unlock() }
        let directory = try PhotoLocation.directory(under: root)
        let expected = PhotoLocation.path(under: root.resolvingSymlinksInPath())
        guard directory.resolvingSymlinksInPath().standardizedFileURL.path == expected.standardizedFileURL.path
        else { throw CocoaError(.fileReadNoPermission) }
        let orphans = try photos.deleteUnlinked()
        // Enumerate the directory once. A removed row's spelling may still name a surviving
        // photo on a case-insensitive volume. A stored path must never direct this sweep.
        let known = Set(try photos.fileNames().map { $0.lowercased() })
        var files = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
        where (name.hasSuffix(".jpg") || name.hasSuffix(".partial")) && !known.contains(name.lowercased()) {
            if deleteIfPresent(directory.appending(path: name)) { files += 1 }
        }
        return Swept(rows: orphans.count, files: files)
    }

    private static func fileName(for photo: PhotoID) -> String { "\(photo.rawValue).jpg" }

    /// True when a file was there and is now gone.
    static func deleteIfPresent(_ file: URL) -> Bool {
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        return (try? FileManager.default.removeItem(at: file)) != nil
    }
}

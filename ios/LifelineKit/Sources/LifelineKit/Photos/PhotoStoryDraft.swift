import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Synchronization

/// The picker owns a draft until the recorder claims it. Copies of the value
/// share that decision, so a delayed cancellation can only discard a preview.
public struct PhotoStoryDraft: Identifiable, Sendable {
    public let id: UUID
    public let photo: Photo
    public let previewURL: URL
    private let root: URL
    private let photos: PhotoRepository
    private let existing: Bool

    private final class Ownership: Sendable {
        enum State: Equatable { case preview, session(SessionID), discarded }
        let state = Mutex<State>(.preview)
    }
    private let ownership = Ownership()

    init(id: UUID, photo: Photo, previewURL: URL, root: URL, photos: PhotoRepository, existing: Bool) {
        self.id = id
        self.photo = photo
        self.previewURL = previewURL
        self.root = root
        self.photos = photos
        self.existing = existing
    }

    /// A sibling of Lifeline, outside the archive and the photo sweep, on
    /// the same volume so Record can rename the prepared JPEG in one step.
    static func directory(under root: URL, create: Bool = true) throws -> URL {
        let name = "Lifeline-photo-drafts"
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        let fm = FileManager.default
        if create { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        guard fm.fileExists(atPath: folder.path) else { return folder }
        let expected = root.resolvingSymlinksInPath().appending(path: name)
        guard folder.resolvingSymlinksInPath().standardizedFileURL.path == expected.standardizedFileURL.path
        else { throw CocoaError(.fileReadNoPermission) }
        if create {
            try AudioLocation.applyBackupExclusion(to: folder)
            #if os(iOS)
            try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.path)
            #endif
        }
        return folder
    }

    func discard(under root: URL) {
        ownership.state.withLock { state in
            guard self.root == root, state == .preview else { return }
            state = .discarded
            if (try? Self.directory(under: root, create: false)) != nil { _ = PhotoLibrary.deleteIfPresent(previewURL) }
        }
    }

    /// The session and a new photo share one transaction. The rename runs
    /// before commit. If the process dies there, the ordinary launch sweep
    /// removes the unreferenced file. A missing older copy is repaired only
    /// when the exact photo that was previewed still exists.
    func commit(_ session: Session, in sessions: SessionRepository) throws -> Session {
        try ownership.state.withLock { state in
            guard state == .preview, photos.sharesArchive(with: sessions),
                  session.subjectPhotoID == nil || session.subjectPhotoID == photo.id
            else { throw PhotoImport.Error.unreadable }
            let saved = try ArchiveAccess.lock.withLock { try transfer(session, in: sessions) }
            state = .session(saved.id)
            return saved
        }
    }

    private func transfer(_ session: Session, in sessions: SessionRepository) throws -> Session {
        let fm = FileManager.default
        _ = try Self.directory(under: root, create: false)
        _ = try Self.previewImage(at: previewURL)
        let destination = try archiveURL()
        // The preview came from the picker. The saved copy with the same
        // original hash may have been damaged since it was first imported.
        let reuseFile = existing && fm.fileExists(atPath: destination.path)
        if reuseFile { _ = try Self.previewImage(at: destination) }
        var moved = false
        do {
            return try sessions.db.writer.write { db in
                let stored = try Photo.filter(Column("sha256") == photo.sha256).fetchOne(db)
                if existing {
                    guard stored?.id == photo.id, stored?.fileName == photo.fileName else { throw PhotoImport.Error.unreadable }
                } else {
                    guard stored == nil else { throw PhotoImport.Error.unreadable }
                    try photo.insert(db)
                }
                var row = session
                row.subjectPhotoID = photo.id
                try row.insert(db)
                if reuseFile {
                    try fm.removeItem(at: previewURL)
                } else {
                    try fm.moveItem(at: previewURL, to: destination)
                    moved = true
                }
                return row
            }
        } catch {
            if moved { try? fm.moveItem(at: destination, to: previewURL) }
            throw error
        }
    }

    /// Only for Lifeline's downscaled copies. A truncated JPEG can yield
    /// pixels, so check the entire image both at preview and at handoff.
    public static func previewImage(at url: URL) throws -> CGImage {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw PhotoImport.Error.unreadable }
        return image
    }

    /// Called only after the recorder has proved the attempt has no audio.
    /// A reused photo remains exactly as it was. A newly inserted row may
    /// have acquired another home during startup.
    func deleteEmptySession(_ id: SessionID, in sessions: SessionRepository) throws {
        try ownership.state.withLock { state in
            guard state == .session(id), photos.sharesArchive(with: sessions) else { throw PhotoImport.Error.unreadable }
            try ArchiveAccess.lock.withLock {
                let removeFile = try sessions.db.writer.write { db in
                    guard let row = try Session.fetchOne(db, key: id.rawValue), row.endedAt == nil,
                          row.subjectPhotoID == photo.id else { throw PhotoImport.Error.unreadable }
                    _ = try Session.deleteOne(db, key: id.rawValue)
                    guard !existing, let gone = try PhotoRepository.deleteIfHomeless(photo.id, in: db),
                          gone.fileName == photo.fileName else { return false }
                    return try Int.fetchOne(db, sql: "select 1 from photo where file_name = ? collate nocase limit 1",
                                            arguments: [photo.fileName]) == nil
                }
                if removeFile, let file = try? archiveURL() {
                    // The launch sweep retries an interrupted unlink.
                    _ = PhotoLibrary.deleteIfPresent(file)
                }
            }
            state = .discarded
        }
    }

    private func archiveURL() throws -> URL {
        let name = photo.fileName
        guard !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"), !name.utf8.contains(0),
              name.lowercased().hasSuffix(".jpg") else { throw PhotoImport.Error.unreadable }
        let folder = try PhotoLocation.directory(under: root)
        let expected = PhotoLocation.path(under: root.resolvingSymlinksInPath())
        guard folder.resolvingSymlinksInPath().standardizedFileURL.path == expected.standardizedFileURL.path
        else { throw CocoaError(.fileReadNoPermission) }
        return folder.appending(path: name)
    }
}

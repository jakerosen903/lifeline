import AVFoundation
import Foundation
import GRDB
import ImageIO

/// Work from the checkpointed database, so a new recording or an abandoned file
/// beside it cannot enter the copy. Restore checks the extracted files too.
enum BackupValidation {
    struct Inventory {
        let audio: [String]
        let photos: [String]
        let unreadableAudio: Int
        let unreadablePhotos: Int
        var isComplete: Bool { unreadableAudio == 0 && unreadablePhotos == 0 }
    }

    enum Failure: LocalizedError, Equatable {
        case invalidDatabase, wrongCounts, unsafeMedia, unexpectedMedia

        var errorDescription: String? {
            switch self {
            case .invalidDatabase: "Lifeline couldn’t verify the database in this copy."
            case .wrongCounts: "The contents of this copy don’t match its summary."
            case .unsafeMedia: "This copy contains an unsafe file name or link."
            case .unexpectedMedia: "This copy contains recordings or photos that don’t belong to its database."
            }
        }
    }

    static func inspect(database: URL, media: URL, manifest: BackupManifest? = nil) throws -> Inventory {
        let references: References
        do {
            references = try readDatabase(database, manifest: manifest)
        } catch let error as Failure {
            throw error
        } catch {
            throw Failure.invalidDatabase
        }
        let audio = try inspectFiles(in: media.appending(path: Backup.audioDirectory), suffix: ".m4a",
                                     expected: Array(references.audio.keys), restoring: manifest != nil) { url in
            playable(url, verifiedMs: references.audio[url.lastPathComponent] ?? 0)
        }
        let photos = try inspectFiles(in: media.appending(path: Backup.photosDirectory), suffix: ".jpg",
                                      expected: references.photos, restoring: manifest != nil, readable: decodablePhoto)
        let inventory = Inventory(audio: audio.names, photos: photos.names,
                                  unreadableAudio: audio.unreadable, unreadablePhotos: photos.unreadable)
        // A missing file also changes the totals. Preserve the more useful per-kind
        // diagnosis for the caller so the owner knows what couldn't be recovered.
        if let manifest, inventory.isComplete {
            guard (manifest.unreadableAudio ?? 0) == 0, (manifest.unreadablePhotos ?? 0) == 0,
                  manifest.audioFiles == audio.names.count, manifest.audioBytes == audio.bytes,
                  (manifest.photoFiles == nil && manifest.photoBytes == nil)
                    || (manifest.photoFiles == photos.names.count && manifest.photoBytes == photos.bytes)
            else { throw Failure.wrongCounts }
        }
        return inventory
    }

    private struct References {
        let audio: [String: Int]
        let photos: [String]
    }

    private struct Recording: FetchableRecord, Decodable {
        let name: String
        let duration: Int
    }

    private static func readDatabase(_ url: URL, manifest: BackupManifest?) throws -> References {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Failure.invalidDatabase }
        var configuration = Configuration()
        // A stand-alone WAL snapshot has no -shm file. Let SQLite create its
        // transient sidecars while keeping SQL writes to this connection off.
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA query_only = ON") }
        let source = try DatabaseQueue(path: url.path, configuration: configuration)
        let snapshot: DatabaseQueue
        if let manifest {
            try source.read { db in
                try checkIntegrity(db)
                let versions = Migrations.versions
                let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations")
                guard !applied.isEmpty, applied.count <= versions.count,
                      Set(applied) == Set(versions.prefix(applied.count)) else { throw Failure.invalidDatabase }
                guard versions[applied.count - 1] == manifest.schemaVersion else { throw Failure.wrongCounts }
            }
            if manifest.schemaVersion != Migrations.currentSchemaVersion {
                // An empty SQLite path opens a private temporary database that
                // disappears on close. Keep the staged version intact for launch.
                snapshot = try DatabaseQueue(path: "")
                try source.backup(to: snapshot)
                try Migrations.migrator.migrate(snapshot)
                try snapshot.read { try checkIntegrity($0) }
            } else {
                snapshot = source
            }
        } else {
            snapshot = source
        }
        return try snapshot.read { db in
            let verified = try db.columns(in: "session").contains { $0.name == "verified_duration_ms" }
            let hasPhotos = try db.tableExists("photo")
            if let manifest {
                // The migrated database must support the launch checks and have
                // no pending deletion requests to replay against the new files.
                guard verified, hasPhotos,
                      try Int.fetchOne(db, sql: "SELECT 1 FROM recording_cleanup LIMIT 1") == nil
                else { throw Failure.invalidDatabase }
                guard try Int.fetchOne(db, sql: "SELECT count(*) FROM session") == manifest.sessions,
                      try Int.fetchOne(db, sql: "SELECT count(*) FROM memory WHERE created_from_candidate_id IS NOT NULL") == manifest.memories
                else { throw Failure.wrongCounts }
            }
            // Text imports have an empty path. Shared recordings need just one
            // archive entry, long enough for every session using it.
            let recordings = try Recording.fetchAll(db, sql: """
                SELECT audio_path AS name, \(verified ? "coalesce(max(verified_duration_ms), 0)" : "0") AS duration
                FROM session WHERE audio_path <> '' GROUP BY audio_path
                """)
            let photos = hasPhotos ? try String.fetchAll(db, sql: "SELECT file_name FROM photo") : []
            var audio: [String: Int] = [:]
            for recording in recordings {
                guard audio.updateValue(recording.duration, forKey: recording.name) == nil else { throw Failure.unsafeMedia }
            }
            return References(audio: audio, photos: photos)
        }
    }

    private static func checkIntegrity(_ db: Database) throws {
        guard try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"],
              try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil else { throw Failure.invalidDatabase }
    }

    private struct Files {
        var names: [String] = []
        var bytes: Int64 = 0
        var unreadable = 0
    }

    private static func inspectFiles(in directory: URL, suffix: String, expected: [String], restoring: Bool,
                                     readable: (URL) -> Bool) throws -> Files {
        let fm = FileManager.default
        guard expected.allSatisfy({ name in
            !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\") && !name.utf8.contains(0)
                && name.lowercased().hasSuffix(suffix)
        }), Set(expected.map { $0.lowercased() }).count == expected.count else { throw Failure.unsafeMedia }
        let present: Set<String>
        do {
            let attributes = try fm.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw Failure.unsafeMedia }
            present = Set(try fm.contentsOfDirectory(atPath: directory.path))
        } catch CocoaError.fileReadNoSuchFile {
            return Files(unreadable: expected.count)
        }
        if restoring && !present.isSubset(of: expected) { throw Failure.unexpectedMedia }
        var result = Files()
        for name in expected.sorted() {
            guard present.contains(name) else {
                result.unreadable += 1
                continue
            }
            let url = directory.appending(component: name)
            let attributes = try fm.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber else { throw Failure.unsafeMedia }
            // Existing bytes can still be worth saving in a rescue copy.
            result.names.append(name)
            result.bytes += size.int64Value
            if !autoreleasepool(invoking: { readable(url) }) { result.unreadable += 1 }
        }
        return result
    }

    private static func playable(_ url: URL, verifiedMs: Int) -> Bool {
        do {
            // Use the recorder's tolerance. Elapsed wall time and transcript
            // timestamps are unreliable for older or interrupted recordings.
            let duration = try SegmentPlayer.durationMs(at: url)
            guard verifiedMs >= 0, duration >= verifiedMs - 100 else { return false }
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else { return false }
            var frames = 0.0
            while frames < Double(file.length) {
                try file.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                frames += Double(buffer.frameLength)
            }
            // AAC priming and padding can add a few packets to the reported duration.
            return frames > 0 && frames + 3 * 1_024 >= Double(duration) * format.sampleRate / 1_000
        } catch {
            return false
        }
    }

    private static func decodablePhoto(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil
        else { return false }
        return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }
}

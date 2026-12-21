import Foundation
import Testing
import GRDB
@testable import LifelineKit

/// Writes the UI tests' restore fixtures when asked (`LIFELINE_WRITE_FIXTURES=<dir>`); a no-op
/// otherwise. Run once and commit the files; they are tiny and invented.
@Test(.enabled(if: ProcessInfo.processInfo.environment["LIFELINE_WRITE_FIXTURES"] != nil))
func writeRestoreFixtureArchives() throws {
    let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIFELINE_WRITE_FIXTURES"]!)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

    try restoreFixture(schema: "v8", title: "The orange house", text: "we lived in an orange house",
                       audio: "a.m4a", includeAudio: true, to: out.appending(path: "fixture-v8.lifeline"))
    try restoreFixture(schema: "v7", title: "The canal", text: "the canal behind the house",
                       audio: "s1.m4a", includeAudio: false, to: out.appending(path: "fixture-v7-missing-audio.lifeline"))
}

/// Use the actual pre-photo schemas so a successful UI restore has to migrate its database.
private func restoreFixture(schema: String, title: String, text: String, audio: String, includeAudio: Bool, to archive: URL) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "fixture-\(schema)-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try AudioLocation.directory(under: root)
    let queue = try DatabaseQueue(path: root.appending(path: "Lifeline/lifeline.sqlite").path)
    try Migrations.migrator.migrate(queue, upTo: schema)
    let words = text.split(separator: " ").map(String.init)
    let duration = words.count * 500
    let card = MemoryOut(ref: "m1", title: title, quote: text, segmentSpan: .init(startWord: 0, endWord: words.count - 1),
                         peopleRefs: [], placeText: nil, anchors: [], collectionHint: nil, chapterHint: nil, confidence: 0.9)
    try queue.write { db in
        try db.execute(sql: """
            INSERT INTO session (id, started_at, ended_at, audio_path, stage_log, landing_choice_made)
            VALUES ('s1', '2026-09-01 12:00:00', '2026-09-01 12:00:03', ?, '[]', 1)
            """, arguments: [audio])
        try db.execute(sql: """
            INSERT INTO segment (id, session_id, "index", start_ms, end_ms, text, status)
            VALUES ('g1', 's1', 0, 0, ?, ?, 'extracted')
            """, arguments: [duration, text])
        for (i, word) in words.enumerated() {
            try Word(segmentID: .init(rawValue: "g1"), index: i, text: word, startMs: i * 500, endMs: (i + 1) * 500).insert(db)
        }
        try db.execute(sql: """
            INSERT INTO candidate (id, segment_id, extractor_version, ordinal, kind, payload, confidence, status, created_at)
            VALUES ('c1', 'g1', 'v4', 0, 'memory', ?, 0.9, 'accepted', '2026-09-01')
            """, arguments: [try CandidatePayload.encode(card)])
        try db.execute(sql: """
            INSERT INTO memory (id, title, summary_quote, visibility, created_from_candidate_id, created_at)
            VALUES ('m1', ?, ?, 'timeline', 'c1', '2026-09-01')
            """, arguments: [title, text])
        try db.execute(sql: """
            INSERT INTO memory_span (memory_id, segment_id, start_ms, end_ms, "order") VALUES ('m1', 'g1', 0, ?, 0)
            """, arguments: [duration])
    }
    if includeAudio { try BackupTone.write(to: directory.appending(path: audio), durationMs: duration) }
    let manifest = try Backup.export(root: root, appVersion: "fixture", to: archive)
    #expect(manifest.schemaVersion == schema && manifest.audioFiles == (includeAudio ? 1 : 0))
}

/// Writes the UI tests' photos to pick (`LIFELINE_WRITE_FIXTURES=<dir>`); a no-op otherwise. The first, an invented image:
/// orange with a white circle, a camera date, a GPS point and orientation 6, so the stored copy must turn upright.
@Test(.enabled(if: ProcessInfo.processInfo.environment["LIFELINE_WRITE_FIXTURES"] != nil))
func writePhotoFixture() throws {
    let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIFELINE_WRITE_FIXTURES"]!)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    try GeneratedPhoto.write(to: out.appending(path: "photo-orange.jpg"), width: 3000, height: 2000, rgb: 0xE07A2E,
                             takenAt: "2012:06:14 15:32:10", gps: (0.5, -30.0), orientation: 6)
    // Part 4: a second photo to pick with the first. Another colour and date, so the two have different hashes and captions.
    try GeneratedPhoto.write(to: out.appending(path: "photo-green.jpg"), width: 1600, height: 1200, rgb: 0x4E7D4A,
                             takenAt: "2005:03:02 09:15:00")
}

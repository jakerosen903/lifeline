import AVFoundation
import Foundation
import Testing
@testable import LifelineKit

@Test func clampKeepsRangeInsideFile() {
    #expect(SegmentPlayer.clamp(MsRange(start: 1_000, end: 99_000), toDurationMs: 5_000) == MsRange(start: 1_000, end: 5_000))
    #expect(SegmentPlayer.clamp(MsRange(start: 9_000, end: 9_500), toDurationMs: 5_000) == MsRange(start: 5_000, end: 5_000))
    #expect(SegmentPlayer.clamp(MsRange(start: -5, end: 100), toDurationMs: 5_000) == MsRange(start: 0, end: 100))
}

private func writeSine(seconds: Int) async throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
    let w = AudioFileWriter()
    try await w.open(url: url, format: CaptureFormat.format)
    for i in 0..<(seconds * 10) {
        let b = AudioFixtures.sine(durationMs: 100)
        try await w.write(AudioChunk(buffer: b, startMs: i * 100, durationMs: 100, levelDb: rmsDb(b)))
    }
    try await w.close()
    return url
}

@Test func fileDurationIsAvailableWithoutTranscriptionOrPlayback() async throws {
    let url = try await writeSine(seconds: 2)
    defer { try? FileManager.default.removeItem(at: url) }
    let duration = try SegmentPlayer.durationMs(at: url)
    #expect(abs(duration - 2_000) < 100)
}

@Test func emptyAndInvalidAudioCannotBeVerified() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    for data in [Data(), Data("not audio".utf8)] {
        try data.write(to: url)
        #expect(throws: (any Error).self) { try SegmentPlayer.durationMs(at: url) }
    }
}

/// The app has a single audio output, including across different screens.
@Suite(.serialized)
struct SegmentPlayerTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIFELINE_SKIP_AUDIO_TESTS"] == nil))
    @MainActor func playStartsAtRangeStartAndStopsAtRangeEnd() async throws {
        let url = try await writeSine(seconds: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        let player = SegmentPlayer()
        try player.play(url: url, range: MsRange(start: 1_000, end: 2_000))
        #expect(player.isPlaying)
        #expect(player.positionMs >= 1_000)
        try await Task.sleep(for: .milliseconds(1_400))
        #expect(!player.isPlaying)
        #expect(player.playingRange == nil)
    }

    @Test @MainActor func stopClearsState() async throws {
        let url = try await writeSine(seconds: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let player = SegmentPlayer()
        try player.play(url: url, range: MsRange(start: 0, end: 1_000))
        player.stop()
        #expect(!player.isPlaying && player.playingRange == nil)
    }

    @Test @MainActor func playingAMissingFileThrows() {
        let player = SegmentPlayer()
        #expect(throws: (any Error).self) {
            try player.play(url: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).m4a"), range: MsRange(start: 0, end: 10))
        }
        #expect(!player.isPlaying)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIFELINE_SKIP_AUDIO_TESTS"] == nil))
    @MainActor func recordingCanReachTheEndAndReplacesTheClip() async throws {
        let url = try await writeSine(seconds: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        let duration = try SegmentPlayer.durationMs(at: url)
        let clip = SegmentPlayer()
        let full = SegmentPlayer()
        defer { SegmentPlayer.stopActivePlayback() }
        try clip.play(url: url, range: MsRange(start: 0, end: 1_000))
        try full.playRecording(url: url, fromMs: 1_500)
        #expect(!clip.isPlaying && clip.playingRange == nil)
        #expect(full.isPlayingRecording && full.isPlaying)
        #expect(full.playingRange == MsRange(start: 0, end: duration))
        #expect(full.recordingPositionMs == 1_500)
        full.seekRecording(toMs: -100)
        #expect(full.recordingPositionMs == 0)
        full.seekRecording(toMs: duration - 500)
        #expect(full.positionMs >= duration - 500)
        try await Task.sleep(for: .milliseconds(900))
        #expect(!full.isPlaying && !full.isPlayingRecording && full.playingRange == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIFELINE_SKIP_AUDIO_TESTS"] == nil))
    @MainActor func clipsReplaceTheRecordingAndCannotBeScrubbed() async throws {
        let url = try await writeSine(seconds: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        let player = SegmentPlayer()
        try player.playRecording(url: url)
        try player.play(url: url, range: MsRange(start: 0, end: 1_000))
        player.seekRecording(toMs: 2_000)
        #expect(!player.isPlayingRecording && player.isPlaying)
        #expect(player.positionMs < 1_000)
        SegmentPlayer.stopActivePlayback()
        #expect(!player.isPlaying && player.playingRange == nil)
    }

    @Test @MainActor func missingRecordingAndEmptyClipThrow() async throws {
        let player = SegmentPlayer()
        let url = try await writeSine(seconds: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: SegmentPlayer.PlaybackError.self) {
            try player.play(url: url, range: MsRange(start: 2_000, end: 3_000))
        }
        #expect(throws: (any Error).self) {
            try player.playRecording(url: url.appending(path: "missing.m4a"))
        }
        #expect(!player.isPlayingRecording && player.playingRange == nil)
    }
}

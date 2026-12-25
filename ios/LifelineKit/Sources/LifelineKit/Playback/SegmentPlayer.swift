import AVFoundation
import Observation

/// A clip and its full recording share one audio output. Starting either stops playback on any other screen.
@MainActor
@Observable
public final class SegmentPlayer {
    public enum PlaybackError: LocalizedError {
        case noAudio, couldNotStart

        public var errorDescription: String? {
            switch self {
            case .noAudio: "There is no playable audio in this part of the recording."
            case .couldNotStart: "Playback could not start. Try again."
            }
        }
    }

    private static weak var active: SegmentPlayer?
    public private(set) var playingRange: MsRange?
    public private(set) var isPlayingRecording = false
    /// The scrubber observes this value. Clip playback does not need to redraw every tick.
    public private(set) var recordingPositionMs: Milliseconds = 0
    private var player: AVAudioPlayer?
    private var timer: Task<Void, Never>?

    public init() {}

    public var isPlaying: Bool { player?.isPlaying ?? false }

    public var positionMs: Milliseconds {
        guard let player else { return 0 }
        return Int((player.currentTime * 1_000).rounded())
    }

    /// Probe local media without activating audio output. A container header alone is not enough.
    public nonisolated static func durationMs(at url: URL) throws -> Milliseconds {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_024) else {
            throw PlaybackError.noAudio
        }
        try file.read(into: buffer)
        guard buffer.frameLength > 0 else { throw PlaybackError.noAudio }
        return try duration(of: AVAudioPlayer(contentsOf: url))
    }

    private nonisolated static func duration(of player: AVAudioPlayer) throws -> Milliseconds {
        guard let ms = Int(exactly: (player.duration * 1_000).rounded()), ms > 0 else { throw PlaybackError.noAudio }
        return ms
    }

    /// Starts playback at `range.start` and stops at `range.end`, clamped to the file.
    public func play(url: URL, range: MsRange) throws {
        try start(url: url, clip: range, fromMs: range.start)
    }

    /// The full file can outlast its last word by any amount, or have no words at all.
    public func playRecording(url: URL, fromMs: Milliseconds = 0) throws {
        try start(url: url, clip: nil, fromMs: fromMs)
    }

    private func start(url: URL, clip: MsRange?, fromMs: Milliseconds) throws {
        Self.stopActivePlayback()
        let p = try AVAudioPlayer(contentsOf: url)
        let duration = try Self.duration(of: p)
        let range = Self.clamp(clip ?? MsRange(start: 0, end: duration), toDurationMs: duration)
        guard range.duration > 0 else { throw PlaybackError.noAudio }
        // Pressing Play with the scrubber at the very end replays from the beginning.
        let start = fromMs >= range.end ? range.start : max(range.start, fromMs)
        p.currentTime = Double(start) / 1_000
        guard p.play() else { throw PlaybackError.couldNotStart }
        player = p
        Self.active = self
        playingRange = range
        isPlayingRecording = clip == nil
        recordingPositionMs = isPlayingRecording ? start : 0
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    /// A clip that replaced the recording while the slider was on screen must not move.
    public func seekRecording(toMs target: Milliseconds) {
        guard isPlayingRecording, let player, let range = playingRange else { return }
        guard target < range.end else { stop(); return }
        recordingPositionMs = max(0, target)
        player.currentTime = Double(recordingPositionMs) / 1_000
    }

    public static func stopActivePlayback() { active?.stop() }

    public func stop() {
        timer?.cancel()
        timer = nil
        player?.stop()
        player = nil
        playingRange = nil
        isPlayingRecording = false
        recordingPositionMs = 0
        if Self.active === self { Self.active = nil }
    }

    private func tick() {
        guard let player, let range = playingRange else { return }
        if !player.isPlaying || positionMs >= range.end { stop(); return }
        if isPlayingRecording { recordingPositionMs = positionMs }
    }

    public nonisolated static func clamp(_ range: MsRange, toDurationMs duration: Milliseconds) -> MsRange {
        let start = min(max(0, range.start), duration)
        let end = min(max(start, range.end), duration)
        return MsRange(start: start, end: end)
    }
}

import AVFoundation
@testable import LifelineKit

/// Invented sound in the same AAC format as a recording. The file must be closed
/// before a synchronous export can inspect and copy its completed index.
enum BackupTone {
    static func write(to url: URL, durationMs: Int = 1_000, hz: Double = 440) throws {
        let buffer = AudioFixtures.sine(durationMs: durationMs, hz: hz)
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: buffer.format.sampleRate,
            AVNumberOfChannelsKey: buffer.format.channelCount,
            AVEncoderBitRateKey: AudioFileWriter.bitRate,
        ])
        defer { file.close() }
        try file.write(from: buffer)
    }
}

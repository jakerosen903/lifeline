import AVFoundation

/// One buffer of captured audio with its position on the file clock and its level.
/// `@unchecked` because the buffer is handed from the source to the session and never
/// shared after that; consumers must not retain it past the call.
public struct AudioChunk: @unchecked Sendable {
    public let buffer: AVAudioPCMBuffer
    public let startMs: Milliseconds
    public let durationMs: Milliseconds
    /// RMS level in dBFS.
    public let levelDb: Float

    public init(buffer: AVAudioPCMBuffer, startMs: Milliseconds, durationMs: Milliseconds, levelDb: Float) {
        self.buffer = buffer; self.startMs = startMs; self.durationMs = durationMs; self.levelDb = levelDb
    }

    public var range: MsRange { MsRange(start: startMs, end: startMs + durationMs) }

    /// A separate PCM buffer for the speech queue. Never hand the borrowed tap buffer to a later task.
    func ownedCopy() -> AudioChunk? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, target) {
            guard let src = from.mData, let dst = to.mData, from.mDataByteSize <= to.mDataByteSize else { return nil }
            dst.copyMemory(from: src, byteCount: Int(from.mDataByteSize))
        }
        return AudioChunk(buffer: copy, startMs: startMs, durationMs: durationMs, levelDb: levelDb)
    }
}

public enum AudioSourceEvent: Sendable {
    case chunk(AudioChunk)
    case interrupted
    case resumed
}

/// Where audio comes from: the microphone on iOS, a fake in tests.
public protocol AudioSource: Sendable {
    var format: AVAudioFormat { get }
    func start() async throws -> AsyncStream<AudioSourceEvent>
    func stop() async
    /// Stops delivering chunks without ending the stream. Frame counting continues where it left off at `resume`.
    func pause() async
    func resume() async throws
}

/// Where audio goes: the m4a file, a fake in tests.
public protocol AudioSink: Sendable {
    func open(url: URL, format: AVAudioFormat) async throws
    func write(_ chunk: AudioChunk) async throws
    func close() async throws
}

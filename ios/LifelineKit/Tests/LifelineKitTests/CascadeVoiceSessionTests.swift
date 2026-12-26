import Foundation
import Testing
@testable import LifelineKit

private struct Harness {
    let src = FakeAudioSource(), tr = FakeTranscriber(), sink = FakeAudioSink(), output = FakeVoiceOutput()
    let log = LogCollector()
    let vs: CascadeVoiceSession
    init() {
        let log = self.log
        vs = CascadeVoiceSession(source: src, sink: sink, transcriber: tr, output: output,
                                 timing: .init(finalizeGraceMs: 700, finalizeTimeoutMs: 1_500),
                                 log: { log.append($0) })
    }
}

final class LogCollector: Sendable {
    private let lines = Mutex<[String]>([])
    func append(_ s: String) { lines.withLock { $0.append(s) } }
    var all: [String] { lines.withLock { $0 } }
}
import Synchronization

private func firstEvent(_ events: AsyncStream<VoiceEvent>, where match: @escaping @Sendable (VoiceEvent) -> Bool, timeoutMs: Int = 3_000) async throws -> VoiceEvent {
    try await withThrowingTaskGroup(of: VoiceEvent?.self) { group in
        group.addTask { for await e in events where match(e) { return e }; return nil }
        group.addTask { try await Task.sleep(for: .milliseconds(timeoutMs)); return nil }
        let first = try await group.next() ?? nil
        group.cancelAll()
        return try #require(first, "timed out waiting for event")
    }
}

private func collectUntil(_ events: AsyncStream<VoiceEvent>, timeoutMs: Int = 3_000, _ stop: @escaping @Sendable (VoiceEvent) -> Bool) async throws -> [VoiceEvent] {
    try await withThrowingTaskGroup(of: [VoiceEvent].self) { group in
        group.addTask { var out: [VoiceEvent] = []; for await e in events { out.append(e); if stop(e) { break } }; return out }
        group.addTask { try await Task.sleep(for: .milliseconds(timeoutMs)); return [] }
        let first = try await group.next() ?? []
        group.cancelAll()
        return first
    }
}

private func collect(_ events: AsyncStream<VoiceEvent>, count: Int, timeoutMs: Int = 3_000) async throws -> [VoiceEvent] {
    try await withThrowingTaskGroup(of: [VoiceEvent].self) { group in
        group.addTask { var out: [VoiceEvent] = []; for await e in events { out.append(e); if out.count == count { break } }; return out }
        group.addTask { try await Task.sleep(for: .milliseconds(timeoutMs)); return [] }
        let first = try await group.next() ?? []
        group.cancelAll()
        return first
    }
}

@Test func segmentClosedCarriesWordsInsideRange() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.tr.push(TranscriptResult(text: "the blue door", words: [w("the", 0, 300), w("blue", 300, 700), w("door", 700, 1_100)], range: MsRange(start: 0, end: 1_100), isFinal: true))
    h.tr.push(TranscriptResult(text: "later", words: [w("later", 4_500, 4_900)], range: MsRange(start: 4_500, end: 4_900), isFinal: true))
    h.src.push(speechMs: 0..<4_000, silenceMs: 4_000..<6_000)
    let closed = try await firstEvent(events) { if case .segmentClosed = $0 { true } else { false } }
    guard case .segmentClosed(let seg) = closed else { Issue.record("not a segmentClosed"); return }
    #expect(seg.range == MsRange(start: 0, end: 4_000))
    #expect(seg.words.map(\.text) == ["the", "blue", "door"])
    #expect(seg.text == "the blue door")
    #expect(h.tr.finalizedThrough == [4_000])
}

@Test func anAbandonedBlipEndsSpeaking() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<500, silenceMs: 500..<2_500)
    let seen = try await collectUntil(events) { if case .userPaused = $0 { true } else { false } }
    #expect(seen.filter { $0 != .transcriptionReady } == [.firstWrite(throughMs: 100), .speechStarted(atMs: 0), .userPaused(afterMs: 500)])
    try await h.vs.stop()
    var rest: [VoiceEvent] = []
    for await e in events { rest.append(e) }
    #expect(!rest.contains { if case .segmentClosed = $0 { true } else { false } })
}

@Test func aShortBlipThenPauseEndsSpeakingWithoutASegment() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<500, silenceMs: 500..<500)
    try await Task.sleep(for: .milliseconds(200))
    try await h.vs.pause()
    let seen = try await collectUntil(events) { $0 == .paused }
    #expect(seen.contains(.userPaused(afterMs: 500)))
    #expect(!seen.contains { if case .segmentClosed = $0 { true } else { false } })
    try await h.vs.stop()
    var rest: [VoiceEvent] = []
    for await e in events { rest.append(e) }
    #expect(!rest.contains { if case .segmentClosed = $0 { true } else { false } })
}

@Test func wordsAfterASegmentEndWidenTheNextSegment() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<4_000, silenceMs: 4_000..<6_000)
    // Wait until the session asked for finalization, then deliver the final late (during the grace wait).
    for _ in 0..<50 where h.tr.finalizedThrough.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    #expect(h.tr.finalizedThrough == [4_000])
    h.tr.push(TranscriptResult(text: "we moved house later", words: [w("we", 3_000, 3_400), w("moved", 3_400, 3_900), w("house", 3_900, 4_200), w("later", 4_100, 4_400)], range: MsRange(start: 3_000, end: 4_400), isFinal: true))
    let closed = try await firstEvent(events) { if case .segmentClosed = $0 { true } else { false } }
    guard case .segmentClosed(let seg) = closed else { Issue.record("not a segmentClosed"); return }
    #expect(seg.words.map(\.text) == ["we", "moved", "house"])   // "later" starts at 4_100, outside 0..<4_000
    #expect(seg.range == MsRange(start: 0, end: 4_000))
    // The held word lands in the next segment, whose range widens to contain it.
    h.src.push(speechMs: 6_000..<10_000, silenceMs: 10_000..<12_000)
    h.tr.push(TranscriptResult(text: "", words: [], range: MsRange(start: 10_000, end: 10_000), isFinal: true))
    let next = try await firstEvent(events) { if case .segmentClosed = $0 { true } else { false } }
    guard case .segmentClosed(let seg2) = next else { return }
    #expect(seg2.words.map(\.text) == ["later"])
    #expect(seg2.range == MsRange(start: 4_100, end: 10_000))
    #expect(seg2.words.allSatisfy { seg2.range.contains($0.range.start) })
}

@Test func wordsArrivingDuringStopAreStored() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<4_000)
    for _ in 0..<50 where h.tr.fed.count < 40 { try await Task.sleep(for: .milliseconds(20)) }
    // The last finals only arrive once the transcriber is told to finish: a closing remark after the last pause.
    h.tr.resultsOnFinish.withLock { $0 = [TranscriptResult(text: "a tail", words: [w("a", 0, 500), w("tail", 4_100, 4_500)], range: MsRange(start: 0, end: 4_500), isFinal: true)] }
    try await h.vs.stop()
    var closed: [SegmentTranscript] = []
    for await e in events { if case .segmentClosed(let s) = e { closed.append(s) } }
    #expect(closed.map(\.range) == [MsRange(start: 0, end: 4_000), MsRange(start: 4_100, end: 4_500)])
    #expect(closed.map { $0.words.map(\.text) } == [["a"], ["tail"]])
}

@Test func hungFinalizeDoesNotBlockSegmentCloseOrStop() async throws {
    let h = Harness()
    h.tr.finalizeDelay.withLock { $0 = .seconds(60) }
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<4_000, silenceMs: 4_000..<6_000)
    let closed = try await firstEvent(events) { if case .segmentClosed = $0 { true } else { false } }
    guard case .segmentClosed(let seg) = closed else { Issue.record("not a segmentClosed"); return }
    #expect(seg.range == MsRange(start: 0, end: 4_000))
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await h.vs.stop() }
        group.addTask { try await Task.sleep(for: .seconds(3)); Issue.record("stop() hung behind finalize") }
        try await group.next()
        group.cancelAll()
    }
}

@Test func interruptionClosesOpenSegment() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<5_000)
    h.src.pushInterrupted()
    h.tr.push(TranscriptResult(text: "x", words: [w("x", 100, 400)], range: MsRange(start: 100, end: 400), isFinal: true))
    let got = try await collectUntil(events) { if case .segmentClosed = $0 { true } else { false } }
    #expect(got.contains(.userPaused(afterMs: 5_000)))
    let closed = got.compactMap { if case .segmentClosed(let s) = $0 { s } else { nil } }
    #expect(closed.map(\.range) == [MsRange(start: 0, end: 5_000)])
    #expect(got.contains(.interrupted), "the indicator pauses before the transcript finishes")
}

@Test func everyChunkReachesSinkAndTranscriberInOrder() async throws {
    let h = Harness()
    _ = try await h.vs.start(writingTo: URL(fileURLWithPath: "/tmp/never-written.m4a"))
    h.src.push(speechMs: 0..<1_000)
    for _ in 0..<50 where h.tr.fed.count < 10 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(h.sink.written.count == 10 && h.tr.fed.count == 10)
    #expect(h.sink.written.map(\.start) == Array(stride(from: 0, to: 1_000, by: 100)))
    #expect(h.sink.opened?.path == "/tmp/never-written.m4a")
}

@Test func stopFlushesFinishesAndEndsStream() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<4_000)
    for _ in 0..<50 where h.tr.fed.count < 40 { try await Task.sleep(for: .milliseconds(20)) }
    h.tr.push(TranscriptResult(text: "a", words: [w("a", 0, 500)], range: MsRange(start: 0, end: 500), isFinal: true))
    try await h.vs.stop()
    var all: [VoiceEvent] = []
    for await e in events { all.append(e) }    // the stream must end
    #expect(all.contains { if case .segmentClosed(let s) = $0 { s.range == MsRange(start: 0, end: 4_000) } else { false } })
    #expect(h.sink.closed && h.tr.finished && h.src.stopped)
}

@Test func aSilentTurnStartsAndEndsAtOnce() async throws {
    let vs = CascadeVoiceSession(source: FakeAudioSource(), sink: FakeAudioSink(), transcriber: FakeTranscriber())
    let events = try await vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "What would you like to tell me about today?")
    await vs.say(turn)
    let seen = try await collect(events, count: 2)
    #expect(seen == [.turnStarted(turn.id, atMs: 0), .turnEnded(turn.id, atMs: 0, interrupted: false)])
    try await vs.stop()
}

@Test func acknowledgeAndInterruptWithNoTurnOnlyLog() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    await h.vs.acknowledge(); await h.vs.interrupt()
    #expect(h.log.all.count == 2)
    #expect(try await collect(events, count: 1, timeoutMs: 200).isEmpty)
    #expect(h.output.stops == 0)
}

@Test func pausesAreLoggedNotEmitted() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<3_000, silenceMs: 3_000..<4_000)
    h.src.push(speechMs: 4_000..<6_000, silenceMs: 6_000..<8_000)
    h.tr.push(TranscriptResult(text: "", words: [], range: MsRange(start: 0, end: 0), isFinal: true))
    _ = try await firstEvent(events) { if case .segmentClosed = $0 { true } else { false } }
    #expect(h.log.all.contains("pause 1000"))
}

@Test func resultsStreamEndingBeforeStopDoesNotStopCapture() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.tr.endResults()
    _ = try await firstEvent(events) { $0 == .transcriptionUnavailable }
    h.src.push(speechMs: 0..<100)
    _ = try await firstEvent(events) { $0 == .firstWrite(throughMs: 100) }
    #expect(h.sink.written.count == 1)
    try await h.vs.stop()
}

@Test func pauseClosesTheOpenSegmentAndResumeContinuesTheClock() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<4_000)
    h.tr.push(TranscriptResult(text: "one", words: [TranscribedWord(text: "one", range: MsRange(start: 0, end: 300))], range: MsRange(start: 0, end: 300), isFinal: true))
    _ = try await firstEvent(events) { if case .transcriptFinal = $0 { true } else { false } }
    try await Task.sleep(for: .milliseconds(300))   // let the source task observe every pushed chunk
    try await h.vs.pause()
    _ = try await firstEvent(events) { $0 == .paused }
    let closed = try await firstEvent(events) { if case .segmentClosed = $0 { true } else { false } }
    guard case .segmentClosed(let segment) = closed else { Issue.record("expected a segment"); return }
    #expect(segment.range == MsRange(start: 0, end: 4_000) && segment.words.count == 1, "pausing closes what was said")
    #expect(await h.src.paused)
    #expect(await h.vs.capturedMs == 4_000)
    try await h.vs.resume()
    #expect(await h.vs.capturedMs == 4_000, "resuming alone adds no time")
    // The next chunk follows on the same file clock: the source keeps counting frames, so the session accepts it as is.
    h.src.push(speechMs: 4_000..<7_000, silenceMs: 7_000..<9_000)
    _ = try await firstEvent(events) { if case .resumed = $0 { true } else { false } }
    h.tr.push(TranscriptResult(text: "two", words: [TranscribedWord(text: "two", range: MsRange(start: 4_000, end: 4_300))], range: MsRange(start: 4_000, end: 4_300), isFinal: true))
    let second = try await firstEvent(events) { if case .segmentClosed(let s) = $0 { s.range.start >= 4_000 } else { false } }
    guard case .segmentClosed(let next) = second else { Issue.record("expected a second segment"); return }
    #expect(next.range.start == 4_000)
}

// MARK: Turns (M8)

private func isTurnStarted(_ e: VoiceEvent) -> Bool { if case .turnStarted = e { true } else { false } }
private func isTurnEnded(_ e: VoiceEvent) -> Bool { if case .turnEnded = e { true } else { false } }

/// Waits until the session has taken `chunks` chunks, so `lastChunkEndMs` is where the test expects.
private func settle(_ h: Harness, chunks: Int) async throws {
    for _ in 0..<100 where h.tr.fed.count < chunks { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(100))
}

@Test func appWordsInAFinalNeverReachASegment() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<0, silenceMs: 0..<1_000)
    try await settle(h, chunks: 10)
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "Where did you grow up?")
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    h.src.push(speechMs: 1_000..<2_500)   // the app's own voice reaches the mic
    try await settle(h, chunks: 25)
    h.output.finish()
    _ = try await firstEvent(events, where: isTurnEnded)
    // The transcriber hears the turn and then the person, in one final.
    let heard = [w("where", 1_100, 1_300), w("did", 1_300, 1_500), w("you", 1_500, 1_700), w("grow", 1_700, 2_000), w("up", 2_000, 2_300),
                 w("by", 2_600, 2_800), w("the", 2_800, 3_000), w("sea", 3_000, 3_600), w("every", 4_000, 4_500), w("summer", 4_500, 6_400)]
    h.tr.push(TranscriptResult(text: heard.map(\.text).joined(separator: " "), words: heard, range: MsRange(start: 1_100, end: 6_400), isFinal: true))
    h.src.push(speechMs: 2_500..<6_500, silenceMs: 6_500..<8_500)
    let closed = try await firstEvent(events) { if case .segmentClosed = $0 { true } else { false } }
    guard case .segmentClosed(let segment) = closed else { Issue.record("expected a segment"); return }
    #expect(segment.words.map(\.text) == ["by", "the", "sea", "every", "summer"])
    #expect(segment.text == "by the sea every summer")
    #expect(segment.range == MsRange(start: 2_500, end: 6_500), "the app's words do not widen the segment")
}

@Test func energyDuringPlaybackOpensNoSegment() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "Tell me about the house.")
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    h.src.push(speechMs: 0..<4_000, silenceMs: 4_000..<6_000)
    try await settle(h, chunks: 60)
    h.output.finish()
    let during = try await collectUntil(events, isTurnEnded)
    #expect(during == [.firstWrite(throughMs: 100), .transcriptionReady, .turnEnded(turn.id, atMs: 6_000, interrupted: false)], "no speech, pause or segment from the app's voice; saw \(during)")
    #expect(h.sink.written.count == 60, "the audio file still records every chunk")
    // After the turn, the person's energy opens a segment again.
    h.src.push(speechMs: 6_000..<7_000)
    let started = try await firstEvent(events) { if case .speechStarted = $0 { true } else { false } }
    #expect(started == .speechStarted(atMs: 6_000))
}

@Test func pauseCutsTheTurn() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<0, silenceMs: 0..<1_000)
    try await settle(h, chunks: 10)
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "Who lived next door?")
    await h.vs.say(turn)
    #expect(try await firstEvent(events, where: isTurnStarted) == .turnStarted(turn.id, atMs: 1_000))
    try await h.vs.pause()
    let seen = try await collectUntil(events) { $0 == .paused }
    #expect(seen.contains(.turnEnded(turn.id, atMs: 1_000, interrupted: true)))
    #expect(h.output.stops == 1)
    // A turn offered while paused is dropped, and the cut turn does not come back.
    await h.vs.say(SpokenTurn(id: InterviewerTurnID(), text: "And after that?"))
    #expect(h.output.played == [turn.text])
    try await h.vs.resume()
    h.src.push(speechMs: 0..<0, silenceMs: 1_000..<1_100)
    #expect(try await collect(events, count: 1) == [.resumed], "the dropped turn emitted nothing")
}

@Test func anInterruptionCutsTheTurn() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "Who lived next door?")
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    h.src.pushInterrupted()
    let seen = try await collectUntil(events) { $0 == .interrupted }
    #expect(seen.contains(.turnEnded(turn.id, atMs: 0, interrupted: true)))
    #expect(h.output.stops == 1)
}

@Test func stopCutsTheTurnAndAcceptsNoOther() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "Who lived next door?")
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    try await h.vs.stop()
    await h.vs.say(SpokenTurn(id: InterviewerTurnID(), text: "And after that?"))
    var rest: [VoiceEvent] = []
    for await e in events { rest.append(e) }
    #expect(rest == [.turnEnded(turn.id, atMs: 0, interrupted: true), .captureEnded(throughMs: 0)])
    #expect(h.output.stops == 1 && h.output.played == [turn.text])
}

@Test func aNewTurnEndsThePlayingOneFirst() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let first = SpokenTurn(id: InterviewerTurnID(), text: "Who lived next door?")
    let second = SpokenTurn(id: InterviewerTurnID(), text: "We can leave it here, or carry on.")
    await h.vs.say(first)
    _ = try await firstEvent(events, where: isTurnStarted)
    await h.vs.say(second)
    let seen = try await collect(events, count: 2)
    #expect(seen == [.turnEnded(first.id, atMs: 0, interrupted: true), .turnStarted(second.id, atMs: 0)])
}

@Test func aTurnDuringAnInterruptionIsDropped() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.pushInterrupted()
    _ = try await firstEvent(events) { $0 == .interrupted }
    await h.vs.say(SpokenTurn(id: InterviewerTurnID(), text: "Who lived next door?"))
    #expect(h.output.played.isEmpty)
    h.src.pushResumed()
    h.src.push(speechMs: 0..<0, silenceMs: 0..<100)
    let seen = try await collectUntil(events) { $0 == .resumed }
    #expect(seen.first == .firstWrite(throughMs: 100) && seen.last == .resumed)
}

@Test func overlappingTurnsStayBalanced() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let first = SpokenTurn(id: InterviewerTurnID(), text: "Who lived next door?")
    let second = SpokenTurn(id: InterviewerTurnID(), text: "And after that?")
    let third = SpokenTurn(id: InterviewerTurnID(), text: "We can leave it here, or carry on.")
    await h.vs.say(first)
    #expect(try await firstEvent(events, where: isTurnStarted) == .turnStarted(first.id, atMs: 0))
    h.output.stopDelay.withLock { $0 = .milliseconds(300) }
    // `second` cuts `first` and waits in the slow stop; `third` arrives meanwhile.
    let pending = Task { await h.vs.say(second) }
    try await Task.sleep(for: .milliseconds(50))
    await h.vs.say(third)
    await pending.value
    h.output.stopDelay.withLock { $0 = nil }
    await h.vs.interrupt()   // ends whatever plays now
    try await h.vs.stop()
    var all: [VoiceEvent] = []
    for await e in events { all.append(e) }
    // A turn cut before playback reported `started` ends with no start; it never starts after that.
    var open: Set<InterviewerTurnID> = [first.id], ended: Set<InterviewerTurnID> = [], maxOpen = 1
    for e in all {
        if case .turnStarted(let id, _) = e {
            #expect(!ended.contains(id) && open.insert(id).inserted, "a turn starts once, before its end")
            maxOpen = max(maxOpen, open.count)
        }
        if case .turnEnded(let id, _, _) = e {
            open.remove(id)
            #expect(ended.insert(id).inserted, "a turn ends once; saw \(all)")
        }
    }
    #expect(open.isEmpty, "every started turn ended; saw \(all)")
    #expect(maxOpen == 1, "one turn at a time")
    #expect(!h.output.played.contains(second.text), "the superseded turn never plays")
}

@Test func aTurnCutBeforeItStartsStillEnds() async throws {
    // A pause.
    let paused = Harness()
    paused.output.startsAtOnce.withLock { $0 = false }
    var events = try await paused.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "Who lived next door?")
    #expect(await paused.vs.say(turn))
    try await paused.vs.pause()
    #expect(try await collectUntil(events) { $0 == .paused } == [.turnEnded(turn.id, atMs: 0, interrupted: true), .paused])

    // Barge-in.
    let bargeIn = Harness()
    bargeIn.output.startsAtOnce.withLock { $0 = false }
    events = try await bargeIn.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    #expect(await bargeIn.vs.say(turn))
    await bargeIn.vs.interrupt()
    #expect(try await collect(events, count: 1) == [.turnEnded(turn.id, atMs: 0, interrupted: true)])

    // A newer turn.
    let superseded = Harness()
    superseded.output.startsAtOnce.withLock { $0 = false }
    events = try await superseded.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let newer = SpokenTurn(id: InterviewerTurnID(), text: "And after that?")
    #expect(await superseded.vs.say(turn))
    #expect(await superseded.vs.say(newer))
    #expect(try await collect(events, count: 1) == [.turnEnded(turn.id, atMs: 0, interrupted: true)])
    try await superseded.vs.stop()
    var rest: [VoiceEvent] = []
    for await e in events { rest.append(e) }
    #expect(rest == [.turnEnded(newer.id, atMs: 0, interrupted: true), .captureEnded(throughMs: 0)], "stop ends the unstarted newer turn too")
}

@Test func aRefusedSayReturnsFalse() async throws {
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "Who lived next door?")

    let paused = Harness()
    _ = try await paused.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    try await paused.vs.pause()
    #expect(await paused.vs.say(turn) == false)

    let interrupted = Harness()
    let events = try await interrupted.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    interrupted.src.pushInterrupted()
    _ = try await firstEvent(events) { $0 == .interrupted }
    #expect(await interrupted.vs.say(turn) == false)

    let stopped = Harness()
    _ = try await stopped.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    try await stopped.vs.stop()
    #expect(await stopped.vs.say(turn) == false)
    #expect(paused.output.played.isEmpty && interrupted.output.played.isEmpty && stopped.output.played.isEmpty)

    let open = Harness()
    _ = try await open.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    #expect(await open.vs.say(turn), "an open session accepts the turn")
}

// MARK: Barge-in and voice commands (M8)

private func partial(_ text: String, _ start: Int, _ end: Int) -> TranscriptResult {
    TranscriptResult(text: text, words: [], range: MsRange(start: start, end: end), isFinal: false)
}

private func final(_ words: [TranscribedWord]) -> TranscriptResult {
    TranscriptResult(text: words.map(\.text).joined(separator: " "), words: words,
                     range: MsRange(start: words.first?.range.start ?? 0, end: words.last?.range.end ?? 0), isFinal: true)
}

/// Every event within `ms`. It ends the stream's iteration, so use it last.
private func collectFor(_ events: AsyncStream<VoiceEvent>, ms: Int) async -> [VoiceEvent] {
    let seen = Mutex<[VoiceEvent]>([])
    let reader = Task { for await e in events { seen.withLock { $0.append(e) } } }
    try? await Task.sleep(for: .milliseconds(ms))
    reader.cancel()
    return seen.withLock { $0 }
}

private func isHeard(_ e: VoiceEvent) -> Bool { if case .heard = e { true } else { false } }

/// Waits until the session has asked the output to stop `count` times.
private func waitForStops(_ h: Harness, _ count: Int) async throws {
    for _ in 0..<100 where h.output.stops < count { try await Task.sleep(for: .milliseconds(10)) }
}

/// One second of quiet, then `turn` plays from 1_000 ms. The mic hears the turn and the person
/// until 2_000 ms, when the partial `heard` (audio 1_000–2_000 ms) arrives.
private func partialMidTurn(_ h: Harness, turn: SpokenTurn, partial heard: String) async throws -> AsyncStream<VoiceEvent> {
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<0, silenceMs: 0..<1_000)
    try await settle(h, chunks: 10)
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    h.src.push(speechMs: 1_000..<2_000)
    try await settle(h, chunks: 20)
    h.tr.push(partial(heard, 1_000, 2_000))
    return events
}

/// The rest of the person's sentence after the cut (3 s, enough speech for a segment), and its
/// final. "tell me" echoes the turn.
private func finishTheSentence(_ h: Harness) {
    h.src.push(speechMs: 2_000..<5_000, silenceMs: 5_000..<7_000)
    h.tr.push(final([w("tell", 1_000, 1_200), w("me", 1_200, 1_400), w("my", 1_500, 1_700), w("brother", 1_700, 2_100),
                     w("built", 2_200, 2_600), w("it", 2_600, 5_000)]))
}

private let houseTurn = "Tell me about the house."

@Test func bargeInStopsPlaybackAndKeepsThePersonsWords() async throws {
    let h = Harness()
    let turn = SpokenTurn(id: InterviewerTurnID(), text: houseTurn)
    let events = try await partialMidTurn(h, turn: turn, partial: "tell me my brother")
    let seen = try await collectUntil(events) { if case .transcriptPartial = $0 { true } else { false } }
    #expect(seen == [.turnEnded(turn.id, atMs: 2_000, interrupted: true), .transcriptPartial("tell me my brother")],
            "the turn is cut, then the partial is emitted; saw \(seen)")
    finishTheSentence(h)
    let closed = try await firstEvent(events) { if case .segmentClosed = $0 { true } else { false } }
    guard case .segmentClosed(let segment) = closed else { Issue.record("expected a segment"); return }
    #expect(segment.words.map(\.text) == ["my", "brother", "built", "it"])
    #expect(h.output.stops == 1)
}

@Test func aBargeInSegmentStartsAtThePersonsFirstWord() async throws {
    let h = Harness()
    let turn = SpokenTurn(id: InterviewerTurnID(), text: houseTurn)
    let events = try await partialMidTurn(h, turn: turn, partial: "tell me my brother")
    _ = try await firstEvent(events) { if case .transcriptPartial = $0 { true } else { false } }
    finishTheSentence(h)
    let seen = try await collectUntil(events) { if case .segmentClosed = $0 { true } else { false } }
    #expect(seen.first == .speechStarted(atMs: 2_000), "real levels reach the segmenter at once after the cut; saw \(seen)")
    guard case .segmentClosed(let segment)? = seen.last else { Issue.record("expected a segment; saw \(seen)"); return }
    #expect(segment.range == MsRange(start: 1_500, end: 5_000), "the segment starts at \"my\", not at the cut")
}

@Test func aBargeInCanCarryACommand() async throws {
    // The barge-in partial carries no request; the request is heard on its final.
    let h = Harness()
    let turn = SpokenTurn(id: InterviewerTurnID(), text: houseTurn)
    let events = try await partialMidTurn(h, turn: turn, partial: "let me talk")
    let talk = final([w("let", 1_500, 1_700), w("me", 1_700, 1_800), w("talk", 1_800, 2_000)])
    h.tr.push(talk)
    let seen = try await collectUntil(events, isHeard)
    #expect(seen == [.turnEnded(turn.id, atMs: 2_000, interrupted: true), .transcriptPartial("let me talk"),
                     .transcriptFinal(talk), .heard(.quiet)], "saw \(seen)")
    try await waitForStops(h, 1)
    #expect(h.output.stops == 1)
}

@Test func theAppsOwnWordsAreNotACommandOrABargeIn() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "No questions for now, just tell me what comes to mind.")
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    h.tr.push(partial("no questions", 0, 0))          // the app's own words
    h.tr.push(partial("no questions for yes", 0, 0))  // one new word is not enough to barge in
    try await Task.sleep(for: .milliseconds(100))
    h.output.finish()
    #expect(try await collectUntil(events, isTurnEnded) == [.turnEnded(turn.id, atMs: 0, interrupted: false)],
            "dropped partials are not emitted")
    // Within the pad after the turn ends, its echo is still dropped, and its final carries no request.
    h.tr.push(partial("no questions", 0, 0))
    let echo = final([w("no", 0, 100), w("questions", 100, 200)])
    h.tr.push(echo)
    #expect(await collectFor(events, ms: 300) == [.transcriptFinal(echo)])
    #expect(h.output.stops == 0)
}

@Test func anEchoedCommandPhraseIsNotHeard() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "Say a bit more.")
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    h.src.push(speechMs: 0..<1_000)
    try await settle(h, chunks: 10)
    h.output.finish()
    _ = try await firstEvent(events, where: isTurnEnded)
    let echo = final([w("a", 300, 400), w("bit", 400, 600), w("more", 600, 900)])
    h.tr.push(echo)
    #expect(await collectFor(events, ms: 300) == [.transcriptFinal(echo)])
}

@Test func aLateEchoPartialIsStillDropped() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: houseTurn)
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    h.src.push(speechMs: 0..<1_000)
    try await settle(h, chunks: 10)
    h.output.finish()
    _ = try await firstEvent(events, where: isTurnEnded)
    h.src.push(speechMs: 0..<0, silenceMs: 1_000..<2_000)   // 1 s after the turn's end: past the pad
    try await settle(h, chunks: 20)
    h.tr.push(partial("tell me about", 100, 800))   // the turn's own audio, reported late
    #expect(try await collect(events, count: 1, timeoutMs: 300).isEmpty)
}

@Test func aPartialAndACommandAfterThePadAreThePersons() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let turn = SpokenTurn(id: InterviewerTurnID(), text: "No questions for now, just tell me what comes to mind.")
    await h.vs.say(turn)
    _ = try await firstEvent(events, where: isTurnStarted)
    h.output.finish()
    _ = try await firstEvent(events, where: isTurnEnded)
    h.src.push(speechMs: 0..<0, silenceMs: 0..<400)   // 400 ms after the turn's end: past the 300 ms pad
    _ = try await firstEvent(events) { $0 == .transcriptionReady }
    try await settle(h, chunks: 4)
    h.tr.push(partial("no questions", 400, 600))
    let request = final([w("no", 400, 500), w("questions", 500, 600)])
    h.tr.push(request)
    #expect(try await collect(events, count: 3) == [.transcriptPartial("no questions"), .transcriptFinal(request), .heard(.quiet)])
}

@Test func aCommandIsEmittedOncePerUtterance() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    let first = final([w("shh", 0, 300)]), second = final([w("shh", 300, 500)])
    h.tr.push(partial("shh", 0, 300))
    h.tr.push(first)
    h.tr.push(second)
    #expect(try await collect(events, count: 4) == [.transcriptPartial("shh"), .transcriptFinal(first), .heard(.quiet), .transcriptFinal(second)])
    // The person pauses: the next utterance can carry a request again.
    h.src.push(speechMs: 0..<500, silenceMs: 500..<2_500)
    _ = try await firstEvent(events) { if case .userPaused = $0 { true } else { false } }
    let more = final([w("keep", 3_000, 3_300), w("going", 3_300, 3_600)])
    h.tr.push(more)
    #expect(try await collect(events, count: 2) == [.transcriptFinal(more), .heard(.keepGoing)])
}

@Test func aPauseEndsTheUtterance() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<0, silenceMs: 0..<100)
    _ = try await firstEvent(events) { $0 == .transcriptionReady }
    let shh = final([w("shh", 0, 300)])
    h.tr.push(shh)
    #expect(try await collect(events, count: 2) == [.transcriptFinal(shh), .heard(.quiet)])
    try await h.vs.pause()
    try await h.vs.resume()
    h.src.push(speechMs: 0..<0, silenceMs: 100..<200)
    _ = try await firstEvent(events) { $0 == .resumed }
    h.tr.push(shh)
    #expect(try await collect(events, count: 2) == [.transcriptFinal(shh), .heard(.quiet)])
}

@Test func aCommandAtTheStartOfAStoryIsIgnored() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    for text in ["let", "let me", "let me talk", "let me talk about"] { h.tr.push(partial(text, 0, 1_000)) }
    let story = final([w("let", 0, 200), w("me", 200, 300), w("talk", 300, 600), w("about", 600, 900),
                       w("my", 900, 1_000), w("mother", 1_000, 1_400)])
    h.tr.push(story)
    let seen = await collectFor(events, ms: 300)
    #expect(seen.count == 5 && seen.last == .transcriptFinal(story))
    #expect(!seen.contains(where: isHeard), "saw \(seen)")
}

@Test func aLoneShhOverTheAppIsHeard() async throws {
    let h = Harness()
    let turn = SpokenTurn(id: InterviewerTurnID(), text: houseTurn)
    let events = try await partialMidTurn(h, turn: turn, partial: "shh")   // one word: dropped
    let shh = final([w("shh", 1_500, 1_800)])
    h.tr.push(shh)
    let seen = try await collectUntil(events, isTurnEnded)
    #expect(seen == [.transcriptFinal(shh), .heard(.quiet), .turnEnded(turn.id, atMs: 2_000, interrupted: true)], "saw \(seen)")
    try await waitForStops(h, 1)
    #expect(h.output.stops == 1)
}

@Test func aTurnAfterABargeInWaitsForTheStop() async throws {
    let h = Harness()
    let turn = SpokenTurn(id: InterviewerTurnID(), text: houseTurn)
    let next = SpokenTurn(id: InterviewerTurnID(), text: "And after that?")
    h.output.stopDelay.withLock { $0 = .milliseconds(300) }
    let events = try await partialMidTurn(h, turn: turn, partial: "tell me my brother")
    _ = try await firstEvent(events) { if case .transcriptPartial = $0 { true } else { false } }
    #expect(await h.vs.say(next))
    #expect(try await firstEvent(events, where: isTurnStarted) == .turnStarted(next.id, atMs: 2_000))
    #expect(h.output.stops == 1)
    try await Task.sleep(for: .milliseconds(400))   // past the slow stop
    h.output.finish()
    #expect(try await collect(events, count: 1) == [.turnEnded(next.id, atMs: 2_000, interrupted: false)],
            "the barge-in's stop does not cut the next turn")
}

// MARK: Capture does not depend on transcription

@Test func microphoneWritesImmediatelyWhileSpeechStartsAndReplaysItsPrefixInOrder() async throws {
    let (gate, release) = AsyncStream<Void>.makeStream()
    let tr = FakeTranscriber(startup: gate), sink = FakeAudioSink(), source = FakeAudioSource()
    let voice = CascadeVoiceSession(source: source, sink: sink, transcriber: tr)
    let events = try await voice.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    source.push(speechMs: 0..<1_000)
    let first = try await firstEvent(events) { _ in true }
    #expect(first == .firstWrite(throughMs: 100))
    for _ in 0..<100 where sink.written.count < 10 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(sink.written.count == 10 && tr.fed.isEmpty)
    release.finish()
    _ = try await firstEvent(events) { $0 == .transcriptionReady }
    source.push(speechMs: 1_000..<1_200)
    try await voice.stop()
    #expect(tr.fed.count == 12 && tr.fed == sink.written)
}

@Test func speechTimeoutDropsTheEntirePrefixWithoutLosingAudio() async throws {
    let (gate, release) = AsyncStream<Void>.makeStream()
    let tr = FakeTranscriber(startup: gate), sink = FakeAudioSink(), source = FakeAudioSource()
    let voice = CascadeVoiceSession(source: source, sink: sink, transcriber: tr)
    let events = try await voice.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    source.push(speechMs: 0..<2_100)
    _ = try await firstEvent(events) { $0 == .transcriptionUnavailable }
    release.finish()
    tr.push(final([w("late", 100, 300)]))
    source.push(speechMs: 2_100..<2_400)
    try await voice.stop()
    #expect(sink.written.count == 24 && tr.fed.isEmpty && sink.closed)
    for await event in events {
        if case .transcriptFinal = event { Issue.record("A late transcription escaped") }
        #expect(event != .transcriptionReady)
    }
}

@Test func failedSpeechStartupFallsBackToRecordingWithoutAnInterviewer() async throws {
    let tr = FakeTranscriber(failStart: true), sink = FakeAudioSink(), source = FakeAudioSource()
    let voice = CascadeVoiceSession(source: source, sink: sink, transcriber: tr)
    let events = try await voice.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    _ = try await firstEvent(events) { $0 == .transcriptionUnavailable }
    source.push(speechMs: 0..<500)
    #expect(await !voice.say(SpokenTurn(id: InterviewerTurnID(), text: "Question?")))
    try await voice.stop()
    #expect(sink.written.count == 5 && tr.fed.isEmpty)
}

@Test func thirdWriteFailureSealsOnlyTheSuccessfulPrefix() async throws {
    let tr = FakeTranscriber(), sink = FakeAudioSink(failWrite: 3), source = FakeAudioSource()
    let voice = CascadeVoiceSession(source: source, sink: sink, transcriber: tr)
    let events = try await voice.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    source.push(speechMs: 0..<1_000)
    _ = try await firstEvent(events) { if case .failed = $0 { true } else { false } }
    tr.push(final([w("beyond", 250, 300)]))
    try await voice.stop()
    #expect(source.stopped && sink.closed)
    #expect(sink.written.count == 2 && tr.fed == sink.written)
    var rest: [VoiceEvent] = []
    for await event in events { rest.append(event) }
    #expect(rest.contains(.captureEnded(throughMs: 200)))
    #expect(!rest.contains { if case .transcriptFinal = $0 { true } else { false } })
}

@Test func failedFirstWriteMakesNoRecordingClaimAndCloseFailureStillEndsTheStream() async throws {
    let tr = FakeTranscriber(), sink = FakeAudioSink(failWrite: 1, failClose: true), source = FakeAudioSource()
    let voice = CascadeVoiceSession(source: source, sink: sink, transcriber: tr)
    let events = try await voice.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    source.push(speechMs: 0..<100)
    await #expect(throws: FakeAudioSink.Failure.close) { try await voice.stop() }
    var seen: [VoiceEvent] = []
    for await event in events { seen.append(event) }
    #expect(seen.contains { if case .failed = $0 { true } else { false } })
    #expect(!seen.contains { if case .firstWrite = $0 { true } else { false } })
    #expect(sink.written.isEmpty && tr.fed.isEmpty)
}

@Test func aStalledSpeechFinishCannotKeepTheWriterOpen() async throws {
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let tr = FakeTranscriber(finishing: gate), sink = FakeAudioSink(), source = FakeAudioSource()
    let voice = CascadeVoiceSession(source: source, sink: sink, transcriber: tr, timing: .init(finalizeTimeoutMs: 50))
    let events = try await voice.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    source.push(speechMs: 0..<100)
    _ = try await firstEvent(events) { $0 == .transcriptionReady }
    let stopping = Task { try await voice.stop() }
    _ = try await firstEvent(events) { $0 == .transcriptionUnavailable }
    #expect(sink.closed)
    try await stopping.value
}

@Test func routeChangeWhilePausedDoesNotResumeUntilANewWrite() async throws {
    let h = Harness()
    let events = try await h.vs.start(writingTo: URL(fileURLWithPath: "/dev/null"))
    h.src.push(speechMs: 0..<0, silenceMs: 0..<200)
    _ = try await firstEvent(events) { $0 == .transcriptionReady }
    try await h.vs.pause()
    _ = try await firstEvent(events) { $0 == .paused }
    h.src.pushInterrupted()
    h.src.pushResumed()
    _ = try await firstEvent(events) { $0 == .interrupted }
    try await h.vs.resume()
    h.src.push(speechMs: 0..<0, silenceMs: 8_000..<8_100)
    try await h.vs.stop()
    var rest: [VoiceEvent] = []
    for await event in events { rest.append(event) }
    #expect(rest.filter { $0 == .resumed }.count == 1)
    #expect(h.sink.written.last == MsRange(start: 200, end: 300))
    #expect(await h.vs.capturedMs == 300, "a route change adds no time to the display")
}

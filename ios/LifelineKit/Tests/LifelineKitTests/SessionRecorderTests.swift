import Foundation
import Synchronization
import Testing
@testable import LifelineKit

private func makeRecorder(voice: FakeVoiceSession, repo: SessionRepository, db: AppDatabase) -> SessionRecorder {
    SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db),
                    audioURL: { URL(fileURLWithPath: "/tmp/\($0.rawValue).m4a") },
                    now: { Date(timeIntervalSince1970: 1_000) }, verify: { _ in 4_000 })
}

private func waitUntil(_ cond: @escaping () async -> Bool, timeoutMs: Int = 2_000) async {
    for _ in 0..<(timeoutMs / 20) {
        if await cond() { return }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

@Test func startInsertsOpenSessionBeforeVoiceStarts() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let chosen = SessionID()
    let id = try await rec.start(id: chosen)
    #expect(id == chosen, "the caller's id is the session's id")
    let row = try #require(try repo.fetch(id))
    #expect(row.endedAt == nil && row.startedAt == Date(timeIntervalSince1970: 1_000))
    #expect(row.audioPath == "\(id.rawValue).m4a")
    #expect(await voice.startCalled)
    #expect(await voice.audioURL?.lastPathComponent == "\(id.rawValue).m4a")
}

@Test func startStoresTheSubjectAndOrigin() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let maya = try EntityRepository(db).insert(type: .person, title: "Maya")
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start(subject: maya.id, startedFrom: .page)
    let row = try #require(try repo.fetch(id))
    #expect(row.subjectEntityID == maya.id && row.startedFrom == .page)
}

@Test func startWithoutASubjectReadsAsFromATab() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let row = try #require(try repo.fetch(try await rec.start()))
    #expect(row.subjectEntityID == nil && row.startedFrom == .tab)
}

@Test func aPhotoSessionRowCarriesItsPhotoFromTheStart() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let photo = Photo(fileName: "a.jpg", sha256: "hash-a", pixelWidth: 4, pixelHeight: 3, addedAt: Date(timeIntervalSince1970: 1_700_000_000))
    try PhotoRepository(db).insert(photo)
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start(subjectPhoto: photo.id, startedFrom: .photo)
    let row = try #require(try repo.fetch(id))   // no segment has closed yet
    #expect(row.subjectPhotoID == photo.id && row.startedFrom == .photo)
    #expect(row.kind == .quick && row.subjectEntityID == nil)
}

@Test func startFailureRemovesTheOrphanRow() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    await voice.setFailOnStart()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    await #expect(throws: (any Error).self) { try await rec.start() }
    #expect(try repo.listSessions().isEmpty)
}

@Test func segmentClosedBecomesRows() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    let words = [w("the", 0, 300), w("blue", 300, 700), w("door", 700, 1_100)]
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 0, end: 4_000), text: "the blue door", words: words)))
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 6_000, end: 9_000), text: "and a garden", words: [w("and", 6_000, 6_200), w("a", 6_200, 6_300), w("garden", 6_300, 6_900)])))
    await waitUntil { (try? repo.segments(in: id).count) == 2 }
    let segs = try repo.segments(in: id)
    #expect(segs.map(\.index) == [0, 1])
    #expect(segs[0].text == "the blue door" && segs[0].range == MsRange(start: 0, end: 4_000) && segs[0].status == .localOnly)
    let stored = try repo.words(in: segs[0].id)
    #expect(stored.map(\.text) == ["the", "blue", "door"])
    #expect(stored.map(\.startMs) == [0, 300, 700])
}

@Test func emptySegmentIsNotStored() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 0, end: 4_000), text: "", words: [])))
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 5_000, end: 9_000), text: "hello there", words: [w("hello", 5_000, 5_400), w("there", 5_400, 5_900)])))
    await waitUntil { (try? repo.segments(in: id).count) == 1 }
    #expect(try repo.segments(in: id).map(\.index) == [0])
}

@Test func stateReflectsPartialsSegmentsAndInterruptions() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    _ = try await rec.start()
    await voice.emit(.transcriptPartial("the bl"))
    await voice.emit(.interrupted)
    await waitUntil { await rec.state.isInterrupted }
    var s = await rec.state
    #expect(s.partial == "the bl" && s.isInterrupted)
    await voice.emit(.resumed)
    await waitUntil { await rec.state.capturePhase == .recording }
    #expect(await rec.state.partial.isEmpty, "an abandoned partial must not block cues after resuming")
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 0, end: 4_000), text: "the blue", words: [w("the", 0, 300), w("blue", 300, 700)])))
    await waitUntil { await rec.state.segments.count == 1 }
    s = await rec.state
    #expect(!s.isInterrupted && s.partial.isEmpty && s.segments.first?.text == "the blue")
}

@Test func stateKeepsSpokenTextAndSpeakingFlagBetweenSegments() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    _ = try await rec.start()
    await voice.emit(.speechStarted(atMs: 0))
    await voice.emit(.transcriptPartial("the bl"))
    await voice.emit(.transcriptFinal(TranscriptResult(text: "the blue", words: [w("the", 0, 300), w("blue", 300, 700)], range: MsRange(start: 0, end: 700), isFinal: true)))
    await voice.emit(.transcriptPartial("do"))
    await waitUntil { await rec.state.partial == "do" }
    var s = await rec.state
    // Finals that have not closed into a segment yet stay on screen; the partial is the next utterance.
    #expect(s.isSpeaking && s.spoken == "the blue" && s.partial == "do")
    await voice.emit(.transcriptFinal(TranscriptResult(text: "door", words: [w("door", 700, 1_000)], range: MsRange(start: 700, end: 1_000), isFinal: true)))
    await voice.emit(.userPaused(afterMs: 1_000))
    await waitUntil { await !rec.state.isSpeaking }
    s = await rec.state
    #expect(s.spoken == "the blue door" && s.partial.isEmpty)
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 0, end: 4_000), text: "the blue door", words: [w("the", 0, 300), w("blue", 300, 700), w("door", 700, 1_000)])))
    await waitUntil { await rec.state.segments.count == 1 }
    s = await rec.state
    #expect(s.spoken.isEmpty && s.partial.isEmpty)
}

@Test func stopSetsEndedAt() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    try await rec.stop()
    #expect(try repo.fetch(id)?.endedAt == Date(timeIntervalSince1970: 1_000))
    #expect(await voice.stopCalled)
    #expect(try repo.unfinishedSessions().isEmpty)
}

@Test func stopTwiceIsHarmless() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    _ = try await rec.start()
    try await rec.stop()
    try await rec.stop()
    #expect(try repo.listSessions().count == 1)
}

@Test func recoverUnfinishedSessionsSetsEndedAt() throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db)
    try repo.insert(Session(id: .init(), startedAt: .now, endedAt: nil, audioPath: "a.m4a", stageLog: "[]", landingChoiceMade: false))
    try repo.insert(Session(id: .init(), startedAt: .now, endedAt: .now, audioPath: "b.m4a", stageLog: "[]", landingChoiceMade: false))
    #expect(try SessionRecorder.recoverUnfinishedSessions(repo).map(\.audioPath) == ["a.m4a"])
    #expect(try repo.unfinishedSessions().isEmpty)
    #expect(try SessionRecorder.recoverUnfinishedSessions(repo).isEmpty)
    #expect(try repo.unlandedSessions().count == 2, "both recordings await a choice even without a transcript")
}

@Test func storedSegmentsReachTheHookInOrder() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let seen = LogCollector()
    let rec = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { URL(fileURLWithPath: "/tmp/\($0.rawValue).m4a") }, verify: { _ in 4_000 },
                              hooks: .init(onSegmentStored: { seen.append($0.rawValue) }))
    let id = try await rec.start()
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 0, end: 4_000), text: "one", words: [w("one", 0, 300)])))
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 5_000, end: 9_000), text: "", words: [])))
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 10_000, end: 14_000), text: "two", words: [w("two", 10_000, 10_300)])))
    await waitUntil { await rec.state.segments.count == 2 }
    let stored = try repo.segments(in: id).map(\.id.rawValue)
    #expect(seen.all == stored, "the hook sees exactly the stored segments, in order; the empty one never reaches it")
}

@Test func stoppedHookFiresAfterTheRowIsEnded() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let seen = LogCollector()
    let rec = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { URL(fileURLWithPath: "/tmp/\($0.rawValue).m4a") },
                              now: { Date(timeIntervalSince1970: 1_000) }, verify: { _ in 4_000 },
                              hooks: .init(onStopped: { seen.append((try? repo.listSessions().first?.endedAt) == nil ? "open" : "ended") }))
    try await rec.start()
    try await rec.stop()
    #expect(seen.all == ["ended"], "the background sorting starts from an ended session")
    try await rec.stop()
    #expect(seen.all == ["ended"], "a second Finish is a no-op")
}

@Test func stopReturnsBeforeExtractionFinishes() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let finished = LogCollector()
    // The hook's "sorting" waits on a gate the test holds; it cannot finish until the test opens it,
    // so the order is what is asserted, never the clock.
    let (gate, open) = AsyncStream<Void>.makeStream()
    let rec = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { URL(fileURLWithPath: "/tmp/\($0.rawValue).m4a") }, verify: { _ in 4_000 },
                              hooks: .init(onStopped: { Task { for await _ in gate { break }; finished.append("sorted") } }))
    let id = try await rec.start()
    try await rec.stop()
    #expect(try repo.fetch(id)?.endedAt != nil, "stop returned and the session is ended")
    #expect(finished.all.isEmpty, "sorting is still going on in the background")
    open.yield(()); open.finish()
    for _ in 0..<100 where finished.all.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
    #expect(finished.all == ["sorted"], "the background sorting finished once the gate opened")
}

@Test func recoveryKeepsRecordingsWithAndWithoutSegments() throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db)
    let (withWords, _) = try StoreFixtures.session(in: repo, segments: ["the garden had a pomegranate tree"])
    var crashed = try #require(try repo.fetch(withWords)); crashed.endedAt = nil; try repo.update(crashed)
    let empty = Session(id: .init(), startedAt: .now, endedAt: nil, audioPath: "e.m4a", stageLog: "[]", landingChoiceMade: false)
    try repo.insert(empty)
    let start = Date(timeIntervalSince1970: 1_000)
    let arc = SessionArc(kind: .quick, config: .default, startedAt: start)
    try repo.updateStageLog(empty.id, try SessionArc.encode(arc.log))
    let prompts = PromptLogRepository(db)
    try prompts.record(promptID: "photo", session: empty.id, at: start)
    let resume = try SessionRecorder.recoverUnfinishedSessions(repo, now: Date(timeIntervalSince1970: 2_000))
    #expect(Set(resume.map(\.id)) == Set([withWords, empty.id]))
    #expect(try repo.fetch(withWords)?.endedAt != nil, "its recording has ended, though")
    #expect(try repo.fetch(withWords)?.landingChoiceMade == false)
    let interrupted = try #require(try repo.fetch(empty.id))
    #expect(interrupted.endedAt != nil && !interrupted.landingChoiceMade)
    #expect(try SessionArc.decode(interrupted.stageLog).map(\.reason) == ["started", "crash"])
    #expect(try prompts.lastUsed()["photo"] == start)
    try repo.recordRecoveredDuration(0, for: empty.id)
    #expect(try repo.fetch(empty.id)?.audioOutcome == nil)
    try repo.recordRecoveredDuration(4_900, for: empty.id)
    #expect(try repo.fetch(empty.id)?.audioOutcome == .partial)
    #expect(try repo.fetch(empty.id)?.verifiedDurationMs == 4_900)
}

@Test func fullRecordingWithoutWordsSurvivesRelaunchAndRespectsHide() throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db)
    let (id, _) = try StoreFixtures.session(in: repo, segments: [])
    #expect(try repo.unlandedSessions().isEmpty, "a live recording cannot open a landing")
    try repo.markEnded(id, at: .now, audioOutcome: .complete, durationMs: 8_100, transcriptionUnavailable: true)
    try repo.recordRecoveredDuration(4_000, for: id)
    let unlanded = try #require(try repo.unlandedSessions().first)
    #expect(unlanded.verifiedDurationMs == 8_100 && unlanded.audioOutcome == .complete)
    try repo.setHidden(id, true)
    #expect(try repo.unlandedSessions().isEmpty, "a kill between Hide and Done must not reopen the recording")
    #expect(try repo.listSessions().map(\.id) == [id], "the owner still has the original in Sessions")
}

@Test func markLandedAndUnlandedSessions() throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db)
    let (a, _) = try StoreFixtures.session(in: repo)
    try repo.markEnded(a, at: .now)
    #expect(try repo.unlandedSessions().map(\.id) == [a])
    try repo.markLanded(a)
    #expect(try repo.unlandedSessions().isEmpty)
    #expect(try repo.fetch(a)?.landingChoiceMade == true)
}

@Test func pauseAndResumeAreRecordedInState() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    _ = try await rec.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await voice.emit(.transcriptionReady)
    await waitUntil { await rec.state.canSpeak }
    try await rec.pause()
    #expect(await voice.pauseCalls == 1)
    await waitUntil { await rec.state.isPaused }
    try await rec.resume()
    #expect(await voice.resumeCalls == 1)
    await waitUntil { await !rec.state.isPaused }
}

@Test func stageLogIsStoredOnTheRow() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start(kind: .settleIn)
    try await rec.record(stageLog: #"[{"stage":"open"}]"#)
    let row = try #require(try repo.fetch(id))
    #expect(row.stageLog == #"[{"stage":"open"}]"# && row.kind == .settleIn)
}

// MARK: Interviewer turns (M8)

@Test func aTurnIsStoredOnTheFileClock() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let turns = InterviewerTurnRepository(db)
    let src = FakeAudioSource(), tr = FakeTranscriber(), output = FakeVoiceOutput()
    let voice = CascadeVoiceSession(source: src, sink: FakeAudioSink(), transcriber: tr, output: output)
    let seen = Mutex<[VoiceEvent]>([])
    let rec = SessionRecorder(voice: voice, sessions: repo, turns: turns, audioURL: { URL(fileURLWithPath: "/tmp/\($0.rawValue).m4a") }, verify: { _ in 4_000 },
                              hooks: .init(onVoiceEvent: { e in seen.withLock { $0.append(e) } }))
    let id = try await rec.start()
    src.push(speechMs: 0..<0, silenceMs: 0..<2_000)
    for _ in 0..<100 where tr.fed.count < 20 { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(100))
    let text = "What would you like to tell me about today?"
    await rec.speak(TurnDraft(kind: .opening, source: .fixed, text: text))
    await waitUntil { await rec.state.speakingTurn != nil }
    let started = try #require(try turns.turns(in: id).first)
    #expect(started.kind == .opening && started.source == .fixed && started.text == text && started.sessionID == id)
    #expect(started.startMs == 2_000 && started.endMs == nil, "the row is written when the turn starts, on the file clock")
    src.push(speechMs: 0..<0, silenceMs: 2_000..<3_000)
    for _ in 0..<100 where tr.fed.count < 30 { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(100))
    output.finish()
    await waitUntil { await rec.state.speakingTurn == nil }
    let ended = try turns.turns(in: id)
    #expect(ended.count == 1 && ended[0].startMs == 2_000 && ended[0].endMs == 3_000 && !ended[0].interrupted)
    #expect(await rec.state.turns == ended)
    let events = seen.withLock { $0 }
    #expect(events.contains(.turnStarted(started.id, atMs: 2_000)) && events.contains(.turnEnded(started.id, atMs: 3_000, interrupted: false)),
            "the hook sees every voice event")
    try await rec.stop()
}

@Test func aSegmentOfOnlyAppWordsIsNotStored() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db)
    let src = FakeAudioSource(), tr = FakeTranscriber(), output = FakeVoiceOutput()
    let voice = CascadeVoiceSession(source: src, sink: FakeAudioSink(), transcriber: tr, output: output)
    let rec = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db),
                              audioURL: { URL(fileURLWithPath: "/tmp/\($0.rawValue).m4a") }, verify: { _ in 4_000 })
    let id = try await rec.start()
    src.push(speechMs: 0..<0, silenceMs: 0..<100)
    await waitUntil { await rec.state.canSpeak }
    await rec.speak(TurnDraft(kind: .question, source: .model, text: "Who lived next door?"))
    await waitUntil { await rec.state.speakingTurn != nil }
    src.push(speechMs: 0..<1_000)   // the app's voice, heard by the mic
    for _ in 0..<100 where tr.fed.count < 10 { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(100))
    output.finish()
    await waitUntil { await rec.state.speakingTurn == nil }
    // The transcriber hears only the app; the words reach the final flush at stop.
    let echo = [w("who", 0, 200), w("lived", 200, 500), w("next", 500, 700), w("door", 700, 900)]
    tr.push(TranscriptResult(text: "who lived next door", words: echo, range: MsRange(start: 0, end: 900), isFinal: true))
    await waitUntil { await rec.state.spoken == "who lived next door" }
    try await rec.stop()
    #expect(try repo.segments(in: id).isEmpty)
}

@Test func aTurnCutByACrashHasNoEnd() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let turns = InterviewerTurnRepository(db)
    let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await voice.emit(.transcriptionReady)
    await waitUntil { await rec.state.canSpeak }
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 0, end: 4_000), text: "the blue door", words: [w("the", 0, 300), w("blue", 300, 700), w("door", 700, 1_100)])))
    await rec.speak(TurnDraft(kind: .reflection, source: .model, text: "A blue door."))
    let said = try #require(await voice.said.first)
    #expect(said.text == "A blue door.")
    await voice.emit(.turnStarted(said.id, atMs: 4_500))
    await waitUntil { (try? turns.turns(in: id).count) == 1 }
    // The app dies here: no turnEnded, no stop.
    let resume = try SessionRecorder.recoverUnfinishedSessions(repo, now: Date(timeIntervalSince1970: 2_000))
    #expect(resume.map(\.id) == [id], "the session still goes to its landing")
    let row = try #require(try turns.turns(in: id).first)
    #expect(row.id == said.id && row.startMs == 4_500 && row.endMs == nil && !row.interrupted)
}

@Test func onlyATurnTheVoiceStartedIsStored() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let turns = InterviewerTurnRepository(db)
    let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await voice.emit(.transcriptionReady)
    await waitUntil { await rec.state.canSpeak }
    await rec.speak(TurnDraft(kind: .question, source: .model, text: "Who lived next door?"))
    let stranger = InterviewerTurnID()
    await voice.emit(.turnStarted(stranger, atMs: 100))
    await voice.emit(.turnEnded(stranger, atMs: 900, interrupted: false))
    await voice.emit(.transcriptPartial("marker"))
    await waitUntil { await rec.state.partial == "marker" }
    #expect(try turns.turns(in: id).isEmpty, "a turn the recorder did not ask for, or the voice dropped, has no row")
    let state = await rec.state
    #expect(state.turns.isEmpty && state.speakingTurn == nil)
    try await rec.stop()
    await rec.speak(TurnDraft(kind: .question, source: .model, text: "And after that?"))
    #expect(await voice.said.count == 1, "nothing is said after the session ended")
}

@Test func anEndWithoutAStartStoresNothing() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let turns = InterviewerTurnRepository(db)
    let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await voice.emit(.transcriptionReady)
    await waitUntil { await rec.state.canSpeak }
    #expect(await rec.speak(TurnDraft(kind: .disclosure, source: .fixed, text: "Invented words.")))
    let said = try #require(await voice.said.first)
    await voice.emit(.turnEnded(said.id, atMs: 900, interrupted: true))   // cut before it started
    await voice.emit(.transcriptPartial("marker"))
    await waitUntil { await rec.state.partial == "marker" }
    #expect(try turns.turns(in: id).isEmpty)
    let state = await rec.state
    #expect(state.turns.isEmpty && state.speakingTurn == nil && state.error == nil, "no row and no error")
    try await rec.stop()
}

@Test func aRefusedTurnReturnsFalseAndLeavesNoDraft() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let turns = InterviewerTurnRepository(db)
    let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await voice.emit(.transcriptionReady)
    await waitUntil { await rec.state.canSpeak }
    await voice.setAcceptsTurns(false)
    #expect(await rec.speak(TurnDraft(kind: .disclosure, source: .fixed, text: "Invented words.")) == false)
    let said = try #require(await voice.said.first)
    // A late start for the refused id finds no draft, so it stores nothing.
    await voice.emit(.turnStarted(said.id, atMs: 100))
    await voice.emit(.transcriptPartial("marker"))
    await waitUntil { await rec.state.partial == "marker" }
    #expect(try turns.turns(in: id).isEmpty)
    try await rec.stop()
    #expect(await rec.speak(TurnDraft(kind: .disclosure, source: .fixed, text: "Invented words.")) == false, "the session ended")
}

@Test func skippingAnOpeningNeverCutsTheFollowingTurn() async throws {
    let db = try AppDatabase.inMemory()
    let voice = FakeVoiceSession()
    let recorder = makeRecorder(voice: voice, repo: SessionRepository(db), db: db)
    _ = try await recorder.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await voice.emit(.transcriptionReady)
    await waitUntil { await recorder.state.canSpeak }
    _ = await recorder.speak(TurnDraft(kind: .opening, source: .fixed, text: "What happened next?"))
    let opening = try #require(await voice.said.first)
    await voice.emit(.turnStarted(opening.id, atMs: 100))
    await waitUntil { await recorder.state.speakingTurn == opening.id }
    await recorder.interruptTurn(ifPlaying: opening.id)
    #expect(await voice.interruptCalls == 1)
    await voice.emit(.turnEnded(opening.id, atMs: 200, interrupted: true))
    _ = await recorder.speak(TurnDraft(kind: .disclosure, source: .fixed, text: "Take your time."))
    let reply = try #require(await voice.said.last)
    await voice.emit(.turnStarted(reply.id, atMs: 300))
    await waitUntil { await recorder.state.speakingTurn == reply.id }
    await recorder.interruptTurn(ifPlaying: opening.id)
    #expect(await voice.interruptCalls == 1, "a delayed skip leaves the new turn playing")
    try await recorder.stop()
}

@Test func interruptTurnCutsThePlayingTurnOnlyWhileTheSessionRuns() async throws {
    let db = try AppDatabase.inMemory(); let repo = SessionRepository(db); let voice = FakeVoiceSession()
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    await rec.interruptTurn()
    #expect(await voice.interruptCalls == 0, "no session yet")
    _ = try await rec.start()
    await rec.interruptTurn()
    #expect(await voice.interruptCalls == 1)
    try await rec.stop()
    await rec.interruptTurn()
    #expect(await voice.interruptCalls == 1, "an ended session has no turn to cut")
}

@Test func recorderWaitsForAWriteBeforeStartingTheClockAndForSpeechBeforeTalking() async throws {
    let db = try AppDatabase.inMemory(), voice = FakeVoiceSession()
    let repo = SessionRepository(db)
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let draft = TurnDraft(kind: .opening, source: .fixed, text: "A question?")
    let id = try await rec.start()
    let preparing = await rec.state
    #expect(preparing.capturePhase == .preparing && preparing.startedAt == nil)
    #expect(await !rec.speak(draft))
    await voice.emit(.firstWrite(throughMs: 100))
    await waitUntil { await rec.state.capturePhase == .recording }
    #expect(await rec.state.startedAt != nil)
    #expect(await !rec.speak(draft))
    await voice.emit(.transcriptionReady)
    await waitUntil { await rec.state.canSpeak }
    #expect(await rec.speak(draft))
    await voice.emit(.transcriptionUnavailable)
    await waitUntil { await rec.state.transcriptionState == .unavailable }
    #expect(await rec.state.capturePhase == .recording)
    #expect(await !rec.speak(draft))
    async let first: Void = rec.stop()
    async let second: Void = rec.stop()
    _ = try await (first, second)
    #expect(await voice.stopCount == 1)
    let row = try #require(try repo.fetch(id))
    #expect(row.audioOutcome == .complete && row.verifiedDurationMs == 4_000 && row.transcriptionUnavailable == true)
}

@Test func cancellingAStartDoesNotLogARecordingOrAcceptLateEvents() async throws {
    let (gate, release) = AsyncStream<Void>.makeStream()
    let db = try AppDatabase.inMemory(), voice = FakeVoiceSession(startup: gate)
    let repo = SessionRepository(db)
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let starting = Task { try await rec.start() }
    await waitUntil { await voice.startCalled }
    let cancelling = Task { try await rec.stop(cancelIfEmpty: true) }
    await waitUntil { await voice.stopCalled }
    #expect(await voice.stopCalled, "Cancel must break the startup wait without releasing the gate")
    release.finish()   // keep the test bounded if cancellation regresses
    _ = try await starting.value
    try await cancelling.value
    await voice.emit(.firstWrite(throughMs: 100))
    #expect(try repo.listSessions().isEmpty)
    #expect(await rec.state.sessionID == nil)
    #expect(await voice.stopCount == 1)
}

@Test func aWriteRacingCancellationIsPreserved() async throws {
    let db = try AppDatabase.inMemory(), voice = FakeVoiceSession()
    let repo = SessionRepository(db)
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    await voice.emit(.firstWrite(throughMs: 100))
    try await rec.stop(cancelIfEmpty: true)
    #expect(try repo.fetch(id)?.audioOutcome == .complete)
}

@Test func unverifiedStopLeavesTheSessionAvailableForRecovery() async throws {
    let db = try AppDatabase.inMemory(), voice = FakeVoiceSession()
    let repo = SessionRepository(db)
    let rec = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db),
                              audioURL: { _ in FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) })
    let id = try await rec.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await #expect(throws: (any Error).self) { try await rec.stop() }
    #expect(await rec.state.capturePhase == .failed)
    #expect(try repo.unfinishedSessions().map(\.id) == [id])
}

@Test func anInterruptedWriteMarksAPlayablePrefixAsPartial() async throws {
    let db = try AppDatabase.inMemory(), voice = FakeVoiceSession()
    let repo = SessionRepository(db)
    let rec = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await rec.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await voice.emit(.failed("write failed"))
    await voice.emit(.captureEnded(throughMs: 4_000))
    try await rec.stop()
    #expect(await rec.state.capturePhase == .saved(.partial))
    #expect(try repo.fetch(id)?.audioOutcome == .partial)
}

@Test func aNewLocalRecordingIsPlayableWithoutATranscript() async throws {
    let db = try AppDatabase.inMemory()
    let repo = SessionRepository(db)
    let url = FileManager.default.temporaryDirectory.appending(path: "voice-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let mic = FakeAudioSource(), tr = FakeTranscriber(failStart: true)
    let voice = CascadeVoiceSession(source: mic, sink: AudioFileWriter(), transcriber: tr)
    let rec = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { _ in url })
    let id = try await rec.start()
    mic.push(speechMs: 0..<1_000)
    await waitUntil { await rec.state.transcriptionState == .unavailable }
    try await rec.stop()
    let saved = try #require(try repo.fetch(id))
    #expect(saved.audioOutcome == .complete && saved.transcriptionUnavailable == true)
    #expect(try repo.segments(in: id).isEmpty)
    #expect(try SegmentPlayer.durationMs(at: url) == saved.verifiedDurationMs)
    #expect(abs((saved.verifiedDurationMs ?? 0) - 1_000) <= 100)
}

@Test func processingOptInUsesPendingForANewSegment() async throws {
    let db = try AppDatabase.inMemory(), voice = FakeVoiceSession()
    let repo = SessionRepository(db)
    let rec = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db),
                              audioURL: { _ in FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) },
                              verify: { _ in 100 }, localOnly: false)
    let id = try await rec.start()
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 0, end: 100), text: "hi", words: [w("hi", 0, 100)])))
    try await rec.stop()
    #expect(try repo.segments(in: id).map(\.status) == [.pending])
}

@Test func recorderRemovesFreshHeaderWhenTheMicrophoneCannotStart() async throws {
    let db = try AppDatabase.inMemory(), repo = SessionRepository(db)
    let url = FileManager.default.temporaryDirectory.appending(path: "empty-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let mic = FakeAudioSource { throw CocoaError(.fileReadUnknown) }
    let voice = CascadeVoiceSession(source: mic, sink: AudioFileWriter(), transcriber: FakeTranscriber())
    let recorder = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { _ in url })
    await #expect(throws: CocoaError.self) { try await recorder.start() }
    #expect(mic.stopped)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(try repo.listSessions().isEmpty)
    #expect(try SessionRecorder.recoverUnfinishedSessions(repo).isEmpty)
}

@Test func recorderCancelDuringMicrophoneStartupClosesTheFreshContainer() async throws {
    let (gate, release) = AsyncStream<Void>.makeStream()
    let entered = Mutex(false)
    let db = try AppDatabase.inMemory(), repo = SessionRepository(db)
    let url = FileManager.default.temporaryDirectory.appending(path: "cancel-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let mic = FakeAudioSource {
        entered.withLock { $0 = true }
        for await _ in gate {}
        try Task.checkCancellation()
    }
    let voice = CascadeVoiceSession(source: mic, sink: AudioFileWriter(), transcriber: FakeTranscriber())
    let recorder = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { _ in url })
    let starting = Task { try await recorder.start() }
    await waitUntil { entered.withLock { $0 } }
    #expect(entered.withLock { $0 })
    let stopping = Task { try await recorder.stop(cancelIfEmpty: true) }
    await waitUntil { await recorder.state.sessionID == nil }
    #expect(await recorder.state.sessionID == nil)
    release.finish()
    _ = try await starting.value
    try await stopping.value
    #expect(mic.stopped && !FileManager.default.fileExists(atPath: url.path))
    #expect(try repo.listSessions().isEmpty)
}

@Test func recorderDoesNotKeepAHeaderOnlyRecordingWhenTheEngineNeverDeliversAudio() async throws {
    let db = try AppDatabase.inMemory(), repo = SessionRepository(db)
    let url = FileManager.default.temporaryDirectory.appending(path: "silent-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let voice = CascadeVoiceSession(source: FakeAudioSource(), sink: AudioFileWriter(), transcriber: FakeTranscriber())
    let recorder = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { _ in url })
    try await recorder.start()
    await #expect(throws: (any Error).self) { try await recorder.stop() }
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(try repo.listSessions().isEmpty)
}

@Test func recorderDoesNotClaimOrEraseAnExistingFile() async throws {
    let db = try AppDatabase.inMemory(), repo = SessionRepository(db)
    let url = FileManager.default.temporaryDirectory.appending(path: "original-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let original = Data("existing bytes".utf8)
    try original.write(to: url)
    let voice = FakeVoiceSession()
    let recorder = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { _ in url })
    await #expect(throws: (any Error).self) { try await recorder.start() }
    #expect(await !voice.startCalled)
    #expect(try Data(contentsOf: url) == original)
    #expect(try repo.listSessions().isEmpty)
}

@Test func recorderKeepsUnverifiedMediaFromAnUnknownWriterAfterStartupFailure() async throws {
    let db = try AppDatabase.inMemory(), repo = SessionRepository(db)
    let url = FileManager.default.temporaryDirectory.appending(path: "uncertain-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let bytes = Data("unverified media".utf8)
    let mic = FakeAudioSource {
        try bytes.write(to: url)
        throw CocoaError(.fileReadUnknown)
    }
    let voice = CascadeVoiceSession(source: mic, sink: FakeAudioSink(), transcriber: FakeTranscriber())
    let recorder = SessionRecorder(voice: voice, sessions: repo, turns: InterviewerTurnRepository(db), audioURL: { _ in url })
    await #expect(throws: CocoaError.self) { try await recorder.start() }
    #expect(try Data(contentsOf: url) == bytes)
    #expect(try repo.unfinishedSessions().map(\.audioPath) == [url.lastPathComponent])
}

@Test func recorderKeepsTranscriptFailureAfterALaterReadySignal() async throws {
    let db = try AppDatabase.inMemory(), repo = SessionRepository(db)
    let voice = FakeVoiceSession()
    let recorder = makeRecorder(voice: voice, repo: repo, db: db)
    let id = try await recorder.start()
    await voice.emit(.firstWrite(throughMs: 100))
    await voice.emit(.transcriptionReady)
    // Occupy the segment index to force a real database constraint failure.
    let existing = Segment(id: .init(), sessionID: id, index: 0, startMs: 0, endMs: 100, text: "Already there", status: .localOnly)
    try repo.insert(existing, words: [])
    await voice.emit(.segmentClosed(SegmentTranscript(range: MsRange(start: 0, end: 100), text: "Hi", words: [w("Hi", 0, 100)])))
    await voice.emit(.transcriptionReady)
    try await recorder.stop()
    #expect(await recorder.state.transcriptionState == .unavailable)
    let saved = try #require(try repo.fetch(id))
    #expect(saved.transcriptionUnavailable == true && saved.audioOutcome == .complete)
    #expect(try repo.segments(in: id) == [existing])
}

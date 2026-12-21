import Foundation
import Testing
@testable import LifelineKit

@Test func availabilityDecision() {
    #expect(TranscriberAvailability.decide(isSupported: true, isInstalled: true) == .ready)
    #expect(TranscriberAvailability.decide(isSupported: true, isInstalled: false) == .needsDownload)
    #expect(TranscriberAvailability.decide(isSupported: false, isInstalled: false) == .unsupportedLocale)
    #expect(TranscriberAvailability.decide(isSupported: false, isInstalled: true) == .unsupportedLocale)
}

@Test func aRecordingCanLeaveWhileTheSpeechModelKeepsInstalling() async {
    let installer = SpeechModelInstaller()
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (download, release) = AsyncStream<Void>.makeStream()
    let (result, completed) = AsyncStream<Bool>.makeStream()
    let recording = Task {
        try await installer.installIfNeeded(for: Locale(identifier: "en-US")) {
            signal.finish()
            for await _ in download {}
            completed.yield(!Task.isCancelled)
            completed.finish()
        }
    }
    for await _ in started {}
    recording.cancel()
    await #expect(throws: CancellationError.self) { try await recording.value }
    release.finish()
    #expect(await result.first(where: { _ in true }) == true)
}

@Test func aFailedSpeechModelInstallCanRetryOnTheNextRecording() async throws {
    struct Offline: Error {}
    let installer = SpeechModelInstaller()
    let locale = Locale(identifier: "en-US")
    await #expect(throws: Offline.self) {
        try await installer.installIfNeeded(for: locale) { throw Offline() }
    }
    try await installer.installIfNeeded(for: locale) {}
}

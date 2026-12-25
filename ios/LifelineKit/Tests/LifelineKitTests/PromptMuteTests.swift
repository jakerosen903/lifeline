import Foundation
import Testing
@testable import LifelineKit

@Test func promptMutesAreIdempotentAndResetIndependentlyOfUsage() throws {
    let db = try AppDatabase.inMemory()
    let log = PromptLogRepository(db)
    try log.mute(promptID: "v2.photo.frame")
    try log.mute(promptID: "v2.photo.frame")
    try log.mute(promptID: "v2.person.laugh")
    #expect(try log.mutedIDs() == ["v2.photo.frame", "v2.person.laugh"])
    #expect(try log.lastUsed().isEmpty)

    let (session, _) = try StoreFixtures.session(in: SessionRepository(db))
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    try log.record(promptID: "v2.scene.table", session: session, at: date)
    try log.resetMutes()
    #expect(try log.mutedIDs().isEmpty)
    #expect(try log.lastUsed() == ["v2.scene.table": date])
}

@Test func promptMutesRejectLegacyIDsAndPrivateText() throws {
    let log = PromptLogRepository(try AppDatabase.inMemory())
    for invalid in ["photo", "subject:1234", "v2.person.maya", "When did Maya catch you off guard?"] {
        #expect(throws: PromptLogRepository.Error.unknownTemplate) { try log.mute(promptID: invalid) }
    }
    #expect(try log.mutedIDs().isEmpty)
}

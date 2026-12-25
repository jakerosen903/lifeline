import Foundation
import GRDB

/// Opening history and the templates the user has explicitly muted.
public struct PromptLogRepository: Sendable {
    public enum Error: Swift.Error, Equatable {
        case unknownTemplate
    }

    private let db: AppDatabase

    public init(_ db: AppDatabase) { self.db = db }

    public func record(promptID: String, session: SessionID, at date: Date = .now) throws {
        try db.writer.write { db in
            try db.execute(sql: "insert or replace into prompt_log (prompt_id, session_id, used_at) values (?, ?, ?)",
                           arguments: [promptID, session.rawValue, date])
        }
    }

    /// Each prompt id to the most recent time it opened a session.
    public func lastUsed() throws -> [String: Date] {
        try db.writer.read { db in
            let rows = try Row.fetchAll(db, sql: "select prompt_id, max(used_at) as used_at from prompt_log group by prompt_id")
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["prompt_id"] as String, $0["used_at"] as Date) })
        }
    }

    public func mutedIDs() throws -> Set<String> {
        try db.writer.read { Set(try String.fetchAll($0, sql: "select prompt_id from prompt_mute")) }
    }

    /// Accept only bundled IDs so a rendered question or private subject cannot be stored here.
    public func mute(promptID: String) throws {
        guard try StoryQuestionBank.load().contains(where: { $0.id == promptID }) else { throw Error.unknownTemplate }
        try db.writer.write { db in
            try db.execute(sql: "insert into prompt_mute (prompt_id) values (?) on conflict(prompt_id) do nothing",
                           arguments: [promptID])
        }
    }

    public func resetMutes() throws {
        try db.writer.write { try $0.execute(sql: "delete from prompt_mute") }
    }
}

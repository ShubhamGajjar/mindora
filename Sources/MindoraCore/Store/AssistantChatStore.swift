import Foundation
import GRDB

// A2: the Assistant's chats, saved on this Mac (`assistant_chat`). Never logged.

/// One tool call in a saved turn.
public struct AssistantChatStep: Codable, Sendable, Equatable {
    public var id: String
    public var tool: String
    /// The risk class's raw value.
    public var risk: String
    public var outcome: String?
    public var preview: String

    public init(id: String, tool: String, risk: String, outcome: String?, preview: String) {
        self.id = id
        self.tool = tool
        self.risk = risk
        self.outcome = outcome
        self.preview = preview
    }
}

/// One question and its answer, as saved.
public struct AssistantChatTurn: Codable, Sendable, Equatable {
    public var id: String
    public var question: String
    public var agent: String?
    public var answer: String?
    public var failure: String?
    public var steps: [AssistantChatStep]
    public var undone: [String]?
    /// Untrusted text reached its run, and it had to stay on this Mac (A2 review). nil (a chat saved
    /// before these were kept) counts as both, to be safe.
    public var untrusted: Bool?
    public var localOnly: Bool?

    public init(
        id: String, question: String, agent: String? = nil, answer: String? = nil, failure: String? = nil, steps: [AssistantChatStep] = [],
        undone: [String]? = nil, untrusted: Bool? = false, localOnly: Bool? = false
    ) {
        self.untrusted = untrusted
        self.localOnly = localOnly
        self.id = id
        self.question = question
        self.agent = agent
        self.answer = answer
        self.failure = failure
        self.steps = steps
        self.undone = undone
    }
}

/// A chat in the list: no turns, just what the row shows.
public struct AssistantChatSummary: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var updatedAt: Date
    public var turns: Int

    public init(id: String, title: String, updatedAt: Date, turns: Int) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.turns = turns
    }
}

/// Where the Assistant's chats are kept (the store; a fake in tests).
public protocol AssistantChatStoring: Sendable {
    /// Newest first.
    func assistantChats(limit: Int) async throws -> [AssistantChatSummary]
    func assistantChat(_ id: String) async throws -> (title: String, turns: [AssistantChatTurn])?
    /// Inserts or replaces the chat.
    func saveAssistantChat(id: String, title: String, turns: [AssistantChatTurn]) async throws
    func deleteAssistantChat(_ id: String) async throws
    func deleteAllAssistantChats() async throws
}

/// A chat as stored: its turns as JSON.
struct StoredAssistantChat: Codable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "assistant_chat"

    var id: String
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var turnCount: Int
    var turns: String
}

extension Store: AssistantChatStoring {
    static func registerAssistantChatMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v21: assistant chats") { db in
            try db.create(table: "assistant_chat") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("turnCount", .integer).notNull().defaults(to: 0)
                t.column("turns", .text).notNull()
            }
            try db.create(index: "assistant_chat_updated", on: "assistant_chat", columns: ["updatedAt"])
        }
    }

    public func assistantChats(limit: Int = 200) async throws -> [AssistantChatSummary] {
        try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT id, title, updatedAt, turnCount FROM assistant_chat ORDER BY updatedAt DESC, id DESC LIMIT ?",
                arguments: [max(limit, 1)]
            ).map { row in
                AssistantChatSummary(id: row["id"], title: row["title"], updatedAt: row["updatedAt"], turns: row["turnCount"])
            }
        }
    }

    public func assistantChat(_ id: String) async throws -> (title: String, turns: [AssistantChatTurn])? {
        guard let row = try await writer.read({ db in try StoredAssistantChat.fetchOne(db, key: id) }) else { return nil }
        // Turns that can't be read aren't opened as an empty chat: the next save would replace them (review fix).
        guard let turns = try? JSONDecoder().decode([AssistantChatTurn].self, from: Data(row.turns.utf8)) else { return nil }
        return (row.title, turns)
    }

    public func saveAssistantChat(id: String, title: String, turns: [AssistantChatTurn]) async throws {
        let json = String(decoding: try JSONEncoder().encode(turns), as: UTF8.self)
        let now = Date()
        try await writer.write { db in
            let created = try StoredAssistantChat.fetchOne(db, key: id)?.createdAt ?? now
            try StoredAssistantChat(id: id, title: title, createdAt: created, updatedAt: now, turnCount: turns.count, turns: json).save(db)
        }
    }

    public func deleteAssistantChat(_ id: String) async throws {
        _ = try await writer.write { db in try StoredAssistantChat.deleteOne(db, key: id) }
    }

    public func deleteAllAssistantChats() async throws {
        _ = try await writer.write { db in try StoredAssistantChat.deleteAll(db) }
    }
}

/// The chat rules (A2), pure so they're tested.
public enum AssistantChats {
    /// How many finished turns a new question carries, and how much of each question and answer,
    /// and in all.
    public static let contextTurns = 6
    public static let questionLimit = 300
    public static let answerLimit = 600
    public static let contextLimit = 4_000

    /// A chat's title: its first question on one line, up to 60 characters.
    public static func title(_ question: String) -> String {
        let line = question.split(whereSeparator: \.isNewline).first.map(String.init) ?? question
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 60 ? String(trimmed.prefix(59)).trimmingCharacters(in: .whitespaces) + "…" : trimmed
    }

    /// The task the agent gets for `question` in a chat with `earlier` turns: the question as asked,
    /// then the last few finished turns, so a follow-up ("and the second one?") makes sense. The
    /// question stays first, so "@researcher …" still names its agent and "@Priya said…" stays a
    /// sentence; the service decides which it is (review fix: a list loaded at launch didn't know
    /// agents added since). Also the turns it carried, whose trust the run takes on.
    public static func task(_ question: String, earlier: [AssistantChatTurn]) -> (text: String, carried: [AssistantChatTurn]) {
        let finished = earlier.filter { $0.answer != nil }.suffix(contextTurns)
        var blocks: [String] = []
        var carried: [AssistantChatTurn] = []
        var used = 0
        for turn in finished.reversed() {
            let asked = cut(turn.question, to: questionLimit)
            let answer = cut(turn.answer ?? "", to: answerLimit)
            let block = "You asked: \(asked)\nMindora answered: \(answer)"
            // One that doesn't fit is skipped, not the end: older, shorter ones may (review fix).
            guard used + block.count <= contextLimit else { continue }
            blocks.insert(block, at: 0)
            carried.insert(turn, at: 0)
            used += block.count
        }
        guard !blocks.isEmpty else { return (question, []) }
        return ("\(question)\n\nFor context, earlier in this chat:\n\n" + blocks.joined(separator: "\n\n"), carried)
    }

    /// What a run starts with after carrying `turns`: untrusted if any of them read untrusted text,
    /// local-only if any had to stay local (unknown counts as both).
    public static func trust(carrying turns: [AssistantChatTurn], untrusted: Bool = false, localOnly: Bool = false) -> AgentRunTrust {
        AgentRunTrust(
            untrusted: untrusted || turns.contains { $0.untrusted ?? true }, localOnly: localOnly || turns.contains { $0.localOnly ?? true })
    }

    static func cut(_ text: String, to limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}

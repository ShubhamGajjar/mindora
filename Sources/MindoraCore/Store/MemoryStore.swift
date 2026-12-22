import Foundation
import GRDB

/// A lasting fact a meeting's summary proposed (M1.6). Phase 4's memory system reviews these
/// and writes the approved ones to the vault's `Memory/`; until then they only live here.
public struct StoredMemory: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "memory"

    public enum Status: String, Codable, Sendable {
        case proposed
        /// Put in the vault's `Memory/Review.md` for you to approve (M4.4).
        case queued
    }

    public var id: Int64?
    public var meetingId: String
    public var text: String
    public var status: Status
    public var created: Date

    public init(id: Int64? = nil, meetingId: String, text: String, status: Status = .proposed, created: Date = Date()) {
        self.id = id
        self.meetingId = meetingId
        self.text = text
        self.status = status
        self.created = created
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

extension Store {
    static func registerMemoryMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v8: proposed memories") { db in
            try db.create(table: "memory") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("meetingId", .text).notNull().indexed().references("meeting", onDelete: .cascade)
                t.column("text", .text).notNull()
                t.column("status", .text).notNull()
                t.column("created", .datetime).notNull()
            }
        }
    }

    /// Replaces a meeting's proposed memories with `texts` (a new summary proposes afresh).
    public func replaceMemories(_ texts: [String], of meetingID: String, at date: Date = Date()) async throws {
        try await writer.write { db in
            try StoredMemory
                .filter(Column("meetingId") == meetingID && Column("status") == StoredMemory.Status.proposed.rawValue)
                .deleteAll(db)
            for text in texts {
                var memory = StoredMemory(meetingId: meetingID, text: text, created: date)
                try memory.insert(db)
            }
        }
    }

    /// Proposed memories not yet put in the review queue, oldest first (M4.4).
    public func memoriesToQueue(limit: Int = 200) async throws -> [StoredMemory] {
        try await writer.read { db in
            try StoredMemory.filter(Column("status") == StoredMemory.Status.proposed.rawValue).order(Column("created"), Column("id")).limit(limit).fetchAll(db)
        }
    }

    public func markMemoriesQueued(_ ids: [Int64]) async throws {
        try await writer.write { db in
            for id in ids {
                try db.execute(sql: "UPDATE memory SET status = ? WHERE id = ?", arguments: [StoredMemory.Status.queued.rawValue, id])
            }
        }
    }

    /// A meeting's memories, or every meeting's (newest first) when `meetingID` is nil.
    public func memories(of meetingID: String? = nil, limit: Int = 500) async throws -> [StoredMemory] {
        try await writer.read { db in
            var request = StoredMemory.order(Column("created").desc, Column("id"))
            if let meetingID { request = request.filter(Column("meetingId") == meetingID) }
            return try request.limit(limit).fetchAll(db)
        }
    }
}

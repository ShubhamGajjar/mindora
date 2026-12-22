import Foundation
import GRDB

/// One recorded field, as stored (`typing_history`, M3.4). The text is only ever in `sealed`,
/// encrypted with `TypingHistoryCrypting`; the app, the times and the length are in the clear so
/// the history can be listed and pruned without opening anything.
public struct TypingHistoryRow: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "typing_history"

    public var id: Int64?
    public var bundleID: String
    public var appName: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// Characters in the text.
    public var characters: Int
    /// Whether a suggestion was taken in the field.
    public var accepted: Bool
    public var sealed: Data

    public init(
        id: Int64? = nil, bundleID: String, appName: String?, createdAt: Date, updatedAt: Date, characters: Int, accepted: Bool, sealed: Data
    ) {
        self.id = id
        self.bundleID = bundleID
        self.appName = appName
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.characters = characters
        self.accepted = accepted
        self.sealed = sealed
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// An app in the typing history: how many entries and when.
public struct TypingHistoryApp: Codable, Sendable, Equatable, Identifiable {
    public var bundleID: String
    public var appName: String?
    public var entries: Int
    public var characters: Int
    public var first: Date
    public var last: Date

    public var id: String { bundleID }

    public init(bundleID: String, appName: String?, entries: Int, characters: Int, first: Date, last: Date) {
        self.bundleID = bundleID
        self.appName = appName
        self.entries = entries
        self.characters = characters
        self.first = first
        self.last = last
    }
}

/// Where the typing history lives (the store; tests use the store in memory).
public protocol TypingHistoryStoring: Sendable {
    func insertTyping(_ row: TypingHistoryRow) async throws -> Int64
    /// Replaces an entry's text; false when it's gone (deleted meanwhile).
    func updateTyping(id: Int64, sealed: Data, characters: Int, accepted: Bool, at date: Date) async throws -> Bool
    func typingApps() async throws -> [TypingHistoryApp]
    func typingRows(bundleID: String?, limit: Int) async throws -> [TypingHistoryRow]
    func deleteTyping(id: Int64) async throws
    func deleteTyping(bundleID: String) async throws
    func deleteAllTyping() async throws
    /// Deletes entries last changed before `cutoff`, and all but the newest `maxPerApp` per app.
    /// Returns how many went.
    func pruneTyping(before cutoff: Date, maxPerApp: Int) async throws -> Int
}

extension Store: TypingHistoryStoring {
    static func registerTypingHistoryMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v13: typing history") { db in
            try db.create(table: "typing_history") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("bundleID", .text).notNull().indexed()
                t.column("appName", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull().indexed()
                t.column("characters", .integer).notNull().defaults(to: 0)
                t.column("accepted", .boolean).notNull().defaults(to: false)
                t.column("sealed", .blob).notNull()
            }
        }
    }

    public func insertTyping(_ row: TypingHistoryRow) async throws -> Int64 {
        try await writer.write { db in
            var row = row
            try row.insert(db)
            return row.id ?? db.lastInsertedRowID
        }
    }

    public func updateTyping(id: Int64, sealed: Data, characters: Int, accepted: Bool, at date: Date) async throws -> Bool {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE typing_history SET sealed = ?, characters = ?, accepted = (accepted OR ?), updatedAt = ? WHERE id = ?",
                arguments: [sealed, characters, accepted, date, id])
            return db.changesCount > 0
        }
    }

    public func typingApps() async throws -> [TypingHistoryApp] {
        try await writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT bundleID, MAX(appName) AS appName, COUNT(*) AS entries, SUM(characters) AS characters,
                           MIN(createdAt) AS first, MAX(updatedAt) AS last
                    FROM typing_history GROUP BY bundleID ORDER BY last DESC
                    """)
            return rows.map {
                TypingHistoryApp(
                    bundleID: $0["bundleID"], appName: $0["appName"], entries: $0["entries"], characters: $0["characters"] ?? 0,
                    first: $0["first"], last: $0["last"])
            }
        }
    }

    public func typingRows(bundleID: String?, limit: Int) async throws -> [TypingHistoryRow] {
        try await writer.read { db in
            var request = TypingHistoryRow.order(Column("updatedAt").desc)
            if let bundleID { request = request.filter(Column("bundleID") == bundleID) }
            return try request.limit(max(1, limit)).fetchAll(db)
        }
    }

    public func deleteTyping(id: Int64) async throws {
        _ = try await writer.write { db in try TypingHistoryRow.deleteOne(db, key: id) }
    }

    public func deleteTyping(bundleID: String) async throws {
        _ = try await writer.write { db in try TypingHistoryRow.filter(Column("bundleID") == bundleID).deleteAll(db) }
    }

    public func deleteAllTyping() async throws {
        _ = try await writer.write { db in try TypingHistoryRow.deleteAll(db) }
    }

    public func pruneTyping(before cutoff: Date, maxPerApp: Int) async throws -> Int {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM typing_history WHERE updatedAt < ?", arguments: [cutoff])
            var removed = db.changesCount
            try db.execute(
                sql: """
                    DELETE FROM typing_history WHERE id IN (
                      SELECT id FROM (
                        SELECT id, ROW_NUMBER() OVER (PARTITION BY bundleID ORDER BY updatedAt DESC, id DESC) AS rank FROM typing_history
                      ) WHERE rank > ?
                    )
                    """,
                arguments: [max(1, maxPerApp)])
            removed += db.changesCount
            return removed
        }
    }
}

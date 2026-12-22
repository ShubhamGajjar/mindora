import Foundation
import GRDB

extension Store {
    static func registerTrashMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v9: trash, imported meetings") { db in
            try db.alter(table: "meeting") { t in
                t.add(column: "trashedAt", .datetime)
                t.add(column: "source", .text)
                t.add(column: "sourceID", .text)
                t.add(column: "customTitle", .boolean).notNull().defaults(to: false)
            }
            try db.create(index: "meeting_source", on: "meeting", columns: ["source", "sourceID"])
        }
    }

    /// Meetings in the Trash, most recently trashed first.
    public func trashedMeetings() async throws -> [StoredMeeting] {
        try await writer.read { db in
            try StoredMeeting.filter(Column("trashedAt") != nil).order(Column("trashedAt").desc).fetchAll(db)
        }
    }

    /// The meeting imported from `source` with that ID there, trashed or not.
    public func meeting(source: String, sourceID: String) async throws -> StoredMeeting? {
        try await writer.read { db in
            try StoredMeeting.filter(Column("source") == source && Column("sourceID") == sourceID).fetchOne(db)
        }
    }

    /// The IDs of every meeting imported from `source`.
    public func importedIDs(source: String) async throws -> Set<String> {
        try await writer.read { db in
            Set(try String.fetchAll(db, sql: "SELECT sourceID FROM meeting WHERE source = ? AND sourceID IS NOT NULL", arguments: [source]))
        }
    }

    /// Lines containing any of `words` (as word prefixes), best match first, optionally only in
    /// some meetings. Echoes and the Trash are left out. For questions, where not every word appears.
    public func searchAny(_ words: [String], limit: Int = 200, in meetingIDs: [String]? = nil) async throws -> [SearchHit] {
        let tokens = words.map { $0.filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }
        let pattern = tokens.map { "\"\($0)\"*" }.joined(separator: " OR ")
        return try await writer.read { db in
            var sql = """
                SELECT segment.* FROM segment
                JOIN segment_ft ON segment_ft.rowid = segment.id AND segment_ft MATCH ?
                JOIN meeting ON meeting.id = segment.meetingId AND meeting.trashedAt IS NULL
                WHERE segment.isEcho = 0
                """
            var arguments: [any DatabaseValueConvertible] = [pattern]
            if let meetingIDs {
                guard !meetingIDs.isEmpty else { return [] }
                sql += " AND segment.meetingId IN (\(meetingIDs.map { _ in "?" }.joined(separator: ",")))"
                arguments += meetingIDs
            }
            sql += " ORDER BY rank LIMIT ?"
            arguments.append(limit)
            let rows = try StoredSegment.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            return rows.map { SearchHit(meetingID: $0.meetingId, segment: $0.segment) }
        }
    }
}

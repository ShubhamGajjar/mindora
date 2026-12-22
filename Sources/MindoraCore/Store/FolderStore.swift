import Foundation
import GRDB

/// A folder the person files meetings in. A meeting is in at most one folder (`meeting.folderId`);
/// deleting a folder only takes its meetings out of it, it never deletes them.
public struct StoredMeetingFolder: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "meetingFolder"

    public var id: String
    public var name: String
    public var createdAt: Date
    /// Where it shows among the folders, lowest first; new folders go last.
    public var sortOrder: Int

    public init(id: String = "fld_" + UUID().uuidString.lowercased(), name: String, createdAt: Date = Date(), sortOrder: Int = 0) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.sortOrder = sortOrder
    }

    /// The longest folder name kept.
    public static let maxNameLength = 200

    /// The name as stored: trimmed, at most `maxNameLength` characters; nil when nothing's left.
    public static func cleanName(_ name: String) -> String? {
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength))
        return clean.isEmpty ? nil : clean
    }
}

public enum MeetingFolderError: Error, Sendable, Equatable, LocalizedError {
    case emptyName
    case notFound
    case duplicateName(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName: "A folder needs a name."
        case .notFound: "That folder isn't there any more."
        case .duplicateName(let name): "There's already a folder called “\(name)”."
        }
    }
}

extension Store {
    static func registerFolderMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v11: meeting folders") { db in
            try db.create(table: "meetingFolder") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
            }
            try db.alter(table: "meeting") { t in
                t.add(column: "folderId", .text).references("meetingFolder", onDelete: .setNull)
            }
            try db.create(index: "meeting_folder", on: "meeting", columns: ["folderId"])
        }
    }

    /// Every folder in order, with how many meetings each holds (the Trash and recordings in
    /// progress left out, as the library leaves them out).
    public func meetingFolders() async throws -> [(folder: StoredMeetingFolder, count: Int)] {
        try await writer.read { db in
            let folders = try StoredMeetingFolder.order(Column("sortOrder"), Column("createdAt"), Column("id")).fetchAll(db)
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT folderId, COUNT(*) AS n FROM meeting
                    WHERE folderId IS NOT NULL AND trashedAt IS NULL AND status != 'recording'
                    GROUP BY folderId
                    """)
            let counts = Dictionary(uniqueKeysWithValues: rows.map { ($0["folderId"] as String, $0["n"] as Int) })
            return folders.map { ($0, counts[$0.id] ?? 0) }
        }
    }

    public func meetingFolder(id: String) async throws -> StoredMeetingFolder? {
        try await writer.read { try StoredMeetingFolder.fetchOne($0, key: id) }
    }

    /// Makes a folder, last in order. Throws `MeetingFolderError.emptyName` for a blank name.
    @discardableResult
    public func createMeetingFolder(named name: String, at date: Date = Date()) async throws -> StoredMeetingFolder {
        guard let clean = StoredMeetingFolder.cleanName(name) else { throw MeetingFolderError.emptyName }
        return try await writer.write { db in
            try Self.refuseDuplicate(clean, except: nil, db)
            let last = try Int.fetchOne(db, sql: "SELECT MAX(sortOrder) FROM meetingFolder") ?? -1
            let folder = StoredMeetingFolder(name: clean, createdAt: date, sortOrder: last + 1)
            try folder.insert(db)
            return folder
        }
    }

    public func renameMeetingFolder(_ id: String, to name: String) async throws {
        guard let clean = StoredMeetingFolder.cleanName(name) else { throw MeetingFolderError.emptyName }
        try await writer.write { db in
            guard var folder = try StoredMeetingFolder.fetchOne(db, key: id) else { throw MeetingFolderError.notFound }
            guard folder.name != clean else { return }
            try Self.refuseDuplicate(clean, except: id, db)
            folder.name = clean
            try folder.update(db)
        }
    }

    /// Names are unique, ignoring case, so a folder named in an MCP call is never ambiguous.
    static func refuseDuplicate(_ name: String, except id: String?, _ db: Database) throws {
        let taken = try Bool.fetchOne(
            db, sql: "SELECT EXISTS(SELECT 1 FROM meetingFolder WHERE lower(name) = lower(?) AND id IS NOT ?)",
            arguments: [name, id]) ?? false
        if taken { throw MeetingFolderError.duplicateName(name) }
    }

    /// Deletes the folder; its meetings go back to the library's top level.
    public func deleteMeetingFolder(_ id: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE meeting SET folderId = NULL WHERE folderId = ?", arguments: [id])
            guard try StoredMeetingFolder.deleteOne(db, key: id) else { throw MeetingFolderError.notFound }
        }
    }

    /// Files meetings in a folder, or takes them out of any folder when `folderID` is nil.
    /// Unknown meeting IDs are skipped; an unknown folder throws.
    public func moveMeetings(_ meetingIDs: [String], toFolder folderID: String?) async throws {
        guard !meetingIDs.isEmpty else { return }
        try await writer.write { db in
            if let folderID, try !StoredMeetingFolder.exists(db, key: folderID) { throw MeetingFolderError.notFound }
            let marks = meetingIDs.map { _ in "?" }.joined(separator: ",")
            var arguments: [(any DatabaseValueConvertible)?] = [folderID]
            arguments += meetingIDs.map { $0 as (any DatabaseValueConvertible)? }
            arguments.append(folderID)
            try db.execute(
                sql: "UPDATE meeting SET folderId = ? WHERE id IN (\(marks)) AND folderId IS NOT ?",
                arguments: StatementArguments(arguments))
        }
    }

    /// Marks a meeting as changed without changing it, so library observers reload it (its mixed
    /// recording just appeared, say).
    public func touchMeeting(_ id: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE meeting SET id = id WHERE id = ?", arguments: [id])
        }
    }

    /// Each filed meeting's folder, by meeting ID.
    public func meetingFolderIDs() async throws -> [String: String] {
        try await writer.read { db in
            // Like the library: the Trash and a recording in progress aren't in any folder's list.
            let rows = try Row.fetchAll(
                db, sql: "SELECT id, folderId FROM meeting WHERE folderId IS NOT NULL AND trashedAt IS NULL AND status != 'recording'")
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as String, $0["folderId"] as String) })
        }
    }

    /// The folder one meeting is in, if any.
    public func folderID(ofMeeting id: String) async throws -> String? {
        try await writer.read { db in
            try String.fetchOne(db, sql: "SELECT folderId FROM meeting WHERE id = ?", arguments: [id])
        }
    }
}

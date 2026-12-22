import Foundation
import GRDB

/// One showing of a slide in a meeting (M1.5). A slide shown again is a new showing that
/// repeats the earlier one's number and image.
public struct StoredSlide: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "slide"

    public var id: Int64?
    public var meetingId: String
    /// 1-based, in order of first appearance.
    public var number: Int
    /// Seconds from the meeting's start.
    public var start: Double
    /// When the next slide appeared or the share ended.
    public var end: Double?
    /// dHash, as a signed 64-bit pattern.
    public var hash: Int64
    public var text: String
    public var title: String?
    /// The image, in the meeting's folder.
    public var file: String
    /// The number of the slide this repeats.
    public var repeats: Int?

    public init(
        id: Int64? = nil, meetingId: String, number: Int, start: Double, end: Double? = nil, hash: UInt64, text: String = "",
        title: String? = nil, file: String, repeats: Int? = nil
    ) {
        self.id = id
        self.meetingId = meetingId
        self.number = number
        self.start = start
        self.end = end
        self.hash = Int64(bitPattern: hash)
        self.text = text
        self.title = title
        self.file = file
        self.repeats = repeats
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

extension Store {
    static func registerSlideMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v7: slides") { db in
            try db.create(table: "slide") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("meetingId", .text).notNull().indexed().references("meeting", onDelete: .cascade)
                t.column("number", .integer).notNull()
                t.column("start", .double).notNull()
                t.column("end", .double)
                t.column("hash", .integer).notNull()
                t.column("text", .text).notNull()
                t.column("title", .text)
                t.column("file", .text).notNull()
                t.column("repeats", .integer)
            }
        }
    }

    @discardableResult
    public func saveSlide(_ slide: StoredSlide) async throws -> StoredSlide {
        try await writer.write { db in
            var slide = slide
            try slide.save(db)
            return slide
        }
    }

    public func endSlide(_ id: Int64, at end: Double) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE slide SET \"end\" = ? WHERE id = ?", arguments: [end, id])
        }
    }

    public func deleteSlides(of meetingID: String) async throws {
        _ = try await writer.write { db in try StoredSlide.filter(Column("meetingId") == meetingID).deleteAll(db) }
    }

    /// A meeting's slide showings in time order.
    public func slides(of meetingID: String) async throws -> [StoredSlide] {
        try await writer.read { db in
            try StoredSlide.filter(Column("meetingId") == meetingID).order(Column("start")).fetchAll(db)
        }
    }
}

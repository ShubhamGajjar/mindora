import Foundation
import GRDB

/// Someone Mindora has heard (M1.4). Their note is `People/<name>.md` in the vault.
public struct StoredPerson: Codable, Sendable, Equatable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "person"

    public var id: Int64?
    public var name: String
    public var email: String?
    public var notePath: String?
    public var createdAt: Date

    public init(id: Int64? = nil, name: String, email: String? = nil, notePath: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.email = email
        self.notePath = notePath
        self.createdAt = createdAt
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// One voice in one meeting and who it is.
public struct MeetingSpeaker: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "meeting_speaker"

    public var meetingId: String
    /// The diarization label: "S1", "S2"…
    public var label: String
    public var personId: Int64?
    /// The name shown: the person's, or "Speaker N" while unnamed.
    public var name: String
    public var source: NameSource?
    public var confidence: Double
    /// The voice's embedding, to teach a voiceprint when it's named later.
    public var embedding: Data?
    /// The person whose voiceprint learned this voice, so it's learned once and moved on a rename.
    public var taughtPersonId: Int64?

    public init(
        meetingId: String, label: String, personId: Int64? = nil, name: String, source: NameSource? = nil, confidence: Double = 0,
        embedding: Data? = nil, taughtPersonId: Int64? = nil
    ) {
        self.taughtPersonId = taughtPersonId
        self.meetingId = meetingId
        self.label = label
        self.personId = personId
        self.name = name
        self.source = source
        self.confidence = confidence
        self.embedding = embedding
    }
}

public enum StoreError: Error, Equatable, CustomStringConvertible {
    case notFound(String)

    public var description: String {
        switch self {
        case .notFound(let what): "No \(what) found."
        }
    }
}

extension Store {
    static func registerPeopleMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v5: people, voiceprints, meeting speakers") { db in
            try db.create(table: "person") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull().unique(onConflict: .abort).collate(.nocase)
                t.column("email", .text)
                t.column("notePath", .text)
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "voiceprint") { t in
                t.primaryKey("personId", .integer).references("person", onDelete: .cascade)
                t.column("embedding", .blob).notNull()
                t.column("samples", .integer).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
            try db.create(table: "meeting_speaker") { t in
                t.column("meetingId", .text).notNull().references("meeting", onDelete: .cascade)
                t.column("label", .text).notNull()
                t.column("personId", .integer).references("person", onDelete: .setNull)
                t.column("name", .text).notNull()
                t.column("source", .text)
                t.column("confidence", .double).notNull()
                t.column("embedding", .blob)
                t.primaryKey(["meetingId", "label"])
            }
            try db.alter(table: "segment") { t in
                t.add(column: "speakerLabel", .text)
                t.add(column: "name", .text)
            }
        }
        migrator.registerMigration("v6: which voiceprint a voice taught") { db in
            try db.alter(table: "meeting_speaker") { t in
                t.add(column: "taughtPersonId", .integer).references("person", onDelete: .setNull)
            }
        }
    }

    // MARK: People

    /// The person with this name (any case), created if new.
    public func person(named name: String, email: String? = nil) async throws -> StoredPerson {
        try await writer.write { db in
            if var existing = try StoredPerson.filter(Column("name").collating(.nocase) == name).fetchOne(db) {
                if existing.email == nil, let email {
                    existing.email = email
                    try existing.update(db)
                }
                return existing
            }
            var person = StoredPerson(name: name, email: email)
            try person.insert(db)
            return person
        }
    }

    public func person(id: Int64) async throws -> StoredPerson? {
        try await writer.read { db in try StoredPerson.fetchOne(db, key: id) }
    }

    public func people() async throws -> [StoredPerson] {
        try await writer.read { db in try StoredPerson.order(Column("name").collating(.nocase)).fetchAll(db) }
    }

    public func setNotePath(_ path: String, ofPerson id: Int64) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE person SET notePath = ? WHERE id = ?", arguments: [path, id])
        }
    }

    // MARK: Voiceprints

    /// Every voiceprint, with its person's name.
    public func voiceprints() async throws -> [KnownVoice] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT v.personId, v.embedding, p.name FROM voiceprint v JOIN person p ON p.id = v.personId")
                .map { KnownVoice(personID: $0["personId"], name: $0["name"], embedding: Voiceprint.vector($0["embedding"])) }
        }
    }

    /// Adds one voice sample to a person's voiceprint.
    public func teachVoiceprint(personID: Int64, sample: [Float]) async throws {
        try await writer.write { db in try Self.teach(db, personID: personID, sample: sample) }
    }

    static func teach(_ db: Database, personID: Int64, sample: [Float]) throws {
        guard !sample.isEmpty else { return }
        let row = try Row.fetchOne(db, sql: "SELECT embedding, samples FROM voiceprint WHERE personId = ?", arguments: [personID])
        let samples: Int = row?["samples"] ?? 0
        let current = row.map { Voiceprint.vector($0["embedding"]) }
        let updated = Voiceprint.adding(sample, to: current, count: samples)
        try db.execute(
            sql: """
                INSERT INTO voiceprint (personId, embedding, samples, updatedAt) VALUES (?, ?, ?, ?)
                ON CONFLICT(personId) DO UPDATE SET embedding = excluded.embedding, samples = excluded.samples, updatedAt = excluded.updatedAt
                """,
            arguments: [personID, Voiceprint.data(updated), samples + 1, Date()])
    }

    /// Takes one sample back out of a person's voiceprint (the voice turned out to be someone else).
    static func untrain(_ db: Database, personID: Int64, sample: [Float]) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT embedding, samples FROM voiceprint WHERE personId = ?", arguments: [personID]) else { return }
        let samples: Int = row["samples"]
        if let updated = Voiceprint.removing(sample, from: Voiceprint.vector(row["embedding"]), count: samples) {
            try db.execute(
                sql: "UPDATE voiceprint SET embedding = ?, samples = ?, updatedAt = ? WHERE personId = ?",
                arguments: [Voiceprint.data(updated), samples - 1, Date(), personID])
        } else {
            try db.execute(sql: "DELETE FROM voiceprint WHERE personId = ?", arguments: [personID])
        }
    }

    // MARK: Meeting speakers

    /// Replaces a meeting's voices, and each line's voice and name (by segment ID). Voices with a
    /// `taughtPersonId` teach that person's voiceprint in the same transaction, so a retried job
    /// never teaches twice.
    public func saveSpeakers(of meetingID: String, voices: [MeetingSpeaker], lines: [Int64: (label: String?, name: String?)]) async throws {
        try await writer.write { db in
            try MeetingSpeaker.filter(Column("meetingId") == meetingID).deleteAll(db)
            for voice in voices {
                try voice.insert(db)
                if let person = voice.taughtPersonId, let embedding = voice.embedding {
                    try Self.teach(db, personID: person, sample: Voiceprint.vector(embedding))
                }
            }
            for (id, line) in lines {
                try db.execute(sql: "UPDATE segment SET speakerLabel = ?, name = ? WHERE id = ?", arguments: [line.label, line.name, id])
            }
        }
    }

    public func speakers(of meetingID: String) async throws -> [MeetingSpeaker] {
        try await writer.read { db in
            try MeetingSpeaker.filter(Column("meetingId") == meetingID).order(Column("label")).fetchAll(db)
        }
    }

    /// Names one voice: the voice and all its lines take the person's name, and the voice's sample
    /// moves to that person's voiceprint (out of the one it taught before, if any).
    public func renameSpeaker(_ label: String, of meetingID: String, to person: StoredPerson) async throws {
        try await writer.write { db in
            guard let voice = try MeetingSpeaker.filter(Column("meetingId") == meetingID && Column("label") == label).fetchOne(db) else {
                throw StoreError.notFound("speaker \(label)")
            }
            if let embedding = voice.embedding.map(Voiceprint.vector), let id = person.id, voice.taughtPersonId != id {
                if let before = voice.taughtPersonId { try Self.untrain(db, personID: before, sample: embedding) }
                try Self.teach(db, personID: id, sample: embedding)
            }
            try db.execute(
                sql: "UPDATE meeting_speaker SET personId = ?, name = ?, source = ?, confidence = 1, taughtPersonId = ? WHERE meetingId = ? AND label = ?",
                arguments: [person.id, person.name, NameSource.you.rawValue, voice.embedding == nil ? voice.taughtPersonId : person.id, meetingID, label])
            try db.execute(
                sql: "UPDATE segment SET name = ? WHERE meetingId = ? AND speakerLabel = ?", arguments: [person.name, meetingID, label])
        }
    }

    /// Moves one voice's lines into another's and drops the first voice.
    public func mergeSpeaker(_ from: String, into: String, of meetingID: String) async throws {
        try await writer.write { db in
            guard let target = try MeetingSpeaker.filter(Column("meetingId") == meetingID && Column("label") == into).fetchOne(db) else {
                throw StoreError.notFound("speaker \(into)")
            }
            try db.execute(
                sql: "UPDATE segment SET speakerLabel = ?, name = ? WHERE meetingId = ? AND speakerLabel = ?",
                arguments: [into, target.name, meetingID, from])
            // The dropped voice's sample leaves the voiceprint it taught (Q2: it stayed with the wrong
            // person). It isn't taught to the target's person: with its row gone, nothing would
            // remember to take it out again if the target were renamed later (review fix).
            if let voice = try MeetingSpeaker.filter(Column("meetingId") == meetingID && Column("label") == from).fetchOne(db),
                let embedding = voice.embedding.map(Voiceprint.vector), let before = voice.taughtPersonId, before != target.personId
            {
                try Self.untrain(db, personID: before, sample: embedding)
            }
            try MeetingSpeaker.filter(Column("meetingId") == meetingID && Column("label") == from).deleteAll(db)
        }
    }
}

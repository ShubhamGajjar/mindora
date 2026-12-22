import Foundation
import GRDB

/// An open action item from an earlier meeting (MQ3), carried into this one's Follow-ups.
public struct CarriedItem: Sendable, Equatable, Codable {
    public var owner: String?
    public var task: String
    /// Which meeting it came from: "Tue 9 Dec".
    public var meeting: String
    /// When it came up there, "12:10".
    public var time: String?

    public init(owner: String?, task: String, meeting: String, time: String? = nil) {
        self.owner = owner
        self.task = task
        self.meeting = meeting
        self.time = time
    }

    /// "Ravi: send the vendor list (from Tue 9 Dec, at 12:10)".
    var line: String {
        (owner.map { "\($0): " } ?? "") + task + " (from \(meeting)" + (time.map { ", at \($0)" } ?? "") + ")"
    }
}

/// A recurring meeting as Mindora learns it (MQ3, `meeting_series`): what it's called, how often
/// it met, the recognizer language it used, the terms its transcripts keep using (MQ2), and the
/// template you chose for it. The DB keeps it; the vault keeps your templates.
public struct StoredSeries: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "meeting_series"

    /// `SeriesKey.make`'s key.
    public var key: String
    public var name: String
    /// The calendar event behind it, when there is one.
    public var calendarID: String?
    public var count: Int
    public var lastSeen: Date
    /// The recognizer language its last meeting used ("en", "hi", "gu", "auto").
    public var language: String?
    /// Terms its transcripts kept using, most first (MQ2).
    public var terms: [SeriesTerm]
    /// The template you last chose for it in a Rewrite (rule 2), by name.
    public var template: String?
    /// Rewrites asked for and summaries you edited in its meetings, toward a proposed template.
    public var rewrites: Int
    public var edits: Int
    /// When Mindora last drafted a template for it, so it proposes once.
    public var proposedAt: Date?

    public init(key: String, name: String, calendarID: String? = nil, count: Int = 0, lastSeen: Date = Date()) {
        self.key = key
        self.name = name
        self.calendarID = calendarID
        self.count = count
        self.lastSeen = lastSeen
        terms = []
        rewrites = 0
        edits = 0
    }
}

public struct SeriesTerm: Codable, Sendable, Equatable {
    public var term: String
    public var count: Int
}

/// What MQ1, MQ3 and MQ4 note about one meeting (`meeting_quality`): its series, how its template
/// was picked, whether you edited its summary, and how its points checked out. Never transcript
/// text, except `edits`: the lines you changed in its summary, short, for drafting a template.
public struct MeetingQuality: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "meeting_quality"

    public var meetingId: String
    public var seriesKey: String?
    public var template: String?
    public var templateReason: TemplateReason?
    public var summaryEdited: Bool
    public var rewrites: Int
    /// Points checked against the transcript, and those flagged (MQ4).
    public var checked: Int
    public var flagged: Int
    /// The lines you removed ("- ") and added ("+ ") in its summary.
    public var edits: String?

    public init(meetingId: String) {
        self.meetingId = meetingId
        summaryEdited = false
        rewrites = 0
        checked = 0
        flagged = 0
    }
}

extension Store {
    static func registerMeetingSeriesMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v23-mq: meeting series and quality") { db in
            try db.create(table: "meeting_series") { t in
                t.primaryKey("key", .text)
                t.column("name", .text).notNull()
                t.column("calendarID", .text)
                t.column("count", .integer).notNull().defaults(to: 0)
                t.column("lastSeen", .datetime).notNull()
                t.column("language", .text)
                t.column("terms", .jsonText).notNull().defaults(to: "[]")
                t.column("template", .text)
                t.column("rewrites", .integer).notNull().defaults(to: 0)
                t.column("edits", .integer).notNull().defaults(to: 0)
                t.column("proposedAt", .datetime)
            }
            try db.create(table: "meeting_quality") { t in
                t.primaryKey("meetingId", .text).references("meeting", onDelete: .cascade)
                t.column("seriesKey", .text).indexed().references("meeting_series", onDelete: .setNull)
                t.column("template", .text)
                t.column("templateReason", .text)
                t.column("summaryEdited", .boolean).notNull().defaults(to: false)
                t.column("rewrites", .integer).notNull().defaults(to: 0)
                t.column("checked", .integer).notNull().defaults(to: 0)
                t.column("flagged", .integer).notNull().defaults(to: 0)
                t.column("edits", .text)
            }
        }
    }

    // MARK: Series

    public func series(key: String) async throws -> StoredSeries? {
        try await writer.read { try StoredSeries.fetchOne($0, key: key) }
    }

    /// Puts a meeting in a series, once: the series is made the first time, and its count and last
    /// meeting move on only for a meeting that wasn't in it yet. Returns the series.
    @discardableResult
    public func assignSeries(meetingID: String, key: String, name: String, calendarID: String?, at date: Date) async throws -> StoredSeries {
        try await writer.write { db in
            var quality = try MeetingQuality.fetchOne(db, key: meetingID) ?? MeetingQuality(meetingId: meetingID)
            var series = try StoredSeries.fetchOne(db, key: key) ?? StoredSeries(key: key, name: name, calendarID: calendarID, lastSeen: date)
            if quality.seriesKey != key {
                series.count += 1
                series.lastSeen = max(series.lastSeen, date)
                if !name.isEmpty { series.name = name }
                if let calendarID { series.calendarID = calendarID }
                try series.save(db)
                quality.seriesKey = key
                try quality.save(db)
            } else if try !series.exists(db) {
                try series.save(db)
            }
            return series
        }
    }

    /// Changes a series in one transaction; nothing happens when it's gone.
    @discardableResult
    public func updateSeries(key: String, _ change: @escaping @Sendable (inout StoredSeries) -> Void) async throws -> StoredSeries? {
        try await writer.write { db in
            guard var series = try StoredSeries.fetchOne(db, key: key) else { return nil }
            change(&series)
            try series.update(db)
            return series
        }
    }

    /// The series' other meetings that started before `date`, newest first, Trash left out.
    public func seriesMeetings(key: String, before date: Date, limit: Int = 10) async throws -> [StoredMeeting] {
        try await writer.read { db in
            try StoredMeeting.fetchAll(
                db,
                sql: """
                    SELECT meeting.* FROM meeting JOIN meeting_quality ON meeting_quality.meetingId = meeting.id
                    WHERE meeting_quality.seriesKey = ? AND meeting.start < ? AND meeting.trashedAt IS NULL
                    ORDER BY meeting.start DESC LIMIT ?
                    """,
                arguments: [key, date, limit])
        }
    }

    // MARK: Per meeting

    public func meetingQuality(_ meetingID: String) async throws -> MeetingQuality? {
        try await writer.read { try MeetingQuality.fetchOne($0, key: meetingID) }
    }

    /// Changes (or makes) a meeting's quality row in one transaction; nothing when the meeting's gone.
    @discardableResult
    public func updateMeetingQuality(_ meetingID: String, _ change: @escaping @Sendable (inout MeetingQuality) -> Void) async throws -> MeetingQuality? {
        try await writer.write { db in
            guard try StoredMeeting.exists(db, key: meetingID) else { return nil }
            var quality = try MeetingQuality.fetchOne(db, key: meetingID) ?? MeetingQuality(meetingId: meetingID)
            change(&quality)
            try quality.save(db)
            return quality
        }
    }
}

// MARK: - What a series adds to the prompt

extension MeetingSummarizer {
    /// MQ2 and MQ3's part of the prompt: the note-taker, the people, the names and terms, earlier
    /// meetings and the items carried from them.
    static func individualContext(_ input: Input) -> [String] {
        var parts: [String] = []
        if let noteTaker = input.noteTaker?.trimmingCharacters(in: .whitespacesAndNewlines), !noteTaker.isEmpty {
            parts.append("About the note-taker (\"Me\"), from their own profile:\n" + noteTaker)
        }
        if !input.aboutPeople.isEmpty {
            parts.append("About people in this meeting, from the note-taker's notes on them:\n" + input.aboutPeople.map { "- " + $0 }.joined(separator: "\n"))
        }
        if !input.glossary.isEmpty {
            parts.append(
                "Names and terms in this meeting (spell them this way; speech recognition may have misheard them): "
                    + input.glossary.joined(separator: ", ") + ".")
        }
        if !input.earlier.isEmpty {
            parts.append("Earlier meetings in this series, for context only (take this meeting's facts from its transcript):\n\n" + input.earlier.joined(separator: "\n\n"))
        }
        if !input.carried.isEmpty {
            let numbered = input.carried.enumerated().map { "\($0.offset + 1). \($0.element.line)" }
            parts.append("Open action items from earlier meetings, numbered (say what became of each under Follow-ups):\n" + numbered.joined(separator: "\n"))
        }
        return parts
    }
}

// MARK: - People notes

extension PeopleNotes {
    /// What a person's note says for meeting notes (MQ3): its `## For meeting notes` section as you
    /// wrote it, at most 600 characters, and whether the note is `privacy: local`. Nil without a
    /// note or a section.
    public static func forMeetingNotes(_ text: String) -> (text: String?, local: Bool) {
        let local = FrontMatter.read(text)?.text("privacy")?.lowercased() == "local"
        var lines: [String] = []
        var inside = false
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                if inside { break }
                let heading = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces).lowercased()
                inside = heading == "for meeting notes"
                continue
            }
            if inside { lines.append(line) }
        }
        let section = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (section.isEmpty ? nil : String(section.prefix(600)), local)
    }

    /// The `aliases` a person's note lists, as written.
    public static func aliases(_ text: String) -> [String] {
        switch FrontMatter.read(text)?.value("aliases") {
        case .list(let items): items.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case .text(let item) where !item.isEmpty: item.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        default: []
        }
    }

    /// The note for a name in `People/`, if there is one (by its file name).
    public func note(named name: String) -> String? {
        let url = vault.mainFolderURL.appending(path: Self.folder, directoryHint: .isDirectory).appending(path: Self.fileName(for: name) + ".md")
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

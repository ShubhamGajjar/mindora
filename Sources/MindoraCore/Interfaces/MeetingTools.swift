import Foundation
import Synchronization

/// The meeting tools AI apps call over MCP (M1.7), with Yogurt's names, arguments and reply
/// shapes, so prompts written for Yogurt keep working. Reading is always allowed; changes only
/// with Settings → Meetings → "Let AI apps make changes" (`mcp.allowChanges`).
public struct MeetingTools: Sendable {
    let service: MeetingService
    let calendar: (any CalendarProvider)?
    let router: ModelRouter?
    let recording: RecordingControl?
    /// Makes the Yogurt importer, for `import_from_yogurt`'s dry run.
    let yogurt: (@Sendable () -> YogurtImporter)?
    let timeZone: TimeZone

    public init(
        service: MeetingService, calendar: (any CalendarProvider)? = nil, router: ModelRouter? = nil, recording: RecordingControl? = nil,
        yogurt: (@Sendable () -> YogurtImporter)? = nil, timeZone: TimeZone = .current
    ) {
        self.service = service
        self.calendar = calendar
        self.router = router
        self.recording = recording
        self.yogurt = yogurt
        self.timeZone = timeZone
    }

    public static let instructions = """
        Mindora keeps the person's meeting notes on this Mac: transcripts with speaker names, summaries, slides \
        and their own notes, in their Obsidian vault. Use list_meetings or search to find a meeting, then \
        get_meeting and get_transcript to read it; ask answers questions across meetings with sources. Tools that \
        change anything work only when the person allows it in Mindora's settings.
        """

    // MARK: Schemas

    static let idArg = JSONValue.property("string", "The meeting id, from list_meetings or search (\"last\" for the newest)")
    static let folderArg = JSONValue.property("string", "Only meetings in this folder: its id or name, from list_folders")
    static let personArg = JSONValue.property("string", "Only meetings with this person: their name or email, from list_people")
    static let readOnly = JSONValue.object(["readOnlyHint": .bool(true), "destructiveHint": .bool(false), "openWorldHint": .bool(false)])
    static func change(destructive: Bool = false) -> JSONValue {
        .object([
            "readOnlyHint": .bool(false), "destructiveHint": .bool(destructive), "idempotentHint": .bool(false), "openWorldHint": .bool(false),
        ])
    }

    /// Every tool, reading first.
    public func all() -> [MCPTool] { readTools() + changeTools() + importTools() }

    // MARK: Helpers

    static func json(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    /// ISO 8601 in the Mac's time zone (`2026-12-16T20:53:00-05:00`): what a person reads as the time.
    /// An ISO time as clients write them: with or without fractional seconds or an offset.
    static func date(_ text: String) -> Date? {
        ISO8601DateFormatter.mindora.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    static func iso(_ date: Date) -> JSONValue {
        // One formatter per time zone, not one per date (Q2: a list made hundreds).
        .string(isoFormatter(for: .current).string(from: date))
    }

    private static let isoFormatters = Mutex<[String: ISO8601DateFormatter]>([:])

    private static func isoFormatter(for zone: TimeZone) -> ISO8601DateFormatter {
        isoFormatters.withLock { cache in
            if let formatter = cache[zone.identifier] { return formatter }
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = zone
            formatter.formatOptions = [.withInternetDateTime]
            cache[zone.identifier] = formatter
            return formatter
        }
    }

    static func optional(_ text: String?) -> JSONValue { text.map(JSONValue.string) ?? .null }

    /// `obsidian://open?path=…`, which opens the note in Obsidian.
    static func obsidianLink(_ path: String?) -> JSONValue {
        guard let path, FileManager.default.fileExists(atPath: path) else { return .null }
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: path)]
        return optional(components.url?.absoluteString)
    }

    func meetingID(_ arguments: [String: JSONValue], key: String = "id") async throws -> String {
        try await service.resolve(try arguments.string(key, max: 200, required: true)!)
    }

    func limit(_ arguments: [String: JSONValue], default value: Int = 20, max: Int = 100) throws -> Int {
        guard let number = try arguments.number("limit") else { return value }
        return Swift.max(1, Swift.min(max, Int(number)))
    }

    /// A folder by its id or (ignoring case) its name.
    func folder(_ text: String) async throws -> StoredMeetingFolder {
        let folders = try await service.store.meetingFolders().map(\.folder)
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let folder = folders.first(where: { $0.id == wanted }) ?? folders.first(where: { $0.name.lowercased() == wanted.lowercased() }) {
            return folder
        }
        throw MCPToolError("There's no folder \(Self.json(.string(wanted))). list_folders shows them.")
    }

    /// The meetings in the `folder` argument's folder, or nil when there's no folder argument.
    func folderMeetings(_ arguments: [String: JSONValue]) async throws -> Set<String>? {
        guard let text = try arguments.string("folder", max: 200) else { return nil }
        let folder = try await folder(text)
        return Set(try await service.store.meetingFolderIDs().filter { $0.value == folder.id }.keys)
    }

    /// Every folder by ID, and each filed meeting's folder ID.
    func folderIndex() async -> (folders: [String: StoredMeetingFolder], byMeeting: [String: String]) {
        let folders = ((try? await service.store.meetingFolders()) ?? []).map(\.folder)
        return (Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) }), (try? await service.store.meetingFolderIDs()) ?? [:])
    }

    static func folderValue(_ folder: StoredMeetingFolder) -> JSONValue {
        .object(["id": .string(folder.id), "name": .string(folder.name)])
    }

    /// The emails People notes know, by name.
    func emails() async -> [String: String] {
        var result: [String: String] = [:]
        for person in (try? await service.store.people()) ?? [] {
            if let email = person.email { result[person.name.lowercased()] = email }
        }
        return result
    }

    /// The meeting fields `list_meetings` gives, as Yogurt gives them, plus `note`.
    func summary(_ meeting: StoredMeeting, emails: [String: String], folder: StoredMeetingFolder? = nil) -> JSONValue {
        .object([
            "id": .string(meeting.id),
            "link": .string("mindora://meeting/\(meeting.id)"),
            "note": Self.obsidianLink(meeting.notePath),
            "title": .string(meeting.title ?? "\(MeetingNote.appName(meeting.app)) call"),
            "start": Self.iso(meeting.start),
            "end": Self.iso(meeting.start.addingTimeInterval(meeting.duration)),
            "attendees": .array((meeting.attendees ?? []).map { name in
                .object(["name": .string(name), "email": Self.optional(emails[name.lowercased()])])
            }),
            "app": .string(meeting.app),
            "folders": .array(folder.map { [Self.folderValue($0)] } ?? []),
        ])
    }

    /// Whether the person was in the meeting: invited, or a named voice.
    func includes(_ meeting: StoredMeeting, person: String, emails: [String: String]) async -> Bool {
        let wanted = person.lowercased()
        let names = (meeting.attendees ?? []) + ((try? await service.store.speakers(of: meeting.id)) ?? []).filter { $0.personId != nil }.map(\.name)
        return names.contains { name in
            name.lowercased().contains(wanted) || emails[name.lowercased()]?.lowercased() == wanted
        }
    }

    /// Meetings whose title or lines match `query`, best first, Trash left out.
    func matching(_ query: String, limit: Int, before: Date? = nil) async throws -> [(meeting: StoredMeeting, lines: [TranscriptSegment])] {
        let store = service.store
        var order: [String] = []
        var lines: [String: [TranscriptSegment]] = [:]
        let lowered = query.lowercased()
        for meeting in try await store.recentMeetings(limit: 2_000) where (meeting.title ?? "").lowercased().contains(lowered) {
            order.append(meeting.id)
        }
        for hit in try await store.search(query, limit: 500) {
            if !order.contains(hit.meetingID) { order.append(hit.meetingID) }
            lines[hit.meetingID, default: []].append(hit.segment)
        }
        var result: [(StoredMeeting, [TranscriptSegment])] = []
        for id in order {
            if let meeting = try await store.meeting(id: id), meeting.trashedAt == nil, before.map({ meeting.start < $0 }) ?? true {
                result.append((meeting, lines[id] ?? []))
            }
            if result.count >= limit * 3 { break }
        }
        return result
    }

    /// The line with every word starting with a query word in **bold**.
    static func snippet(_ text: String, query: String) -> String {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        var result = ""
        var word = ""
        func flush() {
            guard !word.isEmpty else { return }
            result += words.contains(where: { word.lowercased().hasPrefix($0) }) ? "**\(word)**" : word
            word = ""
        }
        for character in text {
            if character.isLetter || character.isNumber {
                word.append(character)
            } else {
                flush()
                result.append(character)
            }
        }
        flush()
        return result
    }

    func notesText(_ meeting: StoredMeeting) async -> (myNotes: String, summary: String?) {
        guard let note = await service.noteText(of: meeting) else { return ("", nil) }
        let lines = MyNotes.lines(in: note.text)
        return (lines.joined(separator: "\n"), ManagedRegion.body("summary", in: note.text))
    }

    func requireChanges() async throws {
        guard await service.config.config.mcp.allowChanges else {
            throw MCPToolError(
                "Mindora isn't allowing AI apps to make changes. The person can turn on \"Let AI apps make changes\" in Mindora's Settings → Meetings.")
        }
    }

    func line(_ segment: TranscriptSegment) -> JSONValue {
        .object([
            "start_ms": .number((segment.start * 1_000).rounded()), "end_ms": .number((segment.end * 1_000).rounded()),
            "speaker": .string(segment.displayName), "is_me": .bool(segment.speaker == .me), "text": .string(segment.text),
        ])
    }

    func event(_ event: CalendarEvent, meetingIDs: [String: String]) -> JSONValue {
        .object([
            "event_id": .string(event.id), "title": .string(event.title), "start": Self.iso(event.start), "end": Self.iso(event.end),
            "calendar": .null, "meeting_link": Self.optional(event.link),
            "attendees": .array(event.attendees.map { .object(["name": .string($0), "email": .null]) }),
            "meeting_id": Self.optional(meetingIDs[event.id]),
        ])
    }

    func events(from start: Date, to end: Date) async throws -> String {
        guard let calendar else { return "[]" }
        let events = await calendar.events(from: start, to: end).sorted { $0.start < $1.start }
        var ids: [String: String] = [:]
        for meeting in try await service.store.recentMeetings(limit: 500) {
            if let event = meeting.eventID { ids[event] = meeting.id }
        }
        return Self.json(.array(events.map { event($0, meetingIDs: ids) }))
    }

    // MARK: Reading

    func readTools() -> [MCPTool] {
        let store = service.store
        func tool(_ name: String, _ description: String, _ schema: JSONValue, _ handler: @escaping MCPTool.Handler) -> MCPTool {
            MCPTool(name: name, description: description, inputSchema: schema, annotations: Self.readOnly, handler: handler)
        }
        return [
            tool("list_folders", "The folders the person files meetings in: id, name and how many meetings each holds. A meeting is in at most one folder.", .schema([:])) { _ in
                let folders = try await store.meetingFolders()
                if folders.isEmpty { return "[]" }
                return Self.json(.array(folders.map { folder, count in
                    .object(["id": .string(folder.id), "name": .string(folder.name), "meeting_count": .number(Double(count))])
                }))
            },
            tool(
                "list_meetings",
                "Meetings recorded in Mindora, newest first: id, link (mindora://meeting/<id>), note (opens the meeting's note in Obsidian), title, start and end (ISO times), people invited (attendees: name and email), call app, and the folders it is in. Optional query finds meetings by words in their title or transcript; optional person keeps only meetings with them.",
                .schema([
                    "query": .property("string"), "folder": Self.folderArg, "person": Self.personArg,
                    "limit": .property("number", "Most to return (default 20, at most 100)"),
                    "before": .property("string", "Only meetings that started before this ISO time, to page back"),
                ])
            ) { arguments in
                let inFolder = try await folderMeetings(arguments)
                let limit = try limit(arguments)
                var before: Date?
                if let text = try arguments.string("before", max: 40) {
                    guard let date = Self.date(text) else { throw MCPToolError("before must be an ISO time, like 2026-11-03T15:00:00Z.") }
                    before = date
                }
                let person = try arguments.string("person", max: 200)
                let emails = await emails()
                var candidates: [StoredMeeting]
                if let query = try arguments.string("query", max: 500) {
                    // Filters run after the match, so fetch enough for them to still fill `limit`.
                    candidates = try await matching(query, limit: person == nil && inFolder == nil ? limit : 2_000, before: before)
                        .map(\.meeting)
                } else {
                    candidates = try await store.recentMeetings(limit: person == nil && inFolder == nil ? limit : 2_000, before: before)
                }
                if let before { candidates = candidates.filter { $0.start < before } }
                if let inFolder { candidates = candidates.filter { inFolder.contains($0.id) } }
                let index = await folderIndex()
                var result: [JSONValue] = []
                for meeting in candidates where result.count < limit {
                    if let person, !(await includes(meeting, person: person, emails: emails)) { continue }
                    result.append(summary(meeting, emails: emails, folder: index.byMeeting[meeting.id].flatMap { index.folders[$0] }))
                }
                return Self.json(.array(result))
            },
            tool(
                "get_meeting",
                "One meeting: its details, the link that opens it, its attendees with their emails, the calendar event it is linked to (calendar_event: title, start, end; null when none), the folder suggested for it (suggested_folder, always null), the notes the person typed (myNotes), Mindora's written summary (Markdown), the named speakers and how many slides were captured.",
                .schema(["id": Self.idArg], required: ["id"])
            ) { arguments in
                let meeting = try await service.existing(try await meetingID(arguments))
                var object: [String: JSONValue] = [:]
                let index = await folderIndex()
                let folder = index.byMeeting[meeting.id].flatMap { index.folders[$0] }
                if case .object(let base) = summary(meeting, emails: await emails(), folder: folder) { object = base }
                let notes = await notesText(meeting)
                let fallback = MeetingNote(
                    id: meeting.id, app: meeting.app, start: meeting.start, duration: meeting.duration, transcript: [], summary: meeting.summary
                ).summaryBody
                object["calendar_event"] = meeting.eventID == nil ? .null : .object([
                    "title": Self.optional(meeting.title), "start": Self.iso(meeting.start),
                    "end": Self.iso(meeting.start.addingTimeInterval(meeting.duration)), "calendar": .null,
                ])
                object["suggested_folder"] = .null
                object["myNotes"] = .string(notes.myNotes)
                object["summary"] = meeting.summary == nil && notes.summary == nil ? .null : .string(notes.summary ?? fallback)
                object["status"] = .string(meeting.status.rawValue)
                object["speakers"] = .array(((try? await store.speakers(of: meeting.id)) ?? []).map { .string($0.name) })
                object["slides"] = .number(Double(((try? await store.slides(of: meeting.id)) ?? []).filter { $0.repeats == nil }.count))
                if let source = meeting.source { object["source"] = .string(source) }
                return Self.json(.object(object))
            },
            tool(
                "get_transcript",
                "What was said in a meeting, line by line with who said it. format \"text\" (default): \"[mm:ss] Name: words\" lines. format \"lines\": JSON with start_ms, end_ms, speaker, is_me and text. \"Them\" is the other side of the call when no name is known; \"Me\" is the person.",
                .schema(["id": Self.idArg, "format": .property("string", extra: ["enum": .array([.string("text"), .string("lines")])])], required: ["id"])
            ) { arguments in
                let meeting = try await service.existing(try await meetingID(arguments))
                let lines = try await store.segments(of: meeting.id)
                if try arguments.string("format") == "lines" { return Self.json(.array(lines.map(line))) }
                guard !lines.isEmpty else { return "Nothing was transcribed in this meeting." }
                return lines.map { "[\(MeetingClock.text($0.start))] \($0.displayName): \($0.text)" }.joined(separator: "\n")
            },
            tool(
                "live_transcript",
                "What is being said in the meeting Mindora is recording right now, so you can follow it and answer questions about it while it happens: the meeting (no id needed) and its lines so far. Pass after_line (next_after_line from the last call) to get only the lines added since. Lines come in a few seconds after they are said, and only when Mindora transcribes live.",
                .schema([
                    "after_line": .property("number", "next_after_line from the last call: only lines added after it"),
                    "since_ms": .property("number", "Older cursor (next_since_ms): only lines that end after it; can miss a line that finishes late"),
                ])
            ) { arguments in
                guard let meeting = try await store.meetings(status: .recording).last else {
                    return "Nothing is recording right now. get_transcript reads a meeting once it is recorded."
                }
                let since = try arguments.number("since_ms")
                if let since, since < 0 { throw MCPToolError("since_ms must be a number of milliseconds (next_since_ms from the last call).") }
                let after = try arguments.number("after_line")
                if let after, after < 0 { throw MCPToolError("after_line must be next_after_line from the last call.") }
                // By row (Q2): the two voices' lines are stored as each finishes, so a line that ends
                // earlier can arrive later, and a time cursor skipped it for good.
                let all = try await store.storedSegments(of: meeting.id)
                let wanted = all.filter { row in
                    if let after { return Double(row.id ?? 0) > after }
                    return since == nil || row.end * 1_000 > since!
                }
                let live = await service.config.config.meetings.transcription == .live
                var object: [String: JSONValue] = [
                    "meeting_id": .string(meeting.id), "title": Self.optional(meeting.title), "start": Self.iso(meeting.start),
                    "transcribing_live": .bool(live),
                    "lines": .array(wanted.map { line($0.segment) }),
                    "next_after_line": .number(max(after ?? 0, Double(all.compactMap(\.id).max() ?? 0))),
                    "next_since_ms": .number(max(since ?? 0, (all.map(\.end).max() ?? 0) * 1_000)),
                ]
                if !live {
                    object["note"] = .string("Mindora transcribes this meeting after it ends (Settings → Meetings), so there are no lines yet. get_transcript reads it then.")
                }
                return Self.json(.object(object))
            },
            tool(
                "search",
                "Finds words across every meeting (titles, transcripts): meeting id, the link that opens it, title, start and a snippet with the matched words in **bold**. Optional person keeps only meetings with them.",
                .schema([
                    "query": .property("string"), "folder": Self.folderArg, "person": Self.personArg,
                    "limit": .property("number", "Most meetings to return (default 20, at most 100)"),
                ], required: ["query"])
            ) { arguments in
                let inFolder = try await folderMeetings(arguments)
                guard let query = try arguments.string("query", max: 500) else { throw MCPToolError("search needs a query.") }
                let limit = try limit(arguments)
                let person = try arguments.string("person", max: 200)
                let emails = await emails()
                var result: [JSONValue] = []
                for (meeting, lines) in try await matching(query, limit: inFolder == nil ? limit : 2_000) where result.count < limit {
                    if let inFolder, !inFolder.contains(meeting.id) { continue }
                    if let person, !(await includes(meeting, person: person, emails: emails)) { continue }
                    let snippet = lines.prefix(3).map { "[\(MeetingClock.text($0.start))] \($0.displayName): \(Self.snippet($0.text, query: query))" }
                    result.append(.object([
                        "meeting_id": .string(meeting.id), "link": .string("mindora://meeting/\(meeting.id)"),
                        "title": .string(meeting.title ?? "\(MeetingNote.appName(meeting.app)) call"), "start": Self.iso(meeting.start),
                        "snippet": .string(snippet.isEmpty ? Self.snippet(meeting.title ?? "", query: query) : snippet.joined(separator: " … ")),
                    ]))
                }
                return Self.json(.array(result))
            },
            tool(
                "ask",
                "Mindora answers a question from the person's meetings itself, on this computer, with numbered sources ([1], [2]) naming the meeting (with the link that opens it at the moment). Optional meeting_ids limit what it reads. Slower than search (it writes an answer); use it for questions that need meetings read and put together.",
                .schema([
                    "question": .property("string"), "folder": .property("string", "Only meetings in this folder"),
                    "meeting_ids": .property("array", "Only these meetings (at most 40)", extra: ["items": .property("string")]),
                ], required: ["question"])
            ) { arguments in
                let inFolder = try await folderMeetings(arguments)
                guard let question = try arguments.string("question", max: 4_000, required: true) else { return "" }
                guard let router else { throw MCPToolError("Mindora has no model to answer with.") }
                var ids: [String]?
                if let items = try arguments.list("meeting_ids", max: 40) {
                    ids = []
                    for item in items {
                        guard case .string(let id) = item else { throw MCPToolError("meeting_ids must be a list of ids.") }
                        ids?.append(try await service.existing(try await service.resolve(id)).id)
                    }
                }
                if let inFolder {
                    // The folder's newest 40, in a fixed order, like `meeting_ids`' own cap.
                    let newest = try await store.recentMeetings(limit: 2_000, before: nil).map(\.id).filter(inFolder.contains)
                    ids = ids.map { $0.filter(inFolder.contains) } ?? Array(newest.prefix(40))
                    if ids?.isEmpty == true { throw MCPToolError("That folder has no meetings to answer from.") }
                }
                let answer = try await MeetingAsk.answer(
                    question, store: store, router: router, allowCloud: await service.config.config.meetings.allowCloud, in: ids,
                    timeZone: timeZone)
                return answer.rendered(timeZone: timeZone)
            },
            tool(
                "list_people",
                "The people in the person's meetings: name and email (null when none is known). Pass one as person to list_meetings or search.",
                .schema(["limit": .property("number", "Most to return (default 200, at most 1000)")])
            ) { arguments in
                let limit = try limit(arguments, default: 200, max: 1_000)
                var people: [String: JSONValue] = [:]
                var order: [String] = []
                for person in try await store.people() where people[person.name.lowercased()] == nil {
                    people[person.name.lowercased()] = .object(["name": .string(person.name), "email": Self.optional(person.email)])
                    order.append(person.name.lowercased())
                }
                for meeting in try await store.recentMeetings(limit: 1_000) {
                    for name in meeting.attendees ?? [] where people[name.lowercased()] == nil {
                        people[name.lowercased()] = .object(["name": .string(name), "email": .null])
                        order.append(name.lowercased())
                    }
                }
                return Self.json(.array(order.prefix(limit).compactMap { people[$0] }))
            },
            tool(
                "upcoming_meetings",
                "What is on the person's calendar for the rest of today and tomorrow, soonest first: event_id, title, start, end, calendar, meeting_link (the call's address, null when none), attendees, and meeting_id when Mindora already has notes for it. Empty without calendar access.",
                .schema([:])
            ) { _ in
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                let now = Date()
                let end = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(172_800)
                return try await events(from: now, to: end)
            },
            tool(
                "calendar_day",
                "The events on one day of the person's calendar, earliest first, the same way upcoming_meetings gives them.",
                .schema(["date": .property("string", "The day, like 2026-11-03")], required: ["date"])
            ) { arguments in
                let text = try arguments.string("date", max: 10, required: true)!
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = timeZone
                formatter.dateFormat = "yyyy-MM-dd"
                guard let day = formatter.date(from: text) else { throw MCPToolError("date must be a day like 2026-11-03.") }
                // The next midnight by the calendar (Q2): a day that changes the clock isn't 24 hours.
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                let next = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
                return try await events(from: day, to: next)
            },
            tool(
                "list_trash",
                "Meetings in the Trash: id, title, start and when they were moved there. They are deleted for good 30 days after. restore_meeting brings one back.",
                .schema([:])
            ) { _ in
                Self.json(.array(try await store.trashedMeetings().map { meeting in
                    .object([
                        "id": .string(meeting.id), "title": Self.optional(meeting.title), "start": Self.iso(meeting.start),
                        "trashed_at": meeting.trashedAt.map(Self.iso) ?? .null,
                    ])
                }))
            },
            tool(
                "get_settings",
                "Mindora's settings that shape notes: the language spoken in meetings, the language summaries are written in, custom words spelled right in transcripts, when transcription and summaries run, the summary template, whether recording stops when a call ends, whether audio is kept, and whether AI apps may make changes.",
                .schema([:])
            ) { _ in
                let config = await service.config.config
                return Self.json(.object([
                    "name": .null, "interface_language": .string("en"),
                    "spoken_language": .string(config.meetings.language == "auto" ? "multi" : config.meetings.language),
                    "summary_language": .string("en"),
                    "custom_words": .array(config.meetings.customWords.map(JSONValue.string)),
                    "transcription_timing": .string(config.meetings.transcription == .live ? "live" : "after-call"),
                    "summary_timing": .string("after-call"),
                    "summary_template": .string(config.meetings.template),
                    "stop_when_call_ends": .bool(config.meetings.detection.autoStop),
                    "keep_audio": .bool(true),
                    "capture_slides": .bool(config.meetings.captureSlides),
                    "ai_apps_can_make_changes": .bool(config.mcp.allowChanges),
                ]))
            },
            tool(
                "export_meeting",
                "A meeting as one Markdown document: title, date, people, the notes, and the transcript. side \"summary\" (default) uses Mindora's summary, \"my_notes\" the person's own notes.",
                .schema(["id": Self.idArg, "side": .property("string", extra: ["enum": .array([.string("summary"), .string("my_notes")])])], required: ["id"])
            ) { arguments in
                let meeting = try await service.existing(try await meetingID(arguments))
                let notes = await notesText(meeting)
                let side = try arguments.string("side") ?? "summary"
                let title = meeting.title ?? "\(MeetingNote.appName(meeting.app)) call"
                var parts = ["# \(title)", "", "Date: \(meeting.start.formatted(Date.FormatStyle(date: .long, time: .shortened, timeZone: timeZone)))"]
                if let people = meeting.attendees, !people.isEmpty { parts.append("People: " + people.joined(separator: ", ")) }
                // The summary region starts with its own "## Summary" heading; your notes get one.
                parts += side == "my_notes" ? ["", "## My notes", "", notes.myNotes] : ["", notes.summary ?? "_No summary yet._"]
                let lines = try await store.segments(of: meeting.id)
                parts += ["", "## Transcript", ""] + lines.map { "[\(MeetingClock.text($0.start))] \($0.displayName): \($0.text)" }
                return parts.joined(separator: "\n")
            },
            tool(
                "get_audio",
                "A meeting's recording as files on this Mac: one per side (track me: the person's microphone; them: the other side of the call), AAC in .m4a. Gives paths, which apps on this Mac can open.",
                .schema(["id": Self.idArg], required: ["id"])
            ) { arguments in
                let meeting = try await service.existing(try await meetingID(arguments))
                let folder = URL(fileURLWithPath: meeting.folder, isDirectory: true)
                let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
                    .filter { ["m4a", "caf", "ogg", "wav"].contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }
                    .filter { $0.hasPrefix("me") || $0.hasPrefix("them") }
                guard !files.isEmpty else { throw MCPToolError("This meeting has no audio.") }
                return Self.json(.array(files.map { name in
                    .object(["track": .string(name.hasPrefix("me") ? "me" : "them"), "path": .string(folder.appending(path: name).path)])
                }))
            },
            tool(
                "get_slides",
                "The slides captured from screens shared in a meeting: number, when it appeared (start, end in seconds), title, the text read off it, the image file, and repeats (the earlier slide it shows again).",
                .schema(["id": Self.idArg], required: ["id"])
            ) { arguments in
                let meeting = try await service.existing(try await meetingID(arguments))
                let vault = Vault(await service.config.config.vault)
                return Self.json(.array(try await store.slides(of: meeting.id).map { slide in
                    let file = URL(fileURLWithPath: slide.file)
                    let asset = vault?.mainFolderURL.appending(path: "Meetings/_assets/\(meeting.id)/\(file.lastPathComponent)")
                    let image = asset.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0.path : nil } ?? slide.file
                    return .object([
                        "number": .number(Double(slide.number)), "start": .number(slide.start), "end": slide.end.map(JSONValue.number) ?? .null,
                        "title": Self.optional(slide.title), "text": .string(slide.text), "image": .string(image),
                        "repeats": slide.repeats.map { .number(Double($0)) } ?? .null,
                    ])
                }))
            },
            tool(
                "get_speakers",
                "The voices in a meeting: label (S1, S2…), name, whether it's a named person, where the name came from, and how sure Mindora is.",
                .schema(["id": Self.idArg], required: ["id"])
            ) { arguments in
                let meeting = try await service.existing(try await meetingID(arguments))
                return Self.json(.array(try await store.speakers(of: meeting.id).map { voice in
                    .object([
                        "label": .string(voice.label), "name": .string(voice.name), "named": .bool(voice.personId != nil),
                        "source": Self.optional(voice.source?.rawValue), "confidence": .number(voice.confidence),
                    ])
                }))
            },
        ]
    }

    // MARK: Changing

    func changeTools() -> [MCPTool] {
        func tool(
            _ name: String, _ description: String, _ properties: [String: JSONValue], _ required: [String] = [], destructive: Bool = false,
            _ handler: @escaping MCPTool.Handler
        ) -> MCPTool {
            MCPTool(
                name: name, description: description, inputSchema: .schema(properties, required: required),
                annotations: Self.change(destructive: destructive)
            ) { arguments in
                try await requireChanges()
                return try await handler(arguments)
            }
        }
        let folder = JSONValue.property("string", "The folder: its id or name, from list_folders")
        let noSuggestions: MCPTool.Handler = { _ in
            throw MCPToolError("Mindora doesn't suggest folders yet. Nothing was changed.")
        }
        let store = service.store
        let config = service.config
        return [
            tool("create_folder", "Makes a new folder for filing meetings and returns its id and name.", ["name": .property("string", "At most 200 characters")], ["name"]) { arguments in
                let name = try arguments.string("name", max: StoredMeetingFolder.maxNameLength, required: true)!
                guard StoredMeetingFolder.cleanName(name) != nil else { throw MCPToolError("A folder needs a name.") }
                return Self.json(Self.folderValue(try await store.createMeetingFolder(named: name)))
            },
            tool("rename_folder", "Renames a folder.", ["folder": folder, "name": .property("string", "At most 200 characters")], ["folder", "name"]) { arguments in
                let found = try await self.folder(try arguments.string("folder", max: 200, required: true)!)
                let name = try arguments.string("name", max: StoredMeetingFolder.maxNameLength, required: true)!
                guard StoredMeetingFolder.cleanName(name) != nil else { throw MCPToolError("A folder needs a name.") }
                try await store.renameMeetingFolder(found.id, to: name)
                return "Renamed the folder \(Self.json(.string(found.name))) to \(Self.json(.string(StoredMeetingFolder.cleanName(name)!)))."
            },
            tool("delete_folder", "Deletes a folder. Its meetings aren't deleted: they just aren't in a folder any more.", ["folder": folder], ["folder"], destructive: true) { arguments in
                let found = try await self.folder(try arguments.string("folder", max: 200, required: true)!)
                try await store.deleteMeetingFolder(found.id)
                return "Deleted the folder \(Self.json(.string(found.name))); its meetings are still in the library."
            },
            tool("add_to_folder", "Files a meeting in a folder (a meeting is in one folder at most, so this moves it from any other).", ["folder": folder, "id": Self.idArg], ["folder", "id"]) { arguments in
                let found = try await self.folder(try arguments.string("folder", max: 200, required: true)!)
                let id = try await service.existing(try await meetingID(arguments)).id
                try await store.moveMeetings([id], toFolder: found.id)
                return "Filed \(id) in \(Self.json(.string(found.name)))."
            },
            tool("remove_from_folder", "Takes a meeting out of a folder.", ["folder": folder, "id": Self.idArg], ["folder", "id"]) { arguments in
                let found = try await self.folder(try arguments.string("folder", max: 200, required: true)!)
                let id = try await service.existing(try await meetingID(arguments)).id
                guard try await store.folderID(ofMeeting: id) == found.id else {
                    return "\(id) isn't in \(Self.json(.string(found.name))); nothing was changed."
                }
                try await store.moveMeetings([id], toFolder: nil)
                return "Took \(id) out of \(Self.json(.string(found.name)))."
            },
            tool("accept_folder_suggestion", "Files a meeting in its suggested folder. (Mindora doesn't suggest folders yet.)", ["id": Self.idArg], ["id"], noSuggestions),
            tool("dismiss_folder_suggestion", "Turns down a meeting's suggested folder. (Mindora doesn't suggest folders yet.)", ["id": Self.idArg], ["id"], noSuggestions),
            tool("rename_meeting", "Gives a meeting the person's own title (in Mindora and the note's title property); summaries keep it.", [
                "id": Self.idArg, "title": .property("string", "At most 200 characters"),
            ], ["id", "title"]) { arguments in
                let id = try await meetingID(arguments)
                let title = try arguments.string("title", max: 200, required: true)!
                try await service.renameMeeting(id, to: title)
                return "Renamed \(id) to \(Self.json(.string(title)))."
            },
            tool("set_attendees", "Sets who was in a meeting, replacing the list (in Mindora and the note's attendees property).", [
                "id": Self.idArg,
                "attendees": .property("array", "At most 100", extra: [
                    "items": .schema(["name": .property("string"), "email": .property("string")], required: ["name"]),
                ]),
            ], ["id", "attendees"], destructive: true) { arguments in
                let id = try await meetingID(arguments)
                let names = try (arguments.list("attendees", max: 100) ?? []).compactMap { item -> String? in
                    switch item {
                    case .object(let person): return try person.string("name", max: 200) ?? person.string("email", max: 200)
                    case .string(let name): return name.trimmingCharacters(in: .whitespaces).isEmpty ? nil : name
                    default: throw MCPToolError("Each attendee needs a name.")
                    }
                }
                try await service.setAttendees(id, to: names)
                return "\(id) now lists \(names.count) attendee\(names.count == 1 ? "" : "s")."
            },
            tool("link_calendar_event", "Links a meeting to a calendar event. (Not in Mindora yet: it links meetings to events when they start.)", [
                "id": Self.idArg, "event_id": .property("string"), "date": .property("string"),
            ], ["id", "event_id"]) { _ in
                throw MCPToolError("Mindora links a meeting to its calendar event when recording starts; linking one afterwards isn't supported yet. Nothing was changed.")
            },
            tool("unlink_calendar_event", "Unlinks a meeting from its calendar event. Its title, people and notes stay.", ["id": Self.idArg], ["id"]) { arguments in
                let id = try await meetingID(arguments)
                try await service.unlinkCalendarEvent(id)
                return "Unlinked \(id) from its calendar event."
            },
            tool("trash_meeting", "Moves a meeting to the Trash, where it can be restored for 30 days (restore_meeting). Its note moves to the vault's .trash folder. Never while it records.", ["id": Self.idArg], ["id"], destructive: true) { arguments in
                let id = try await meetingID(arguments)
                try await service.trash(id)
                return "Moved \(id) to the Trash. restore_meeting brings it back within 30 days."
            },
            tool("restore_meeting", "Brings a meeting back from the Trash (ids from list_trash).", [
                "id": .property("string", "The meeting id, from list_trash"),
            ], ["id"]) { arguments in
                let id = try arguments.string("id", max: 200, required: true)!
                try await service.restore(id)
                return "Restored \(id)."
            },
            tool("prepare_meeting", "Makes the note for a meeting on the calendar before it happens. (Not in Mindora yet.)", [
                "event_id": .property("string"), "date": .property("string"),
            ], ["event_id"]) { _ in
                throw MCPToolError("Mindora makes a meeting's note when recording starts; preparing one ahead isn't supported yet. Nothing was changed.")
            },
            tool("set_my_notes", "Writes the person's own notes for a meeting (Markdown) into its note's My notes section. mode \"replace\" (default) replaces them, \"append\" adds after them.", [
                "id": Self.idArg, "markdown": .property("string"),
                "mode": .property("string", extra: ["enum": .array([.string("replace"), .string("append")])]),
            ], ["id", "markdown"], destructive: true) { arguments in
                let id = try await meetingID(arguments)
                let markdown = try arguments.string("markdown", max: 100_000) ?? ""
                let append = try arguments.string("mode") == "append"
                try await service.setMyNotes(id, markdown: markdown, append: append)
                return append ? "Added to the notes of \(id)." : "Replaced the notes of \(id)."
            },
            tool("set_summary", "Replaces Mindora's written summary of a meeting with this Markdown. It counts as the person's edit, so Mindora won't rewrite it by itself.", [
                "id": Self.idArg, "markdown": .property("string"),
            ], ["id", "markdown"], destructive: true) { arguments in
                let id = try await meetingID(arguments)
                try await service.setSummary(id, markdown: try arguments.string("markdown", max: 100_000, required: true)!)
                return "Replaced the summary of \(id)."
            },
            tool("rewrite_summary", "Has Mindora write a meeting's summary again from its transcript, notes and slides, optionally with an instruction (\"shorter\", \"focus on decisions\"). It takes a while: get_meeting shows it once done. A summary the person edited is kept.", [
                "id": Self.idArg, "instruction": .property("string", "At most 240 characters"),
            ], ["id"], destructive: true) { arguments in
                let id = try await meetingID(arguments)
                _ = try await service.existing(id)
                try await service.summarizeAgain(meetingID: id, instruction: try arguments.string("instruction", max: 240))
                return "Mindora is writing the summary of \(id) again; get_meeting shows it once done, usually within a minute."
            },
            tool("start_recording", "Starts taking notes of a call now: Mindora records the microphone and the call's sound on this Mac and transcribes it. Optional title. Only one recording at a time. The person should have asked for it: everyone in the call should know they are recorded.", [
                "title": .property("string", "At most 200 characters"), "event_id": .property("string"),
            ]) { arguments in
                guard let recording else { throw MCPToolError("Recording can't be started from here.") }
                if try await service.store.meetings(status: .recording).isEmpty == false { throw MCPToolError("A meeting is already recording.") }
                let id = try await recording.start()
                if let title = try arguments.string("title", max: 200) { try? await service.renameMeeting(id, to: title) }
                return "Recording \(id). stop_recording ends it; the transcript and summary follow."
            },
            tool("pause_recording", "Pauses the recording (id: the meeting recording now, the one recording when left out).", ["id": Self.idArg]) { _ in
                guard let recording, try await service.store.meetings(status: .recording).isEmpty == false else { throw MCPToolError("Nothing is recording.") }
                try await recording.setPaused(true)
                return "Paused. resume_recording carries on."
            },
            tool("resume_recording", "Carries on a paused recording.", ["id": Self.idArg]) { _ in
                guard let recording, try await service.store.meetings(status: .recording).isEmpty == false else { throw MCPToolError("Nothing is recording.") }
                try await recording.setPaused(false)
                return "Recording again."
            },
            tool("stop_recording", "Stops the recording. Transcription and summary follow the saved timing choices.", ["id": Self.idArg], destructive: true) { _ in
                guard let recording, let meeting = try await service.store.meetings(status: .recording).last else { throw MCPToolError("Nothing is recording.") }
                try await recording.stop()
                return "Stopped recording \(Self.json(.string(meeting.title ?? "the call"))) (\(meeting.id)). Mindora is finishing the transcript and writing the summary: get_meeting shows them once done."
            },
            tool("set_custom_words", "Sets the custom words Mindora spells right in transcripts (names, products, acronyms), replacing the list: at most 100, each at most 50 characters. Gives the list kept.", [
                "words": .property("array", extra: ["items": .property("string")]),
            ], ["words"], destructive: true) { arguments in
                let words = try (arguments.list("words", max: 100) ?? []).map { item -> String in
                    guard case .string(let word) = item, word.count <= 50 else { throw MCPToolError("words must be a list of text, each at most 50 characters.") }
                    return word.trimmingCharacters(in: .whitespaces)
                }.filter { !$0.isEmpty }
                try await config.update { $0.meetings.customWords = words }
                return Self.json(.object(["custom_words": .array(words.map(JSONValue.string))]))
            },
            tool("set_spoken_language", "Sets the language spoken in meetings: \"en\" (English, the most accurate for English), \"hi\" (Hindi or Hinglish), \"gu\" (Gujarati) or \"multi\" (any language, heard per meeting).", [
                "language": .property("string", extra: ["enum": .array(["en", "hi", "gu", "multi"].map(JSONValue.string))]),
            ], ["language"]) { arguments in
                let language = try arguments.string("language", max: 10, required: true)!.lowercased()
                let value = language == "multi" ? "auto" : language
                guard MindoraConfig.Meetings.languages.contains(value) else {
                    throw MCPToolError("Mindora hears \"en\", \"hi\", \"gu\" or \"multi\" (any language).")
                }
                try await config.update { $0.meetings.language = value }
                return "Meetings are now heard as \(["en": "English", "hi": "Hindi", "gu": "Gujarati", "auto": "any language"][value] ?? value)."
            },
            tool("set_transcription_timing", "Sets when future recordings are transcribed: \"live\" (as people speak, with captions) or \"after-call\".", [
                "timing": .property("string", extra: ["enum": .array([.string("live"), .string("after-call"), .string("manual")])]),
            ], ["timing"]) { arguments in
                let timing: MindoraConfig.TranscriptionTiming = switch try arguments.string("timing", required: true) {
                case "live": .live
                case "after-call": .afterCall
                default: throw MCPToolError("Mindora transcribes \"live\" or \"after-call\"; \"manual\" isn't supported.")
                }
                try await config.update { $0.meetings.transcription = timing }
                return "Transcription timing is now \(timing == .live ? "live" : "after-call") for future recordings."
            },
            tool("set_summary_timing", "Sets when future recordings are summarized. Mindora always summarizes after the call.", [
                "timing": .property("string", extra: ["enum": .array([.string("after-call"), .string("manual")])]),
            ], ["timing"]) { arguments in
                guard try arguments.string("timing", required: true) == "after-call" else {
                    throw MCPToolError("Mindora always summarizes after the call; \"manual\" isn't supported. Nothing was changed.")
                }
                return "Summaries are written after each call."
            },
            tool("set_summary_language", "Sets the language Mindora writes new summaries in. Mindora writes them in English, with quotes in the language spoken.", [
                "language": .property("string"),
            ], ["language"]) { arguments in
                let language = (try arguments.string("language", max: 20) ?? "").lowercased()
                guard language.isEmpty || language.hasPrefix("en") else {
                    throw MCPToolError("Mindora writes summaries in English (quotes stay in the language spoken); other languages aren't supported yet. Nothing was changed.")
                }
                return "Summaries are written in English."
            },
            tool("rename_speaker", "Names a voice in a meeting (label from get_speakers, like S1); Mindora remembers the voice for later meetings.", [
                "id": Self.idArg, "label": .property("string"), "name": .property("string"),
            ], ["id", "label", "name"]) { arguments in
                let id = try await meetingID(arguments)
                let label = try arguments.string("label", max: 20, required: true)!
                let name = try arguments.string("name", max: 200, required: true)!
                try await service.renameSpeaker(label, of: id, to: name)
                return "\(label) in \(id) is now \(name)."
            },
            tool("merge_speakers", "Merges one voice into another in a meeting (labels from get_speakers), when one person was split in two.", [
                "id": Self.idArg, "from": .property("string"), "into": .property("string"),
            ], ["id", "from", "into"]) { arguments in
                let id = try await meetingID(arguments)
                let from = try arguments.string("from", max: 20, required: true)!
                let into = try arguments.string("into", max: 20, required: true)!
                try await service.mergeSpeaker(from, into: into, of: id)
                return "Merged \(from) into \(into) in \(id)."
            },
        ]
    }

    // MARK: Importing

    static let importProperties: [String: JSONValue] = [
        "title": .property("string", "At most 200 characters"),
        "started_at": .property("string", "When it started, ISO time"),
        "ended_at": .property("string", "When it ended, ISO time"),
        "attendees": .property("array", extra: ["items": .schema(["name": .property("string"), "email": .property("string")], required: ["name"])]),
        "transcript": .property("string", "The transcript as \"[mm:ss] Name: words\" lines"),
        "transcript_lines": .property("array", "Or the lines as JSON: start_ms, end_ms, speaker, text", extra: [
            "items": .schema(["start_ms": .property("number"), "end_ms": .property("number"), "speaker": .property("string"), "text": .property("string")], required: ["text"]),
        ]),
        "summary": .property("string", "The other app's summary (Markdown); without one, Mindora writes its own"),
        "my_notes": .property("string", "The person's own notes (Markdown)"),
        "source": .property("string", "Where it comes from, like \"granola\""),
    ]

    /// One meeting as `create_meeting` takes it.
    static func imported(_ arguments: [String: JSONValue]) throws -> ImportedMeeting {
        let title = try arguments.string("title", max: 200, required: true)!
        func time(_ key: String, required: Bool) throws -> Date? {
            guard let text = try arguments.string(key, max: 40, required: required) else { return nil }
            guard let date = ISO8601DateFormatter.mindora.date(from: text) ?? ISO8601DateFormatter().date(from: text) else {
                throw MCPToolError("\(key) must be an ISO time, like 2026-11-03T15:00:00Z.")
            }
            return date
        }
        let start = try time("started_at", required: true)!
        let end = try time("ended_at", required: false)
        if let end, end < start { throw MCPToolError("ended_at is before started_at.") }
        let attendees = try (arguments.list("attendees", max: 100) ?? []).compactMap { item -> String? in
            if case .object(let person) = item { return try person.string("name", max: 200) }
            if case .string(let name) = item { return name }
            return nil
        }
        let text = try arguments.string("transcript", max: 5_000_000)
        let given = try arguments.list("transcript_lines", max: 20_000)
        if text != nil, given != nil { throw MCPToolError("Give transcript or transcript_lines, not both.") }
        var lines: [TranscriptSegment] = []
        if let text {
            lines = TranscriptSegment.lines(fromText: text, allowingUntimed: true)
            guard !lines.isEmpty else {
                throw MCPToolError("transcript has no lines Mindora can read: write them as \"[mm:ss] Name: words\" or \"Name: words\", or use transcript_lines.")
            }
        }
        if let given {
            lines = try given.enumerated().map { index, item in
                guard case .object(let line) = item, let words = try line.string("text", max: 20_000) else {
                    throw MCPToolError("transcript_lines[\(index)] must be an object with text.")
                }
                let start = (try line.number("start_ms") ?? 0) / 1_000
                guard start >= 0 else { throw MCPToolError("transcript_lines[\(index)].start_ms must be 0 or more.") }
                let speaker = try line.string("speaker", max: 200)
                let isMe = speaker?.lowercased() == "me" || line.bool("is_me")
                return TranscriptSegment(
                    speaker: isMe ? .me : .them, start: start, end: (try line.number("end_ms")).map { $0 / 1_000 } ?? start + 1, text: words,
                    name: isMe || speaker?.lowercased() == "them" ? nil : speaker)
            }
        }
        return ImportedMeeting(
            title: title, start: start, end: end, attendees: attendees, lines: lines, summary: try arguments.string("summary", max: 500_000),
            myNotes: try arguments.string("my_notes", max: 500_000), source: try arguments.string("source", max: 50) ?? "import")
    }

    func importTools() -> [MCPTool] {
        let adding = JSONValue.object(["readOnlyHint": .bool(false), "destructiveHint": .bool(false), "idempotentHint": .bool(false), "openWorldHint": .bool(false)])
        return [
            MCPTool(
                name: "create_meeting",
                description: "Brings one meeting into Mindora from another notes app (Granola, Otter, Fireflies, …): title, start, people, the transcript (text or lines), and the other app's summary (or Mindora writes its own). It has no recording. It gets a note in the vault and shows in search and ask like a meeting recorded here.",
                inputSchema: .schema(Self.importProperties, required: ["title", "started_at"]), annotations: adding
            ) { arguments in
                try await requireChanges()
                let id = try await service.importMeeting(try Self.imported(arguments))
                return Self.json(.object(["id": .string(id), "link": .string("mindora://meeting/\(id)")]))
            },
            MCPTool(
                name: "import_meetings",
                description: "Brings several meetings in at once, each as create_meeting takes it: at most 50 a call. Gives each one's id or why it was not brought in.",
                inputSchema: .schema(["meetings": .property("array", extra: ["items": .schema(Self.importProperties, required: ["title", "started_at"])])], required: ["meetings"]),
                annotations: adding
            ) { arguments in
                try await requireChanges()
                var results: [JSONValue] = []
                for item in try arguments.list("meetings", max: 50) ?? [] {
                    guard case .object(let fields) = item else {
                        results.append(.object(["error": .string("Each meeting must be an object.")]))
                        continue
                    }
                    do {
                        results.append(.object(["id": .string(try await service.importMeeting(try Self.imported(fields)))]))
                    } catch {
                        results.append(.object(["error": .string("\(error)")]))
                    }
                }
                return Self.json(.array(results))
            },
            MCPTool(
                name: "import_from_yogurt",
                description: "Brings the person's Yogurt history into Mindora (meetings, transcripts, notes, summaries, audio), through Yogurt's own MCP. Meetings already brought in are skipped. dry_run: only say what would come in. The import runs in the background; list_meetings shows meetings as they arrive.",
                inputSchema: .schema(["dry_run": .property("boolean", "Only list what would come in")]), annotations: adding
            ) { arguments in
                // A dry run only reads, so it doesn't need changes allowed.
                if !arguments.bool("dry_run") { try await requireChanges() }
                guard let yogurt else { throw MCPToolError("Importing from Yogurt isn't available here.") }
                let (all, new) = try await yogurt().pending()
                if arguments.bool("dry_run") {
                    let sample = new.prefix(20).map { "- \($0.start.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: timeZone))): \($0.title)" }
                    return "Yogurt has \(all.count) meetings; \(new.count) would come in (\(all.count - new.count) already have).\n" + sample.joined(separator: "\n")
                        + (new.count > 20 ? "\n…and \(new.count - 20) more." : "")
                }
                guard !new.isEmpty else { return "All \(all.count) Yogurt meetings are already in Mindora." }
                try await service.jobs.enqueue(YogurtImporter.job, payload: "")
                return "Importing \(new.count) Yogurt meetings in the background; list_meetings shows them as they arrive."
            },
        ]
    }
}

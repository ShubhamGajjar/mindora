import Foundation
import Logging

/// Where a file import comes from (Settings → Import, M1.7). The raw value is the meeting's
/// `source`, so the meetings list shows "Imported from Granola", "Imported from Markdown"…
public enum FileImportKind: String, Sendable, CaseIterable {
    /// Granola's local `cache-v3.json`, or its Markdown exports.
    case granola
    /// Markdown or plain-text notes, one meeting per file.
    case markdown
    /// .vtt and .srt subtitles and transcripts (Zoom, Teams, Otter, Google Meet).
    case subtitles

    public var source: String { rawValue }

    /// The file extensions this kind reads, lowercased.
    public var extensions: Set<String> {
        switch self {
        case .granola: ["json", "md", "markdown", "txt"]
        case .markdown: ["md", "markdown", "txt"]
        case .subtitles: ["vtt", "srt"]
        }
    }
}

/// Brings meetings in from files the person picks: parses each with `MeetingFileParser`, skips
/// those already here (same source and source ID: Granola's document ID, else a hash of the file's
/// text), and hands the rest to `MeetingService.importMeeting`, the same path the Yogurt import uses.
public struct FileImporter: Sendable {
    public struct Report: Sendable, Equatable {
        /// Meetings found in the files.
        public var found = 0
        /// The new meetings' IDs.
        public var imported: [String] = []
        /// Already in Mindora, or the same meeting twice in this import.
        public var skipped = 0
        /// A file or meeting that couldn't come in, and why.
        public var failed: [String: String] = [:]

        public init() {}

        /// "Imported 12 meetings, skipped 3 already here".
        public var summary: String {
            func count(_ n: Int) -> String { n == 1 ? "1 meeting" : "\(n) meetings" }
            var text = found == 0 && failed.isEmpty ? "No meetings found in those files" : "Imported \(count(imported.count))"
            if skipped > 0 { text += ", skipped \(skipped) already here" }
            if !failed.isEmpty { text += "; \(failed.count) couldn't be read" }
            return text
        }
    }

    let service: MeetingService
    private let log = Logger(label: "import")

    public init(service: MeetingService) {
        self.service = service
    }

    /// The files to read: each file as given (if its extension fits), and every fitting file in a
    /// folder and its subfolders, hidden ones left out. Sorted by path, each once.
    public static func files(in urls: [URL], kind: FileImportKind) -> [URL] {
        var found: [URL] = []
        let manager = FileManager.default
        for url in urls {
            var isFolder: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isFolder) else { continue }
            if isFolder.boolValue {
                let walker = manager.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                while let file = walker?.nextObject() as? URL {
                    let ext = file.pathExtension.lowercased()
                    // In a folder (Granola's own, say), only its cache counts among JSON files:
                    // settings files beside it aren't meetings. A JSON file picked by hand still is.
                    if kind == .granola, ext == "json", !Self.isGranolaCache(file) { continue }
                    if kind.extensions.contains(ext) { found.append(file) }
                }
            } else if kind.extensions.contains(url.pathExtension.lowercased()) {
                found.append(url)
            }
        }
        var seen = Set<String>()
        return found.map { $0.resolvingSymlinksInPath() }.filter { seen.insert($0.path).inserted }.sorted { $0.path < $1.path }
    }

    /// Granola's cache file: `cache-v3.json`, and the versions before and after it.
    static func isGranolaCache(_ file: URL) -> Bool {
        file.lastPathComponent.lowercased().range(of: #"^cache(-v\d+)?\.json$"#, options: .regularExpression) != nil
    }

    /// The meetings in one file.
    public static func meetings(in file: URL, kind: FileImportKind) throws -> [ImportedMeeting] {
        let data = try Data(contentsOf: file)
        let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let name = file.lastPathComponent
        let ext = file.pathExtension.lowercased()
        if kind == .granola, ext == "json" { return try MeetingFileParser.granola(data) }
        let text = String(decoding: data, as: UTF8.self)
        switch kind {
        case .subtitles:
            return MeetingFileParser.subtitles(text, fileName: name, modified: modified).map { [$0] } ?? []
        case .granola, .markdown:
            let meeting = MeetingFileParser.markdown(text, fileName: name, modified: modified, source: kind.source)
            return meeting.lines.isEmpty && (meeting.myNotes ?? "").isEmpty ? [] : [meeting]
        }
    }

    /// Imports every meeting in `urls` (files or folders), off the caller's actor. `progress` gets
    /// (done, total) as meetings are handled.
    @concurrent public func run(
        _ urls: [URL], kind: FileImportKind, progress: @escaping @Sendable (_ done: Int, _ total: Int) -> Void = { _, _ in }
    ) async -> Report {
        var report = Report()
        var meetings: [ImportedMeeting] = []
        for file in Self.files(in: urls, kind: kind) {
            do {
                meetings += try Self.meetings(in: file, kind: kind)
            } catch {
                report.failed[file.lastPathComponent] = "\(error)"
            }
        }
        report.found = meetings.count
        var done = (try? await service.store.importedIDs(source: kind.source)) ?? []
        progress(0, meetings.count)
        for (index, meeting) in meetings.enumerated() {
            if let id = meeting.sourceID, !done.insert(id).inserted {
                report.skipped += 1
            } else {
                do {
                    report.imported.append(try await service.importMeeting(meeting))
                } catch {
                    report.failed[meeting.title] = "\(error)"
                    log.error("Couldn't import a \(kind.source) meeting", metadata: ["title": "\(meeting.title)", "error": "\(error)"])
                }
            }
            progress(index + 1, meetings.count)
        }
        log.notice("\(kind.source) import: \(report.summary)")
        return report
    }
}

/// Pure parsers for the file imports: text or bytes in, `ImportedMeeting`s out.
public enum MeetingFileParser {
    // MARK: Markdown and text

    /// One meeting from a Markdown or text file. Title: front matter `title:`, the first `# `
    /// heading, or the file's name. Date: front matter `date:`, a date in the file's name, or
    /// `modified`. Lines like `[mm:ss] Name: text`, Otter's `Name  0:00` paragraphs and runs of
    /// `Name: text` (three or more, two speakers or more, or under a Transcript heading) become
    /// transcript lines; the rest is the meeting's notes.
    public static func markdown(_ text: String, fileName: String, modified: Date, source: String) -> ImportedMeeting {
        let (fields, body) = frontMatter(normalized(text))
        // A Mindora note's own markers mean nothing in the copy (Q2): kept, they broke its regions.
        var lines = body.components(separatedBy: "\n").filter { !ManagedRegion.isMarkerLine($0) }
        var title = fields["title"].flatMap(\.nonEmpty)
        // Only a heading that opens the note is its title, and it's dropped only when it becomes
        // the title: a later "# Decisions" stays in the notes, and front matter's title wins.
        if title == nil, let index = lines.firstIndex(where: { !$0.trimmed.isEmpty }), lines[index].hasPrefix("# "),
            let heading = String(lines[index].dropFirst(2)).trimmed.nonEmpty,
            !["transcript", "notes", "summary", "action items"].contains(heading.lowercased())  // Section names, not titles.
        {
            title = heading
            lines.remove(at: index)
        }
        let start = (fields["date"] ?? fields["created"] ?? fields["start"]).flatMap(date(from:)) ?? date(inFileName: fileName) ?? modified
        let (segments, used) = transcript(in: lines)
        var notes: [String] = []
        for (index, line) in lines.enumerated() where !used.contains(index) {
            if !segments.isEmpty, isTranscriptHeading(line) { continue }
            notes.append(line)
        }
        return ImportedMeeting(
            title: title ?? stem(fileName), start: start, app: source, attendees: list(fields["attendees"] ?? fields["participants"]),
            lines: segments, myNotes: tidy(notes.joined(separator: "\n")).nonEmpty, source: source, sourceID: contentID(text))
    }

    /// The transcript lines found in `lines`, and the indexes they used.
    static func transcript(in lines: [String]) -> (segments: [TranscriptSegment], used: Set<Int>) {
        struct Found {
            var index: [Int]
            var time: Double?
            var name: String
            var text: String
        }
        var found: [Found] = []
        var used = Set<Int>()
        // Timed lines and Otter's "Name  0:00" paragraphs always count.
        var index = 0
        while index < lines.count {
            let line = lines[index].replacingOccurrences(of: "**", with: "")
            if let timed = timedLine(line) {
                found.append(Found(index: [index], time: timed.time, name: timed.name, text: timed.text))
            } else if let header = otterHeader(line), index + 1 < lines.count, !lines[index + 1].trimmed.isEmpty {
                var paragraph: [String] = []
                var next = index + 1
                while next < lines.count, !lines[next].trimmed.isEmpty, otterHeader(lines[next]) == nil {
                    paragraph.append(lines[next].trimmed)
                    next += 1
                }
                found.append(Found(index: Array(index..<next), time: header.time, name: header.name, text: paragraph.joined(separator: " ")))
                index = next
                continue
            }
            index += 1
        }
        found.forEach { used.formUnion($0.index) }
        // Runs of "Name: text", blank lines allowed between.
        var run: [Found] = []
        var underTranscript = false
        func closeRun() {
            if run.count >= 3 && Set(run.map(\.name)).count >= 2 || underTranscript && !run.isEmpty {
                found += run
                run.forEach { used.formUnion($0.index) }
            }
            run = []
        }
        for (index, raw) in lines.enumerated() where !used.contains(index) {
            if raw.trimmed.isEmpty { continue }
            if raw.hasPrefix("#") {
                closeRun()
                underTranscript = isTranscriptHeading(raw)
                continue
            }
            if let line = namedLine(raw.replacingOccurrences(of: "**", with: "")) {
                run.append(Found(index: [index], time: nil, name: line.name, text: line.text))
            } else {
                closeRun()
            }
        }
        closeRun()
        found.sort { $0.index[0] < $1.index[0] }
        // Untimed lines get times from an estimate of speaking pace, after the last known time.
        var segments: [TranscriptSegment] = []
        var clock = 0.0
        for (position, line) in found.enumerated() {
            let start = line.time ?? clock
            let nextTime = found[(position + 1)...].first?.time
            let estimate = max(2, Double(line.text.split(separator: " ").count) / 2.5)
            let end = nextTime.map { $0 > start ? $0 : start + estimate } ?? start + estimate
            segments.append(segment(name: line.name, start: start, end: end, text: line.text))
            clock = end
        }
        return (segments, used)
    }

    /// `[00:12] Name: text`, `00:12 Name: text`, `- [1:02:03] Name: text`.
    static func timedLine(_ line: String) -> (time: Double, name: String, text: String)? {
        guard let match = line.firstMatch(of: #/^\s*(?:[-*]\s+)?\[?(\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d+)?)\]?\s*[-–]?\s*([^:\[\]]{1,40}?):\s+(.+)$/#),
            let time = timestamp(String(match.1)), let name = speakerName(String(match.2))
        else { return nil }
        return (time, name, String(match.3).trimmed)
    }

    /// Otter's text export: `Name  0:00` (two spaces or more) above the paragraph they said.
    static func otterHeader(_ line: String) -> (time: Double, name: String)? {
        guard let match = line.firstMatch(of: #/^\s*([^\s\d:#\-*][^:]{0,39}?)\s{2,}(\d{1,2}:\d{2}(?::\d{2})?)\s*$/#),
            let time = timestamp(String(match.2)), let name = speakerName(String(match.1))
        else { return nil }
        return (time, name)
    }

    /// `Name: text`, where the name looks like one: up to four words, capitalized, not a label.
    static func namedLine(_ line: String) -> (name: String, text: String)? {
        // Lowercase first letters are notes ("next: …"); scripts without case (Devanagari) pass.
        guard let match = line.firstMatch(of: #/^\s*([^:\s\-*>|`#\[][^:]{0,39}?):\s+(\S.*)$/#), let name = speakerName(String(match.1)),
            name.first?.isLowercase != true
        else { return nil }
        return (name, String(match.2).trimmed)
    }

    /// The name, unless it's too long, too wordy, a label or punctuation.
    static func speakerName(_ raw: String) -> String? {
        let name = raw.trimmed
        let words = name.split(separator: " ")
        guard !name.isEmpty, name.count <= 40, words.count <= 4, name.first?.isLetter == true,
            !name.contains(where: { "()/\\=<>{}\"".contains($0) }), !labels.contains(name.lowercased())
        else { return nil }
        return name
    }

    /// Words before a colon that are labels in notes, not speakers.
    static let labels: Set<String> = [
        "date", "time", "when", "where", "location", "title", "attendees", "participants", "agenda", "note", "notes", "summary",
        "action", "actions", "action items", "action item", "todo", "to do", "decision", "decisions", "next steps", "owner", "due",
        "status", "topic", "topics", "goal", "goals", "context", "background", "question", "questions", "answer", "q", "a", "tl;dr",
        "tldr", "link", "links", "url", "source", "tags", "tag", "project", "meeting", "host", "organizer", "duration", "result",
        "results", "outcome", "outcomes", "risk", "risks", "update", "updates", "blockers", "important", "warning", "tip", "example",
    ]

    static func isTranscriptHeading(_ line: String) -> Bool {
        line.hasPrefix("#") && line.drop(while: { $0 == "#" }).trimmed.lowercased().hasPrefix("transcript")
    }

    /// A line of transcript: "Me", "You" or "I" are you; anyone else is them, by name.
    static func segment(name: String?, start: Double, end: Double, text: String) -> TranscriptSegment {
        let lower = name?.lowercased()
        if let lower, ["me", "you", "i", "myself"].contains(lower) {
            return TranscriptSegment(speaker: .me, start: start, end: end, text: text)
        }
        let named = lower.flatMap { ["them", "speaker", "unknown"].contains($0) ? nil : name }
        return TranscriptSegment(speaker: .them, start: start, end: end, text: text, name: named)
    }

    // MARK: Subtitles

    /// One meeting from a .vtt or .srt file: each cue a line, with the speaker from `<v Name>` or
    /// `Name: text`; a speaker's cues that follow on within a second are joined. Nil without cues.
    public static func subtitles(_ text: String, fileName: String, modified: Date) -> ImportedMeeting? {
        var segments: [TranscriptSegment] = []
        for block in normalized(text).components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n")
            guard let arrow = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let times = lines[arrow].components(separatedBy: "-->")
            guard times.count == 2, let start = timestamp(times[0].trimmed),
                let end = timestamp(String(times[1].trimmed.split(separator: " ").first ?? ""))
            else { continue }
            var words = lines[(arrow + 1)...].map(\.trimmed).filter { !$0.isEmpty }.joined(separator: " ")
            var name: String?
            if let voice = words.firstMatch(of: #/<v(?:\.[^\s>]+)*\s+([^>]+)>/#) { name = String(voice.1).trimmed }
            words = words.replacing(#/<[^>]*>/#, with: "").trimmed
            words = words.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&nbsp;", with: " ")
            if name == nil, let match = words.firstMatch(of: #/^(?:>>\s*|-\s*)?\[?([^:\[\]]{1,40}?)\]?:\s+(.+)$/#), let speaker = speakerName(String(match.1)) {
                name = speaker
                words = String(match.2).trimmed
            }
            guard !words.isEmpty else { continue }
            let line = segment(name: name, start: start, end: max(end, start), text: words)
            if var last = segments.last, last.speaker == line.speaker, last.name == line.name, line.start - last.end <= 1,
                last.text.count + line.text.count < 500
            {
                last.text += " " + line.text
                last.end = line.end
                segments[segments.count - 1] = last
            } else {
                segments.append(line)
            }
        }
        guard !segments.isEmpty else { return nil }
        let lower = fileName.lowercased()
        let app =
            if lower.contains("zoom") || lower.hasPrefix("gmt") { "zoom" } else if lower.contains("teams") { "teams" } else if lower.contains("meet") {
                "meet"
            } else if lower.contains("otter") { "otter" } else { "import" }
        var attendees: [String] = []
        for name in segments.compactMap(\.name) where !attendees.contains(name) { attendees.append(name) }
        var title = stem(fileName)
        for suffix in [".transcript", ".captions", ".cc"] where title.lowercased().hasSuffix(suffix) { title = String(title.dropLast(suffix.count)) }
        return ImportedMeeting(
            title: title, start: date(inFileName: fileName) ?? modified, app: app, attendees: attendees, lines: segments,
            source: FileImportKind.subtitles.source, sourceID: contentID(text))
    }

    // MARK: Granola

    /// Granola's local cache (`cache-v3.json`): `{"cache": "<JSON text>"}` whose `state` holds
    /// `documents` (title, created_at, notes_markdown, notes, people, google_calendar_event,
    /// deleted_at, last_viewed_panel), `transcripts` (per document: text, source microphone or
    /// system, start_timestamp, end_timestamp) and `documentPanels` (the AI notes). Read
    /// defensively: missing or odd fields are skipped, deleted and empty documents left out.
    public static func granola(_ data: Data) throws -> [ImportedMeeting] {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data), let top = object(root) else {
            throw MCPToolError("That file isn't Granola's cache: it isn't JSON.")
        }
        let cache = top["cache"].flatMap(object) ?? top
        let state = cache["state"].flatMap(object) ?? cache
        var documents: [(key: String, value: [String: JSONValue])] = []
        switch state["documents"] {
        case .object(let byID)?: documents = byID.keys.sorted().compactMap { key in object(byID[key]!).map { (key, $0) } }
        case .array(let items)?: documents = items.compactMap(object).map { (text($0["id"]) ?? "", $0) }
        default: throw MCPToolError("That file has no Granola documents.")
        }
        let transcripts = state["transcripts"].flatMap(object) ?? [:]
        let panels = state["documentPanels"].flatMap(object) ?? [:]
        return documents.compactMap { key, document -> ImportedMeeting? in
            if text(document["deleted_at"]) != nil { return nil }
            guard let id = text(document["id"]) ?? key.nonEmpty else { return nil }
            let event = document["google_calendar_event"].flatMap(object)
            let entries: [JSONValue] = if case .array(let items)? = transcripts[id] { items } else { [] }
            let firstSpoken = entries.compactMap { object($0).flatMap { isoDate($0["start_timestamp"]) } }.min()
            guard let start = eventTime(event?["start"]) ?? isoDate(document["created_at"]) ?? firstSpoken else { return nil }
            let lines = granolaLines(entries, start: start)
            let notes = (text(document["notes_markdown"]) ?? document["notes"].map { prose($0) }?.nonEmpty ?? text(document["notes_plain"]))?.trimmed.nonEmpty
            let summary = granolaSummary(document: document, panels: panels[id].flatMap(object))
            guard notes != nil || summary != nil || !lines.isEmpty else { return nil }
            return ImportedMeeting(
                title: text(document["title"]) ?? "Granola meeting", start: start, end: eventTime(event?["end"]), app: "granola",
                attendees: granolaAttendees(document, event: event), lines: lines, summary: summary, myNotes: notes,
                source: FileImportKind.granola.source, sourceID: id)
        }
    }

    static func granolaLines(_ entries: [JSONValue], start: Date) -> [TranscriptSegment] {
        var clock = 0.0
        return entries.compactMap { entry -> TranscriptSegment? in
            guard let fields = object(entry), let words = text(fields["text"])?.trimmed.nonEmpty else { return nil }
            let estimate = max(1, Double(words.split(separator: " ").count) / 2.5)
            let from = isoDate(fields["start_timestamp"]).map { max(0, $0.timeIntervalSince(start)) } ?? clock
            let to = isoDate(fields["end_timestamp"]).map { max(from, $0.timeIntervalSince(start)) } ?? from + estimate
            clock = to
            let side = text(fields["source"])?.lowercased()
            let speaker = text(fields["speaker"])
            if side == "microphone" || side == "mic" || side == "me" {
                return TranscriptSegment(speaker: .me, start: from, end: to, text: words)
            }
            return segment(name: speaker, start: from, end: to, text: words)
        }
    }

    static func granolaSummary(document: [String: JSONValue], panels: [String: JSONValue]?) -> String? {
        func render(_ panel: [String: JSONValue]) -> String? {
            panel["content"].map { prose($0) }?.trimmed.nonEmpty ?? text(panel["original_content"]).map(stripHTML)?.trimmed.nonEmpty
        }
        if let panel = document["last_viewed_panel"].flatMap(object), let text = render(panel) { return text }
        let all = (panels ?? [:]).values.compactMap(object).sorted { (text($0["created_at"]) ?? "") > (text($1["created_at"]) ?? "") }
        return all.lazy.compactMap(render).first
    }

    static func granolaAttendees(_ document: [String: JSONValue], event: [String: JSONValue]?) -> [String] {
        var names: [String] = []
        func add(_ person: JSONValue) {
            guard let fields = object(person) else {
                if let name = text(person) { names.append(name) }
                return
            }
            if case .bool(true)? = fields["self"] { return }
            let details = fields["details"].flatMap(object)?["person"].flatMap(object)?["name"].flatMap(object)
            if let name = text(fields["name"]) ?? text(fields["displayName"]) ?? text(details?["fullName"]) ?? text(fields["email"]) {
                if !names.contains(name) { names.append(name) }
            }
        }
        if case .array(let people)? = document["people"].flatMap(object)?["attendees"] { people.forEach(add) }
        if names.isEmpty, case .array(let people)? = event?["attendees"] { people.forEach(add) }
        return names
    }

    /// Google Calendar's `{"dateTime": "…"}` or `{"date": "2026-11-02"}`, or a bare string.
    static func eventTime(_ value: JSONValue?) -> Date? {
        guard let value else { return nil }
        if let fields = object(value) { return isoDate(fields["dateTime"]) ?? text(fields["date"]).flatMap(date(from:)) }
        return isoDate(value)
    }

    /// ProseMirror's JSON (Granola's notes and panels) as Markdown.
    static func prose(_ value: JSONValue) -> String {
        tidy(proseBlocks(value, indent: "").joined(separator: "\n"))
    }

    private static func proseBlocks(_ value: JSONValue, indent: String) -> [String] {
        guard let node = object(value) else { return [] }
        let children: [JSONValue] = if case .array(let items)? = node["content"] { items } else { [] }
        switch text(node["type"]) ?? "" {
        case "heading":
            let level: Int = if case .number(let n)? = node["attrs"].flatMap(object)?["level"] { Int(n) } else { 2 }
            return [String(repeating: "#", count: max(1, min(6, level))) + " " + proseInline(children), ""]
        case "paragraph":
            return [indent + proseInline(children), ""]
        case "bulletList", "orderedList":
            let ordered = text(node["type"]) == "orderedList"
            var out: [String] = []
            for (n, item) in children.enumerated() {
                let marker = ordered ? "\(n + 1). " : "- "
                let itemChildren: [JSONValue] = if case .array(let items)? = object(item)?["content"] { items } else { [] }
                var first = true
                for child in itemChildren {
                    if text(object(child)?["type"]) == "paragraph" {
                        let inline = proseInline(object(child).flatMap { if case .array(let items)? = $0["content"] { items } else { nil } } ?? [])
                        out.append(indent + (first ? marker : "  ") + inline)
                        first = false
                    } else {
                        out += proseBlocks(child, indent: indent + "  ").filter { !$0.isEmpty }
                    }
                }
            }
            return out + (indent.isEmpty ? [""] : [])
        case "text":
            return [indent + (text(node["text"]) ?? "")]
        default:
            return children.flatMap { proseBlocks($0, indent: indent) }
        }
    }

    private static func proseInline(_ nodes: [JSONValue]) -> String {
        nodes.map { node -> String in
            guard let fields = object(node) else { return "" }
            switch text(fields["type"]) {
            case "text": return text(fields["text"]) ?? ""
            case "hardBreak": return "\n"
            default:
                let children: [JSONValue] = if case .array(let items)? = fields["content"] { items } else { [] }
                return proseInline(children)
            }
        }.joined()
    }

    /// Granola's HTML panels as plain Markdown-ish text.
    static func stripHTML(_ html: String) -> String {
        var text = html
        for (pattern, replacement) in [("<h1[^>]*>", "# "), ("<h2[^>]*>", "## "), ("<h3[^>]*>", "### "), ("<li[^>]*>", "- "),
                                       ("<br\\s*/?>", "\n"), ("</(p|h\\d|li|div|ul|ol)>", "\n")] {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: [.regularExpression, .caseInsensitive])
        }
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, character) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        return tidy(text)
    }

    // MARK: Shared pieces

    /// The source ID for a file without one: a hash of its text, so the same file isn't imported twice.
    public static func contentID(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in normalized(text).trimmingCharacters(in: .whitespacesAndNewlines).utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        let digits = String(hash, radix: 16)
        return "sha-" + String(repeating: "0", count: 16 - digits.count) + digits
    }

    /// Simple front matter: `key: value`, inline `[a, b]` lists and `- item` lists. Values are
    /// unquoted; lists come back joined with "\n".
    static func frontMatter(_ text: String) -> (fields: [String: String], body: String) {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmed == "---", let close = lines.dropFirst().firstIndex(where: { $0.trimmed == "---" || $0.trimmed == "..." }) else {
            return ([:], text)
        }
        var fields: [String: String] = [:]
        var key: String?
        for line in lines[1..<close] {
            if line.hasPrefix(" ") || line.hasPrefix("\t") || line.hasPrefix("-"), let key, line.trimmed.hasPrefix("- ") {
                let item = unquote(String(line.trimmed.dropFirst(2)))
                fields[key] = (fields[key].flatMap(\.nonEmpty).map { $0 + "\n" } ?? "") + item
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmed.lowercased()
            var value = line[line.index(after: colon)...].trimmed
            if value.hasPrefix("["), value.hasSuffix("]") {
                value = value.dropFirst().dropLast().split(separator: ",").map { unquote($0.trimmed) }.joined(separator: "\n")
            }
            fields[name] = unquote(value)
            key = name
        }
        return (fields, lines[(close + 1)...].joined(separator: "\n"))
    }

    static func list(_ value: String?) -> [String] {
        (value ?? "").components(separatedBy: "\n").map { $0.trimmed.replacingOccurrences(of: "[[", with: "").replacingOccurrences(of: "]]", with: "") }
            .filter { !$0.isEmpty }
    }

    static func unquote(_ value: String) -> String {
        var value = value.trimmed
        if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" { value = String(value.dropFirst().dropLast()) }
        return value
    }

    /// `mm:ss`, `h:mm:ss`, with `.mmm` or `,mmm`, in seconds. Digits only, and at most a week
    /// (Q2): `Double` alone read "inf" or a 20-digit hour, and the duration later crashed `Int(_:)`.
    static func timestamp(_ text: String) -> Double? {
        let parts = text.trimmed.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            let isLast = index == parts.count - 1
            // Whole numbers of at most 3 digits; only the seconds may have a fraction.
            let pieces = part.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...(isLast ? 2 : 1)).contains(pieces.count), let whole = pieces.first, (1...3).contains(whole.count),
                pieces.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
                pieces.count == 1 || (1...9).contains(pieces[1].count),
                let value = Double(part)
            else { return nil }
            total = total * 60 + value
        }
        return total.isFinite && total <= 7 * 24 * 3_600 ? total : nil
    }

    /// A date as front matter writes it: ISO 8601, `2026-11-02`, `2026-11-02 15:30`, `November 2, 2026`.
    static func date(from text: String) -> Date? {
        let text = unquote(text)
        if let date = ISO8601DateFormatter.mindora.date(from: text) ?? ISO8601DateFormatter().date(from: text) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd", "yyyy/MM/dd",
                       "MMMM d, yyyy h:mm a", "MMMM d, yyyy", "MMM d, yyyy", "d MMMM yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    /// A date in a file's name: `2026-11-02` (with ` 15.30`, `_1530` or `T15-30` after it), or
    /// Zoom's `GMT20261102-153000` (UTC).
    static func date(inFileName name: String) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        if let match = name.firstMatch(of: #/GMT(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})/#) {
            calendar.timeZone = TimeZone(identifier: "UTC")!
            return calendar.date(from: DateComponents(
                year: Int(match.1), month: Int(match.2), day: Int(match.3), hour: Int(match.4), minute: Int(match.5), second: Int(match.6)))
        }
        guard let match = name.firstMatch(of: #/(\d{4})[-_.](\d{2})[-_.](\d{2})(?:[ T_@-]+(\d{2})[.:\-h]?(\d{2}))?/#),
            let year = Int(match.1), let month = Int(match.2), let day = Int(match.3), (1...12).contains(month), (1...31).contains(day)
        else { return nil }
        var components = DateComponents(year: year, month: month, day: day)
        if let hour = match.4.flatMap({ Int($0) }), let minute = match.5.flatMap({ Int($0) }), hour < 24, minute < 60 {
            components.hour = hour
            components.minute = minute
        }
        return calendar.date(from: components)
    }

    static func stem(_ fileName: String) -> String {
        let name = (fileName as NSString).deletingPathExtension.replacingOccurrences(of: "_", with: " ").trimmed
        return name.isEmpty ? "Imported meeting" : name
    }

    static func normalized(_ text: String) -> String {
        var text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    /// Trims the ends and squeezes runs of blank lines to one.
    static func tidy(_ text: String) -> String {
        text.replacingOccurrences(of: "\n[ \t]*(\n[ \t]*)+\n", with: "\n\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func object(_ value: JSONValue) -> [String: JSONValue]? {
        switch value {
        case .object(let object): object
        // Granola keeps its state as JSON inside a string.
        case .string(let text): (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))).flatMap { if case .object(let o) = $0 { o } else { nil } }
        default: nil
        }
    }

    static func text(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value, !text.trimmed.isEmpty else { return nil }
        return text
    }

    static func isoDate(_ value: JSONValue?) -> Date? {
        guard let text = text(value) else { return nil }
        return ISO8601DateFormatter.mindora.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

extension StringProtocol {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespaces) }
}

extension String {
    fileprivate var nonEmpty: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}

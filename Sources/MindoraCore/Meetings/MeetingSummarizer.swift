import Foundation

/// Turns a transcript into a meeting summary (M1.6): title, summary, your notes expanded,
/// the template's sections, decisions, action items, slide notes and memories.
public enum MeetingSummarizer {
    /// A slide as the prompt shows it.
    public struct Slide: Sendable, Equatable {
        public var number: Int
        public var start: Double
        public var title: String?
        /// The text read off it (OCR).
        public var text: String
        public var repeats: Int?

        public init(number: Int, start: Double, title: String? = nil, text: String = "", repeats: Int? = nil) {
            self.number = number
            self.start = start
            self.title = title
            self.text = text
            self.repeats = repeats
        }

        var label: String { NoteSlide(number: number, start: start, title: title).label }
    }

    /// Everything one summary is written from.
    public struct Input: Sendable {
        public var transcript: [TranscriptSegment]
        public var app: String
        public var start: Date
        public var timeZone: TimeZone
        /// The calendar event's title, when there is one.
        public var title: String?
        public var slides: [Slide]
        /// Your `## My notes` lines, as written.
        public var notes: [String]
        public var template: MeetingTemplate
        /// The summary being rewritten, with `instruction`.
        public var previous: MeetingSummary?
        public var instruction: String?
        /// Names and terms in this meeting (MQ2): attendees, the call's roster, People aliases, the
        /// series' and slides' terms, your custom words. The model spells them this way.
        public var glossary: [String] = []
        /// Open action items from earlier meetings of the series or with this person (MQ3).
        public var carried: [CarriedItem] = []
        /// The last meetings' Summary and Decisions, shortened (a template's `previous`, MQ3).
        public var earlier: [String] = []
        /// What the attendees' People notes say under "For meeting notes", as written (MQ3).
        public var aboutPeople: [String] = []
        /// The start of the note-taker's profile (`Memory/Profile.md`, MQ3).
        public var noteTaker: String?
        /// A People note in it is `privacy: local` (MQ3): the summary stays on this Mac.
        public var localOnly = false

        public init(
            transcript: [TranscriptSegment], app: String, start: Date, timeZone: TimeZone = .current, title: String? = nil,
            slides: [Slide] = [], notes: [String] = [], template: MeetingTemplate = MeetingTemplate.general,
            previous: MeetingSummary? = nil, instruction: String? = nil
        ) {
            self.transcript = transcript
            self.app = app
            self.start = start
            self.timeZone = timeZone
            self.title = title
            self.slides = slides
            self.notes = notes
            self.template = template
            self.previous = previous
            let instruction = instruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.instruction = instruction.isEmpty ? nil : instruction
        }
    }

    /// Transcripts longer than this many characters (about 60k tokens, three hours of talk)
    /// are summarized in parts first.
    public static let singlePassLimit = 240_000
    /// The reply's room. Thinking is off: on the 60-minute test transcript gemma4 thought through
    /// all 16k tokens (6 minutes) without writing a word, and the summary doesn't need it.
    static let maxTokens = 16_000

    /// Summarizes through the router and reports which model wrote it. A server that refuses the
    /// request as longer than its context (LM Studio loads models with a few thousand tokens by
    /// default) gets it again in parts a quarter the size (Q4), down to a floor.
    public static func summarize(
        _ input: Input, allowCloud: Bool, router: ModelRouter, limit: Int = singlePassLimit
    ) async throws -> (summary: MeetingSummary, model: String) {
        do {
            return try await summarizeOnce(input, allowCloud: allowCloud, router: router, limit: limit)
        } catch ChatClientError.http(let status, let body) where status == 400 && isContextOverflow(body) && limit > 8_000 {
            // Once, a quarter the size and never under 8,000 characters (review fix: retrying again
            // and again redid every part and could end below any useful size).
            return try await summarizeOnce(input, allowCloud: allowCloud, router: router, limit: max(limit / 4, 8_000))
        }
    }

    /// Whether an error body says the prompt was too long for the model's context.
    static func isContextOverflow(_ body: String) -> Bool {
        let lower = body.lowercased()
        if lower.contains("prompt is too long") || lower.contains("context window") || lower.contains("maximum context") { return true }
        return lower.contains("context") && (lower.contains("length") || lower.contains("overflow") || lower.contains("exceed") || lower.contains("too long"))
    }

    private static func summarizeOnce(
        _ input: Input, allowCloud: Bool, router: ModelRouter, limit: Int
    ) async throws -> (summary: MeetingSummary, model: String) {
        let privacy: ChatPrivacy = allowCloud ? .normal : .local
        let lines = transcriptLines(input)
        var body: TranscriptBody = .lines(lines)
        if lines.reduce(0, { $0 + $1.count + 1 }) > limit {
            // Too long for one request: notes on each part, then the summary from the notes.
            let parts = split(lines, limit: limit * 2 / 3)
            var notes: [String] = []
            for (index, part) in parts.enumerated() {
                let reply = try await router.complete(ChatRequest(
                    messages: partPrompt(input, part: part, index: index, of: parts.count),
                    purpose: .summary, privacy: privacy, maxTokens: maxTokens, thinking: false))
                notes.append("Part \(index + 1) of \(parts.count):\n" + strippingFences(reply.text))
            }
            body = .partNotes(notes)
        }
        let reply = try await router.complete(ChatRequest(
            messages: prompt(input, body: body), purpose: .summary, privacy: privacy, maxTokens: maxTokens, thinking: false))
        // A reply that ignores the format still says something; asking again rarely fixes
        // that, and a retried cloud call is paid for, so keep what the model wrote.
        var summary = parse(reply.text, input: input) ?? unformatted(reply.text, input: input)
        summary.template = input.template.name
        summary.instruction = input.instruction
        return (summary, reply.model)
    }

    enum TranscriptBody {
        case lines([String])
        case partNotes([String])
    }

    // MARK: The transcript as the prompt shows it

    /// Consecutive lines from one speaker, less than `gap` seconds apart, joined into one (up to
    /// `maxLength` characters): fewer timestamps and names to read, the same words.
    static func compact(_ transcript: [TranscriptSegment], gap: Double = 2, maxLength: Int = 400) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        for segment in transcript where !segment.isPartial {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if var last = result.last, last.displayName == segment.displayName, segment.start - last.end < gap,
                last.text.count + text.count < maxLength
            {
                last.text += " " + text
                last.end = max(last.end, segment.end)
                result[result.count - 1] = last
            } else {
                var segment = segment
                segment.text = text
                result.append(segment)
            }
        }
        return result
    }

    /// `[mm:ss] Name: text` lines, with a `── Slide 3 · Title ──` marker where each slide appeared.
    static func transcriptLines(_ input: Input) -> [String] {
        var lines: [String] = []
        var pending = input.slides.sorted { $0.start < $1.start }[...]
        func marker(_ slide: Slide) -> String {
            slide.repeats.map { "── Slide \($0) (shown again) ──" } ?? "── \(slide.label) ──"
        }
        for line in compact(input.transcript) {
            while let slide = pending.first, slide.start <= line.start {
                lines.append(marker(slide))
                pending = pending.dropFirst()
            }
            lines.append("[\(MeetingClock.text(line.start))] \(line.displayName): \(line.text)")
        }
        lines += pending.map(marker)
        return lines
    }

    /// Lines grouped into parts of at most `limit` characters (a longer line is a part on its own).
    static func split(_ lines: [String], limit: Int) -> [[String]] {
        var parts: [[String]] = []
        var current: [String] = []
        var size = 0
        for line in lines {
            if size + line.count + 1 > limit, !current.isEmpty {
                parts.append(current)
                current = []
                size = 0
            }
            current.append(line)
            size += line.count + 1
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    // MARK: Prompts

    static let system = """
        You write meeting notes from transcripts. Stay faithful to the transcript: never invent \
        facts, names, dates or numbers. Write in plain English; keep quotes in the language they \
        were spoken in. Speech recognition makes mistakes, so read through obvious mishearings.
        """

    /// "Wednesday, 2026-12-16", which lets the model turn "Friday" into a date.
    static func day(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEEE, yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func intro(_ input: Input) -> String {
        let named = input.title.map { " titled \"\($0)\"" } ?? ""
        let time = input.start.formatted(Date.FormatStyle(date: .omitted, time: .shortened, timeZone: input.timeZone))
        var text = """
            This is a \(MeetingNote.appName(input.app)) call\(named) on \(day(input.start, in: input.timeZone)) at \(time). \
            Transcript lines are "[mm:ss] Speaker: text". "Me" is the person taking these notes; "Them" is anyone \
            else who isn't named.
            """
        if !input.slides.isEmpty {
            text += " A line like \"── Slide 3 · Title ──\" marks when that shared slide appeared on screen."
        }
        return text
    }

    static func context(_ input: Input) -> [String] {
        var parts: [String] = []
        if !input.template.guidance.isEmpty {
            parts.append("About this kind of meeting (\(input.template.name)): \(input.template.guidance)")
        }
        parts += individualContext(input)
        let shown = input.slides.filter { $0.repeats == nil }
        if !shown.isEmpty {
            let list = shown.map { slide in
                let text = slide.text.split(whereSeparator: \.isNewline).joined(separator: " / ")
                let clipped = text.count > 400 ? String(text.prefix(400)) + "…" : text
                return "\(slide.label) (at \(MeetingClock.text(slide.start))): \(clipped.isEmpty ? "no text" : clipped)"
            }
            parts.append("Slides shown, with the text read from each:\n" + list.joined(separator: "\n"))
        }
        if !input.notes.isEmpty {
            let numbered = input.notes.enumerated().map { "\($0.offset + 1). \(MyNotes.stripped($0.element))" }
            parts.append("The note-taker's own notes from during the meeting, numbered:\n" + numbered.joined(separator: "\n"))
        }
        return parts
    }

    static func partPrompt(_ input: Input, part: [String], index: Int, of count: Int) -> [ChatMessage] {
        [
            .system(system),
            .user((["\(intro(input)) The transcript is long, so it comes in \(count) parts; this is part \(index + 1)."]
                + context(input)
                + [
                    "Transcript, part \(index + 1) of \(count):\n" + part.joined(separator: "\n"),
                    """
                    Write detailed notes on this part as Markdown bullets, and nothing else. Keep every decision, \
                    every task with its owner and any due date said, names, numbers, what was said while each slide \
                    was up (name the slide), and one or two short quotes. End every bullet with its time, like [12:34].
                    """,
                ]).joined(separator: "\n\n")),
        ]
    }

    /// The single-request prompt, with the whole transcript.
    static func prompt(_ input: Input) -> [ChatMessage] { prompt(input, body: .lines(transcriptLines(input))) }

    static func prompt(_ input: Input, body: TranscriptBody) -> [ChatMessage] {
        var parts = [intro(input)] + context(input)
        switch body {
        case .lines(let lines):
            parts.append("Transcript:\n" + lines.joined(separator: "\n"))
        case .partNotes(let notes):
            parts.append("The transcript was too long to include, so here are detailed notes on it, part by part:\n\n"
                + notes.joined(separator: "\n\n"))
        }
        if let instruction = input.instruction {
            if let previous = input.previous {
                parts.append("Here is the current summary:\n\n" + replyMarkdown(previous))
                parts.append("Rewrite it following this instruction from the note-taker: \"\(instruction)\". Take facts only from the transcript.")
            } else {
                parts.append("Follow this instruction from the note-taker: \"\(instruction)\".")
            }
        }
        parts.append("Reply with exactly this Markdown and nothing else:\n\n" + format(input))
        return [.system(system), .user(parts.joined(separator: "\n\n"))]
    }

    /// The reply format, with only the sections this meeting needs.
    static func format(_ input: Input) -> String {
        var sections = [
            "# Title\nA title of three to seven words.",
            "# Summary\nTwo to five sentences on what was discussed and concluded."
                + (input.slides.isEmpty ? "" : " Refer to slides by number where it helps, like \"see Slide 3\"."),
        ]
        if !input.notes.isEmpty {
            sections.append("""
                # Your notes
                For each numbered note above, a "## N" heading (N is its number), then bullets with what the meeting \
                said about it, each ending with its time like [12:34]. Don't repeat the note itself. Leave a note's \
                heading with no bullets if the meeting said nothing about it.
                """)
        }
        for section in input.template.sections {
            sections.append("# \(section.title)\n" + (section.description.isEmpty ? "- One point per line." : section.description))
        }
        sections.append("""
            # Decisions
            - One decision per line, ending with the time it was made, like [12:34]. Write "- None" if there were none.
            """)
        sections.append("""
            # Action items
            - Owner: task, ending with the time it came up, like [12:34]. Use a speaker's name, or "Me" or "Them" when no \
            name is clear. Only when a date or day was said, add (due YYYY-MM-DD) before the time; this meeting was on \
            \(day(input.start, in: input.timeZone)). Write "- None" if there were none.
            """)
        if input.slides.contains(where: { $0.repeats == nil }) {
            sections.append("""
                # Slides
                For each slide above, a "## Slide N" heading, then one to three bullets on what was said while it was up, \
                each ending with its time, and at most one key quote in the words spoken, as a line like: \
                > "the words" (Speaker, [12:34])
                """)
        }
        sections.append("""
            # Memories
            - Lasting facts worth remembering after this meeting: who does what, plans, dates, preferences. Not this \
            meeting's tasks. Write "- None" if there are none.
            """)
        return sections.joined(separator: "\n\n")
    }

    /// A summary written back in the reply format, for a rewrite.
    static func replyMarkdown(_ summary: MeetingSummary) -> String {
        var lines = ["# Title", summary.title, "", "# Summary", summary.summary]
        if !summary.notes.isEmpty {
            lines += ["", "# Your notes"]
            for (index, note) in summary.notes.enumerated() {
                lines.append("## \(index + 1)")
                lines += note.bullets.map { "- " + $0 }
            }
        }
        for section in summary.sections {
            lines += ["", "# \(section.title)"] + (section.lines.isEmpty ? ["- None"] : section.lines.map { "- " + $0 })
        }
        lines += ["", "# Decisions"] + (summary.decisions.isEmpty ? ["- None"] : summary.decisions.map { "- " + $0 })
        lines += ["", "# Action items"] + (summary.actionItems.isEmpty ? ["- None"] : summary.actionItems.map { item in
            "- " + (item.owner.map { "\($0): " } ?? "") + item.task + (item.due.map { " (due \($0))" } ?? "")
        })
        if !summary.slides.isEmpty {
            lines += ["", "# Slides"]
            for slide in summary.slides {
                lines.append("## Slide \(slide.number)")
                lines += slide.bullets.map { "- " + $0 }
                if let quote = slide.quote { lines.append("> " + quote) }
            }
        }
        lines += ["", "# Memories"] + (summary.memories.isEmpty ? ["- None"] : summary.memories.map { "- " + $0 })
        return lines.joined(separator: "\n")
    }

    // MARK: Reading the reply

    static func strippingFences(_ reply: String) -> String {
        reply.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The whole reply as the summary, without code fences; your notes still show, with nothing under them.
    static func unformatted(_ reply: String, input: Input) -> MeetingSummary {
        MeetingSummary(
            title: "", summary: strippingFences(reply), decisions: [], actionItems: [],
            notes: input.notes.map { ExpandedNote(line: $0, bullets: []) }, unformatted: true)
    }

    /// "# Summary" → ("Summary", 1). A heading is hashes and then a space, so "#1 risk is…" stays text.
    static func heading(_ line: String) -> (text: String, level: Int)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), let next = line.dropFirst(hashes).first, next == " " || next == "\t" else { return nil }
        return (line.dropFirst(hashes).trimmingCharacters(in: .whitespaces), hashes)
    }

    /// The number a subsection heading starts with: "## 2", "## 2. budget?", "## Note 2", "## Slide 3 · Budget".
    /// Nil for "## Budget for 2 teams", whose number isn't the note's.
    static func number(in heading: String) -> Int? {
        var text = Substring(heading.lowercased())
        for word in ["note", "slide", "#"] where text.hasPrefix(word) {
            text = text.dropFirst(word.count).drop { $0 == " " || $0 == "#" }
            break
        }
        let digits = text.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        let after = text.dropFirst(digits.count).first
        guard after == nil || !(after!.isLetter || after!.isNumber) else { return nil }
        return Int(digits)
    }

    /// The note a heading names by its text, when the model repeats your note instead of its number.
    static func note(named heading: String, in notes: [String]) -> Int? {
        let key = heading.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !key.isEmpty else { return nil }
        let stripped = notes.map { MyNotes.stripped($0).lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) }
        return (stripped.firstIndex(of: key) ?? stripped.firstIndex { !$0.isEmpty && (key.contains($0) || $0.contains(key)) })
            .map { $0 + 1 }
    }

    /// "- point" → "point"; "[ ] task" → "task".
    static func item(_ line: String) -> String {
        var text = line
        for marker in ["- ", "* ", "• "] where text.hasPrefix(marker) {
            text = String(text.dropFirst(marker.count))
            break
        }
        if text.hasPrefix("[ ] ") { text = String(text.dropFirst(4)) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    static func isNone(_ text: String) -> Bool {
        text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) == "none"
    }

    /// Reads the sections out of the model's reply. Nil if there's no summary.
    static func parse(_ reply: String, input: Input) -> MeetingSummary? {
        let templateSections = input.template.sections.map { $0.title.lowercased() }
        let known = Set(["title", "summary", "your notes", "notes", "decisions", "action items", "slides", "memories"] + templateSections)
        let numbered: Set<String> = ["your notes", "slides"]
        var sections: [String: [String]] = [:]
        var subsections: [String: [Int: [String]]] = [:]
        var current: String?
        var sub: Int?
        for rawLine in reply.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // Some models wrap the reply in a code fence, or leave a bare "#".
            if line.hasPrefix("```") || (!line.isEmpty && line.allSatisfy { $0 == "#" }) { continue }
            if let (text, level) = heading(line) {
                // "# Title: Release planning" carries its content on the heading line.
                let parts = text.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                let name = (parts.first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "*_")).lowercased()
                if known.contains(name) {
                    current = name == "notes" ? "your notes" : name
                    sub = nil
                    if parts.count == 2, !parts[1].isEmpty, let current { sections[current, default: []].append(parts[1]) }
                    continue
                }
                // A note's or slide's own heading: its number, else (for a note) its text. One that
                // names nothing gets number 0, which nothing reads, so its lines are dropped.
                if let current, numbered.contains(current), level >= 2 || number(in: text) != nil {
                    let found = number(in: text) ?? (current == "your notes" ? note(named: text, in: input.notes) : nil)
                    sub = found ?? 0
                    subsections[current, default: [:]][sub!, default: []] += []
                    continue
                }
                if level == 1 {  // An unknown section: its lines are dropped.
                    current = nil
                    sub = nil
                    continue
                }
                // A subheading inside a template's section ("## Alex" under "# Per person"): a label line.
                if current != nil, sub == nil {
                    sections[current!, default: []].append("**\(text.trimmingCharacters(in: CharacterSet(charactersIn: "*_ ")))**")
                    continue
                }
            }
            guard let current, !line.isEmpty else { continue }
            if let sub {
                subsections[current, default: [:]][sub, default: []].append(line)
            } else {
                sections[current, default: []].append(line)
            }
        }
        func items(_ lines: [String]?) -> [String] {
            (lines ?? []).map(item).filter { !$0.isEmpty && !isNone($0) }
        }
        let summary = (sections["summary"] ?? []).map(item).joined(separator: " ")
        guard !summary.isEmpty else { return nil }
        let title = (sections["title"]?.first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\"*_ "))

        let noteBullets = subsections["your notes"] ?? [:]
        let notes = input.notes.enumerated().map { index, line in
            ExpandedNote(line: line, bullets: items(noteBullets[index + 1]))
        }
        let shown = Set(input.slides.filter { $0.repeats == nil }.map(\.number))
        let slideLines = subsections["slides"] ?? [:]
        let slides = slideLines.keys.sorted().compactMap { number -> SlideSummary? in
            guard shown.contains(number), let lines = slideLines[number] else { return nil }
            let quote = lines.first { $0.hasPrefix(">") }
                .map { String($0.drop { $0 == ">" || $0 == " " }) }
                .flatMap { $0.isEmpty || isNone($0) ? nil : $0 }
            let bullets = items(lines.filter { !$0.hasPrefix(">") })
            guard !bullets.isEmpty || quote != nil else { return nil }
            return SlideSummary(number: number, bullets: bullets, quote: quote)
        }
        return MeetingSummary(
            title: title,
            summary: summary,
            decisions: items(sections["decisions"]),
            actionItems: items(sections["action items"]).map(ActionItem.init(text:)),
            notes: notes,
            sections: input.template.sections.map { SummarySection(title: $0.title, lines: items(sections[$0.title.lowercased()])) },
            slides: slides,
            memories: items(sections["memories"]))
    }
}

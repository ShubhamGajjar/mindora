import Foundation

/// A meeting note in the vault, in the format of PLAN.md Appendix B.
/// A slide showing, as the note renders it (M1.5).
public struct NoteSlide: Sendable, Equatable {
    public var number: Int
    public var start: Double
    public var title: String?
    /// The image as an embed target in the vault (vault-relative), when the note is in a vault.
    public var image: String?
    /// Set when this showing repeats an earlier slide.
    public var repeats: Int?

    public init(number: Int, start: Double, title: String? = nil, image: String? = nil, repeats: Int? = nil) {
        self.number = number
        self.start = start
        self.title = title
        self.image = image
        self.repeats = repeats
    }

    /// "Slide 3 · Quarterly budget".
    var label: String {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Slide \(number)" : "Slide \(number) · \(title)"
    }
}

public struct MeetingNote: Sendable {
    public var id: String
    public var app: String
    public var start: Date
    public var duration: TimeInterval
    public var transcript: [TranscriptSegment]
    public var summary: MeetingSummary?
    public var timeZone: TimeZone
    /// The calendar event's title, which names the note (M1.1).
    public var eventTitle: String?
    public var attendees: [String]
    /// The named people who spoke, linked above the transcript (M1.4).
    public var people: [String]
    /// Every slide showing, in time order (M1.5).
    public var slides: [NoteSlide]
    /// What goes under `## My notes` in a new note (an imported meeting's notes, M1.7).
    public var myNotes: String?
    /// Where an imported meeting came from, written as the `source` property.
    public var source: String?
    /// The mixed recording as an embed target in the vault, played at the top of the transcript.
    public var recording: String?
    /// The recurring meeting it belongs to (MQ3), written as `series`.
    public var series: String?
    /// The template its summary followed and how it was picked (MQ3): `template`, `template_reason`.
    public var template: String?
    public var templateReason: String?

    public init(
        id: String,
        app: String,
        start: Date,
        duration: TimeInterval,
        transcript: [TranscriptSegment],
        summary: MeetingSummary? = nil,
        timeZone: TimeZone = .current,
        eventTitle: String? = nil,
        attendees: [String] = [],
        people: [String] = [],
        slides: [NoteSlide] = []
    ) {
        self.slides = slides
        self.people = people
        self.eventTitle = eventTitle
        self.attendees = attendees
        self.id = id
        self.app = app
        self.start = start
        self.duration = duration
        self.transcript = transcript
        self.summary = summary
        self.timeZone = timeZone
    }

    /// A new meeting ID: "mtg_" plus a time-sortable code, like the plan's examples.
    public static func makeID(at date: Date = Date()) -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")  // Crockford base32
        var milliseconds = UInt64(max(0, date.timeIntervalSince1970 * 1_000))
        var time = ""
        for _ in 0..<10 {
            time.insert(alphabet[Int(milliseconds % 32)], at: time.startIndex)
            milliseconds /= 32
        }
        let random = (0..<4).map { _ in alphabet[Int.random(in: 0..<32)] }
        return "mtg_" + time + String(random)
    }

    /// Where the note lives inside the vault, e.g. `Mindora/Meetings/2026/12/2026-12-15 2304 Teams call.md`.
    /// The name stays fixed once written, so links to it keep working.
    public func relativePath(mainFolder: String = "Mindora") -> String {
        let parts = Calendar.dateParts(of: start, in: timeZone)
        let name = "\(parts.day) \(parts.time) \(Vault.safeFileName(placeholderTitle, limit: 80)).md"
        return "\(mainFolder)/Meetings/\(parts.year)/\(parts.month)/\(name)"
    }

    public var markdown: String {
        // Everything from outside is escaped (Q2): a marker line in it would break the note's regions.
        let notes = ManagedRegion.escapingMarkers(myNotes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let head = [frontMatter, "", MyNotes.heading, ""] + (notes.isEmpty ? [] : [notes, ""])
            + [ManagedRegion.wrap("summary", ManagedRegion.escapingMarkers(summaryBody)), ""]
        let slideRegion = slides.isEmpty ? [] : [ManagedRegion.wrap("slides", ManagedRegion.escapingMarkers(slidesBody)), ""]
        return (head + slideRegion + [ManagedRegion.wrap("transcript", ManagedRegion.escapingMarkers(transcriptBody)), ""]).joined(separator: "\n")
    }

    /// What Mindora calls a meeting until the summary gives it a title, like "Teams call".
    public var placeholderTitle: String { eventTitle ?? "\(Self.appName(app)) call" }

    /// The calendar event's title when there is one (it's what you called the meeting),
    /// otherwise the summary's, otherwise the placeholder.
    public var title: String {
        eventTitle ?? summary.map(\.title).flatMap { $0.isEmpty ? nil : $0 } ?? placeholderTitle
    }

    public var status: String { summary == nil ? "transcribed" : "summarized" }

    /// Obsidian properties (PLAN.md Appendix B). `start` is an Obsidian date-time in local
    /// time; the database keeps the exact instant.
    var frontMatter: String {
        var frontMatter = FrontMatter()
        frontMatter.set("type", .text("meeting"))
        frontMatter.set("id", .text(id))
        frontMatter.set("title", .text(title))
        frontMatter.set("start", .raw(Self.dateTime(start, in: timeZone)))
        frontMatter.set("duration", .text(MeetingClock.duration(duration)))
        frontMatter.set("app", .text(app))
        if !attendees.isEmpty {
            frontMatter.set("attendees", .list(attendees))
        }
        frontMatter.set("languages", .list(["en"]))
        frontMatter.set("audio", .text("mindora://meeting/\(id)"))
        frontMatter.set("status", .text(status))
        if let source { frontMatter.set("source", .text(source)) }
        if let series { frontMatter.set("series", .text(series)) }
        if let template { frontMatter.set("template", .text(template)) }
        if let templateReason { frontMatter.set("template_reason", .text(templateReason)) }
        return frontMatter.rendered()
    }

    /// `2026-12-15T10:30:00`, the format Obsidian's date-time properties use.
    static func dateTime(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.string(from: date)
    }

    /// The summary region's body: the summary, or a placeholder until there is one.
    public var summaryBody: String {
        guard let summary else {
            return """
                ## Summary
                _No summary yet. Start Ollama or LM Studio, then choose Summarize Again in Mindora's menu._
                """
        }
        // A reply without the format, or a summary imported from another app: as written.
        if summary.unformatted { return "## Summary\n" + linkTimestamps(summary.summary) }
        var lines = ["## Summary", linkTimestamps(summary.summary)]
        if !summary.notes.isEmpty {
            lines += ["", "## Your notes"]
            for note in summary.notes {
                // Your words exactly; the model's details nest under them.
                lines.append("- " + MyNotes.stripped(note.line))
                lines += note.bullets.map { "\t- " + linkTimestamps($0) }
            }
        }
        for section in summary.sections {
            lines += ["", "## \(section.title)"] + (section.lines.isEmpty ? ["- None"] : section.lines.map { "- " + linkTimestamps($0) })
        }
        lines += ["", "## Decisions"] + (summary.decisions.isEmpty ? ["- None"] : summary.decisions.map { "- " + linkTimestamps($0) })
        lines += ["", "## Action items"] + (summary.actionItems.isEmpty ? ["- None"] : summary.actionItems.map(actionLine))
        if !summary.unverified.isEmpty {
            // MQ4: shown apart, never dropped, with what couldn't be found near the moment cited.
            lines += ["", "## Not found in the transcript", "_Names, numbers or dates Mindora couldn't find near the moment each cites. Check them in the transcript._"]
            lines += summary.unverified.map { point in
                "- " + linkTimestamps(point.text) + " _(\(point.section); not found: \(point.missing.joined(separator: ", ")))_"
            }
        }
        return lines.joined(separator: "\n")
    }

    /// An Obsidian Tasks line (`- [x]` once ticked off): `- [ ] Alex Chen: share the plan ([31:05](…)) 📅 2026-12-19`. The
    /// date goes last, where the Tasks plugin reads it.
    func actionLine(_ item: ActionItem) -> String {
        let owner = item.owner.map { "\($0): " } ?? ""
        return (item.done ? "- [x] " : "- [ ] ") + owner + linkTimestamps(item.task) + (item.due.map { " 📅 \($0)" } ?? "")
    }

    /// The slides region's body: each slide once, with its image, when it was first shown
    /// (a link into the recording) and when it came back.
    public var slidesBody: String {
        var lines = ["## Slides"]
        for slide in slides where slide.repeats == nil {
            let again = slides.filter { $0.repeats == slide.number }.map { "[\(MeetingClock.text($0.start))]" }
            lines += ["", linkTimestamps("### \(slide.label) · [\(MeetingClock.text(slide.start))]")]
            if let image = slide.image { lines.append("![[\(image)]]") }
            if !again.isEmpty { lines.append(linkTimestamps("_Shown again at \(again.joined(separator: ", "))._")) }
            // What was said about it: the summary's notes on this slide and its repeats.
            if let discussed = summary?.slides.first(where: { $0.number == slide.number }) {
                lines += discussed.bullets.map { "- " + linkTimestamps($0) }
                if let quote = discussed.quote, !quote.isEmpty { lines.append("> " + linkTimestamps(quote)) }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// The transcript as a plain code block, one `Me · 00:02: …` line each: easy to scan and
    /// copy, and no Markdown in what people said gets rendered.
    public var transcriptBody: String {
        // Obsidian plays an embedded .m4a inline; it sits outside the code block below.
        let player = recording.map { ["![[\($0)]]", ""] } ?? []
        guard !transcript.isEmpty else { return (["## Transcript"] + player + ["_Nothing was transcribed._"]).joined(separator: "\n") }
        // A marker where each slide appeared, so the discussion of a slide sits under it.
        var lines: [String] = []
        var pending = slides[...]
        for line in transcript {
            while let slide = pending.first, slide.start <= line.start {
                lines.append("── \(slide.label) ──")
                pending = pending.dropFirst()
            }
            lines.append("\(line.displayName) · \(MeetingClock.text(line.start)): \(line.text)")
        }
        lines += pending.map { "── \($0.label) ──" }
        // A fence longer than any run of backticks in the text, so nobody's words can close it.
        var longest = 0
        for line in lines {
            var run = 0
            for character in line {
                run = character == "`" ? run + 1 : 0
                longest = max(longest, run)
            }
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        // Links can't work inside the code block, so the people who spoke are linked above it.
        let speakers = people.isEmpty ? [] : ["Speakers: " + people.map(PeopleNotes.link(to:)).joined(separator: ", "), ""]
        return (["## Transcript"] + player + speakers + [fence] + lines + [fence]).joined(separator: "\n")
    }

    /// Turns "[mm:ss]" or "[h:mm:ss]" into a link that opens the meeting at that moment.
    public func linkTimestamps(_ text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") {
            let inside = rest[rest.index(after: open)..<close]
            result += rest[..<open]
            // "[10:52, 11:15]": several times in one bracket, each linked.
            let stamps = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let links = stamps.compactMap { stamp in Self.seconds(Substring(stamp)).map { "[\(stamp)](mindora://meeting/\(id)?t=\($0))" } }
            if !stamps.isEmpty, links.count == stamps.count {
                result += "(" + links.joined(separator: ", ") + ")"
            } else {
                result += rest[open...close]
            }
            rest = rest[rest.index(after: close)...]
        }
        return result + rest
    }

    static func seconds(_ stamp: Substring) -> Int? {
        let fields = stamp.split(separator: ":")
        // The first field may be one to three digits ("1:02:05", "125:30"); the rest exactly two.
        guard (2...3).contains(fields.count), (1...3).contains(fields[0].count), fields.dropFirst().allSatisfy({ $0.count == 2 }) else {
            return nil
        }
        let numbers = fields.compactMap { Int($0) }
        guard numbers.count == fields.count, numbers.dropFirst().allSatisfy({ $0 < 60 }) else { return nil }
        return numbers.reduce(0) { $0 * 60 + $1 }
    }

    public static func appName(_ app: String) -> String {
        switch app.lowercased() {
        case "teams": "Teams"
        case "zoom": "Zoom"
        case "meet": "Meet"
        case "facetime": "FaceTime"
        case "browser": "Browser"
        default: app.prefix(1).uppercased() + app.dropFirst()
        }
    }
}

extension Calendar {
    /// Zero-padded date parts for file names: "2026", "12", "2026-12-15", "2304".
    static func dateParts(of date: Date, in timeZone: TimeZone) -> (year: String, month: String, day: String, time: String) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let year = String(format: "%04d", c.year ?? 0)
        let month = String(format: "%02d", c.month ?? 0)
        let day = "\(year)-\(month)-" + String(format: "%02d", c.day ?? 0)
        return (year, month, day, String(format: "%02d%02d", c.hour ?? 0, c.minute ?? 0))
    }
}

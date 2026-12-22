import Foundation

/// What the summarizer extracts from a transcript. Stored as JSON with the meeting; every
/// field after `decisions` arrived in M1.6, so older rows decode with them empty.
public struct MeetingSummary: Codable, Sendable, Equatable {
    public var title: String
    public var summary: String
    public var decisions: [String]
    public var actionItems: [ActionItem]
    /// Your `## My notes` lines with what the meeting added to each.
    public var notes: [ExpandedNote]
    /// The template's extra sections, in its order.
    public var sections: [SummarySection]
    /// What was said about each slide.
    public var slides: [SlideSummary]
    /// Lasting facts proposed for the memory system.
    public var memories: [String]
    /// The template it followed.
    public var template: String?
    /// The instruction it was rewritten with, if any.
    public var instruction: String?
    /// The model's reply ignored the format and is kept whole as `summary`.
    public var unformatted: Bool
    /// Points whose names, numbers or dates couldn't be found near the moment they cite (MQ4),
    /// shown under "Not found in the transcript" instead of their section.
    public var unverified: [UnverifiedPoint] = []

    public init(
        title: String, summary: String, decisions: [String], actionItems: [ActionItem], notes: [ExpandedNote] = [],
        sections: [SummarySection] = [], slides: [SlideSummary] = [], memories: [String] = [], template: String? = nil,
        instruction: String? = nil, unformatted: Bool = false
    ) {
        self.unformatted = unformatted
        self.title = title
        self.summary = summary
        self.decisions = decisions
        self.actionItems = actionItems
        self.notes = notes
        self.sections = sections
        self.slides = slides
        self.memories = memories
        self.template = template
        self.instruction = instruction
    }

    enum CodingKeys: String, CodingKey {
        case title, summary, decisions, actionItems, notes, sections, slides, memories, template, instruction, unformatted
        case unverified
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        decisions = try c.decodeIfPresent([String].self, forKey: .decisions) ?? []
        // Before M1.6 action items were "Owner: task [12:34]" strings.
        if let items = try? c.decodeIfPresent([ActionItem].self, forKey: .actionItems) {
            actionItems = items
        } else {
            actionItems = (try c.decodeIfPresent([String].self, forKey: .actionItems) ?? []).map(ActionItem.init(text:))
        }
        notes = try c.decodeIfPresent([ExpandedNote].self, forKey: .notes) ?? []
        sections = try c.decodeIfPresent([SummarySection].self, forKey: .sections) ?? []
        slides = try c.decodeIfPresent([SlideSummary].self, forKey: .slides) ?? []
        memories = try c.decodeIfPresent([String].self, forKey: .memories) ?? []
        template = try c.decodeIfPresent(String.self, forKey: .template)
        instruction = try c.decodeIfPresent(String.self, forKey: .instruction)
        unformatted = try c.decodeIfPresent(Bool.self, forKey: .unformatted) ?? false
        unverified = (try? c.decodeIfPresent([UnverifiedPoint].self, forKey: .unverified)) ?? []
    }
}

/// A task from the meeting: who, what (with the `[mm:ss]` it came up at) and, when one was said, by when.
public struct ActionItem: Codable, Sendable, Equatable, ExpressibleByStringLiteral {
    public var owner: String?
    public var task: String
    /// `YYYY-MM-DD`.
    public var due: String?
    /// Ticked off (in the main window); the note renders it as `- [x]`. Older rows decode as not done.
    public var done: Bool

    public init(owner: String?, task: String, due: String? = nil, done: Bool = false) {
        self.owner = owner
        self.task = task
        self.due = due
        self.done = done
    }

    enum CodingKeys: String, CodingKey { case owner, task, due, done }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        task = try c.decodeIfPresent(String.self, forKey: .task) ?? ""
        due = try c.decodeIfPresent(String.self, forKey: .due)
        done = (try? c.decodeIfPresent(Bool.self, forKey: .done)) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(owner, forKey: .owner)
        try c.encode(task, forKey: .task)
        try c.encodeIfPresent(due, forKey: .due)
        if done { try c.encode(true, forKey: .done) }
    }

    public init(stringLiteral value: String) { self.init(text: value) }

    /// Reads "Owner: task (due 2026-12-19) [12:34]", the way the model writes one. The owner is
    /// the text before the first colon when that's short and isn't a timestamp; a due date is
    /// `(due YYYY-MM-DD)`, `due YYYY-MM-DD` or `📅 YYYY-MM-DD`.
    public init(text: String) {
        var rest = text.trimmingCharacters(in: .whitespaces)
        var due: String?
        let patterns = [#"\(\s*due:?\s*(\d{4}-\d{2}-\d{2})\s*\)"#, #"📅\s*(\d{4}-\d{2}-\d{2})"#, #"\bdue:?\s+(\d{4}-\d{2}-\d{2})"#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            let range = NSRange(rest.startIndex..., in: rest)
            if let match = regex.firstMatch(in: rest, range: range), let date = Range(match.range(at: 1), in: rest),
                let whole = Range(match.range, in: rest)
            {
                due = Self.validDate(String(rest[date]))
                rest.removeSubrange(whole)
                break
            }
        }
        rest = rest.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
        var owner: String?
        if let colon = rest.firstIndex(of: ":") {
            let head = rest[..<colon].trimmingCharacters(in: .whitespaces)
            // "[12:34] …" or "Note: at 10:30" aren't owners; names are short and have no digits.
            if !head.isEmpty, head.count <= 40, !head.contains("["), !head.contains(where: \.isNumber),
                head.split(separator: " ").count <= 4
            {
                owner = head
                rest = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        self.init(owner: owner, task: rest, due: due)
    }

    /// The date if it's a real calendar date.
    static func validDate(_ text: String) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
        return text
    }
}

/// One of your note lines, word for word, with the meeting's details under it.
public struct ExpandedNote: Codable, Sendable, Equatable {
    public var line: String
    public var bullets: [String]

    public init(line: String, bullets: [String]) {
        self.line = line
        self.bullets = bullets
    }
}

/// A template's section, as the model filled it.
public struct SummarySection: Codable, Sendable, Equatable {
    public var title: String
    public var lines: [String]

    public init(title: String, lines: [String]) {
        self.title = title
        self.lines = lines
    }
}

/// What was said while a slide was up.
public struct SlideSummary: Codable, Sendable, Equatable {
    public var number: Int
    public var bullets: [String]
    /// `"words" (Speaker, [mm:ss])`.
    public var quote: String?

    public init(number: Int, bullets: [String], quote: String? = nil) {
        self.number = number
        self.bullets = bullets
        self.quote = quote
    }
}

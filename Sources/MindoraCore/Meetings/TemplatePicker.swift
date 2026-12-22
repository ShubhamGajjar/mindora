import Foundation

/// How a meeting's template was picked (MQ3), written as the note's `template_reason` and counted.
public enum TemplateReason: String, Codable, Sendable, CaseIterable {
    /// You asked for it (Rewrite, the API).
    case asked
    /// The template you last chose for this series.
    case binding
    /// A template whose `series` names this series.
    case series
    /// A template whose `people` are in the meeting.
    case person
    /// `meetings.template`, when it isn't Automatic.
    case setting
    /// A word in the title (`match`).
    case title
    /// The fast local model picked among the types.
    case classifier
    /// Nothing else answered.
    case general

    public var label: String {
        switch self {
        case .asked: "asked for"
        case .binding: "chosen for this series"
        case .series: "the series' template"
        case .person: "for the people in it"
        case .setting: "your default"
        case .title: "the title"
        case .classifier: "picked by the local model"
        case .general: "nothing more specific"
        }
    }
}

extension MeetingTemplate {
    /// MQ3's keys, read leniently: one that doesn't read is left at its default.
    mutating func readIndividualKeys(_ frontMatter: FrontMatter) {
        func list(_ key: String) -> [String] {
            switch frontMatter.value(key) {
            case .list(let items): items
            case .text(let item) where !item.isEmpty: item.split(separator: ",").map(String.init)
            default: []
            }
        }
        series = frontMatter.text("series").map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        people = list("people").map(Self.personName).filter { !$0.isEmpty }
        when = frontMatter.text("when").flatMap { PeopleMatch(rawValue: $0.lowercased()) } ?? .only
        language = frontMatter.text("language").map { $0.lowercased() }.flatMap { MindoraConfig.Meetings.languages.contains($0) ? $0 : nil }
        words = list("words").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        carry = frontMatter.text("carry")?.lowercased() == "open"
        previous = frontMatter.text("previous").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { min(max($0, 0), 3) } ?? 0
    }

    /// "[[Priya Sharma]]", "[[People/Priya Sharma|Priya]]" or "Priya Sharma" → "Priya Sharma".
    static func personName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("[["), name.hasSuffix("]]") {
            name = String(name.dropFirst(2).dropLast(2))
            // The link's target names the note; its text after "|" may be a nickname.
            name = String(name.split(separator: "|").first ?? Substring(name))
            name = String(name.split(separator: "/").last ?? Substring(name))
        }
        return name.trimmingCharacters(in: .whitespaces)
    }

    /// The section that carried items go into, when a template with `carry` doesn't declare one.
    public static let followUpsSection = Section(
        title: "Follow-ups",
        description: """
            For each numbered open item from earlier meetings above, one line: the item, then "done", "still open" (and why) \
            or "dropped", ending with the time it came up in this meeting, like [12:34]. Write "not discussed" for an item \
            that didn't come up. Write "- None" if there were no open items.
            """)
}

/// Picks a meeting's template (MQ3), most specific first. The first rule that answers wins:
/// 1. the template asked for; 2. the series' binding (the template you last chose for it); 3. a
/// template whose `series` names the series; 4. one whose `people` are the other attendees exactly
/// (`when: only`), then one whose people attend (`when: present`); 5. `meetings.template` when it
/// isn't Automatic; 6. title words; 7. the fast local model, given at least 3 minutes of transcript;
/// 8. General.
public enum TemplatePicker {
    public struct Meeting: Sendable, Equatable {
        public var title: String?
        /// The series' name, when the meeting belongs to one.
        public var series: String?
        /// The template bound to the series (you chose it in a Rewrite), by name.
        public var binding: String?
        /// The other people in the meeting: attendees, else the named speakers.
        public var people: [String]

        public init(title: String? = nil, series: String? = nil, binding: String? = nil, people: [String] = []) {
            self.title = title
            self.series = series
            self.binding = binding
            self.people = people
        }
    }

    public typealias Classifier = @Sendable ([MeetingTemplate]) async -> MeetingTemplate?

    /// The template and why, without the model (rules 1–6 and 8).
    public static func choose(
        asked: String?, defaultName: String, meeting: Meeting, among templates: [MeetingTemplate]
    ) -> (template: MeetingTemplate, reason: TemplateReason) {
        if let match = rules(asked: asked, defaultName: defaultName, meeting: meeting, among: templates) { return match }
        return (templates.first { $0.key == MeetingTemplate.key("General") } ?? MeetingTemplate.general, .general)
    }

    /// The same, with the fast local model as rule 7 when there are at least three minutes of
    /// transcript: it sees the type templates' names and guidance and the first five minutes.
    public static func choose(
        asked: String?, defaultName: String, meeting: Meeting, among templates: [MeetingTemplate], transcript: [TranscriptSegment],
        classify: Classifier?
    ) async -> (template: MeetingTemplate, reason: TemplateReason) {
        if let match = rules(asked: asked, defaultName: defaultName, meeting: meeting, among: templates) { return match }
        let spoken = transcript.filter { !$0.isPartial }.map(\.end).max() ?? 0
        if let classify, spoken >= 180 {
            let types = templates.filter { $0.series == nil && $0.people.isEmpty && $0.key != MeetingTemplate.key("General") }
            if !types.isEmpty, let picked = await classify(types), types.contains(where: { $0.key == picked.key }) {
                return (picked, .classifier)
            }
        }
        return choose(asked: nil, defaultName: "auto", meeting: Meeting(), among: templates)
    }

    static func rules(asked: String?, defaultName: String, meeting: Meeting, among templates: [MeetingTemplate]) -> (MeetingTemplate, TemplateReason)? {
        func named(_ name: String?) -> MeetingTemplate? {
            guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return templates.first { $0.key == MeetingTemplate.key(name) }
        }
        if let template = named(asked) { return (template, .asked) }
        if let template = named(meeting.binding) { return (template, .binding) }
        if let series = meeting.series.map(SeriesKey.normalizedTitle), !series.isEmpty,
            let template = templates.first(where: { $0.series.map(SeriesKey.normalizedTitle) == series })
        {
            return (template, .series)
        }
        // A template for a series is that series' (rule 3), even when it also lists people.
        let others = Set(meeting.people.map(personKey).filter { !$0.isEmpty })
        let personal = templates.filter { $0.series == nil && !$0.people.isEmpty }
        if !others.isEmpty {
            if let template = personal.first(where: { $0.when == .only && Set($0.people.map(personKey)) == others }) {
                return (template, .person)
            }
            if let template = personal.first(where: { template in
                template.when == .present && template.people.contains { person in others.contains(personKey(person)) }
            }) {
                return (template, .person)
            }
        }
        if MeetingTemplate.key(defaultName) != "auto", let template = named(defaultName) { return (template, .setting) }
        if let title = meeting.title?.lowercased(), !title.isEmpty {
            for template in templates where template.match.contains(where: { MeetingTemplate.matches($0, in: title) }) {
                return (template, .title)
            }
        }
        return nil
    }

    /// A person's name as compared: lowercased, spaces collapsed.
    static func personKey(_ name: String) -> String {
        MeetingTemplate.personName(name).lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: Rule 7

    /// The one request rule 7 sends: the type templates' names and guidance and the first five
    /// minutes, thinking off, never leaving the Mac. The answer is a template's name.
    public static func classifierRequest(_ templates: [MeetingTemplate], transcript: [TranscriptSegment], title: String?) -> ChatRequest {
        let options = templates.map { template in
            "- \(template.name): " + (template.guidance.isEmpty ? "(no description)" : String(template.guidance.prefix(240)))
        }.joined(separator: "\n")
        let opening = MeetingSummarizer.compact(transcript.filter { $0.start < 300 })
            .map { "[\(MeetingClock.text($0.start))] \($0.displayName): \($0.text)" }
        let excerpt = String(opening.joined(separator: "\n").prefix(6_000))
        return ChatRequest(
            messages: [
                .system(
                    """
                    You pick the kind of meeting from its opening minutes. Reply with exactly one name from the list, or \
                    "General" when none fits. Reply with the name only.
                    """),
                .user("Kinds:\n\(options)\n- General: anything else\n\n" + (title.map { "Title: \($0)\n\n" } ?? "") + "Opening minutes:\n\(excerpt)"),
            ],
            purpose: .summary, privacy: .local, maxTokens: 24, thinking: false)
    }

    /// The template the model named, if it named one of them.
    public static func template(named reply: String, among templates: [MeetingTemplate]) -> MeetingTemplate? {
        let answer = reply.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: CharacterSet(charactersIn: " \"'*.-`")) ?? ""
        let key = MeetingTemplate.key(answer)
        return templates.first { $0.key == key } ?? templates.first { !key.isEmpty && key.hasPrefix($0.key) }
    }
}

/// How meetings are grouped into a series (MQ3): a recurring calendar event's own identifier, else
/// the title without dates, numbers or "(rescheduled)", with the people in it.
public enum SeriesKey {
    /// "cal:<id>" for a recurring event; "title:platform sync|priya sharma,ravi kumar" otherwise.
    /// Nil for a meeting without a title of its own: an untitled call isn't a series.
    public static func make(eventID: String?, recurring: Bool, title: String?, attendees: [String]) -> String? {
        if recurring, let eventID, !eventID.isEmpty { return "cal:" + eventID }
        guard let title, !normalizedTitle(title).isEmpty else { return nil }
        let people = attendees.map(TemplatePicker.personKey).filter { !$0.isEmpty }.sorted()
        return "title:" + normalizedTitle(title) + "|" + people.joined(separator: ",")
    }

    /// "Platform Sync (rescheduled) – 16 Dec #42" → "platform sync".
    public static func normalizedTitle(_ title: String) -> String {
        var text = title.lowercased()
        for noise in ["(rescheduled)", "rescheduled", "(updated)", "(moved)", "(canceled)", "(cancelled)", "fw:", "fwd:", "re:"] {
            text = text.replacingOccurrences(of: noise, with: " ")
        }
        // Dates and numbers: "16 dec", "2026-12-16", "#42", "week 3".
        text = text.replacingOccurrences(of: #"\b\d{4}-\d{2}-\d{2}\b"#, with: " ", options: .regularExpression)
        let months = "jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec|january|february|march|april|june|july|august|september|october|november|december"
        text = text.replacingOccurrences(of: #"\b\d{1,2}(st|nd|rd|th)?\s+(\#(months))\b"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\b(\#(months))\s+\d{1,2}(st|nd|rd|th)?\b"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[#№]?\d+"#, with: " ", options: .regularExpression)
        let words = text.split { !$0.isLetter && !$0.isNumber && $0 != ":" && $0 != "&" }
        return words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " :-–&"))
    }
}

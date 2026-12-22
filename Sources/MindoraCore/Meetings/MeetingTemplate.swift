import Foundation

/// How a kind of meeting is summarized (M1.6): guidance for the model and the extra sections
/// it fills. Written as Markdown, built in or in the vault's `<main folder>/Templates/Meeting/`:
///
///     ---
///     name: Standup
///     match: [standup, stand-up]
///     ---
///     Guidance for the model.
///
///     ## Per person
///     What goes in this section.
public struct MeetingTemplate: Sendable, Equatable, Codable {
    public struct Section: Sendable, Equatable, Codable {
        public var title: String
        public var description: String
    }

    public enum Source: String, Sendable, Codable {
        case builtIn
        case vault
    }

    public var name: String
    /// Words that pick the template when the meeting's title contains one.
    public var match: [String]
    public var guidance: String
    public var sections: [Section]
    public var source: Source
    /// The file it was read from, for one in the vault.
    public var path: String?
    /// MQ3, templates for individuals (all optional in the front matter; old templates work unchanged):
    /// the recurring meeting it's for, as each of its notes names it in `series`.
    public var series: String? = nil
    /// The people it's for, by name (`[[Priya Sharma]]` or `Priya Sharma`), with `when`.
    public var people: [String] = []
    public var when: PeopleMatch = .only
    /// The recognizer language for the series: "en", "hi", "gu" or "auto".
    public var language: String? = nil
    /// Always in the series' word list (MQ2).
    public var words: [String] = []
    /// `carry: open`: open action items from earlier meetings go into Follow-ups.
    public var carry = false
    /// `previous: N`: the last N meetings' Summary and Decisions, shortened, as context.
    public var previous = 0

    /// Whether `people` must be everyone else in the meeting, or just there.
    public enum PeopleMatch: String, Sendable, Codable {
        /// The meeting is with just these people and you (a 1:1, a fixed group).
        case only
        /// Any meeting they attend.
        case present
    }

    public init(name: String, match: [String] = [], guidance: String = "", sections: [Section] = [], source: Source = .builtIn, path: String? = nil) {
        self.name = name
        self.match = match
        self.guidance = guidance
        self.sections = sections
        self.source = source
        self.path = path
    }

    enum CodingKeys: String, CodingKey {
        case name, match, guidance, sections, source, path, series, people, when, language, words, carry, previous
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        match = try c.decodeIfPresent([String].self, forKey: .match) ?? []
        guidance = try c.decodeIfPresent(String.self, forKey: .guidance) ?? ""
        sections = try c.decodeIfPresent([Section].self, forKey: .sections) ?? []
        source = (try? c.decodeIfPresent(Source.self, forKey: .source)) ?? .vault
        path = try c.decodeIfPresent(String.self, forKey: .path)
        series = try? c.decodeIfPresent(String.self, forKey: .series)
        people = (try? c.decodeIfPresent([String].self, forKey: .people)) ?? []
        when = (try? c.decodeIfPresent(PeopleMatch.self, forKey: .when)) ?? .only
        language = try? c.decodeIfPresent(String.self, forKey: .language)
        words = (try? c.decodeIfPresent([String].self, forKey: .words)) ?? []
        carry = (try? c.decodeIfPresent(Bool.self, forKey: .carry)) ?? false
        previous = (try? c.decodeIfPresent(Int.self, forKey: .previous)) ?? 0
    }

    /// The name as a key: "1:1" and "1:1 " match, as do "Client call" and "client call".
    public var key: String { Self.key(name) }

    static func key(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// The sections Mindora always asks for, which a template can't also declare.
    static let reserved: Set<String> = ["title", "summary", "your notes", "decisions", "action items", "slides", "memories"]

    /// Reads a template file. Nil when it has no name: neither in its front matter nor `fallbackName` (the file's name).
    public static func parse(_ text: String, fallbackName: String? = nil, source: Source = .vault, path: String? = nil) -> MeetingTemplate? {
        let frontMatter = FrontMatter.read(text)
        var name = frontMatter?.text("name") ?? fallbackName ?? ""
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let match: [String] = switch frontMatter?.value("match") {
        case .list(let items): items
        case .text(let item) where !item.isEmpty: item.split(separator: ",").map(String.init)
        default: []
        }
        var guidance: [String] = []
        var sections: [Section] = []
        for line in body(of: text).components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") {
                let title = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                if !title.isEmpty, !reserved.contains(title.lowercased()) {
                    sections.append(Section(title: title, description: ""))
                } else {
                    sections.append(Section(title: "", description: ""))  // Its text is dropped.
                }
            } else if sections.isEmpty {
                guidance.append(line)
            } else {
                let description = sections[sections.count - 1].description
                sections[sections.count - 1].description = description.isEmpty ? trimmed : description + "\n" + trimmed
            }
        }
        var template = MeetingTemplate(
            name: name,
            match: match.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty },
            guidance: guidance.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
            sections: sections.compactMap { section in
                section.title.isEmpty ? nil
                    : Section(title: section.title, description: section.description.trimmingCharacters(in: .whitespacesAndNewlines))
            },
            source: source, path: path)
        if let frontMatter { template.readIndividualKeys(frontMatter) }
        return template
    }

    /// The text after the front matter.
    static func body(of text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
            let close = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else { return text }
        return lines[(close + 1)...].joined(separator: "\n")
    }

    /// Templates in the vault's folder: every `.md` file, named by its front matter or file name.
    public static func load(from folder: URL) -> [MeetingTemplate] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { file in
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
                return parse(text, fallbackName: file.deletingPathExtension().lastPathComponent, source: .vault, path: file.path)
            }
    }

    /// The built-in templates with the vault's on top: one with a built-in's name replaces it.
    public static func all(vaultTemplates: [MeetingTemplate]) -> [MeetingTemplate] {
        var result = builtIn
        for template in vaultTemplates {
            if let index = result.firstIndex(where: { $0.key == template.key }) {
                result[index] = template
            } else if !result.contains(where: { $0.key == template.key }) {
                result.append(template)
            }
        }
        return result
    }

    /// The template to use: the one asked for, else the default unless it's "auto", else the
    /// first whose `match` word is in the title, else General.
    public static func choose(asked: String?, defaultName: String, title: String?, among templates: [MeetingTemplate]) -> MeetingTemplate {
        func named(_ name: String?) -> MeetingTemplate? {
            guard let name, !name.isEmpty else { return nil }
            return templates.first { $0.key == key(name) }
        }
        if let template = named(asked) { return template }
        if key(defaultName) != "auto", let template = named(defaultName) { return template }
        if let title = title?.lowercased(), !title.isEmpty {
            for template in templates where template.match.contains(where: { matches($0, in: title) }) {
                return template
            }
        }
        return named("General") ?? general
    }

    public static let general = MeetingTemplate(name: "General")

    /// Whether a match word or phrase is in a (lowercased) title as a whole: "standup" in
    /// "Standup: Platform", but not "class" in "Classified", nor "1:1" in "11:15".
    static func matches(_ word: String, in title: String) -> Bool {
        let word = word.lowercased()
        guard !word.isEmpty else { return false }
        if word.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return title.split { !$0.isLetter && !$0.isNumber }.contains { $0 == word }
        }
        // Phrases and words with symbols: anywhere, as long as no letter or digit touches either end.
        var from = title.startIndex
        while let range = title.range(of: word, range: from..<title.endIndex) {
            let before = range.lowerBound == title.startIndex ? nil : title[title.index(before: range.lowerBound)]
            let after = range.upperBound == title.endIndex ? nil : title[range.upperBound]
            let touches: (Character?) -> Bool = { $0.map { $0.isLetter || $0.isNumber } ?? false }
            if !touches(before), !touches(after) { return true }
            from = title.index(after: range.lowerBound)
        }
        return false
    }

    /// General, 1:1, Standup, Client call, Interview and Lecture.
    public static let builtIn: [MeetingTemplate] = [general] + [
        """
        ---
        name: "1:1"
        match: ["1:1", "1-1", "1on1", "one on one", "one-on-one"]
        ---
        A one-on-one conversation. Capture what each person raised, feedback given in either direction, \
        and anything about goals, growth or concerns. Keep a warm, factual tone.

        ## Topics
        One line per topic raised, with who raised it.

        ## Feedback
        Feedback given in either direction, attributed. Write "- None" if there was none.
        """,
        """
        ---
        name: Standup
        match: [standup, stand-up, "daily scrum", scrum, daily]
        ---
        A short status meeting. Keep the summary to two sentences and focus on progress and blockers.

        ## Per person
        One line per person: what they finished, what's next, and any blocker.

        ## Blockers
        Each blocker and who can unblock it. Write "- None" if there were none.
        """,
        """
        ---
        name: Client call
        match: [client, customer, demo, sales, prospect, discovery, kickoff]
        ---
        A call with a client or customer. Capture what they need, what was promised to them, and any risk to the relationship.

        ## Client needs
        What the client asked for or cares about, in their terms.

        ## Commitments
        What was promised to the client, by whom and by when.

        ## Risks
        Concerns, objections or risks raised. Write "- None" if there were none.
        """,
        """
        ---
        name: Interview
        match: [interview, screening, candidate, "phone screen", hiring]
        ---
        A job interview. Stay factual: record what the candidate said and did, not a verdict.

        ## Candidate background
        Experience and skills the candidate described.

        ## Questions and answers
        One line per question asked, with the gist of the answer.

        ## Follow-ups
        Open questions or things to check. Write "- None" if there were none.
        """,
        """
        ---
        name: Lecture
        match: [lecture, class, seminar, webinar, course, talk, lesson, workshop]
        ---
        A lecture or talk. Summarize what was taught so it can be studied later; decisions and action items are often none.

        ## Key concepts
        One line per concept, with a short explanation.

        ## Questions
        Questions asked by the audience and the answers given. Write "- None" if there were none.
        """,
    ].compactMap { parse($0, source: .builtIn) }
}

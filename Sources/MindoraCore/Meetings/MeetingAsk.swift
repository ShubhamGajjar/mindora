import Foundation

/// Answers a question from your meetings with numbered sources (M1.7): finds the meetings
/// that talk about it, gives a local model their summaries and the transcript around each match,
/// and lists the sources it cited with links to the moment.
public enum MeetingAsk {
    /// One excerpt the model may cite as `[number]`.
    public struct Source: Sendable, Equatable {
        public var number: Int
        public var meetingID: String
        public var title: String
        public var start: Date
        /// Seconds into the meeting where the excerpt starts.
        public var at: Double
        public var text: String

        public var link: String { "mindora://meeting/\(meetingID)?t=\(Int(at))" }
    }

    public struct Answer: Sendable, Equatable {
        public var text: String
        /// Only the sources the answer cites, in number order.
        public var sources: [Source]
        public var model: String?

        /// The answer, then "Sources:" with each cited one's meeting, moment and link.
        public func rendered(timeZone: TimeZone = .current) -> String {
            guard !sources.isEmpty else { return text }
            let lines = sources.map { source in
                "[\(source.number)] \(source.title), \(MeetingAsk.date(source.start, timeZone)), \(MeetingClock.text(source.at)): \(source.link)"
            }
            return text + "\n\nSources:\n" + lines.joined(separator: "\n")
        }
    }

    public static let noMatch = "I couldn't find anything about that in your meetings."
    /// Meetings read per question, and characters of excerpts in all.
    static let meetingLimit = 6
    static let characterLimit = 60_000

    static let stopWords: Set<String> = [
        "a", "an", "and", "are", "about", "as", "at", "be", "by", "can", "did", "do", "does", "for", "from", "had", "has", "have",
        "how", "i", "in", "is", "it", "its", "me", "my", "of", "on", "or", "our", "say", "said", "that", "the", "their", "them",
        "there", "they", "this", "to", "was", "we", "were", "what", "when", "where", "which", "who", "why", "will", "with", "you",
        "your", "tell", "any", "all", "meeting", "meetings", "call", "calls",
    ]

    /// The question's words worth searching for.
    public static func keywords(_ question: String) -> [String] {
        var seen = Set<String>()
        return question.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count > 1 && !stopWords.contains($0) && seen.insert($0).inserted }
    }

    /// The numbered excerpts to answer from: the best-matching meetings (at most 6), each with its
    /// summary and the lines within a minute of each match, merged where they overlap.
    public static func sources(for question: String, store: Store, in meetingIDs: [String]? = nil) async throws -> [Source] {
        let hits = try await store.searchAny(keywords(question), limit: 300, in: meetingIDs)
        var order: [String] = []
        var matches: [String: [Double]] = [:]
        for hit in hits {
            if matches[hit.meetingID] == nil { order.append(hit.meetingID) }
            matches[hit.meetingID, default: []].append(hit.segment.start)
        }
        // Meetings asked about by id are read even when no word matched ("what did we decide?"):
        // their summary and the first three minutes.
        let chosen = (meetingIDs ?? []).filter { matches[$0] == nil }
        for id in chosen where !order.contains(id) {
            order.append(id)
            matches[id] = []
        }
        var sources: [Source] = []
        var budget = characterLimit
        for id in order.prefix(Swift.max(meetingLimit, chosen.count)) {
            guard let meeting = try await store.meeting(id: id), budget > 0 else { continue }
            let title = meeting.title ?? "\(MeetingNote.appName(meeting.app)) call"
            let lines = try await store.segments(of: id)
            if let summary = meeting.summary?.summary, !summary.isEmpty {
                let text = "Summary: " + String(summary.prefix(1_500))
                sources.append(Source(number: sources.count + 1, meetingID: id, title: title, start: meeting.start, at: 0, text: text))
                budget -= text.count
            }
            let found = matches[id] ?? []
            var spans = found.isEmpty ? [0...180] : windows(around: found, padding: 60)
            if meeting.status == .recording, let last = lines.last?.start {
                // Still being recorded: questions are mostly about what was just said, so the last
                // five minutes come first, then any earlier matches.
                let recent = Swift.max(0, last - recentWindow)...(last + 1)
                spans = [recent] + (found.isEmpty ? [] : spans.filter { $0.upperBound < recent.lowerBound })
            }
            for window in spans where budget > 0 {
                let excerpt = lines.filter { $0.start >= window.lowerBound && $0.start <= window.upperBound }
                guard let first = excerpt.first else { continue }
                var text = excerpt.map { "[\(MeetingClock.text($0.start))] \($0.displayName): \($0.text)" }.joined(separator: "\n")
                if text.count > budget { text = String(text.prefix(budget)) }
                sources.append(Source(number: sources.count + 1, meetingID: id, title: title, start: meeting.start, at: first.start, text: text))
                budget -= text.count
            }
        }
        return sources
    }

    /// How far back a question about a meeting still being recorded reads, in seconds.
    static let recentWindow: Double = 300

    /// Time windows of ±`padding` seconds around each match, merged where they overlap.
    static func windows(around times: [Double], padding: Double) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        for time in times.sorted() {
            let window = max(0, time - padding)...(time + padding)
            if let last = result.last, window.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, window.upperBound)
            } else {
                result.append(window)
            }
        }
        return result
    }

    static func date(_ date: Date, _ timeZone: TimeZone) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: timeZone))
    }

    static func prompt(_ question: String, sources: [Source], timeZone: TimeZone) -> [ChatMessage] {
        let numbered = sources.map { source in
            "[\(source.number)] \(source.title), \(date(source.start, timeZone)), from \(MeetingClock.text(source.at)):\n\(source.text)"
        }
        return [
            .system("""
                You answer questions about the user's meetings using only the numbered sources given. Cite every claim \
                with its source number in brackets, like [2]. If the sources don't answer the question, say so plainly. \
                Never invent facts, names, dates or numbers. Be brief: a few sentences or a short list. "Me" is the user.
                """),
            .user("Sources:\n\n" + numbered.joined(separator: "\n\n") + "\n\nQuestion: \(question)"),
        ]
    }

    /// The numbers cited as `[n]` (or `[n, m]`) in the answer.
    static func cited(in answer: String) -> Set<Int> {
        var numbers = Set<Int>()
        var rest = Substring(answer)
        while let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") {
            for part in rest[rest.index(after: open)..<close].split(separator: ",") {
                if let number = Int(part.trimmingCharacters(in: .whitespaces)) { numbers.insert(number) }
            }
            rest = rest[rest.index(after: close)...]
        }
        return numbers
    }

    /// Answers through the router; without matches it says so without asking a model.
    public static func answer(
        _ question: String, store: Store, router: ModelRouter, allowCloud: Bool, in meetingIDs: [String]? = nil,
        timeZone: TimeZone = .current
    ) async throws -> Answer {
        let sources = try await sources(for: question, store: store, in: meetingIDs)
        guard !sources.isEmpty else { return Answer(text: noMatch, sources: [], model: nil) }
        let reply = try await router.complete(ChatRequest(
            messages: prompt(question, sources: sources, timeZone: timeZone), purpose: .chat,
            privacy: allowCloud ? .normal : .local, maxTokens: 4_000, thinking: false))
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cited = cited(in: text)
        return Answer(text: text, sources: sources.filter { cited.contains($0.number) }, model: reply.model)
    }
}

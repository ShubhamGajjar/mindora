import Foundation

/// Who said a line. P1 knows only the two tracks; real names arrive in M1.4.
public enum Speaker: String, Codable, Sendable, Hashable {
    case me
    case them

    public var label: String {
        switch self {
        case .me: "Me"
        case .them: "Them"
        }
    }
}

/// One transcribed utterance. Times are seconds from the start of the meeting.
public struct TranscriptSegment: Codable, Sendable, Equatable {
    public var speaker: Speaker
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String
    /// A live caption for a line still being spoken (M1.3): shown, never stored. Its final
    /// line replaces it; an empty caption clears it when the line ends with no text.
    public var isPartial: Bool
    /// Who said it, once known (M1.4): a person's name, or "Speaker 2" for a voice not named yet.
    public var name: String?

    /// The name to show: the person's, else "Me" or "Them".
    public var displayName: String { name ?? speaker.label }

    public init(speaker: Speaker, start: TimeInterval, end: TimeInterval, text: String, isPartial: Bool = false, name: String? = nil) {
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
        self.isPartial = isPartial
        self.name = name
    }

    enum CodingKeys: String, CodingKey { case speaker, start, end, text, isPartial, name }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        speaker = try c.decode(Speaker.self, forKey: .speaker)
        start = try c.decode(TimeInterval.self, forKey: .start)
        end = try c.decode(TimeInterval.self, forKey: .end)
        text = try c.decode(String.self, forKey: .text)
        isPartial = try c.decodeIfPresent(Bool.self, forKey: .isPartial) ?? false
        name = try c.decodeIfPresent(String.self, forKey: .name)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(speaker, forKey: .speaker)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        try c.encode(text, forKey: .text)
        if isPartial { try c.encode(true, forKey: .isPartial) }
        try c.encodeIfPresent(name, forKey: .name)
    }
}

public enum MeetingClock {
    /// "mm:ss" for a time in the meeting, or "h:mm:ss" past the first hour.
    public static func text(_ seconds: TimeInterval) -> String {
        let total = Self.wholeSeconds(seconds)
        let (hours, minutes, secs) = (total / 3_600, total / 60 % 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    /// "47m", or "1h 05m" past an hour.
    public static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int((Double(Self.wholeSeconds(seconds)) / 60).rounded())
        return minutes >= 60 ? String(format: "%dh %02dm", minutes / 60, minutes % 60) : "\(minutes)m"
    }

    /// Whole seconds, never trapping (Q2): non-finite or negative times count as 0, and anything
    /// past a year is held there, so one bad row can't crash every list that shows it.
    public static func wholeSeconds(_ seconds: TimeInterval) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int(min(seconds, 365 * 24 * 3_600).rounded(.down))
    }
}

/// Drops Me segments that only repeat what Them said.
///
/// Without headphones the mic hears the far end at full volume (S1 measured the
/// echo louder than the source), so remote speech also lands in the Me track.
/// A Me segment counts as an echo when it overlaps a Them segment in time, with
/// some slack for utterance boundaries, and most of its words appear there.
public struct EchoFilter: Sendable {
    /// Seconds of slack around each Them segment.
    public var slack: TimeInterval
    /// Share of a Me segment's words that must appear in the overlapping Them text.
    public var threshold: Double

    public init(slack: TimeInterval = 1.5, threshold: Double = 0.6) {
        self.slack = slack
        self.threshold = threshold
    }

    public func isEcho(_ segment: TranscriptSegment, against them: [TranscriptSegment]) -> Bool {
        guard segment.speaker == .me else { return false }
        let words = Self.words(segment.text)
        guard !words.isEmpty else { return false }
        let nearby = them.filter { $0.end + slack >= segment.start && $0.start - slack <= segment.end }
        guard !nearby.isEmpty else { return false }
        let theirWords = Set(nearby.flatMap { Self.words($0.text) })
        let shared = words.filter(theirWords.contains).count
        return Double(shared) / Double(words.count) >= threshold
    }

    /// The transcript without echoed Me segments, in time order.
    public func filter(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        filter(segments) { Self.words($0.text) }
    }

    /// The same, with each segment's words from `words` (a cache), and only the Them lines that can
    /// overlap a Me line looked at, found by binary search (Q3: every Them line was scanned for every
    /// Me line, several times a second during a meeting, and each was split into words every time).
    public func filter(_ segments: [TranscriptSegment], words: (TranscriptSegment) -> [String]) -> [TranscriptSegment] {
        let them = segments.filter { $0.speaker == .them }.sorted { $0.start < $1.start }
        let longest = them.reduce(0) { max($0, $1.end - $1.start) }
        var theirWords: [Int: Set<String>] = [:]
        func isEcho(_ segment: TranscriptSegment) -> Bool {
            guard segment.speaker == .me else { return false }
            let mine = words(segment)
            guard !mine.isEmpty else { return false }
            // Them lines starting no later than this line's end plus the slack, going back while one
            // could still reach this line's start.
            var low = 0, high = them.count
            while low < high {
                let middle = (low + high) / 2
                if them[middle].start - slack <= segment.end { low = middle + 1 } else { high = middle }
            }
            var shared = Set<String>()
            var nearby = false
            var index = low - 1
            while index >= 0, them[index].start + longest + slack >= segment.start {
                let line = them[index]
                if line.end + slack >= segment.start {
                    nearby = true
                    if theirWords[index] == nil { theirWords[index] = Set(words(line)) }
                    shared.formUnion(theirWords[index] ?? [])
                }
                index -= 1
            }
            guard nearby else { return false }
            return Double(mine.filter(shared.contains).count) / Double(mine.count) >= threshold
        }
        return segments
            .filter { !isEcho($0) }
            .sorted { ($0.start, $0.speaker.rawValue) < ($1.start, $1.speaker.rawValue) }
    }

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map(String.init)
    }
}

/// Takes a track's audio and transcribes nothing: for meetings transcribed after the call,
/// whose audio is only saved while they run (M1.3).
public struct SilentTranscriber: SpeechTranscriber {
    public init() {}

    public func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
        AsyncStream { continuation in
            let drain = Task {
                for await _ in chunks {}
                continuation.finish()
            }
            continuation.onTermination = { _ in drain.cancel() }
        }
    }
}

extension TranscriptSegment {
    /// Reads a text transcript of `[mm:ss] Name: text` lines (or `[h:mm:ss]`), as Mindora prints
    /// them; other lines are skipped. "Me" is the Me track, any other name a Them voice; each line
    /// ends where the next begins.
    /// With `allowingUntimed`, `Name: words` lines without a time are read too (each a second after
    /// the last), and a line that's neither continues the line before it.
    public static func lines(fromText text: String, allowingUntimed: Bool = false) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            var start: Int?
            var rest = Substring(line)
            if line.hasPrefix("["), let close = line.firstIndex(of: "]"), let seconds = MeetingNote.seconds(line[line.index(after: line.startIndex)..<close]) {
                start = seconds
                rest = line[line.index(after: close)...]
            } else if !allowingUntimed {
                continue
            }
            let colon = rest.firstIndex(of: ":")
            let name = colon.map { rest[..<$0].trimmingCharacters(in: .whitespaces) } ?? ""
            // A name is short and has no sentence in it; otherwise the line continues the last one.
            guard let colon, !name.isEmpty, name.count <= 60, name.split(separator: " ").count <= 5 else {
                if allowingUntimed, !segments.isEmpty { segments[segments.count - 1].text += " " + line }
                continue
            }
            let words = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !words.isEmpty else { continue }
            let at = start ?? Int(segments.last.map { $0.start + 1 } ?? 0)
            let me = name.lowercased() == "me"
            segments.append(TranscriptSegment(
                speaker: me ? .me : .them, start: Double(at), end: Double(at) + 1, text: words,
                name: me || name.lowercased() == "them" ? nil : name))
        }
        for index in segments.indices.dropLast() {
            segments[index].end = max(segments[index].start + 1, segments[index + 1].start)
        }
        return segments
    }
}

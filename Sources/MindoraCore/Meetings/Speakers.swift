import Foundation

/// A stretch of the Them track one voice speaks, from diarization (M1.4).
public struct VoiceTurn: Codable, Sendable, Equatable {
    public var label: String
    public var start: Double
    public var end: Double

    public init(label: String, start: Double, end: Double) {
        self.label = label
        self.start = start
        self.end = end
    }
}

/// What diarizing a meeting's Them track found: who spoke when, and each voice's embedding.
public struct Diarization: Codable, Sendable, Equatable {
    public var turns: [VoiceTurn]
    /// One embedding per voice label (WeSpeaker, 256 values).
    public var embeddings: [String: [Float]]

    public init(turns: [VoiceTurn], embeddings: [String: [Float]]) {
        self.turns = turns
        self.embeddings = embeddings
    }
}

/// How many voices a recording can have, when something tells (attendees, the call app).
public struct SpeakerCount: Codable, Sendable, Equatable {
    public var min: Int?
    public var max: Int?

    public init(min: Int? = nil, max: Int? = nil) {
        self.min = min
        self.max = max
    }

    /// From the call app: at most one voice per other person it showed in the call, and at least
    /// one per person it marked speaking who was also on that roster. The calendar isn't used:
    /// an invite can be a list or a room, and people join uninvited.
    public static func hint(othersSeen: Int, markedOnRoster: Int) -> SpeakerCount {
        let low = markedOnRoster > 1 ? markedOnRoster : nil
        let high = othersSeen > 0 ? Swift.max(othersSeen, markedOnRoster) : nil
        return SpeakerCount(min: low, max: high)
    }
}

/// The call app marking someone as speaking, from its window (the speaking ring in Teams).
public struct SpeakingMark: Codable, Sendable, Equatable {
    public var name: String
    public var start: Double
    public var end: Double

    public init(name: String, start: Double, end: Double) {
        self.name = name
        self.start = start
        self.end = end
    }
}

/// A person's voiceprint, to match voices against.
public struct KnownVoice: Sendable, Equatable {
    public var personID: Int64
    public var name: String
    public var embedding: [Float]

    public init(personID: Int64, name: String, embedding: [Float]) {
        self.personID = personID
        self.name = name
        self.embedding = embedding
    }
}

/// Where a speaker's name came from, strongest first.
public enum NameSource: String, Codable, Sendable, Equatable {
    /// You named or merged them.
    case you
    /// The call app showed them speaking.
    case app
    /// The only other attendee of a 1:1.
    case calendar
    /// Their voiceprint matched.
    case voice

    /// Whether this source is sure enough to teach the person's voiceprint. A voiceprint
    /// match isn't, so a wrong match can't reinforce itself.
    public var teaches: Bool { self != .voice }
}

/// The name found for one voice in a meeting.
public struct VoiceName: Codable, Sendable, Equatable {
    public var label: String
    /// Nil while unnamed: shown as "Speaker N".
    public var name: String?
    public var source: NameSource?
    /// The matched person, for voiceprint matches.
    public var personID: Int64?
    public var confidence: Double

    public init(label: String, name: String? = nil, source: NameSource? = nil, personID: Int64? = nil, confidence: Double = 0) {
        self.label = label
        self.name = name
        self.source = source
        self.personID = personID
        self.confidence = confidence
    }
}

/// Who said each Them line, from the evidence there is (M1.4). Pure logic: the service gathers
/// the diarization, the call app's speaking marks, voiceprints and attendees.
public enum SpeakerNaming {
    public struct Result: Sendable, Equatable {
        /// The voice of each line, by the line's index (nil for Me lines and lines no voice covers).
        public var labels: [Int: String]
        /// The name of each voice that has one.
        public var voices: [String: VoiceName]
        /// Lines the speaking marks name directly, overriding their voice's name.
        public var lineNames: [Int: String]
        /// "Speaker N" for each voice left unnamed, numbered by first appearance.
        public var placeholders: [String: String]

        /// The name to show for line `index`, if any.
        public func name(ofLine index: Int) -> String? {
            if let name = lineNames[index] { return name }
            guard let label = labels[index] else { return nil }
            return voices[label]?.name ?? placeholders[label]
        }
    }

    /// Cosine similarity at or above which a voice is taken to be a known person.
    public static let voiceMatchThreshold: Float = 0.6
    /// How much closer the best voiceprint must be than the next person's: two similar voices
    /// (two synthetic ones scored 0.74) mustn't be told apart by a coin toss.
    public static let voiceMatchMargin: Float = 0.08
    /// Share of speech a name's speaking marks must cover to name a voice or a line.
    public static let coverageThreshold = 0.5
    /// A name marked as speaking for this share of the call or more is a stuck mark, not evidence.
    public static let stuckShare = 0.85

    public static func identify(
        lines: [TranscriptSegment], diarization: Diarization, marks: [SpeakingMark] = [], known: [KnownVoice] = [],
        attendees: [String] = []
    ) -> Result {
        // 1. Each Them line belongs to the voice it overlaps most. Only the turns that can overlap a
        // line are looked at, found by binary search over turns sorted by start (Q4: every turn was
        // regrouped for every line).
        var labels: [Int: String] = [:]
        let turns = diarization.turns.sorted { $0.start < $1.start }
        let longestTurn = turns.reduce(0) { max($0, $1.end - $1.start) }
        for (index, line) in lines.enumerated() where line.speaker == .them {
            var low = 0, high = turns.count
            while low < high {
                let middle = (low + high) / 2
                if turns[middle].start < line.end { low = middle + 1 } else { high = middle }
            }
            var totals: [String: Double] = [:]
            var at = low - 1
            while at >= 0, turns[at].start + longestTurn > line.start {
                let shared = overlap(line.start, line.end, turns[at].start, turns[at].end)
                if shared > 0 { totals[turns[at].label, default: 0] += shared }
                at -= 1
            }
            labels[index] = totals.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key
        }

        let usable = usableMarks(marks, lines: lines, oneToOne: attendees.count == 1)
        let voiceLabels = orderedLabels(diarization.turns)
        var voices: [String: VoiceName] = [:]
        let turnsByLabel = Dictionary(grouping: diarization.turns, by: \.label)
        for label in voiceLabels {
            let turns = turnsByLabel[label] ?? []
            // 2a. Speaking marks covering most of this voice's speech.
            if let (name, share) = bestMark(for: turns.map { ($0.start, $0.end) }, marks: usable), share > coverageThreshold {
                voices[label] = VoiceName(label: label, name: name, source: .app, confidence: share)
                continue
            }
            // 2b. The closest voiceprint, clearly closer than anyone else's.
            if let embedding = diarization.embeddings[label], let (person, similarity) = bestVoice(embedding, known) {
                voices[label] = VoiceName(label: label, name: person.name, source: .voice, personID: person.personID, confidence: Double(similarity))
                continue
            }
            // 2c. A 1:1: every voice on the Them track is the one other attendee.
            if attendees.count == 1 {
                voices[label] = VoiceName(label: label, name: attendees[0], source: .calendar, confidence: 0.9)
            }
        }

        // 3. A line its own speaking marks cover for more than half takes that name.
        var lineNames: [Int: String] = [:]
        for (index, line) in lines.enumerated() where line.speaker == .them && line.end > line.start {
            if let (name, share) = bestMark(for: [(line.start, line.end)], marks: usable), share > coverageThreshold {
                lineNames[index] = name
            }
        }

        var placeholders: [String: String] = [:]
        var next = 1
        for label in voiceLabels where voices[label]?.name == nil {
            placeholders[label] = "Speaker \(next)"
            next += 1
        }
        return Result(labels: labels, voices: voices, lineNames: lineNames, placeholders: placeholders)
    }

    /// The known voice this embedding matches: above the threshold and clear of the next person.
    static func bestVoice(_ embedding: [Float], _ known: [KnownVoice]) -> (KnownVoice, Float)? {
        let ranked = known.map { ($0, cosine(embedding, $0.embedding)) }.sorted { $0.1 > $1.1 }
        guard let best = ranked.first, best.1 >= voiceMatchThreshold else { return nil }
        if let runnerUp = ranked.dropFirst().first(where: { $0.0.personID != best.0.personID }), best.1 - runnerUp.1 < voiceMatchMargin {
            return nil
        }
        return best
    }

    /// Voice labels in order of first appearance.
    static func orderedLabels(_ turns: [VoiceTurn]) -> [String] {
        var seen: [String] = []
        for turn in turns.sorted(by: { $0.start < $1.start }) where !seen.contains(turn.label) {
            seen.append(turn.label)
        }
        return seen
    }

    /// Marks without the stuck ones: a name lit for nearly the whole call says nothing about who
    /// spoke. In a 1:1 the one other person may well be lit throughout, so all marks count there.
    static func usableMarks(_ marks: [SpeakingMark], lines: [TranscriptSegment], oneToOne: Bool = false) -> [SpeakingMark] {
        guard !oneToOne, let first = lines.map(\.start).min(), let last = lines.map(\.end).max(), last > first else { return marks }
        let length = last - first
        let lit = Dictionary(grouping: marks, by: \.name).mapValues { $0.reduce(0) { $0 + ($1.end - $1.start) } }
        return marks.filter { (lit[$0.name] ?? 0) / length < stuckShare }
    }

    /// The name whose marks cover the most of these spans, with the share they cover.
    static func bestMark(for spans: [(Double, Double)], marks: [SpeakingMark]) -> (String, Double)? {
        let total = spans.reduce(0) { $0 + max(0, $1.1 - $1.0) }
        guard total > 0, !marks.isEmpty else { return nil }
        var covered: [String: Double] = [:]
        for (name, group) in Dictionary(grouping: marks, by: \.name) {
            covered[name] = spans.reduce(0) { sum, span in
                sum + group.reduce(0) { $0 + overlap(span.0, span.1, $1.start, $1.end) }
            }
        }
        guard let best = covered.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }), best.value > 0 else { return nil }
        return (best.key, min(1, best.value / total))
    }

    static func overlap(_ a0: Double, _ a1: Double, _ b0: Double, _ b1: Double) -> Double {
        max(0, min(a1, b1) - max(a0, b0))
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        guard na > 0, nb > 0 else { return 0 }
        return dot / (na.squareRoot() * nb.squareRoot())
    }
}

/// A person's voiceprint: the sum of their normalized voice embeddings. Matching uses cosine
/// similarity, which ignores length, so the sum works as the mean, and a sample comes back out exactly.
public enum Voiceprint {
    public static func normalized(_ vector: [Float]) -> [Float] {
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return norm > 0 ? vector.map { $0 / norm } : vector
    }

    /// The voiceprint without one sample it learned (a voice renamed to someone else); nil when
    /// it was the only one.
    public static func removing(_ sample: [Float], from print: [Float], count: Int) -> [Float]? {
        let sample = normalized(sample)
        guard count > 1, print.count == sample.count else { return nil }
        return zip(print, sample).map { $0 - $1 }
    }

    /// The voiceprint after one more sample (`count` samples so far).
    public static func adding(_ sample: [Float], to print: [Float]?, count: Int) -> [Float] {
        let sample = normalized(sample)
        guard let print, print.count == sample.count, count > 0 else { return sample }
        return zip(print, sample).map { $0 + $1 }
    }

    /// Bytes for the database (little-endian Float32).
    public static func data(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func vector(_ data: Data) -> [Float] {
        data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

import Foundation

/// When personal replay may run (MQ1): plugged in, the Mac idle, and nothing live going on.
public struct ReplayConditions: Sendable, Equatable {
    /// Nil on a Mac without a battery, which always counts as plugged in.
    public var onBattery: Bool?
    /// Seconds since the last key, click or touch.
    public var idleSeconds: Double
    public var lowPowerMode: Bool
    /// The Mac is hot (serious or critical thermal state).
    public var hot: Bool

    public init(onBattery: Bool?, idleSeconds: Double, lowPowerMode: Bool = false, hot: Bool = false) {
        self.onBattery = onBattery
        self.idleSeconds = idleSeconds
        self.lowPowerMode = lowPowerMode
        self.hot = hot
    }
}

public enum ReplayGate {
    /// Idle this long before replay starts.
    public static let idleNeeded: Double = 300

    /// Why replay can't run now, or nil when it can: never on battery, in Low Power Mode or hot,
    /// never while a meeting records or you dictate, and never while you're at the keyboard.
    public static func blocked(_ conditions: ReplayConditions, recording: Bool, dictating: Bool) -> String? {
        if conditions.onBattery == true { return "on battery" }
        if conditions.lowPowerMode { return "Low Power Mode" }
        if conditions.hot { return "the Mac is hot" }
        if recording { return "a meeting is recording" }
        if dictating { return "you're dictating" }
        if conditions.idleSeconds < idleNeeded { return "you're using the Mac" }
        return nil
    }
}

/// Your own typing, replayed through autocomplete as it's set up now (MQ1): at a word boundary in
/// text you typed, would the suggestion's first word have been the word you typed next? The text
/// is opened in memory for the run and dropped; only the counts are kept. Models trained and judged
/// on real completion events beat ones judged on finished text (Aye et al. 2020).
public enum AutocompleteReplay {
    public struct Case: Sendable, Equatable {
        public var before: String
        public var next: String
        public var bundleID: String
    }

    public struct Outcome: Sendable, Equatable {
        public var cases = 0
        public var firstWord = 0
        public var empty = 0
    }

    /// Up to `limit` cases: in each text of eight words or more, one point after a space, at least
    /// three words in, where the next word has two letters or more. Picked by a hash of the text,
    /// so the same history gives the same cases.
    public static func cases(from texts: [(bundleID: String, text: String)], limit: Int = 40) -> [Case] {
        var cases: [Case] = []
        for (bundleID, text) in texts {
            let words = text.split(separator: " ", omittingEmptySubsequences: false)
            guard words.count >= 8 else { continue }
            let candidates = (3..<(words.count - 1)).filter { index in
                let word = words[index].trimmingCharacters(in: .punctuationCharacters)
                return word.count >= 2 && word.allSatisfy(\.isLetter) && !words[index - 1].isEmpty && !words[index - 1].contains("\n")
            }
            guard !candidates.isEmpty else { continue }
            let pick = candidates[Int(stableHash(text) % UInt64(candidates.count))]
            let before = String(words[..<pick].joined(separator: " ").suffix(1_500)) + " "
            cases.append(Case(before: before, next: String(words[pick]), bundleID: bundleID))
            if cases.count == limit { break }
        }
        return cases
    }

    /// FNV-1a: the same on every run, unlike `hashValue`.
    static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    /// Asks `suggest` for each case, one at a time, and counts first words right and empty answers.
    public static func run(_ cases: [Case], suggest: (String) async -> String?) async -> Outcome {
        var outcome = Outcome()
        for item in cases {
            if Task.isCancelled { break }
            let suggestion = await suggest(item.before) ?? ""
            let score = AutocompleteEval.score(suggestion, for: AutocompleteEval.Case(kind: "replay", before: item.before, expect: [item.next]))
            outcome.cases += 1
            if score.firstWord { outcome.firstWord += 1 }
            if score.empty { outcome.empty += 1 }
        }
        return outcome
    }
}

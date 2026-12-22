import Foundation

/// Rewrites Hindi and Gujarati transcript lines in Latin letters, the way people type them in chat
/// (Hinglish, Gujlish), with English words in English spelling (M1.3). The speech models only
/// write Devanagari or Gujarati script; a local model converts each finished line, with
/// reasoning off, in about half a second. The text never leaves the Mac.
public struct Romanizer: Sendable {
    public typealias Complete = @Sendable (ChatRequest) async throws -> ChatReply

    /// The model's answer couldn't be used (empty, still in Indic script, or a different length).
    public struct Unusable: Error, Equatable, CustomStringConvertible {
        public var reason: String
        public var description: String { "unusable romanization: \(reason)" }
    }

    struct TimedOut: Error {}

    private let complete: Complete
    /// Words in the spellings you use (MQ5's `PersonalProfiles`), after the model.
    private let respell: (@Sendable (String) async -> String)?

    public init(complete: @escaping Complete, respell: (@Sendable (String) async -> String)? = nil) {
        self.complete = complete
        self.respell = respell
    }

    static let instructions = """
        Convert the meeting transcript line into the romanized, code-mixed form people type in chat \
        (Hinglish for Hindi, Gujlish for Gujarati). Write native words phonetically in Latin letters with no \
        diacritics, as commonly texted (hai, nahi, kya, che, shu, nathi). Write English words in normal English \
        spelling (screen, deadline, budget, launch), even when the input wrote them in Devanagari or Gujarati \
        script. Keep names, numbers and punctuation. Don't translate, don't add or drop words. Output only the \
        converted line.
        """

    /// The live model hears Gujarati through a Hindi-leaning vocabulary.
    static let gujaratiNote = """
         The line is Gujarati speech, transcribed by a model that knows Hindi better, so a word is sometimes \
        replaced by a similar-sounding Hindi one; restore the Gujarati word where the sound makes it clear.
        """

    static func instructions(for language: String) -> String {
        language == "gu" ? instructions + gujaratiNote : instructions
    }

    /// Devanagari and Gujarati words in plain Latin letters, without a model: the last resort when
    /// the model can't romanize in time, so dictation never types Indic script into a Hinglish
    /// field. A word's inherent final vowel is dropped ("कल" kala → kal), a written one kept
    /// ("करूँगा" → karumga); Latin words stay as they are. Rougher than the model's.
    public static func transliterated(_ text: String) -> String {
        var result = ""
        var word = ""
        func flush() {
            guard !word.isEmpty else { return }
            if word.unicodeScalars.contains(where: isIndic) {
                var latin = word.applyingTransform(.toLatin, reverse: false) ?? word
                // A plain "a" at the end is the inherent vowel; "ā" is written.
                if latin.count > 2, latin.hasSuffix("a"), let before = latin.dropLast().last, !"aeiouāīūēō".contains(before) {
                    latin.removeLast()
                }
                // How Hinglish is typed: ch for च (chh for छ), sh for श and ष, n for the nasal marks.
                for (from, to) in Self.chatSpelling { latin = latin.replacingOccurrences(of: from, with: to) }
                result += (latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin).replacingOccurrences(of: "\u{0310}", with: "")
            } else {
                result += word
            }
            word = ""
        }
        for character in text {
            if character.unicodeScalars.contains(where: { $0.properties.isAlphabetic }) {
                word.append(character)
            } else {
                flush()
                result.append(character == "।" ? "." : character)
            }
        }
        flush()
        return result
    }

    /// ICU's Latin letters → how people type them in chat, in order.
    /// छ goes through a placeholder, so च's rule doesn't touch it again.
    static let chatSpelling: [(String, String)] = [
        ("ch", "\u{1}"), ("c", "ch"), ("\u{1}", "chh"), ("ś", "sh"), ("ṣ", "sh"), ("m̐", "n"), ("ṁ", "n"), ("ñ", "n"), ("ṅ", "n"),
    ]

    /// Whether the text has Devanagari or Gujarati letters to convert.
    public static func needsRomanizing(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isIndic)
    }

    static func isIndic(_ scalar: Unicode.Scalar) -> Bool {
        (0x0900...0x097F).contains(scalar.value) || (0x0A80...0x0AFF).contains(scalar.value)
    }

    /// The line in Latin letters, or the line itself when it has nothing to convert. Throws
    /// `Unusable` for an answer that can't be trusted, and the model's errors (no local model
    /// running, for one) as they come; `timeout` gives up after that many seconds.
    public func romanize(_ text: String, language: String = "hi", timeout: Double? = nil) async throws -> String {
        guard Self.needsRomanizing(text) else { return text }
        let request = ChatRequest(
            messages: [ChatMessage(role: "system", content: Self.instructions(for: language)), ChatMessage(role: "user", content: text)],
            purpose: .transcript, privacy: .local, maxTokens: max(64, text.unicodeScalars.count * 3), thinking: false)
        let complete = complete
        let reply: ChatReply
        if let timeout {
            reply = try await withThrowingTaskGroup(of: ChatReply.self) { group in
                group.addTask { try await complete(request) }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw TimedOut()
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        } else {
            reply = try await complete(request)
        }
        let checked = try Self.check(reply.text, against: text)
        return await respell?(checked) ?? checked
    }

    /// A recorder step for finished lines: a line the model doesn't convert within `timeout`
    /// seconds stays as it is (the romanize job converts it after the meeting).
    public func polish(language: String, timeout: Double) -> @Sendable (TranscriptSegment) async -> TranscriptSegment {
        { segment in
            var segment = segment
            if let roman = try? await self.romanize(segment.text, language: language, timeout: timeout) { segment.text = roman }
            return segment
        }
    }

    /// The model's answer, cleaned up, if it's plausibly the same line in Latin letters.
    static func check(_ answer: String, against input: String) throws -> String {
        var text = answer.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        for (open, close) in [("\"", "\""), ("“", "”"), ("'", "'")] where text.count > 1 && text.hasPrefix(open) && text.hasSuffix(close) {
            text = String(text.dropFirst().dropLast())
        }
        // "No diacritics" isn't always followed (ādhārit): chat spelling has none.
        text = text.folding(options: .diacriticInsensitive, locale: nil).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { throw Unusable(reason: "empty") }
        guard !needsRomanizing(text) else { throw Unusable(reason: "still in Indic script") }
        // Latin spelling runs a bit longer than Devanagari or Gujarati; far off means it rewrote the line.
        // Counted in code points: a syllable with its vowel sign is one character (है) but two code points.
        let ratio = Double(text.unicodeScalars.count) / Double(max(1, input.unicodeScalars.count))
        guard ratio > 0.5, ratio < 3 else { throw Unusable(reason: "length changed \(String(format: "%.1f", ratio))×") }
        return text
    }
}

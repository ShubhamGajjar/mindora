import AVFoundation
import Foundation
import MindoraCore
import NaturalLanguage

/// Speaks the voice assistant's answers with macOS's voices (M5.1, M5.3): Devanagari in a Hindi
/// voice; Hinglish (Hindi in Roman letters) in an Indian English voice, which says Roman Hindi
/// well (ICU's Latin-Devanagari, PLAN.md §11's idea, spells casual Hinglish wrongly: "aap kaise
/// ho" became "अअप् कैसॆ हॊ"); anything else in the system voice for its language.
public final class MacSpeechSynthesizer: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    // @unchecked: `waiting` is guarded by `lock`; the synthesizer is thread-safe for these calls.
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    /// The utterance being spoken and who waits for it: only its own end resumes the wait (review
    /// fix: a stopped utterance's late "finished" used to end the next one's wait early).
    private var waiting: (utterance: AVSpeechUtterance, done: CheckedContinuation<Void, Never>)?

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public func speak(_ text: String, language: String?) async {
        let (said, voice) = Self.prepare(text, language: language)
        let utterance = AVSpeechUtterance(string: said)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let previous = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { waiting = (utterance, done) }
                return waiting?.done
            }
            previous?.resume()
            synthesizer.speak(utterance)
        }
    }

    public func stop() async {
        synthesizer.stopSpeaking(at: .immediate)
        let done = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { waiting = nil }
            return waiting?.done
        }
        done?.resume()
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { ended(utterance) }
    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { ended(utterance) }

    private func ended(_ utterance: AVSpeechUtterance) {
        let done = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard let waiting, waiting.utterance === utterance else { return nil }
            self.waiting = nil
            return waiting.done
        }
        done?.resume()
    }

    /// What to say and in which voice.
    static func prepare(_ text: String, language: String?) -> (String, AVSpeechSynthesisVoice?) {
        (text, voice(for: voiceLanguage(for: kind(of: text, hint: language))))
    }

    /// The voice's language for a kind of text: the system's own when it's the same language.
    static func voiceLanguage(for kind: String) -> String {
        switch kind {
        case "hi": return "hi-IN"
        case "hinglish": return "en-IN"
        default:
            let system = AVSpeechSynthesisVoice.currentLanguageCode()
            return system.hasPrefix(kind) ? system : kind
        }
    }

    /// The system's voice for the language (the one chosen in System Settings), or a better one
    /// installed for it: enhanced or premium, never a novelty voice (review fix: the first default
    /// voice could be Albert or Bubbles).
    static func voice(for language: String) -> AVSpeechSynthesisVoice? {
        let system = AVSpeechSynthesisVoice(language: language)
        let installed = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            !voice.voiceTraits.contains(.isNoveltyVoice) && voice.language.hasPrefix(String(language.prefix(2)))
        }
        let exact = installed.filter { $0.language == language }
        let pool = exact.isEmpty ? installed : exact
        let floor = system?.quality.rawValue ?? AVSpeechSynthesisVoiceQuality.default.rawValue
        if let better = pool.filter({ $0.quality.rawValue > floor }).max(by: { $0.quality.rawValue < $1.quality.rawValue }) { return better }
        if let system, !system.voiceTraits.contains(.isNoveltyVoice) { return system }
        return pool.first
    }

    /// Hindi words as they're written in Roman letters, leaving out ones that are English words too
    /// ("the", "to", "main", "par", "ho", "kam", "se", "ye": review fix).
    static let hinglishWords: Set<String> = [
        "hai", "hain", "nahi", "nahin", "kya", "kyun", "kaise", "mein", "mai", "aap", "hum", "tum", "karo", "karna", "raha", "rahi", "rahe",
        "tha", "thi", "bhi", "toh", "ko", "ki", "ka", "ke", "aur", "hoga", "gaya", "gayi", "abhi", "kal", "aaj", "yeh", "woh", "accha", "acha",
        "theek", "thik", "haan", "ji", "batao", "bata", "dekho", "chalo", "kuch", "sab", "bahut", "zyada", "wala", "wali", "baje", "pehli",
    ]

    /// "hi" (Devanagari), "hinglish" (Hindi in Roman letters), or a language code. An explicit
    /// hint wins over the Hinglish guess.
    static func kind(of text: String, hint: String?) -> String {
        if text.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) { return "hi" }
        if let hint, hint != "auto" { return hint }
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        let hindi = words.filter(hinglishWords.contains).count
        if hindi >= 2, Double(hindi) / Double(words.count) >= 0.25 { return "hinglish" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage?.rawValue ?? "en"
    }
}

import Foundation
import MindoraCore
import OSLog
import Synchronization

/// Streaming speech-to-text for dictation (M2.1): the same live models as meetings (Parakeet
/// Unified for English, Nemotron for Hindi, Gujarati and the rest), with one recognizer kept warm
/// just for dictation, so dictating during a call doesn't take one of the meeting's.
///
/// A dictation is one utterance: there's no voice detection. Audio is fed as it arrives (in
/// steps of about a third of a second), the text so far comes back for the HUD, and when the audio
/// ends only the last step and the decoder's flush are left: well under the 400 ms target.
public actor DictationSpeech: DictationRecognizing {
    public static let shared = DictationSpeech()

    private var recognizer: (any LiveRecognizer)?
    private var key: String?
    private var loading: Task<any LiveRecognizer, any Error>?
    private var inUse = false
    private let log = Logger(subsystem: "dev.mindora", category: "dictation")

    /// Audio is fed in steps of at least this many samples.
    static let step = Int(AudioChunk.sampleRate * 0.32)
    /// Silence before and after a Hindi, Gujarati or mixed dictation, in seconds.
    static let leadPad = 0.3
    static let tailPad = 0.6

    static func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(AudioChunk.sampleRate * seconds))
    }

    public init() {}

    private func isCurrent(_ wanted: String) -> Bool { key == wanted }

    /// One warm recognizer per language: each dictation's word list is applied to it as the
    /// dictation starts (MQ2), so a changed list never reloads the model.
    private static func key(_ language: String, _ words: [String]) -> String {
        language
    }

    public func prepare(language: String, customWords: [String]) async throws {
        _ = try await warm(language: language, customWords: customWords)
    }

    /// The dictation recognizer for these settings, loading it once.
    private func warm(language: String, customWords: [String]) async throws -> any LiveRecognizer {
        let wanted = Self.key(language, customWords)
        if wanted == key, let recognizer { return recognizer }
        if wanted == key, let loading { return try await loading.value }
        key = wanted
        recognizer = nil
        loading?.cancel()  // An older setting's build (Q4).
        let log = log
        let task = Task<any LiveRecognizer, any Error> {
            let started = ContinuousClock.now
            try? await SpeechEngine.shared.prepareVoice()
            let speechLog = Logger(subsystem: "dev.mindora", category: "speech")
            // Any download outside the lock (R3), then the load under it, unless a newer setting
            // came meanwhile (Q4: each keystroke in Custom words queued a whole build).
            try await LiveSpeech.download(language: language, customWords: customWords, log: speechLog) { _, _ in }
            guard await self.isCurrent(wanted), !Task.isCancelled else { throw CancellationError() }
            // At live priority (review fix: a dictation waiting on this build mustn't queue behind a
            // meeting's captions), and checked again once the lock is had: a newer setting may have
            // come while this waited for it.
            let built = try await SpeechEngine.shared.exclusive {
                guard await self.isCurrent(wanted), !Task.isCancelled else { throw CancellationError() }
                return try await LiveSpeech.build(language: language, customWords: customWords, log: speechLog) { _, _ in }
            }
            log.notice("Dictation recognizer (\(language, privacy: .public)) ready in \(String(describing: ContinuousClock.now - started), privacy: .public)")
            return built
        }
        loading = task
        do {
            let built = try await task.value
            if key == wanted {
                recognizer = built
                loading = nil
            }
            return built
        } catch {
            if key == wanted {
                loading = nil
                key = nil
            }
            log.error("Dictation recognizer failed to load: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// The warm recognizer for one dictation, or a fresh one if the warm one is busy.
    private func checkout(language: String, customWords: [String]) async throws -> (any LiveRecognizer, shared: Bool) {
        let warm: any LiveRecognizer
        do {
            warm = try await self.warm(language: language, customWords: customWords)
        } catch is CancellationError {
            // The settings changed while this waited (review fix): this dictation still gets a
            // recognizer for the settings it started with, instead of coming back empty.
            return (try await extraRecognizer(language: language, customWords: customWords), false)
        }
        // The wake listener may hold it for a moment: it lets go as soon as dictation starts, so
        // wait briefly for it before building a whole second recognizer (M5.2 review fix).
        for _ in 0..<40 where inUse {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if !inUse {
            inUse = true
            return (warm, true)
        }
        return (try await extraRecognizer(language: language, customWords: customWords), false)
    }

    /// A recognizer of its own, for a dictation that can't use the warm one.
    private func extraRecognizer(language: String, customWords: [String]) async throws -> any LiveRecognizer {
        let speechLog = Logger(subsystem: "dev.mindora", category: "speech")
        try await LiveSpeech.download(language: language, customWords: customWords, log: speechLog) { _, _ in }
        return try await SpeechEngine.shared.exclusive {
            try await LiveSpeech.build(language: language, customWords: customWords, log: speechLog) { _, _ in }
        }
    }

    private func checkin(shared: Bool) {
        if shared { inUse = false }
    }

    /// `work`'s value, or nil after `budget`.
    static func within<T: Sendable>(_ budget: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(for: budget)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    public nonisolated func recognize(_ audio: AsyncStream<AudioChunk>, language: String, customWords: [String]) -> AsyncStream<DictationText> {
        recognize(audio, language: language, customWords: customWords, words: { [] })
    }

    /// How long a dictation's own word list may take to arrive before it starts without it.
    static let wordsBudget: Duration = .milliseconds(300)

    public nonisolated func recognize(
        _ audio: AsyncStream<AudioChunk>, language: String, customWords: [String], words listed: @escaping @Sendable () async -> [String]
    ) -> AsyncStream<DictationText> {
        let words = CustomWords(customWords)
        let gujarati = language == "gu"
        let spelling: @Sendable (String) -> String = { text in
            let spelled = words.apply(to: text.trimmingCharacters(in: .whitespacesAndNewlines))
            return gujarati ? IndicScript.gujarati(fromDevanagari: spelled) : spelled
        }
        return AsyncStream { continuation in
            let worker = Task {
                let engine = SpeechEngine.shared
                // Audio arriving while the model loads is kept, so nothing said meanwhile is lost.
                let pending = Mutex<[Float]>([])
                let ended = Mutex(false)
                let collecting = Task {
                    for await chunk in audio { pending.withLock { $0 += chunk.samples } }
                    ended.withLock { $0 = true }
                }
                let checkedOut = try? await self.checkout(language: language, customWords: customWords)
                guard let (recognizer, shared) = checkedOut else {
                    await collecting.value
                    continuation.yield(DictationText(text: "", isFinal: true))
                    continuation.finish()
                    return
                }
                // This dictation's own list (MQ2), with the strict thresholds: a wrong name costs more than a miss.
                let own = await Self.within(Self.wordsBudget) { await listed() } ?? []
                let list = own.isEmpty ? customWords : own
                // Your custom words alone (contextual words off, or nothing found) keep the gentler
                // meeting thresholds they always had; the strict ones are for the contextual list
                // (MQ review fix: "Kubernetes" stopped being boosted).
                let thresholds: VocabularyThresholds = own.isEmpty ? .meeting : .dictation
                await engine.exclusive(.live) { await recognizer.setVocabulary(list, thresholds: thresholds) }
                // The Hindi and mixed model (Nemotron) drops a first word spoken at once and a last word
                // cut off by the key: a moment of silence goes before and after (a short lead, a longer
                // tail). English (Parakeet) keeps both, so it gets none.
                let padded = language != "en"
                if padded { pending.withLock { $0.insert(contentsOf: Self.silence(Self.leadPad), at: 0) } }
                var last = ""
                var broken = false
                var fed: [Float] = []  // Everything fed, for a clean retry if a call fails.
                while true {
                    // Once the audio has ended, what's left is the tail, fed with the flush below.
                    if ended.withLock({ $0 }) { break }
                    let batch: [Float] = pending.withLock { samples in
                        guard samples.count >= Self.step else { return [] }
                        defer { samples.removeAll(keepingCapacity: true) }
                        return samples
                    }
                    if batch.isEmpty {
                        try? await Task.sleep(for: .milliseconds(40))
                        continue
                    }
                    fed += batch
                    guard !broken else { continue }
                    if let text = try? await engine.exclusive(.live, { try await recognizer.feed(batch) }) {
                        let spelled = spelling(text)
                        if !spelled.isEmpty, spelled != last {
                            last = spelled
                            continuation.yield(DictationText(text: spelled, isFinal: false))
                        }
                    } else {
                        broken = true  // Redone whole at the end.
                    }
                }
                let tail = pending.withLock { samples in
                    defer { samples.removeAll() }
                    return samples
                } + (padded ? Self.silence(Self.tailPad) : [])
                fed += tail
                var final: String?
                if !broken {
                    final = try? await engine.exclusive {
                        _ = try await recognizer.feed(tail)
                        return try await recognizer.finish()
                    }
                }
                if final == nil, !fed.isEmpty {
                    // A failed call leaves the decoder mid-line: start clean and decode it all once more.
                    let all = fed
                    final = try? await engine.exclusive {
                        await recognizer.reset()
                        _ = try await recognizer.feed(all)
                        return try await recognizer.finish()
                    }
                    if final == nil { await engine.exclusive { await recognizer.reset() } }
                }
                continuation.yield(DictationText(text: spelling(final ?? last), isFinal: true))
                continuation.finish()
                await self.checkin(shared: shared)
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }
}

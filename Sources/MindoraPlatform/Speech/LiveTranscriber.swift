import AVFoundation
import FluidAudio
import Foundation
import MindoraCore
import Synchronization
import os

/// A streaming recognizer for one track: fed a line's audio as it's spoken, it returns the text
/// so far; `finish` gives the final text and readies it for the next line (M1.3).
protocol LiveRecognizer: AnyObject, Sendable {
    func feed(_ samples: [Float]) async throws -> String
    func finish() async throws -> String
    /// Forgets the line in progress; after a failed call, so the next line starts clean.
    func reset() async
    /// The word list for the lines after this one (MQ2): a warm recognizer takes a meeting's or a
    /// dictation's own list without reloading its model. Call between lines, under the speech lock.
    func setVocabulary(_ lines: [String], thresholds: VocabularyThresholds) async
}

/// English: Parakeet Unified at 640 ms (2.4% WER, about 27× real time on the Neural Engine),
/// with vocabulary boosting for your custom words.
private final class UnifiedRecognizer: LiveRecognizer, @unchecked Sendable {
    let manager: StreamingUnifiedAsrManager
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioChunk.sampleRate, channels: 1, interleaved: false)!
    /// The list and thresholds boosting holds now (changed only under the speech lock).
    private var applied: (lines: [String], thresholds: VocabularyThresholds)?

    init(manager: StreamingUnifiedAsrManager) {
        self.manager = manager
    }

    func setVocabulary(_ lines: [String], thresholds: VocabularyThresholds) async {
        let entries = CustomWords(lines).entries
        if let applied, applied.lines == lines, applied.thresholds == thresholds { return }
        // Nothing listed and nothing boosted: nothing to do (the CTC model isn't loaded for nothing).
        if applied == nil, entries.isEmpty { return }
        do {
            let (ctc, tokenizer) = try await SharedCtc.shared.models()
            let terms = entries.compactMap { entry -> CustomVocabularyTerm? in
                let ids = tokenizer.encode(entry.word)
                return ids.isEmpty ? nil : CustomVocabularyTerm(text: entry.word, aliases: entry.aliases.isEmpty ? nil : entry.aliases, ctcTokenIds: ids)
            }
            try await manager.configureVocabularyBoosting(
                vocabulary: CustomVocabularyContext(terms: terms), ctcModels: ctc,
                thresholds: VocabularyBoostingSession.Thresholds(cbw: thresholds.cbw, minSimilarity: thresholds.minSimilarity))
            applied = (lines, thresholds)
        } catch {
            // Best effort: without boosting the words still get their spelling (`CustomWords.apply`).
            Logger(subsystem: "dev.mindora", category: "speech").error(
                "Custom words couldn't boost recognition: \(String(describing: error), privacy: .public)")
        }
    }

    func feed(_ samples: [Float]) async throws -> String {
        guard !samples.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return await manager.getPartialTranscript()
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try await manager.appendAudio(buffer)
        try await manager.processBufferedAudio()
        return await manager.getPartialTranscript()
    }

    func finish() async throws -> String {
        let text = try await manager.finish()
        try await manager.reset()
        return text
    }

    func reset() async {
        try? await manager.reset()
    }
}

/// Hindi, or any of its 121 languages detected per line: Nemotron 3.5 multilingual at 560 ms.
private final class NemotronRecognizer: LiveRecognizer, @unchecked Sendable {
    let manager: StreamingNemotronMultilingualAsrManager
    private var applied: [String]?

    init(manager: StreamingNemotronMultilingualAsrManager) {
        self.manager = manager
    }

    /// Nemotron's boost is greedy and can't take back an over-fire, so its list holds names only
    /// (capitalized terms); it has no thresholds to set.
    func setVocabulary(_ lines: [String], thresholds: VocabularyThresholds) async {
        let names = CustomWords(lines).entries.filter { $0.word.first?.isUppercase == true }
        let key = names.map { $0.word + ":" + $0.aliases.joined(separator: ",") }
        guard key != applied else { return }
        applied = key
        await manager.setCustomVocabulary(names.map { CustomVocabularyTerm(text: $0.word, aliases: $0.aliases.isEmpty ? nil : $0.aliases) })
    }

    func feed(_ samples: [Float]) async throws -> String {
        if !samples.isEmpty { _ = try await manager.process(samples: samples) }
        return await manager.getPartialTranscript()
    }

    func finish() async throws -> String {
        let text = try await manager.finish()
        await manager.reset()
        return text
    }

    func reset() async {
        await manager.reset()
    }
}

/// The CTC keyword spotter that vocabulary boosting needs (110M), loaded once for every English
/// recognizer (MQ2): calls to it run under the speech lock, one at a time.
actor SharedCtc {
    static let shared = SharedCtc()
    private var loaded: (CtcModels, CtcTokenizer)?
    private var loading: Task<(CtcModels, CtcTokenizer), any Error>?

    func models() async throws -> (CtcModels, CtcTokenizer) {
        if let loaded { return loaded }
        if let loading { return try await loading.value }
        let task = Task { () -> (CtcModels, CtcTokenizer) in
            let folder = SpeechDownloads.ctcFolder
            let ctc = try await CtcModels.downloadAndLoad(to: folder, variant: .ctc110m)
            return (ctc, try await CtcTokenizer.load(from: folder))
        }
        loading = task
        do {
            let models = try await task.value
            loaded = models
            loading = nil
            return models
        } catch {
            loading = nil
            throw error
        }
    }
}

/// Loads and keeps the live recognizers: one per track, warmed at launch so the first meeting
/// doesn't wait for a download or the Neural Engine's first compile (M1.3).
public actor LiveSpeech {
    public static let shared = LiveSpeech()

    public enum Status: Sendable, Equatable {
        case notLoaded
        case loading(String)
        case ready
        case failed(String)
    }

    public private(set) var status = Status.notLoaded
    private var key = ""
    private var idle: [any LiveRecognizer] = []
    /// The pool for `key` finished loading (its recognizers may be out in a meeting now).
    private var poolReady = false
    private var loading: Task<Void, any Error>?
    private let log = Logger(subsystem: "dev.mindora", category: "speech")
    private static let models = SpeechModels.base.appending(path: "Models", directoryHint: .isDirectory)

    /// The pool is kept per language: each meeting's word list is applied to a warm recognizer when
    /// it's checked out, and between its lines (MQ2), so a changed list never reloads a model.
    static func key(_ language: String, _ words: [String]) -> String {
        language
    }

    /// Loads two recognizers for this language (downloading the model the first time), with these
    /// words to start. A different language replaces the ones loaded before.
    public func prepare(language: String, customWords: [String]) async throws {
        let wanted = Self.key(language, customWords)
        if wanted == key, poolReady || idle.count >= 2 { return }
        if wanted == key, let loading { return try await loading.value }
        key = wanted
        idle = []
        poolReady = false
        // An older setting's load is dropped (Q4: every one ran to the end, one after another, under
        // the lock that captions and dictation need).
        loading?.cancel()
        let task = Task {
            for _ in 0..<2 {
                guard self.key == wanted, !Task.isCancelled else { throw CancellationError() }
                // A warm-up: captions and dictation in progress go first.
                let recognizer = try await self.load(language: language, customWords: customWords, priority: .background, onlyFor: wanted)
                self.keep(recognizer, for: wanted)
            }
        }
        loading = task
        do {
            try await task.value
            // Only the load for the current setting reports, and clears `loading` (Q4).
            guard key == wanted else { return }
            poolReady = true
            status = .ready
            loading = nil
        } catch {
            guard key == wanted else { return }
            status = .failed(String(describing: error))
            log.error("Live transcription failed to load: \(String(describing: error), privacy: .public)")
            loading = nil
            throw error
        }
    }

    /// A recognizer for one track; give it back with `checkin` when the meeting ends.
    func checkout(language: String, customWords: [String]) async throws -> any LiveRecognizer {
        let wanted = Self.key(language, customWords)
        if wanted != key || idle.isEmpty {
            // A pool load superseded while this waited throws CancellationError: a fresh recognizer is
            // loaded below instead (review fix: the meeting lost its live captions).
            if wanted == key, let loading { try? await loading.value }
            if wanted != key || idle.isEmpty {
                return try await load(language: language, customWords: customWords)
            }
        }
        return idle.removeLast()
    }

    func checkin(_ recognizer: any LiveRecognizer, language: String, customWords: [String]) {
        keep(recognizer, for: Self.key(language, customWords))
    }

    private func keep(_ recognizer: any LiveRecognizer, for wanted: String) {
        if wanted == key, idle.count < 2 { idle.append(recognizer) }
    }

    /// `onlyFor`: a warm-up for that setting, given up if a newer one comes before the lock is had.
    private func load(
        language: String, customWords: [String], priority: SpeechPriority = .live, onlyFor wanted: String? = nil
    ) async throws -> any LiveRecognizer {
        let started = ContinuousClock.now
        status = .loading(language == "en" ? "Preparing live transcription…" : "Preparing live transcription (Hindi, Gujarati and more)…")
        let log = log
        do {
            // Any download first, outside the lock (R3); then one model load or call at a time
            // (FluidAudio #661).
            try await Self.download(language: language, customWords: customWords, log: log) { fraction, what in
                Task { await self.downloading(fraction, what) }
            }
            let recognizer = try await SpeechEngine.shared.exclusive(priority) {
                // Checked again under the lock (review fix): cancelling the task didn't stop a build
                // already waiting for it.
                if let wanted, await self.key != wanted { throw CancellationError() }
                return try await Self.build(language: language, customWords: customWords, log: log) { fraction, what in
                    Task { await self.downloading(fraction, what) }
                }
            }
            status = .ready
            log.notice("Live recognizer (\(language, privacy: .public)) ready in \(String(describing: ContinuousClock.now - started), privacy: .public)")
            return recognizer
        } catch {
            status = .failed(String(describing: error))
            log.error("Live recognizer (\(language, privacy: .public)) failed to load: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// Nemotron's prompt for the setting; nil detects. Gujarati comes out phonetically in
    /// Devanagari, which `LiveTranscriber` converts to Gujarati script.
    static func nemotronLanguage(_ language: String) -> String? {
        switch language {
        case "hi": "hi-IN"
        case "gu": "hi-IN"  // Its gu-IN prompt writes <unk>: the vocabulary has no Gujarati letters.
        default: nil
        }
    }

    /// Fetches what `build` will load for this language and these words, before the speech lock is
    /// taken (R3): a first download can take minutes, and live captions and dictation need the lock.
    /// Nothing touches the network when the files are there. The custom-words model is best effort,
    /// as in `build`.
    static func download(
        language: String, customWords: [String], log: Logger, progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        if language == "en" {
            try await SpeechDownloads.unified { progress($0.fractionCompleted, "the live transcription model") }
            guard !CustomWords(customWords).entries.isEmpty else { return }
            do {
                try await SpeechDownloads.ctc()
            } catch {
                log.error("The custom-words model couldn't download: \(String(describing: error), privacy: .public)")
            }
            return
        }
        try await SpeechDownloads.nemotron(languageCode: Self.nemotronLanguage(language) ?? "auto") {
            progress($0.fractionCompleted, "the multilingual model (about 600 MB)")
        }
    }

    /// Loads a recognizer. Call under the speech lock, after `download`: the FluidAudio calls here
    /// fetch only what `download` couldn't.
    static func build(
        language: String, customWords: [String], log: Logger, progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> any LiveRecognizer {
        if language == "en" {
            let manager = StreamingUnifiedAsrManager(config: SpeechDownloads.unifiedConfig)
            try await manager.loadModels(to: models, progressHandler: { progress($0.fractionCompleted, "the live transcription model") })
            // One CTC model for every recognizer that boosts words (`SharedCtc`), loaded on first use.
            let recognizer = UnifiedRecognizer(manager: manager)
            await recognizer.setVocabulary(customWords, thresholds: .meeting)
            return recognizer
        }
        let code = Self.nemotronLanguage(language) ?? "auto"
        let folder = try await StreamingNemotronMultilingualAsrManager.downloadVariant(
            languageCode: code, chunkMs: 560, to: models,
            progressHandler: { progress($0.fractionCompleted, "the multilingual model (about 600 MB)") })
        let manager = StreamingNemotronMultilingualAsrManager()
        try await manager.loadModels(from: folder)
        await manager.setLanguage(Self.nemotronLanguage(language))
        let recognizer = NemotronRecognizer(manager: manager)
        await recognizer.setVocabulary(customWords, thresholds: .meeting)
        return recognizer
    }

    private func downloading(_ fraction: Double, _ what: String) {
        guard case .loading = status, fraction < 1 else { return }
        status = .loading("Downloading \(what)… \(Int(fraction * 100))%")
    }
}

/// Transcribes one track live (M1.3): Silero VAD finds where each line starts and ends; while
/// someone speaks, the line's audio streams into a recognizer and its text so far comes out as a
/// caption; when they stop, the recognizer's final text becomes the transcript line. If the live
/// model can't load, it falls back to Parakeet v2 on each finished line.
public struct LiveTranscriber: SpeechTranscriber {
    /// Seconds of audio kept while the models load or voice detection isn't there yet (Q3): ten
    /// minutes (about 38 MB a track) covers a first-run download without keeping a whole meeting.
    static let backlog = 600.0

    public let language: String
    public let customWords: [String]
    /// `.live` for a meeting's captions; `.background` for the after-call transcription job, so
    /// live captions and dictation go first for the speech models (R3).
    public let priority: SpeechPriority
    /// The recording's live word list (MQ2's `LiveMeetingTerms`), read as each line starts; nil
    /// keeps `customWords` for the whole run.
    public let vocabulary: (@Sendable () -> (terms: [String], version: Int)?)?

    public init(
        language: String, customWords: [String], priority: SpeechPriority = .live,
        vocabulary: (@Sendable () -> (terms: [String], version: Int)?)? = nil
    ) {
        self.language = language
        self.customWords = customWords
        self.priority = priority
        self.vocabulary = vocabulary
    }

    public func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: MindoraCore.Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
        let (language, words, priority, vocabulary) = (language, customWords, priority, vocabulary)
        let wordList = CustomWords(customWords)
        let gujarati = language == "gu"
        // Custom spelling, and Gujarati speech (written in Devanagari by the model) in Gujarati script.
        let spelling: @Sendable (String) -> String = { text in
            let spelled = wordList.apply(to: text)
            return gujarati ? IndicScript.gujarati(fromDevanagari: spelled) : spelled
        }
        return AsyncStream { continuation in
            let worker = Task {
                let engine = SpeechEngine.shared
                let ready = Mutex(false)
                // Keep taking audio while the models load, so nothing said meanwhile is lost.
                let preparing = Task { () -> (any LiveRecognizer)? in
                    defer { ready.withLock { $0 = true } }
                    try? await engine.prepareVoice()
                    if let recognizer = try? await LiveSpeech.shared.checkout(language: language, customWords: words) { return recognizer }
                    try? await engine.prepare()  // The fallback: Parakeet v2 per finished line.
                    return nil
                }
                var recognizer: (any LiveRecognizer)?
                var started = false
                var buffer = UtteranceBuffer()
                var voice: VadStreamState?
                var lineStart = 0.0
                var lastCaption = ""
                var lineBroken = false  // A recognizer call failed mid-line; it's redone whole at the end.
                var nextVoiceTry = ContinuousClock.now + .seconds(30)  // The first try is the meeting's own.
                var voiceRetry = 30
                var detectFailures = 0
                var voiceOffset = 0
                var listVersion: Int?  // The live list's version the recognizer holds (MQ2).

                /// Between lines: a pooled recognizer gets this run's words, then the live list when it changes.
                func applyVocabulary(first: Bool) async {
                    guard let recognizer else { return }
                    if let live = vocabulary?() {
                        guard live.version != listVersion else { return }
                        listVersion = live.version
                        await engine.exclusive(priority) { await recognizer.setVocabulary(live.terms, thresholds: .meeting) }
                    } else if first {
                        await engine.exclusive(priority) { await recognizer.setVocabulary(words, thresholds: .meeting) }
                    }
                }

                func caption() async {
                    guard let recognizer, !lineBroken, let audio = buffer.takeOpenAudio(), !audio.isEmpty else { return }
                    guard let text = try? await engine.exclusive(priority, { try await recognizer.feed(audio) }) else {
                        lineBroken = true
                        return
                    }
                    let trimmed = spelling(text.trimmingCharacters(in: .whitespacesAndNewlines))
                    guard !trimmed.isEmpty, trimmed != lastCaption else { return }
                    lastCaption = trimmed
                    // It covers the audio fed so far, not what has arrived since.
                    let end = buffer.time(at: buffer.openAudioEnd ?? buffer.endIndex)
                    continuation.yield(TranscriptSegment(
                        speaker: speaker, start: lineStart - origin, end: end - origin, text: trimmed, isPartial: true))
                }

                func lineEnded(_ utterance: UtteranceBuffer.Utterance, taken: Int) async {
                    lastCaption = ""
                    var text: String?
                    if let recognizer {
                        if !lineBroken {
                            let tail = Array(utterance.samples.dropFirst(taken))
                            text = try? await engine.exclusive(priority) {
                                _ = try await recognizer.feed(tail)
                                return try await recognizer.finish()
                            }
                        }
                        if text == nil {
                            // A failed call leaves the decoder mid-line: start clean, try the whole line once more.
                            text = try? await engine.exclusive(priority) {
                                await recognizer.reset()
                                _ = try await recognizer.feed(utterance.samples)
                                return try await recognizer.finish()
                            }
                            if text == nil { await engine.exclusive(priority) { await recognizer.reset() } }
                        }
                    } else {
                        text = try? await engine.transcribe(utterance.samples, priority: priority)
                    }
                    lineBroken = false
                    guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                        // No line to replace the caption: clear it instead.
                        continuation.yield(TranscriptSegment(
                            speaker: speaker, start: utterance.startTime - origin, end: utterance.endTime - origin, text: "", isPartial: true))
                        return
                    }
                    continuation.yield(TranscriptSegment(
                        speaker: speaker, start: utterance.startTime - origin, end: utterance.endTime - origin, text: spelling(text)))
                }

                func drain() async {
                    if !started {
                        if !ready.withLock({ $0 }) {
                            // A file (the after-call job) waits for the models: its reader is paced by
                            // what's taken, so nothing need be dropped (review fix). Live audio keeps
                            // only the last ten minutes meanwhile (Q3).
                            guard priority == .background else {
                                buffer.discardUnexamined(keeping: Self.backlog)
                                return
                            }
                            _ = await preparing.value
                        }
                        recognizer = await preparing.value
                        started = true
                        await applyVocabulary(first: true)
                    }
                    if voice == nil {
                        if !(await engine.isVoiceReady), ContinuousClock.now >= nextVoiceTry {
                            // Voice detection didn't load (offline on first launch, a failed download):
                            // tried again now and then (Q3), in the background so the audio keeps
                            // being taken meanwhile (review fix).
                            nextVoiceTry = ContinuousClock.now + .seconds(voiceRetry)
                            voiceRetry = min(voiceRetry * 2, 300)
                            Task { try? await engine.prepareVoice() }
                        }
                        guard await engine.isVoiceReady, let state = try? await engine.newVoiceState() else {
                            buffer.discardUnexamined(keeping: Self.backlog)
                            return
                        }
                        voice = state
                        // Its sample count starts at 0 here, where the buffer may have skipped ahead.
                        voiceOffset = buffer.examinedIndex
                    }
                    while let state = voice, let frame = buffer.nextFrame() {
                        guard let result = try? await engine.detectVoice(frame, state: state, priority: priority) else {
                            // Retried next time, keeping the detector in step (Q3); a frame that keeps
                            // failing is let go, so the buffer can't grow without end, and the offset
                            // covers the samples the detector never saw.
                            detectFailures += 1
                            if detectFailures < 3 {
                                buffer.returnFrame()
                            } else {
                                detectFailures = 0
                                voiceOffset += buffer.frameLength
                            }
                            break
                        }
                        detectFailures = 0
                        voice = result.state
                        let at = voiceOffset + (result.event?.sampleIndex ?? 0)
                        switch result.event?.kind {
                        case .speechStart?:
                            await applyVocabulary(first: false)
                            buffer.speechStarted(at: at)
                            lineStart = buffer.time(at: at)
                        case .speechEnd?:
                            let taken = buffer.openAudioTaken
                            if let utterance = buffer.speechEnded(at: at) {
                                await lineEnded(utterance, taken: taken)
                            }
                        case nil:
                            break
                        }
                        if buffer.isOpenTooLong {
                            // Speech with no pause for 30 s: stored as a line now, and the next one goes on (Q3).
                            let taken = buffer.openAudioTaken
                            if let utterance = buffer.split() {
                                await lineEnded(utterance, taken: taken)
                                lineStart = utterance.endTime
                            }
                        }
                        if buffer.isInUtterance { await caption() }
                        buffer.trim()
                    }
                }

                for await chunk in chunks {
                    buffer.append(chunk)
                    await drain()
                }
                _ = await preparing.value
                ready.withLock { $0 = true }
                await drain()
                let taken = buffer.openAudioTaken
                if let last = buffer.finish() {
                    await lineEnded(last, taken: taken)
                }
                if let recognizer { await LiveSpeech.shared.checkin(recognizer, language: language, customWords: words) }
                continuation.finish()
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }
}

import FluidAudio
import Foundation
import MindoraCore
import os

/// Where Mindora keeps its speech models and where they come from.
///
/// | Model | Source (Hugging Face) | Licence |
/// |---|---|---|
/// | Parakeet TDT 0.6B v2, English | FluidInference/parakeet-tdt-0.6b-v2-coreml | CC-BY-4.0 |
/// | Silero VAD v6.2.1 | FluidInference/silero-vad-coreml | MIT |
///
/// Missing models download on first use. A complete copy in FluidAudio's shared
/// cache (left by apps such as FluidVoice) is cloned instead: on APFS that's
/// instant and takes no extra space.
public enum SpeechModels {
    /// `~/Library/Application Support/Mindora/models/fluidaudio`; FluidAudio adds `Models/<repo>`.
    public static let base = URL.applicationSupportDirectory.appending(path: "Mindora/models/fluidaudio", directoryHint: .isDirectory)
    /// FluidAudio's folder name for the model; older releases used `parakeet-tdt-0.6b-v2-coreml`.
    static let asrFolder = base.appending(path: "Models/parakeet-tdt-0.6b-v2", directoryHint: .isDirectory)
    static let asrFiles = ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecision.mlmodelc", "parakeet_vocab.json"]

    /// Copies (on APFS: clones) a complete Parakeet v2 folder from FluidAudio's shared cache.
    static func adoptSharedCopyIfNeeded() {
        let manager = FileManager.default
        func isComplete(_ folder: URL) -> Bool {
            asrFiles.allSatisfy { manager.fileExists(atPath: folder.appending(path: $0).path) }
        }
        guard !isComplete(asrFolder) else { return }
        let shared = URL.applicationSupportDirectory.appending(path: "FluidAudio/Models", directoryHint: .isDirectory)
        let candidates = ["parakeet-tdt-0.6b-v2", "parakeet-tdt-0.6b-v2-coreml"].map { shared.appending(path: $0) }
        guard let source = candidates.first(where: isComplete) else { return }
        try? manager.createDirectory(at: asrFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? manager.removeItem(at: asrFolder)
        try? manager.copyItem(at: source, to: asrFolder)
    }
}

/// Who's waiting for the speech models (R3): live work (meeting captions, dictation) goes ahead
/// of background work (speaker naming, the after-call transcription, Models-page downloads).
public enum SpeechPriority: Sendable, Equatable {
    case live
    case background
}

/// Runs all speech models for every track, one call at a time: FluidAudio's Core ML
/// managers crashed when two ran at once (FluidAudio issue #661).
public actor SpeechEngine {
    public static let shared = SpeechEngine()

    public enum Status: Sendable, Equatable {
        case notLoaded
        case loading(String)
        case ready
        case failed(String)
    }

    public private(set) var status = Status.notLoaded
    private let log = Logger(subsystem: "dev.mindora", category: "speech")
    private var asr: AsrManager?
    private var vad: VadManager?
    private var decoderLayers = 2
    private var loading: Task<Void, any Error>?

    /// Loads the models, downloading any that are missing. Safe to call any number of times.
    public func prepare() async throws {
        if asr != nil, vad != nil { return }
        if let loading {
            return try await loading.value
        }
        let task = Task { try await self.load() }
        loading = task
        do {
            try await task.value
        } catch {
            loading = nil
            status = .failed(String(describing: error))
            log.error("Speech models failed to load: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    public var isReady: Bool { asr != nil && vad != nil }
    public var isVoiceReady: Bool { vad != nil }

    private var voiceLoading: Task<Void, any Error>?

    /// Loads only voice detection, which live transcription needs (its recognizers load in
    /// `LiveSpeech`). Callers at the same moment share one load.
    public func prepareVoice() async throws {
        if vad != nil { return }
        if let voiceLoading { return try await voiceLoading.value }
        let task = Task {
            try await SpeechDownloads.vad()  // Before the lock (R3): a download mustn't hold up live speech.
            let vad = try await self.exclusive { try await VadManager(config: .default, modelDirectory: SpeechModels.base) }
            self.vad = self.vad ?? vad
        }
        voiceLoading = task
        defer { voiceLoading = nil }
        try await task.value
    }

    // One model call at a time, across every track and model (FluidAudio issue #661).
    private var locked = false
    private var waiters: [(priority: SpeechPriority, continuation: CheckedContinuation<Void, Never>)] = []

    /// Runs `body` while no other speech model call runs. When the lock frees up, the oldest live
    /// waiter goes next; background waiters go in turn once no live one waits (R3). A call can't
    /// be interrupted, so live work waits at most for the call already running.
    public func exclusive<T: Sendable>(
        _ priority: SpeechPriority = .live, _ body: @Sendable () async throws -> T
    ) async rethrows -> T {
        if locked {
            await withCheckedContinuation { waiters.append((priority, $0)) }  // Handed over with the lock held.
        } else {
            locked = true
        }
        defer {
            if let next = Self.next(waiters.map(\.priority)) {
                waiters.remove(at: next).continuation.resume()
            } else {
                locked = false
            }
        }
        return try await body()
    }

    /// Which waiter gets the lock: the first live one, else the first in line; nil when none waits.
    static func next(_ waiting: [SpeechPriority]) -> Int? {
        waiting.firstIndex(of: .live) ?? (waiting.isEmpty ? nil : 0)
    }

    /// Calls waiting for the lock (tests).
    var waitingCount: Int { waiters.count }
    /// Whether a call holds the lock (tests).
    var isLocked: Bool { locked }

    private func load() async throws {
        let started = ContinuousClock.now
        log.info("Loading speech models from \(SpeechModels.base.path, privacy: .public)")
        status = .loading("Preparing the speech model…")
        SpeechModels.adoptSharedCopyIfNeeded()
        if !AsrModels.modelsExist(at: SpeechModels.asrFolder, version: .v2) {
            // Downloaded outside the lock (R3), so live captions and dictation keep running meanwhile.
            status = .loading("Downloading the speech model (about 460 MB)…")
            try await SpeechDownloads.asr { progress in
                Task { await self.downloaded(progress.fractionCompleted) }
            }
        }
        let models = try await exclusive {
            // On disk by now. Should the plain download have missed a file, FluidAudio's own
            // download fills it in here, under the lock as before.
            if AsrModels.modelsExist(at: SpeechModels.asrFolder, version: .v2) {
                return try AsrModels.loadLocal(from: SpeechModels.asrFolder, version: .v2)
            }
            return try await AsrModels.downloadAndLoad(to: SpeechModels.asrFolder, version: .v2)
        }
        // Loading a model while another runs is what crashed FluidAudio (#661): one at a time.
        let asr = try await exclusive {
            let asr = AsrManager(config: .default)
            try await asr.loadModels(models)
            return asr
        }
        decoderLayers = await asr.decoderLayerCount
        status = .loading("Preparing voice detection…")
        try await prepareVoice()
        self.asr = asr
        status = .ready
        log.notice("Speech models ready in \(String(describing: ContinuousClock.now - started), privacy: .public)")
    }

    private func downloaded(_ fraction: Double) {
        guard case .loading = status else { return }
        status = .loading("Downloading the speech model… \(Int(fraction * 100))%")
    }

    func newVoiceState() async throws -> VadStreamState {
        guard let vad else { throw ASRError.notInitialized }
        return await vad.makeStreamState()
    }

    func detectVoice(_ frame: [Float], state: VadStreamState, priority: SpeechPriority = .live) async throws -> VadStreamResult {
        guard let vad else { throw ASRError.notInitialized }
        return try await exclusive(priority) { try await vad.processStreamingChunk(frame, state: state) }
    }

    /// Text for one utterance of 16 kHz mono audio.
    func transcribe(_ samples: [Float], priority: SpeechPriority = .live) async throws -> String {
        guard let asr else { throw ASRError.notInitialized }
        let minimum = Int(0.3 * AudioChunk.sampleRate)  // Parakeet's shortest input.
        let audio = samples.count >= minimum ? samples : samples + Array(repeating: 0, count: minimum - samples.count)
        let layers = decoderLayers
        return try await exclusive(priority) {
            var state = TdtDecoderState.make(decoderLayers: layers)
            return try await asr.transcribe(audio, decoderState: &state).text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// Transcribes one track: Silero VAD finds the utterances and Parakeet TDT turns
/// each into punctuated English text.
public struct ParakeetTranscriber: SpeechTranscriber {
    public let engine: SpeechEngine

    public init(engine: SpeechEngine = .shared) {
        self.engine = engine
    }

    public func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: MindoraCore.Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
        let engine = engine
        return AsyncStream { continuation in
            let worker = Task {
                // Keep taking audio while the models load (a first run may download them),
                // so nothing said in the meantime is lost.
                let preparing = Task { try await engine.prepare() }
                var buffer = UtteranceBuffer()
                var voice: VadStreamState?

                func emit(_ utterance: UtteranceBuffer.Utterance) async {
                    guard let text = try? await engine.transcribe(utterance.samples), !text.isEmpty else { return }
                    continuation.yield(TranscriptSegment(
                        speaker: speaker, start: utterance.startTime - origin, end: utterance.endTime - origin, text: text))
                }

                var detectFailures = 0
                var voiceOffset = 0

                func drain() async {
                    if voice == nil {
                        // Not ready: only the last ten minutes wait (Q3), not the whole recording.
                        guard await engine.isReady, let state = try? await engine.newVoiceState() else {
                            buffer.discardUnexamined(keeping: LiveTranscriber.backlog)
                            return
                        }
                        voice = state
                        voiceOffset = buffer.examinedIndex  // Its count starts at 0 here (review fix).
                    }
                    while let state = voice, let frame = buffer.nextFrame() {
                        guard let result = try? await engine.detectVoice(frame, state: state) else {
                            // Retried next time so the detector stays in step; let go if it keeps failing (Q3).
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
                        case .speechStart?: buffer.speechStarted(at: at)
                        case .speechEnd?:
                            if let utterance = buffer.speechEnded(at: at) {
                                await emit(utterance)
                            }
                        case nil: break
                        }
                        // No pause for 30 s: a line now, and the speech goes on in the next (Q3).
                        if buffer.isOpenTooLong, let utterance = buffer.split() { await emit(utterance) }
                        buffer.trim()
                    }
                }

                for await chunk in chunks {
                    buffer.append(chunk)
                    await drain()
                }
                _ = try? await preparing.value
                await drain()
                if let last = buffer.finish() {
                    await emit(last)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }
}

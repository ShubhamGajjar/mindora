@preconcurrency import CoreML
import FluidAudio
import Foundation
import MindoraCore
import os

/// The echo-cancelling model (M1.8): FluidAudio's LocalVQE, a streaming on-device model for
/// echo cancellation, noise suppression and dereverberation at 16 kHz.
///
/// | Model | Source (Hugging Face) | Licence |
/// |---|---|---|
/// | LocalVQE v1.3 (4.8M), Core ML, 256 ms per call | FluidInference/localvqe-coreml | Apache-2.0 |
///
/// Downloaded on first use into `models/fluidaudio/Models/localvqe` (about 20 MB),
/// loaded once and shared: every meeting opens its own stream on it.
public actor EchoModels {
    public static let shared = EchoModels()

    public let config: LocalVqeConfig
    private var manager: LocalVqeManager?
    private var loading: Task<LocalVqeManager, any Error>?
    private let log = Logger(subsystem: "dev.mindora", category: "echo")

    /// Where the model lives once downloaded.
    public nonisolated var modelURL: URL {
        SpeechModels.base.appending(path: "Models/localvqe", directoryHint: .isDirectory)
            .appending(path: ModelNames.LocalVQE.modelFile(variant: config.variant, chunk: config.chunk))
    }

    public init(config: LocalVqeConfig = LocalVqeConfig(variant: .v13, chunk: .batch256ms, computeUnits: .cpuOnly)) {
        self.config = config
    }

    /// A new model session; loads (and on first use downloads) the model.
    public func session() async throws -> any EchoModel {
        LocalVqeSession(stream: try await load().makeStream())
    }

    /// Loads the model; calls at the same moment share one load.
    public func load() async throws -> LocalVqeManager {
        if let manager { return manager }
        if let loading { return try await loading.value }
        let config = config
        let task = Task { () throws -> LocalVqeManager in
            let started = ContinuousClock.now
            // Downloaded outside the lock (R3): a meeting's captions need it meanwhile.
            try await SpeechDownloads.localVqe(config)
            let file = ModelNames.LocalVQE.modelFile(variant: config.variant, chunk: config.chunk)
            // Loading a Core ML model while another runs crashed FluidAudio (#661): one at a time.
            let manager = try await SpeechEngine.shared.exclusive { () throws -> LocalVqeManager in
                let models = try await ModelHub.loadModels(
                    .localVqe, modelNames: [file],
                    directory: SpeechModels.base.appending(path: "Models", directoryHint: .isDirectory),
                    computeUnits: config.computeUnits,
                    variant: ModelNames.LocalVQE.variantKey(variant: config.variant, chunk: config.chunk))
                guard let model = models[file] else { throw LocalVqeError.modelLoadingFailed("\(file) missing after download") }
                return LocalVqeManager(config: config, model: model)
            }
            Logger(subsystem: "dev.mindora", category: "echo")
                .notice("Echo model ready in \(String(describing: ContinuousClock.now - started), privacy: .public)")
            return manager
        }
        loading = task
        do {
            let manager = try await task.value
            self.manager = manager
            loading = nil
            return manager
        } catch {
            loading = nil
            log.error("Echo model failed to load: \(String(describing: error), privacy: .public)")
            throw error
        }
    }
}

/// One LocalVQE stream as an `EchoModel`. Its output lags its input by one 16 ms hop plus
/// whatever is waiting for a whole 256 ms call; `flush` hands back the rest.
struct LocalVqeSession: EchoModel {
    let stream: LocalVqeStream

    func enhance(mic: [Float], reference: [Float]) async throws -> [Float] {
        try await stream.enhance(mic: mic, reference: reference)
    }

    func flush() async throws -> [Float] {
        try await stream.flush()
    }

    func reset() async throws {
        try await stream.reset()
    }
}

/// Echo cancellation for meetings (M1.8): the Core `EchoCanceller` on LocalVQE, saving the
/// cleaned mic as the Me track.
public struct LocalVqeEchoCanceller: EchoCancelling {
    public let models: EchoModels
    public let options: EchoCanceller.Options
    /// Write failures of the cleaned Me track (R3); thread-safe, shared by every copy of this value.
    private let health = TrackHealth()

    public init(models: EchoModels = .shared, options: EchoCanceller.Options = EchoCanceller.Options()) {
        self.models = models
        self.options = options
    }

    /// The cleaned Me track's file isn't being written (a full disk, say).
    public var problem: CaptureProblem? {
        health.notSavingReason.map { .notSaving(track: .me, reason: $0) }
    }

    /// Throws when `recording` can't be created: it's the only copy of the Me track, so the
    /// meeting fails to start, as it did when the mic's own track couldn't be created.
    public func cancel(mic: AsyncStream<AudioChunk>, reference: AsyncStream<AudioChunk>, recording: URL?) throws -> AsyncStream<AudioChunk> {
        let models = models
        let makeCanceller = { EchoCanceller(options: options, makeModel: { try await models.session() }) }
        guard let recording else { return makeCanceller().run(mic: mic, reference: reference) }
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .unbounded)
        let processor: TrackProcessor
        do {
            processor = try TrackProcessor(continuation: continuation, recording: recording, health: health)
        } catch {
            Logger(subsystem: "dev.mindora", category: "echo")
                .error("The Me track couldn't be saved: \(String(describing: error), privacy: .public)")
            continuation.finish()
            throw error
        }
        let cleaned = makeCanceller().run(mic: mic, reference: reference)
        let task = Task {
            for await chunk in cleaned { processor.process(speech: chunk) }
            processor.finish()  // Closes the file, then ends the stream.
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}

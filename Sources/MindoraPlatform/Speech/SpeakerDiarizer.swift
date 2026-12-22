import FluidAudio
import Foundation
import MindoraCore
import os

/// Splits a meeting's Them track into voices after the call (M1.4): FluidAudio's offline
/// pipeline (pyannote community-1 segmentation, WeSpeaker embeddings, VBx clustering), on the
/// Neural Engine. The models (about 30 MB) download into Mindora's models folder on first use.
public actor SpeakerDiarizer {
    public static let shared = SpeakerDiarizer()

    private var models: ModelsBox?

    private var loading: Task<ModelsBox, any Error>?
    private let log = Logger(subsystem: "dev.mindora", category: "speakers")
    private static let folder = SpeechModels.base.appending(path: "Models", directoryHint: .isDirectory)

    /// The voices on `them.caf` (or `them.m4a`) in a meeting folder; none without that track.
    public func diarize(folder: URL, speakers: SpeakerCount = SpeakerCount()) async throws -> Diarization {
        guard let url = ["caf", "m4a"].map({ folder.appending(path: "them.\($0)") })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) })
        else { return Diarization(turns: [], embeddings: [:]) }
        return try await diarize(url: url, speakers: speakers)
    }

    /// The voices in one audio file. `speakers` bounds how many there can be, when known
    /// (the call's attendees, the names its window showed speaking).
    public func diarize(url: URL, speakers: SpeakerCount = SpeakerCount()) async throws -> Diarization {
        let started = ContinuousClock.now
        let models = try await loaded()
        var config = OfflineDiarizerConfig()
        config.clustering.minSpeakers = speakers.min
        config.clustering.maxSpeakers = speakers.max
        if let min = speakers.min, min == speakers.max { config.clustering.numSpeakers = min }
        let manager = ManagerBox(OfflineDiarizerManager(config: config))
        manager.manager.initialize(models: models.models)
        // One model at a time across Mindora (FluidAudio #661); live captions and dictation go first (R3).
        let result = try await SpeechEngine.shared.exclusive(.background) { try await manager.manager.process(url) }
        let turns = result.segments.map {
            VoiceTurn(label: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
        }
        var embeddings = result.speakerDatabase ?? [:]
        if embeddings.isEmpty {
            // Without a speaker database, average each voice's segment embeddings.
            for (label, segments) in Dictionary(grouping: result.segments, by: \.speakerId) {
                let vectors = segments.map(\.embedding).filter { !$0.isEmpty }
                guard let first = vectors.first else { continue }
                embeddings[label] = vectors.dropFirst().reduce(first) { zip($0, $1).map(+) }
            }
        }
        log.notice("Diarized \(url.lastPathComponent, privacy: .public): \(embeddings.count) voices, \(turns.count) turns in \(String(describing: ContinuousClock.now - started), privacy: .public)")
        return Diarization(turns: turns, embeddings: embeddings)
    }

    private func loaded() async throws -> ModelsBox {
        if let models { return models }
        // Two first calls share one load (Q4), instead of loading the models twice.
        if let loading { return try await loading.value }
        let folder = Self.folder
        let task = Task<ModelsBox, any Error> {
            try await SpeechDownloads.diarizer()  // Outside the lock (R3).
            return try await SpeechEngine.shared.exclusive(.background) { ModelsBox(try await OfflineDiarizerModels.load(from: folder)) }
        }
        loading = task
        defer { loading = nil }
        let loaded = try await task.value
        models = loaded
        return loaded
    }
}

/// Core ML models and the manager are used by one call at a time (the speech lock), so handing
/// them across is safe; FluidAudio itself treats the models as read-only after loading.
private struct ModelsBox: @unchecked Sendable {
    let models: OfflineDiarizerModels
    init(_ models: OfflineDiarizerModels) { self.models = models }
}

private struct ManagerBox: @unchecked Sendable {
    let manager: OfflineDiarizerManager
    init(_ manager: OfflineDiarizerManager) { self.manager = manager }
}

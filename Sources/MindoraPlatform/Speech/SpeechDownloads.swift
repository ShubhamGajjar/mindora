import FluidAudio
import Foundation
import MindoraCore

/// Fetches a missing speech model before the speech lock is taken (R3). A download can take
/// minutes, and live captions and dictation need the lock meanwhile; the lock then covers only the
/// load, which finds the files in place. Every function returns at once, without touching the
/// network, when the model's files are already there.
///
/// Only plain downloads (`ModelHub.download`, Nemotron's `downloadVariant`) happen here: FluidAudio's
/// `AsrModels.download` and `CtcModels.download` also compile the models, and loading a model while
/// another runs is what crashed FluidAudio (#661), so that stays under the lock.
///
/// A model counts as present when its files exist. Downloads go to a staging folder and each file
/// or model folder moves into place only once all of it is there, so an interrupted download never
/// looks like a model that's present (review fix). FluidAudio's own completeness check, inside the
/// load, still repairs a model left half-finished before that (under the lock, as before; rare).
///
/// The speech lock used to keep two features from fetching the same model at once (meeting
/// captions and dictation both warm up at launch); `DownloadQueue` does that now, one download per
/// model folder at a time: the second caller waits, then finds the files in place.
enum SpeechDownloads {
    /// `…/models/fluidaudio/Models`, where FluidAudio keeps each repo's folder.
    static var models: URL { SpeechModels.base.appending(path: "Models", directoryHint: .isDirectory) }

    /// The live English recognizer's configuration (`LiveSpeech.build`, the Models page).
    static let unifiedConfig = UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 1)

    /// Parakeet TDT v2, the per-line fallback (`SpeechEngine`), into `SpeechModels.asrFolder`.
    static func asr(progress: ProgressHandler? = nil) async throws {
        try await fetch(.parakeetV2, files: Set(SpeechModels.asrFiles), progress: progress) {
            AsrModels.modelsExist(at: SpeechModels.asrFolder, version: .v2)
        }
    }

    /// Silero VAD (`SpeechEngine.prepareVoice`).
    static func vad(progress: ProgressHandler? = nil) async throws {
        try await fetch(.vad, files: ModelNames.VAD.requiredModels, progress: progress)
    }

    /// Parakeet Unified, for English captions and dictation: the same files
    /// `StreamingUnifiedAsrManager.loadModels(to:)` checks for.
    static func unified(_ config: UnifiedConfig = unifiedConfig, progress: ProgressHandler? = nil) async throws {
        let family = config.family
        let files: Set<String> = [
            family.streamingEncoderFile(precision: .int8, contextSuffix: config.contextSuffix),
            family.decoderFile, family.jointDecisionFile, family.vocab,
        ]
        try await fetch(family.repo, files: files, progress: progress)
    }

    /// The CTC model that boosts custom words, into `ctcFolder`.
    static func ctc(progress: ProgressHandler? = nil) async throws {
        let folder = ctcFolder
        try await fetch(CtcModelVariant.ctc110m.repo, files: ModelNames.CTC.requiredFiles, progress: progress) {
            CtcModels.modelsExist(at: folder)
        }
    }

    /// Where the CTC model lives in Mindora's models folder (its repo's folder, as FluidAudio names it).
    static var ctcFolder: URL {
        models.appending(path: CtcModels.defaultCacheDirectory(for: .ctc110m).lastPathComponent, directoryHint: .isDirectory)
    }

    /// Nemotron multilingual. `downloadVariant` checks its cache itself; returns the variant's folder.
    @discardableResult
    static func nemotron(languageCode: String, chunkMs: Int = 560, progress: ProgressHandler? = nil) async throws -> URL {
        let models = models
        return try await DownloadQueue.shared.run(Repo.nemotronMultilingual.folderName) {
            try await StreamingNemotronMultilingualAsrManager.downloadVariant(
                languageCode: languageCode, chunkMs: chunkMs, to: models, progressHandler: progress)
        }
    }

    /// The offline diarizer (`SpeakerDiarizer`).
    static func diarizer(progress: ProgressHandler? = nil) async throws {
        try await fetch(.diarizer, files: ModelNames.OfflineDiarizer.requiredModels, variant: "offline", progress: progress)
    }

    /// LocalVQE, for echo cancellation (`EchoModels`).
    static func localVqe(_ config: LocalVqeConfig, progress: ProgressHandler? = nil) async throws {
        let file = ModelNames.LocalVQE.modelFile(variant: config.variant, chunk: config.chunk)
        try await fetch(
            .localVqe, files: [file], variant: ModelNames.LocalVQE.variantKey(variant: config.variant, chunk: config.chunk),
            progress: progress)
    }

    /// Downloads `repo` into the models folder unless it's there (every one of `files`, or
    /// `isPresent` when given); the same download FluidAudio's loaders make, with `files` added to
    /// the repo's own list, and no compiling.
    static func fetch(
        _ repo: Repo, files: Set<String>, variant: String? = nil, progress: ProgressHandler? = nil,
        isPresent: (@Sendable () -> Bool)? = nil
    ) async throws {
        let models = models
        try await DownloadQueue.shared.run(repo.folderName) {
            let folder = models.appending(path: repo.folderName, directoryHint: .isDirectory)
            guard !(isPresent?() ?? present(files, in: folder)) else { return }
            // One staging folder per repo: its downloads run one at a time (the queue), so what's
            // there is a leftover of a crash and goes first.
            let staging = models.appending(path: ".staging-\(repo.folderName)", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: staging)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            try await ModelHub.download(repo, to: staging, variant: variant, additionalModelNames: files, progressHandler: progress)
            try moveIntoPlace(from: staging.appending(path: repo.folderName, directoryHint: .isDirectory), to: folder)
        }
    }

    /// Moves each finished file and model folder from `staging` into `folder`, replacing one of the
    /// same name: every move is a rename, so `folder` only ever holds whole ones.
    static func moveIntoPlace(from staging: URL, to folder: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        for item in try manager.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            let target = folder.appending(path: item.lastPathComponent)
            if manager.fileExists(atPath: target.path) {
                _ = try manager.replaceItemAt(target, withItemAt: item)
            } else {
                try manager.moveItem(at: item, to: target)
            }
        }
    }

    static func present(_ files: Set<String>, in folder: URL) -> Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }
    }
}

/// One download per key (a model's folder) at a time, in order of asking (R3). Each caller runs
/// its own download in its own task, so cancelling one (the Models page stopping for a recording)
/// cancels only that one.
actor DownloadQueue {
    static let shared = DownloadQueue()

    private var busy: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Runs `body` while no other `run` for `key` does.
    func run<T: Sendable>(_ key: String, _ body: @Sendable () async throws -> T) async throws -> T {
        if busy.contains(key) {
            await withCheckedContinuation { waiting[key, default: []].append($0) }  // Handed over with the key held.
        } else {
            busy.insert(key)
        }
        defer {
            if var queue = waiting[key], !queue.isEmpty {
                let next = queue.removeFirst()
                waiting[key] = queue.isEmpty ? nil : queue
                next.resume()
            } else {
                busy.remove(key)
            }
        }
        return try await body()
    }

    /// Callers waiting for `key` (tests).
    func waitingCount(_ key: String) -> Int { waiting[key]?.count ?? 0 }
}

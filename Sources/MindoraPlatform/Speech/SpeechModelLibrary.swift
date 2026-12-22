import FluidAudio
import Foundation
import MindoraCore
import os

/// Mindora's speech models on disk (M1.9): lists `SpeechModelCatalog` against
/// `models/fluidaudio/Models`, downloads one now through the same downloads the features make on
/// first use (`SpeechDownloads`), and deletes one by removing its folder (it downloads again when
/// next needed).
///
/// Downloads no longer take the speech lock (R3), but one competes with a call for the network,
/// and a deleted model would be fetched again mid-recording, so both are refused while `isBusy`
/// (a meeting recording or dictation running).
public actor SpeechModelLibrary {
    /// `…/models/fluidaudio/Models`.
    public static let folder = SpeechModels.base.appending(path: "Models", directoryHint: .isDirectory)

    private let isBusy: @Sendable () async -> Bool
    private var downloading: Set<String> = []
    private let log = Logger(subsystem: "dev.mindora", category: "models")

    public init(isBusy: @escaping @Sendable () async -> Bool) {
        self.isBusy = isBusy
    }

    public func models() -> [LibraryModel] {
        SpeechModelCatalog.models(in: Self.folder)
    }

    /// Downloads the model in `folder`; progress goes from 0 to 1.
    public nonisolated func download(_ folder: String) -> AsyncThrowingStream<ModelDownloadProgress, any Error> {
        AsyncThrowingStream { continuation in
            let isBusy = isBusy
            let task = Task {
                do {
                    try await self.begin(folder)
                    defer { Task { await self.end(folder) } }
                    continuation.yield(ModelDownloadProgress(status: "Starting", fraction: 0))
                    let fetch = Task {
                        try await Self.fetch(folder) { fraction in
                            continuation.yield(ModelDownloadProgress(status: "Downloading", fraction: fraction))
                        }
                    }
                    // A recording or dictation that starts meanwhile stops it: a big download
                    // would compete with the call for the network.
                    let watch = Task {
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(1))
                            // Cancelled because the download failed on its own: that's its error, not
                            // an interruption, even if a recording happens to be starting (Q2).
                            guard !Task.isCancelled else { return false }
                            if await isBusy() {
                                fetch.cancel()
                                return true
                            }
                        }
                        return false
                    }
                    defer { watch.cancel() }
                    do {
                        try await withTaskCancellationHandler { try await fetch.value } onCancel: { fetch.cancel() }
                    } catch {
                        watch.cancel()
                        if await watch.value { throw Self.interrupted }
                        throw error
                    }
                    continuation.yield(ModelDownloadProgress(status: "Downloaded", fraction: 1))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Removes the model's folder.
    public func delete(_ folder: String) async throws {
        guard SpeechModelCatalog.spec(folder) != nil else { throw ModelLibraryError("Mindora doesn't know the speech model \(folder).") }
        guard !downloading.contains(folder) else { throw ModelLibraryError("It's downloading; try again when it's done.") }
        if await isBusy() { throw Self.busy }
        let url = Self.folder.appending(path: folder, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        // In the folder's download queue, then under the speech lock (review fix): a download into
        // it from any feature (they run outside the lock since R3) finishes first and none starts
        // mid-delete; a load still reading it finishes first too. Downloads never take the lock, so
        // this order can't deadlock.
        try await DownloadQueue.shared.run(folder) {
            try await SpeechEngine.shared.exclusive(.background) {
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                try FileManager.default.removeItem(at: url)
            }
        }
        log.notice("Deleted the speech model \(folder, privacy: .public)")
    }

    private static let interrupted = ModelLibraryError("Stopped: a recording or dictation started. Download it again when it's done.")
    private static let busy = ModelLibraryError("Mindora is recording a meeting or taking dictation; try again when it's done.")

    private func begin(_ folder: String) async throws {
        guard SpeechModelCatalog.spec(folder) != nil else { throw ModelLibraryError("Mindora doesn't know the speech model \(folder).") }
        guard !downloading.contains(folder) else { throw ModelLibraryError("It's downloading already.") }
        if await isBusy() { throw Self.busy }
        downloading.insert(folder)
    }

    private func end(_ folder: String) {
        downloading.remove(folder)
    }

    /// The download each feature makes on first use (`SpeechDownloads`), outside the speech lock
    /// (R3): only the files, no load. The feature compiles the model the first time it uses it.
    static func fetch(_ folder: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let handler: ProgressHandler = { progress($0.fractionCompleted) }
        switch folder {
        case "parakeet-unified-en-0.6b":
            try await SpeechDownloads.unified(progress: handler)
        case "nemotron-multilingual":
            try await SpeechDownloads.nemotron(languageCode: "auto", progress: handler)
        case "parakeet-ctc-110m-coreml":
            try await SpeechDownloads.ctc(progress: handler)
        case "parakeet-tdt-0.6b-v2":
            try await SpeechDownloads.asr(progress: handler)
        case "silero-vad":
            try await SpeechDownloads.vad(progress: handler)
        case "speaker-diarization":
            try await SpeechDownloads.diarizer(progress: handler)
        case "localvqe":
            try await SpeechDownloads.localVqe(EchoModels.shared.config, progress: handler)
        default:
            throw ModelLibraryError("Mindora doesn't know the speech model \(folder).")
        }
    }

    /// The speech models as a library source.
    public nonisolated var provider: ModelLibraryProvider {
        ModelLibraryProvider(
            source: .speech, list: { await self.models() }, download: { self.download($0) },
            delete: { try await self.delete($0.key) })
    }
}

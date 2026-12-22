import Foundation
import MindoraCore
import Observation

/// Autocomplete model downloads, kept for the app's life (Q2). Held by the Autocomplete pane they
/// were lost when you switched panes while one ran: the progress went, and Download could start a
/// second copy of the same multi-GB file racing on its `.part`.
@MainActor @Observable
final class AutocompleteDownloads {
    static let shared = AutocompleteDownloads()

    /// The download running now, if any: one at a time.
    private(set) var current: (spec: AutocompleteModelSpec, progress: ModelDownloadProgress)?
    private(set) var error: String?
    /// Counts finished downloads, so views can refresh what's installed.
    private(set) var finished = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Starts `stream` unless a download is already running; `installed` runs once it succeeds.
    func start(
        _ spec: AutocompleteModelSpec, stream: AsyncThrowingStream<ModelDownloadProgress, any Error>,
        installed: @escaping @MainActor () async -> Void
    ) {
        guard current == nil else { return }
        error = nil
        current = (spec, ModelDownloadProgress(status: "Starting…", fraction: 0))
        task = Task {
            do {
                for try await step in stream { current = (spec, step) }
                try Task.checkCancellation()
                current = nil
                await installed()
                finished += 1
            } catch is CancellationError {
                current = nil
            } catch {
                current = nil
                if !Task.isCancelled { self.error = "\(spec.name) didn't download: \(error.localizedDescription)" }
            }
            task = nil
        }
    }

    func cancel() { task?.cancel() }
}

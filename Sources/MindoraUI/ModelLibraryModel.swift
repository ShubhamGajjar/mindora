import Foundation
import MindoraCore
import Observation

/// The model library on the Models page (M1.9): Mindora's speech models, Ollama's and LM
/// Studio's, each with its size, a download with progress, and a delete that asks first.
@Observable
public final class ModelLibraryModel {
    public struct SourceState: Equatable {
        public var models: [LibraryModel] = []
        public var isLoaded = false
        /// Why the list couldn't be read ("Ollama isn't running").
        public var unavailable: String?
        /// The last download or delete that failed, shown until the next action.
        public var problem: String?
    }

    public private(set) var states: [ModelLibrarySource: SourceState] = [:]
    /// Downloads under way, by `"<source>/<key>"`.
    public private(set) var downloads: [String: ModelDownloadProgress] = [:]
    /// The model whose delete is waiting for a yes.
    public var pendingDelete: LibraryModel?
    /// What's typed into each source's download field.
    public var drafts: [ModelLibrarySource: String] = [:]

    /// This Mac's memory, chip, free disk and battery, read live for the recommendations; nil until read.
    public private(set) var specs: MacSpecs?

    private let providers: [ModelLibrarySource: ModelLibraryProvider]
    private let readSpecs: @Sendable () -> MacSpecs
    private var tasks: [String: Task<Void, Never>] = [:]

    /// `specs` reads this Mac (`MacSpecsReader` in the app); it runs off the main actor.
    public init(
        speech: ModelLibraryProvider, ollama: ModelLibraryProvider, lmStudio: ModelLibraryProvider,
        specs: @escaping @Sendable () -> MacSpecs = { MacSpecs(memoryBytes: Int64(ProcessInfo.processInfo.physicalMemory)) }
    ) {
        providers = [.speech: speech, .ollama: ollama, .lmStudio: lmStudio]
        readSpecs = specs
    }

    /// A library with nothing in it, until the app gives the real sources.
    public convenience init() {
        self.init(speech: .empty(.speech), ollama: .empty(.ollama), lmStudio: .empty(.lmStudio))
    }

    /// Reads this Mac's specs again (free disk changes after every download).
    public func refreshSpecs() async {
        let read = readSpecs
        specs = await Task.detached(priority: .utility) { read() }.value
    }

    /// Whether `key` is downloading from `source`.
    public func isDownloading(_ key: String, from source: ModelLibrarySource) -> Bool {
        downloads[Self.downloadID(source, key)] != nil
    }

    /// The download under way for `key`, if any.
    public func progress(of key: String, from source: ModelLibrarySource) -> ModelDownloadProgress? {
        downloads[Self.downloadID(source, key)]
    }

    public func state(_ source: ModelLibrarySource) -> SourceState { states[source] ?? SourceState() }

    public static func downloadID(_ source: ModelLibrarySource, _ key: String) -> String { "\(source.rawValue)/\(key)" }

    public func progress(of model: LibraryModel) -> ModelDownloadProgress? { downloads[model.id] }

    /// Downloads under way for `source` whose model isn't listed yet (a new Ollama or LM Studio name).
    public func newDownloads(_ source: ModelLibrarySource) -> [(key: String, progress: ModelDownloadProgress)] {
        let prefix = "\(source.rawValue)/"
        let listed = Set(state(source).models.map(\.id))
        return downloads.filter { $0.key.hasPrefix(prefix) && !listed.contains($0.key) }
            .map { (String($0.key.dropFirst(prefix.count)), $0.value) }
            .sorted { $0.key < $1.key }
    }

    public func refresh() async {
        await refreshSpecs()
        await withTaskGroup(of: Void.self) { group in
            for source in ModelLibrarySource.allCases {
                group.addTask { await self.refresh(source) }
            }
        }
    }

    public func refresh(_ source: ModelLibrarySource) async {
        guard let provider = providers[source] else { return }
        var state = state(source)
        do {
            state.models = try await provider.list()
            state.unavailable = nil
        } catch {
            state.models = []
            state.unavailable = Self.unavailableText(source, error)
        }
        state.isLoaded = true
        // Keep a problem set while this ran.
        state.problem = states[source]?.problem
        states[source] = state
    }

    /// Starts downloading `key` (a speech folder, an Ollama or LM Studio name). `then` runs once
    /// it has finished and the list is fresh, only if it succeeded (not on a failure or Cancel).
    public func download(_ key: String, from source: ModelLibrarySource, then: (@MainActor () -> Void)? = nil) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, let provider = providers[source] else { return }
        let id = Self.downloadID(source, key)
        guard tasks[id] == nil else { return }
        setProblem(nil, for: source)
        downloads[id] = ModelDownloadProgress(status: "Starting")
        tasks[id] = Task {
            var finished = false
            var shownAt = ContinuousClock.now - .seconds(1)
            do {
                for try await progress in provider.download(key) {
                    // At most four updates a second (Q3): Ollama streams a line per chunk, and each
                    // re-ranked every model picker on the page. A new status always shows.
                    let now = ContinuousClock.now
                    guard now - shownAt >= .milliseconds(250) || progress.status != downloads[id]?.status else { continue }
                    shownAt = now
                    downloads[id] = progress
                }
                finished = !Task.isCancelled
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { setProblem("Couldn't download \(key): \(Self.text(error))", for: source) }
            }
            downloads[id] = nil
            tasks[id] = nil
            await refresh(source)
            if finished {
                await refreshSpecs()
                then?()
            }
        }
        if source != .speech { drafts[source] = "" }
    }

    public func cancelDownload(_ id: String) {
        tasks[id]?.cancel()
    }

    /// Asks before deleting.
    public func askToDelete(_ model: LibraryModel) {
        pendingDelete = model
    }

    public func delete(_ model: LibraryModel) async {
        pendingDelete = nil
        guard let provider = providers[model.source] else { return }
        setProblem(nil, for: model.source)
        do {
            try await provider.delete(model)
        } catch {
            setProblem("Couldn't delete \(model.name): \(Self.text(error))", for: model.source)
        }
        await refresh(model.source)
    }

    /// "Delete gemma4:26b (17 GB)?"
    public static func deleteTitle(_ model: LibraryModel) -> String {
        "Delete \(model.name)" + (model.bytes.map { " (\(bytes($0)))" } ?? "") + "?"
    }

    public static func deleteMessage(_ model: LibraryModel) -> String {
        switch model.source {
        case .speech: "Its folder is removed from this Mac. Mindora downloads it again the next time it's needed."
        case .ollama: "Ollama removes it from this Mac. You can download it again later."
        case .lmStudio: "Its folder moves to the Trash, so you can put it back until you empty the Trash."
        }
    }

    static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

    private func setProblem(_ problem: String?, for source: ModelLibrarySource) {
        var state = state(source)
        state.problem = problem
        states[source] = state
    }

    private static func text(_ error: any Error) -> String {
        (error as? ModelLibraryError)?.message ?? error.localizedDescription
    }

    private static func unavailableText(_ source: ModelLibrarySource, _ error: any Error) -> String {
        switch source {
        case .ollama where error is URLError: "Ollama isn't running. Start it to see and download its models."
        default: text(error)
        }
    }
}

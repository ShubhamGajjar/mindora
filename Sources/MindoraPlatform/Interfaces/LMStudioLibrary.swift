import Foundation
import MindoraCore
import Synchronization
import os

/// LM Studio's models on disk (M1.9), through its `lms` command: `lms ls --json` lists them,
/// `lms get <name> --yes` downloads one, and deleting moves the model's folder to the Trash, so
/// it can be put back. Models bundled with LM Studio (outside its downloads folder) aren't deleted.
public actor LMStudioLibrary {
    public static let defaultCommand = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".lmstudio/bin/lms")

    public let command: URL
    private let home: URL
    private let log = Logger(subsystem: "dev.mindora", category: "models")

    public init(command: URL = LMStudioLibrary.defaultCommand, home: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".lmstudio")) {
        self.command = command
        self.home = home
    }

    public nonisolated var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: command.path) }

    public func models() async throws -> [LibraryModel] {
        let listed = try await listing()
        let folders = downloadFolders()
        return listed.map { model in
            let reason: String? = switch deleteTarget(model, listed: listed, folders: folders) {
            case .success: nil
            case .failure(let error): error.message
            }
            return LibraryModel(
                key: model.modelKey, name: model.displayName ?? model.modelKey, job: model.summary, source: .lmStudio,
                bytes: model.sizeBytes, isInstalled: true, undeletableReason: reason)
        }
    }

    /// Moves the model's folder to the Trash.
    public func delete(_ key: String) async throws {
        guard let model = try await listing().first(where: { $0.modelKey == key }) else {
            throw ModelLibraryError("LM Studio doesn't list \(key) any more.")
        }
        let url = try deleteTarget(model, listed: try await listing(), folders: downloadFolders()).get()
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        log.notice("Moved the LM Studio model \(key, privacy: .public) to the Trash")
    }

    /// Runs `lms get <name> --yes`, with progress when its output shows a percentage.
    public nonisolated func download(_ name: String) -> AsyncThrowingStream<ModelDownloadProgress, any Error> {
        let command = command
        return AsyncThrowingStream { continuation in
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.hasPrefix("-") else {
                continuation.finish(throwing: ModelLibraryError("Type a model name, such as qwen/qwen3-8b."))
                return
            }
            let process = Process()
            process.executableURL = command
            process.arguments = ["get", name, "--yes"]
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            process.standardInput = FileHandle.nullDevice
            let last = Mutex(ModelDownloadProgress(status: "Starting"))
            @Sendable func consume(_ data: Data) {
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                let clean = Self.stripEscapes(text)
                let line = clean.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                    .map { $0.trimmingCharacters(in: .whitespaces) }.last(where: { !$0.isEmpty })
                let progress = last.withLock { last in
                    last = ModelDownloadProgress(status: line ?? last.status, fraction: LMStudioListing.progress(in: clean) ?? last.fraction)
                    return last
                }
                continuation.yield(progress)
            }
            continuation.onTermination = { _ in if process.isRunning { process.terminate() } }
            do {
                try process.run()
            } catch {
                continuation.finish(throwing: ModelLibraryError("Couldn't run lms: \(error.localizedDescription)"))
                return
            }
            // Read on a plain thread, in order, until the output closes; then the exit status, from
            // the termination handler (`waitUntilExit` on a queue thread can miss the exit).
            DispatchQueue.global(qos: .utility).async {
                let reader = output.fileHandleForReading
                while true {
                    let data = reader.availableData
                    if data.isEmpty { break }
                    consume(data)
                }
                exited.wait()
                if process.terminationStatus == 0 {
                    continuation.yield(ModelDownloadProgress(status: "Downloaded", fraction: 1))
                    continuation.finish()
                } else {
                    let status = last.withLock { $0.status }
                    continuation.finish(throwing: ModelLibraryError("lms get failed: \(status)"))
                }
            }
        }
    }

    /// LM Studio as a library source.
    public nonisolated var provider: ModelLibraryProvider {
        ModelLibraryProvider(
            source: .lmStudio, list: { try await self.models() }, download: { self.download($0) },
            delete: { try await self.delete($0.key) })
    }

    // MARK: - Helpers

    private func listing() async throws -> [LMStudioListing.Model] {
        guard isInstalled else { throw ModelLibraryError("LM Studio's lms command isn't installed.") }
        return try LMStudioListing.parse(try await Self.run(command, ["ls", "--json"]))
    }

    /// What deleting `model` moves to the Trash: its own .gguf file when the listing names one, or
    /// its whole folder only when nothing else lives there. A folder that holds another listed
    /// model or other quantizations is refused, so one delete never takes a second model with it.
    func deleteTarget(_ model: LMStudioListing.Model, listed: [LMStudioListing.Model], folders: [String]) -> Result<URL, ModelLibraryError> {
        let downloads = downloadsFolder().standardizedFileURL
        guard let relative = LMStudioListing.folder(for: model, among: folders) else {
            return .failure(ModelLibraryError("Its folder isn't in LM Studio's downloads folder (it may come with LM Studio); remove it in LM Studio."))
        }
        let folder = downloads.appending(path: relative, directoryHint: .isDirectory).standardizedFileURL
        guard folder.path.hasPrefix(downloads.path + "/") else {
            return .failure(ModelLibraryError("It isn't in LM Studio's downloads folder."))
        }
        // The listing names the file itself ("publisher/repo/model.Q4_K_M.gguf"): just that file.
        if let path = model.path, path.lowercased().hasSuffix(".gguf") {
            let file = downloads.appending(path: path).standardizedFileURL
            if file.path.hasPrefix(folder.path + "/"), FileManager.default.fileExists(atPath: file.path) {
                return .success(file)
            }
        }
        let sharing = listed.filter { $0.modelKey != model.modelKey && LMStudioListing.folder(for: $0, among: folders) == relative }
        let weights = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { name in
            let lower = name.lowercased()
            return lower.hasSuffix(".gguf") && !lower.hasPrefix("mmproj")
        }
        if !sharing.isEmpty || weights.count > 1 {
            return .failure(ModelLibraryError("Its folder holds other models or versions too; remove it in LM Studio."))
        }
        return .success(folder)
    }

    /// `downloadsFolder` in LM Studio's settings, else `~/.lmstudio/models`.
    func downloadsFolder() -> URL {
        struct Settings: Decodable { var downloadsFolder: String? }
        if let data = try? Data(contentsOf: home.appending(path: "settings.json")),
           let path = (try? JSONDecoder().decode(Settings.self, from: data))?.downloadsFolder, !path.isEmpty {
            return URL(filePath: (path as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        }
        return home.appending(path: "models", directoryHint: .isDirectory)
    }

    /// Every "publisher/repo" folder in the downloads folder.
    private func downloadFolders() -> [String] {
        let manager = FileManager.default
        let downloads = downloadsFolder()
        let publishers = (try? manager.contentsOfDirectory(atPath: downloads.path)) ?? []
        return publishers.filter { !$0.hasPrefix(".") }.flatMap { publisher in
            ((try? manager.contentsOfDirectory(atPath: downloads.appending(path: publisher).path)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .map { "\(publisher)/\($0)" }
        }
    }

    /// Runs a command to the end and gives its standard output.
    private static func run(_ command: URL, _ arguments: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = command
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            // The output is read while it runs (a full pipe would stall it), and the end comes from
            // the termination handler: `waitUntilExit` on a queue thread can miss the exit and hang.
            let group = DispatchGroup()
            let data = Mutex(Data())
            group.enter()
            group.enter()
            process.terminationHandler = { _ in group.leave() }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: ModelLibraryError("Couldn't run lms: \(error.localizedDescription)"))
                return
            }
            DispatchQueue.global(qos: .utility).async {
                let read = output.fileHandleForReading.readDataToEndOfFile()
                data.withLock { $0 = read }
                group.leave()
            }
            group.notify(queue: .global(qos: .utility)) {
                if process.terminationStatus == 0 {
                    continuation.resume(returning: data.withLock { $0 })
                } else {
                    continuation.resume(throwing: ModelLibraryError("lms \(arguments.joined(separator: " ")) failed (\(process.terminationStatus))."))
                }
            }
        }
    }

    /// Terminal colour and cursor codes out of `lms`'s output.
    static func stripEscapes(_ text: String) -> String {
        text.replacingOccurrences(of: #"\x{1B}\[[0-9;?]*[A-Za-z]"#, with: "", options: .regularExpression)
    }
}

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where a model in the library comes from (M1.9).
public enum ModelLibrarySource: String, Sendable, Codable, CaseIterable {
    /// Mindora's own speech models, under `models/fluidaudio/Models`.
    case speech
    case ollama
    case lmStudio

    public var displayName: String {
        switch self {
        case .speech: "Mindora speech"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        }
    }
}

/// One model the library lists: on this Mac, or one it can download.
public struct LibraryModel: Sendable, Equatable, Identifiable {
    /// What the source acts on: a speech model's folder, Ollama's model name, LM Studio's model key.
    public var key: String
    public var name: String
    /// What it's for ("Live English transcription"), or its details ("8B · Q4_K_M").
    public var job: String
    public var source: ModelLibrarySource
    /// Size on disk when installed, else the approximate download size; nil when unknown.
    public var bytes: Int64?
    public var isInstalled: Bool
    /// Why it can't be deleted, when it can't (a model bundled with LM Studio).
    public var undeletableReason: String?

    public var id: String { "\(source.rawValue)/\(key)" }

    public init(
        key: String, name: String, job: String, source: ModelLibrarySource, bytes: Int64?, isInstalled: Bool,
        undeletableReason: String? = nil
    ) {
        self.key = key
        self.name = name
        self.job = job
        self.source = source
        self.bytes = bytes
        self.isInstalled = isInstalled
        self.undeletableReason = undeletableReason
    }
}

/// How a download is going.
public struct ModelDownloadProgress: Sendable, Equatable {
    /// What the source says it's doing ("pulling manifest", "downloading").
    public var status: String
    public var completed: Int64?
    public var total: Int64?
    /// 0…1 when known.
    public var fraction: Double?

    public init(status: String, completed: Int64? = nil, total: Int64? = nil, fraction: Double? = nil) {
        self.status = status
        self.completed = completed
        self.total = total
        if let fraction {
            self.fraction = min(max(fraction, 0), 1)
        } else if let completed, let total, total > 0 {
            self.fraction = min(max(Double(completed) / Double(total), 0), 1)
        } else {
            self.fraction = nil
        }
    }
}

/// A library error with a sentence for the person.
public struct ModelLibraryError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// What one source of models can do, as closures, so the UI doesn't depend on how each works.
public struct ModelLibraryProvider: Sendable {
    public var source: ModelLibrarySource
    public var list: @Sendable () async throws -> [LibraryModel]
    /// Downloads the model with this key (a speech folder, an Ollama or LM Studio name).
    public var download: @Sendable (String) -> AsyncThrowingStream<ModelDownloadProgress, any Error>
    public var delete: @Sendable (LibraryModel) async throws -> Void

    public init(
        source: ModelLibrarySource, list: @escaping @Sendable () async throws -> [LibraryModel],
        download: @escaping @Sendable (String) -> AsyncThrowingStream<ModelDownloadProgress, any Error>,
        delete: @escaping @Sendable (LibraryModel) async throws -> Void
    ) {
        self.source = source
        self.list = list
        self.download = download
        self.delete = delete
    }

    /// A source with nothing in it (previews, tests, a missing tool).
    public static func empty(_ source: ModelLibrarySource) -> ModelLibraryProvider {
        ModelLibraryProvider(
            source: source, list: { [] },
            download: { _ in AsyncThrowingStream { $0.finish(throwing: ModelLibraryError("Downloads aren't available here.")) } },
            delete: { _ in throw ModelLibraryError("Deleting isn't available here.") })
    }
}

// MARK: - Speech models

/// Mindora's speech models (FluidAudio), by the folder FluidAudio writes under `Models/`.
public struct SpeechModelSpec: Sendable, Equatable {
    public var folder: String
    public var name: String
    public var job: String
    /// About how much it downloads.
    public var downloadBytes: Int64

    public init(folder: String, name: String, job: String, downloadBytes: Int64) {
        self.folder = folder
        self.name = name
        self.job = job
        self.downloadBytes = downloadBytes
    }
}

public enum SpeechModelCatalog {
    private static let mb: Int64 = 1_000_000

    /// Every folder Mindora's speech features write, most used first.
    public static let all: [SpeechModelSpec] = [
        SpeechModelSpec(
            folder: "parakeet-unified-en-0.6b", name: "Parakeet (English)",
            job: "Live English transcription for meetings and dictation", downloadBytes: 580 * mb),
        SpeechModelSpec(
            folder: "nemotron-multilingual", name: "Nemotron (multilingual)",
            job: "Live transcription in Hindi, Gujarati and 120 more languages", downloadBytes: 630 * mb),
        SpeechModelSpec(
            folder: "silero-vad", name: "Voice detection",
            job: "Finds where speech starts and stops", downloadBytes: 1 * mb),
        SpeechModelSpec(
            folder: "speaker-diarization", name: "Speaker detection",
            job: "Tells voices apart after a meeting", downloadBytes: 30 * mb),
        SpeechModelSpec(
            folder: "localvqe", name: "Echo cancellation",
            job: "Takes the call's sound out of your microphone in meetings", downloadBytes: 20 * mb),
        SpeechModelSpec(
            folder: "parakeet-ctc-110m-coreml", name: "Custom words (English)",
            job: "Helps English speech catch your own words and names", downloadBytes: 100 * mb),
        SpeechModelSpec(
            folder: "parakeet-tdt-0.6b-v2", name: "Backup English speech",
            job: "Fallback transcription when a live model can't load", downloadBytes: 460 * mb),
    ]

    public static func spec(_ folder: String) -> SpeechModelSpec? { all.first { $0.folder == folder } }

    /// The catalog against `modelsFolder` (`…/fluidaudio/Models`): installed ones with their size
    /// on disk, missing ones with their download size.
    public static func models(in modelsFolder: URL, fileManager: FileManager = .default) -> [LibraryModel] {
        all.map { spec in
            let folder = modelsFolder.appending(path: spec.folder, directoryHint: .isDirectory)
            let size = installedSize(of: folder, fileManager: fileManager)
            return LibraryModel(
                key: spec.folder, name: spec.name, job: spec.job, source: .speech,
                bytes: size ?? spec.downloadBytes, isInstalled: size != nil)
        }
    }

    /// The folder's size on disk, or nil when it's missing or holds no files.
    public static func installedSize(of folder: URL, fileManager: FileManager = .default) -> Int64? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        let size = directorySize(folder, fileManager: fileManager)
        return size > 0 ? size : nil
    }

    /// Bytes allocated by every file under `folder`.
    public static func directorySize(_ folder: URL, fileManager: FileManager = .default) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }
}

// MARK: - Ollama

/// Ollama's native API (`/api/tags`, `/api/pull`, `/api/delete`), for listing, downloading and
/// deleting models. Chat goes through `ChatClient` and its OpenAI-compatible API instead.
public struct OllamaLibraryClient: Sendable {
    public struct Model: Sendable, Equatable, Decodable {
        public var name: String
        public var size: Int64
        public var details: Details?

        public struct Details: Sendable, Equatable, Decodable {
            public var family: String?
            public var parameterSize: String?
            public var quantizationLevel: String?

            enum CodingKeys: String, CodingKey {
                case family
                case parameterSize = "parameter_size"
                case quantizationLevel = "quantization_level"
            }
        }

        /// "3.2B · Q4_K_M".
        public var summary: String {
            [details?.parameterSize, details?.quantizationLevel].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL = URL(string: "http://localhost:11434")!, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func models() async throws -> [Model] {
        struct Tags: Decodable { var models: [Model] }
        var request = URLRequest(url: baseURL.appending(path: "api/tags"))
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data)
        return try JSONDecoder().decode(Tags.self, from: data).models
    }

    /// Pulls `name`, one progress value per line Ollama streams.
    public func pull(_ name: String) -> AsyncThrowingStream<ModelDownloadProgress, any Error> {
        let (session, url) = (session, baseURL.appending(path: "api/pull"))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = try JSONSerialization.data(withJSONObject: ["model": name, "stream": true])
                    request.timeoutInterval = 60 * 60
                    let (bytes, response) = try await session.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await byte in bytes { body.append(byte) }
                        try Self.check(response, body)
                    }
                    for try await line in bytes.lines {
                        if let progress = try Self.parsePullLine(line) { continuation.yield(progress) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func delete(_ name: String) async throws {
        var request = URLRequest(url: baseURL.appending(path: "api/delete"))
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": name])
        let (data, response) = try await session.data(for: request)
        try Self.check(response, data)
    }

    /// One NDJSON line of `/api/pull`: `{"status":"downloading","total":…,"completed":…}`.
    /// Blank lines give nil; `{"error":"…"}` throws.
    public static func parsePullLine(_ line: String) throws -> ModelDownloadProgress? {
        struct Line: Decodable {
            var status: String?
            var total: Int64?
            var completed: Int64?
            var error: String?
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let decoded = try JSONDecoder().decode(Line.self, from: Data(trimmed.utf8))
        if let error = decoded.error { throw ModelLibraryError(error) }
        let status = decoded.status ?? ""
        return ModelDownloadProgress(
            status: status, completed: decoded.completed, total: decoded.total, fraction: status == "success" ? 1 : nil)
    }

    private static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        struct Failure: Decodable { var error: String }
        let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "Ollama answered \(http.statusCode)."
        throw ModelLibraryError(message)
    }

    /// Ollama as a library source.
    public var provider: ModelLibraryProvider {
        let client = self
        return ModelLibraryProvider(
            source: .ollama,
            list: {
                try await client.models().map {
                    LibraryModel(
                        key: $0.name, name: $0.name, job: $0.summary, source: .ollama, bytes: $0.size, isInstalled: true)
                }
            },
            download: { client.pull($0) },
            delete: { try await client.delete($0.key) })
    }
}

// MARK: - LM Studio

/// `lms ls --json` and `lms get`'s output, parsed (the commands run in MindoraPlatform).
public enum LMStudioListing {
    /// Names to offer in the download field (`lms get` takes a Hub name or a search term).
    public static let suggestions = ["qwen/qwen3-8b", "google/gemma-3-12b", "openai/gpt-oss-20b", "mistralai/mistral-small-3.2"]

    public struct Model: Sendable, Equatable, Decodable {
        public var type: String?
        public var modelKey: String
        public var displayName: String?
        public var path: String?
        public var sizeBytes: Int64?
        public var paramsString: String?
        public var format: String?
        public var quantization: Quantization?

        public struct Quantization: Sendable, Equatable, Decodable {
            public var name: String?
        }

        /// "LLM · 35B-A3B · Q4_K_M · gguf".
        public var summary: String {
            let kind = type.map { $0 == "llm" ? "LLM" : $0.capitalized }
            return [kind, paramsString, quantization?.name, format].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    /// The models in `lms ls --json`'s output; anything before the JSON (a "Starting local model
    /// service…" line) is skipped.
    public static func parse(_ output: Data) throws -> [Model] {
        guard let start = output.firstIndex(of: UInt8(ascii: "[")) else {
            throw ModelLibraryError("LM Studio didn't list its models.")
        }
        return try JSONDecoder().decode([Model].self, from: output[start...])
    }

    /// The model's folder, relative to LM Studio's downloads folder ("publisher/repo"), among the
    /// `folders` there (each "publisher/repo"). `lms ls` gives a path such as `qwen/qwen3.6-35b-a3b`
    /// that may not be the folder's name (`lmstudio-community/Qwen3.6-35B-A3B-GGUF`), so this tries
    /// the path itself, then one folder whose name starts with the model's name. Nil when no folder
    /// or more than one matches: then nothing is deleted.
    public static func folder(for model: Model, among folders: [String]) -> String? {
        let lowered = Dictionary(folders.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        if let path = model.path {
            let parts = path.split(separator: "/").map(String.init)
            if parts.count >= 2, let exact = lowered["\(parts[0])/\(parts[1])".lowercased()] { return exact }
        }
        let names = [model.path, model.modelKey].compactMap { $0?.split(separator: "/").last.map { String($0).lowercased() } }
        let stems = Set(names.map { $0.hasSuffix(".gguf") ? String($0.dropLast(5)) : $0 }).filter { !$0.isEmpty }
        let matches = folders.filter { folder in
            guard let repo = folder.split(separator: "/").last?.lowercased() else { return false }
            return stems.contains { repo == $0 || repo.hasPrefix($0 + "-") || repo.hasPrefix($0 + "_") }
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The last percentage in a chunk of `lms get`'s output, as 0…1.
    /// Compiled once (Q3), not once per chunk of output.
    private static let percent = try? NSRegularExpression(pattern: #"(\d{1,3}(?:\.\d+)?)\s?%"#)

    public static func progress(in output: String) -> Double? {
        guard let regex = percent else { return nil }
        let range = NSRange(output.startIndex..., in: output)
        guard let match = regex.matches(in: output, range: range).last,
              let number = Range(match.range(at: 1), in: output).flatMap({ Double(output[$0]) }),
              number <= 100
        else { return nil }
        return number / 100
    }
}

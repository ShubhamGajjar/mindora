import Foundation

/// A model file or folder found on this Mac (PLAN.md §5.1). Mindora uses models
/// where they sit and never copies them.
public struct DiscoveredModel: Codable, Sendable, Equatable, Identifiable {
    public enum Format: String, Codable, Sendable {
        /// `other` covers formats only their own app reads, such as CTranslate2 or a renamed custom file.
        case gguf, ggml, mlx, safetensors, coreML, onnx, other
    }

    /// What the model is for, guessed from its name and folder.
    public enum Role: String, Codable, Sendable {
        /// Text generation: chat, summaries, autocomplete.
        case chat
        case embedding, speech, vad
        /// Speaker identification.
        case speaker
        /// A vision add-on (`mmproj`) for a chat model.
        case projector
    }

    public var name: String
    /// The app or tool that keeps it: Ollama, LM Studio, Yogurt…
    public var source: String
    /// The file to load, or the folder for Core ML and MLX models.
    public var path: String
    public var format: Format
    public var role: Role
    public var quantization: String?
    public var bytes: Int64
    /// Memory left after loading it (`ModelDiscovery.headroom`); negative means it won't fit.
    public var headroomBytes: Int64
    /// The path of a model listed earlier with the same weights: same size, same first and last MiB.
    public var duplicateOf: String?

    public var id: String { path }
}

/// The answer to `models.discover`.
public struct DiscoveryReport: Codable, Sendable, Equatable {
    public var memoryBytes: Int64
    public var models: [DiscoveredModel]
    /// Space taken by likely copies of models listed earlier.
    public var duplicateBytes: Int64

    public init(memoryBytes: Int64, models: [DiscoveredModel]) {
        self.memoryBytes = memoryBytes
        self.models = models
        duplicateBytes = models.filter { $0.duplicateOf != nil }.reduce(0) { $0 + $1.bytes }
    }
}

/// A folder where an app keeps models, and how it lays them out.
public struct ModelLocation: Sendable, Equatable {
    public enum Layout: Sendable, Equatable {
        /// Ollama: JSON manifests under `manifests/<host>/<namespace>/<model>/<tag>` pointing into `blobs/`.
        case ollama
        /// The Hugging Face cache: `models--<org>--<repo>/snapshots/<revision>/…`, linked into `blobs/`.
        case huggingFace
        /// Plain model files, and folders that each hold one Core ML or safetensors model.
        case files
    }

    public var source: String
    public var folder: URL
    public var layout: Layout

    public init(source: String, folder: URL, layout: Layout) {
        self.source = source
        self.folder = folder
        self.layout = layout
    }
}

/// Finds the models already on disk (M0.3). It reads names, sizes and small JSON
/// files and, for possible duplicates only, the first and last MiB of the weights.
public enum ModelDiscovery {
    /// Where models usually are. Mindora's own folder comes first, so copies elsewhere
    /// are the ones marked as duplicates.
    public static func standardLocations(home: URL, environment: [String: String] = [:]) -> [ModelLocation] {
        let support = home.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        func folder(_ path: String) -> URL { URL(filePath: path, directoryHint: .isDirectory) }
        let ollama = environment["OLLAMA_MODELS"].map(folder) ?? home.appending(path: ".ollama/models", directoryHint: .isDirectory)
        let hub = environment["HF_HUB_CACHE"].map(folder)
            ?? environment["HF_HOME"].map { folder($0).appending(path: "hub", directoryHint: .isDirectory) }
            ?? home.appending(path: ".cache/huggingface/hub", directoryHint: .isDirectory)
        return [
            ModelLocation(source: "Mindora", folder: support.appending(path: "Mindora/models"), layout: .files),
            ModelLocation(source: "Ollama", folder: ollama, layout: .ollama),
            ModelLocation(source: "LM Studio", folder: home.appending(path: ".lmstudio/models"), layout: .files),
            ModelLocation(source: "LM Studio", folder: home.appending(path: ".cache/lm-studio/models"), layout: .files),
            ModelLocation(source: "Hugging Face", folder: hub, layout: .huggingFace),
            ModelLocation(source: "Yogurt", folder: support.appending(path: "Yogurt/models"), layout: .files),
            ModelLocation(source: "Cotypist", folder: support.appending(path: "app.cotypist.Cotypist/Models"), layout: .files),
            ModelLocation(source: "FluidVoice", folder: support.appending(path: "FluidIntelligence/Models"), layout: .files),
            ModelLocation(source: "FluidAudio", folder: support.appending(path: "FluidAudio/Models"), layout: .files),
        ]
    }

    /// Scans `locations` in order. A file reached twice (through a link, or Ollama's
    /// two manifest trees) is listed once; files smaller than `minimumBytes` are skipped.
    public static func scan(
        _ locations: [ModelLocation], memoryBytes: Int64 = Int64(ProcessInfo.processInfo.physicalMemory),
        minimumBytes: Int64 = 64 << 10
    ) -> DiscoveryReport {
        var candidates: [Candidate] = []
        var seen = Set<String>()
        for location in locations {
            let found = switch location.layout {
            case .ollama: ollamaModels(location)
            case .huggingFace: huggingFaceModels(location)
            case .files: fileModels(location)
            }
            for var candidate in found where candidate.model.bytes >= minimumBytes {
                guard seen.insert(URL(filePath: candidate.model.path).resolvingSymlinksInPath().path).inserted else { continue }
                candidate.model.headroomBytes = headroom(modelBytes: candidate.model.bytes, memoryBytes: memoryBytes)
                candidates.append(candidate)
            }
        }
        markDuplicates(&candidates)
        return DiscoveryReport(memoryBytes: memoryBytes, models: candidates.map(\.model))
    }

    /// Apple silicon lets the GPU use about three quarters of memory, and a model
    /// needs its own size plus about 10% for its context.
    public static func headroom(modelBytes: Int64, memoryBytes: Int64) -> Int64 {
        Int64(Double(memoryBytes) * 0.75) - Int64(Double(modelBytes) * 1.1)
    }

    // MARK: - Guesses from names

    static func role(name: String, folders: [String] = []) -> DiscoveredModel.Role {
        func words(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let own = words(name)
        let all = own + folders.flatMap(words)
        func has(_ prefixes: String...) -> Bool {
            all.contains { word in prefixes.contains { word.hasPrefix($0) } }
        }
        if own.contains(where: { $0.hasPrefix("mmproj") }) { return .projector }
        if has("vad", "silero") { return .vad }
        if has("titanet", "wespeaker", "ecapa", "pyannote", "diariz", "speaker") { return .speaker }
        if has(
            "whisper", "parakeet", "canary", "wav2vec", "hubert", "asr", "stt", "tts", "speech", "kokoro", "mimi", "moshi",
            "voxtral", "sensevoice")
        {
            return .speech
        }
        if has("embed", "bge", "e5", "gte", "minilm", "mxbai", "nomic") { return .embedding }
        return .chat
    }

    /// "Q4_K_M", "IQ3_XXS", "BF16", "NVFP4", "4-bit"…, as written in the name.
    static func quantization(in name: String) -> String? {
        let separator = "[-_. /:]"
        guard
            let regex = try? Regex(
                "(?:^|\(separator))(I?Q[1-8](?:_[0-9A-Z]{1,4})*|BF16|FP16|F16|F32|FP32|MXFP4|NVFP4|[2-8]-?BIT|INT[48])(?=$|\(separator))"),
            let match = name.uppercased().firstMatch(of: regex),
            let token = match.output[1].substring
        else { return nil }
        return token.hasSuffix("BIT") ? "\(token.prefix(1))-bit" : String(token)
    }

    /// "name-00001-of-00003" → ("name", 1, 3).
    static func shard(_ base: String) -> (prefix: String, index: Int, count: Int)? {
        let parts = base.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[parts.count - 2] == "of",
            parts[parts.count - 1].count == 5, parts[parts.count - 3].count == 5,
            let count = Int(parts[parts.count - 1]), let index = Int(parts[parts.count - 3])
        else { return nil }
        return (parts.dropLast(3).joined(separator: "-"), index, count)
    }

    /// Ollama's manifest path → the name `ollama run` takes: "gemma4:26b", "hf.co/org/repo:tag".
    static func ollamaName(_ parts: [String]) -> String {
        guard parts.count > 1, let tag = parts.last else { return parts.joined(separator: "/") }
        var path = Array(parts.dropLast())
        if ["registry.ollama.ai", "ollama.com"].contains(path[0]) {
            path.removeFirst()
            if path.first == "library" { path.removeFirst() }
        }
        return path.isEmpty ? parts.joined(separator: "/") : path.joined(separator: "/") + ":" + tag
    }

    // MARK: - Layouts

    private struct Candidate {
        var model: DiscoveredModel
        /// The weights file whose size and first and last MiB identify the model.
        var sample: URL
        var sampleBytes: Int64
    }

    private struct Entry {
        /// As listed, links unresolved, so names stay the ones the app chose.
        var url: URL
        var resolved: URL
        var isDirectory: Bool
        var bytes: Int64
        /// Path components below the folder that was listed.
        var relative: [String]

        var name: String { url.lastPathComponent }
        var ext: String { url.pathExtension.lowercased() }
        var base: String { url.deletingPathExtension().lastPathComponent }
    }

    private static func candidate(
        name: String, source: String, path: URL, format: DiscoveredModel.Format, role: DiscoveredModel.Role,
        quantization: String?, bytes: Int64, sample: URL, sampleBytes: Int64
    ) -> Candidate {
        Candidate(
            model: DiscoveredModel(
                name: name, source: source, path: path.path, format: format, role: role, quantization: quantization,
                bytes: bytes, headroomBytes: 0, duplicateOf: nil),
            sample: sample, sampleBytes: sampleBytes)
    }

    private static func fileModels(_ location: ModelLocation) -> [Candidate] {
        var result: [Candidate] = []
        var visited = Set<String>()
        func walk(_ folder: Entry) {
            guard visited.insert(folder.resolved.path).inserted else { return }
            let entries = children(of: folder.url, relative: folder.relative)
            if let model = folderModel(folder, entries: entries, source: location.source) {
                result.append(model)
                return
            }
            for entry in entries {
                if entry.isDirectory {
                    walk(entry)
                } else if let model = fileModel(entry, siblings: entries, source: location.source) {
                    result.append(model)
                }
            }
        }
        let root = location.folder
        walk(Entry(url: root, resolved: root.resolvingSymlinksInPath(), isDirectory: true, bytes: 0, relative: []))
        return result
    }

    /// A folder of Core ML models, or safetensors weights with their `config.json`, is one model.
    private static func folderModel(_ folder: Entry, entries: [Entry], source: String) -> Candidate? {
        let isCoreML = entries.contains { ["mlmodelc", "mlpackage"].contains($0.ext) }
        let isSafetensors = entries.contains { !$0.isDirectory && $0.ext == "safetensors" } && entries.contains { $0.name == "config.json" }
        guard isCoreML || isSafetensors else { return nil }
        let files = allFiles(under: folder.url)
        guard let largest = files.max(by: { $0.bytes < $1.bytes }) else { return nil }
        let name = folder.name
        var format = DiscoveredModel.Format.coreML
        var quantization = quantization(in: name)
        if !isCoreML {
            let bits = mlxBits(in: folder.url.appending(path: "config.json"))
            format = name.lowercased().contains("mlx") || bits != nil ? .mlx : .safetensors
            if quantization == nil, let bits { quantization = "\(bits)-bit" }
        }
        return candidate(
            name: name, source: source, path: folder.url, format: format, role: role(name: name, folders: folder.relative),
            quantization: quantization, bytes: files.reduce(0) { $0 + $1.bytes }, sample: largest.resolved,
            sampleBytes: largest.bytes)
    }

    /// One GGUF (all its shards), ggml, ONNX or safetensors file.
    private static func fileModel(_ entry: Entry, siblings: [Entry], source: String) -> Candidate? {
        var name = entry.base
        var bytes = entry.bytes
        let format: DiscoveredModel.Format
        switch entry.ext {
        case "gguf":
            if let shard = shard(entry.base) {
                guard shard.index == 1 else { return nil }  // Counted with the first shard.
                let parts = siblings.filter { sibling in
                    sibling.ext == "gguf" && shard.count == Self.shard(sibling.base)?.count && shard.prefix == Self.shard(sibling.base)?.prefix
                }
                name = shard.prefix
                bytes = parts.reduce(0) { $0 + $1.bytes }
            }
            // Some apps ship their own format under a .gguf name; only that app can load it.
            format = magic(entry.resolved) == "GGUF" ? .gguf : .other
        case "bin":
            switch magic(entry.resolved) {
            case "GGUF": format = .gguf
            case "lmgg", "tjgg", "fmgg": format = .ggml  // The ggml, ggjt and ggmf magic numbers, little-endian.
            default: return nil
            }
        case "onnx": format = .onnx
        case "safetensors": format = .safetensors
        default: return nil
        }
        return candidate(
            name: name, source: source, path: entry.url, format: format, role: role(name: entry.base, folders: Array(entry.relative.dropLast())),
            quantization: quantization(in: entry.base), bytes: bytes, sample: entry.resolved, sampleBytes: entry.bytes)
    }

    private static func huggingFaceModels(_ location: ModelLocation) -> [Candidate] {
        var result: [Candidate] = []
        for repo in children(of: location.folder) where repo.isDirectory && repo.name.hasPrefix("models--") {
            let name = repo.name.dropFirst("models--".count).replacingOccurrences(of: "--", with: "/")
            guard let snapshot = snapshot(of: repo.url) else { continue }
            let files = allFiles(under: snapshot)
            // GGUF and ggml files stand alone; anything else is one model per repo.
            let singles = files.compactMap { file -> Candidate? in
                guard ["gguf", "bin"].contains(file.ext), var model = fileModel(file, siblings: files, source: location.source),
                    [.gguf, .ggml].contains(model.model.format)
                else { return nil }
                model.model.name = "\(name)/\(model.model.name)"
                return model
            }
            if !singles.isEmpty {
                result += singles
                continue
            }
            let weights = files.filter { ["safetensors", "bin", "onnx", "pt", "pth", "npz", "ckpt", "mlmodel"].contains($0.ext) }
            let isCoreML = files.contains { $0.relative.contains { $0.hasSuffix(".mlmodelc") || $0.hasSuffix(".mlpackage") } }
            guard isCoreML || !weights.isEmpty, let largest = files.max(by: { $0.bytes < $1.bytes }) else { continue }
            let format: DiscoveredModel.Format
            if isCoreML {
                format = .coreML
            } else if weights.contains(where: { $0.ext == "safetensors" }) {
                format = name.lowercased().contains("mlx") || mlxBits(in: snapshot.appending(path: "config.json")) != nil ? .mlx : .safetensors
            } else if weights.contains(where: { $0.ext == "onnx" }) {
                format = .onnx
            } else {
                format = .other
            }
            result.append(candidate(
                name: name, source: location.source, path: snapshot, format: format, role: role(name: name),
                quantization: quantization(in: name), bytes: files.reduce(0) { $0 + $1.bytes }, sample: largest.resolved,
                sampleBytes: largest.bytes))
        }
        return result
    }

    /// The revision `refs/main` names, or else the newest snapshot.
    private static func snapshot(of repo: URL) -> URL? {
        let snapshots = repo.appending(path: "snapshots", directoryHint: .isDirectory)
        if let ref = try? String(contentsOf: repo.appending(path: "refs/main"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty
        {
            let folder = snapshots.appending(path: ref, directoryHint: .isDirectory)
            if FileManager.default.fileExists(atPath: folder.path) { return folder }
        }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return children(of: snapshots).filter(\.isDirectory).max { modified($0.url) < modified($1.url) }?.url
    }

    private struct OllamaManifest: Decodable {
        struct Layer: Decodable {
            var mediaType: String
            var digest: String
            var size: Int64
        }

        var config: Layer?
        var layers: [Layer]
    }

    private struct OllamaConfig: Decodable {
        var modelFamily: String?
        var fileType: String?

        enum CodingKeys: String, CodingKey {
            case modelFamily = "model_family"
            case fileType = "file_type"
        }
    }

    private static func ollamaModels(_ location: ModelLocation) -> [Candidate] {
        func blob(_ digest: String) -> URL {
            location.folder.appending(path: "blobs/" + digest.replacingOccurrences(of: ":", with: "-"))
        }
        var result: [Candidate] = []
        var seen = Set<String>()
        for tree in ["manifests", "manifests-v2"] {
            for file in allFiles(under: location.folder.appending(path: tree, directoryHint: .isDirectory)) {
                guard let manifest = try? JSONDecoder().decode(OllamaManifest.self, from: Data(contentsOf: file.resolved)),
                    let largest = manifest.layers.max(by: { $0.size < $1.size })
                else { continue }
                // GGUF models have one weights layer; newer safetensors models have one layer per tensor.
                let weights = manifest.layers.first { $0.mediaType.hasSuffix(".model") }
                guard seen.insert(weights?.digest ?? manifest.config?.digest ?? file.resolved.path).inserted else { continue }
                let name = ollamaName(file.relative)
                let config = manifest.config.flatMap { try? JSONDecoder().decode(OllamaConfig.self, from: Data(contentsOf: blob($0.digest))) }
                let format: DiscoveredModel.Format = weights != nil ? .gguf : name.lowercased().contains("mlx") ? .mlx : .safetensors
                let quantization = config?.fileType.flatMap { $0.isEmpty ? nil : $0.uppercased() } ?? quantization(in: name)
                result.append(candidate(
                    name: name, source: location.source, path: weights.map { blob($0.digest) } ?? file.url, format: format,
                    role: role(name: name, folders: [config?.modelFamily ?? ""]), quantization: quantization,
                    bytes: manifest.layers.reduce(0) { $0 + $1.size }, sample: blob(largest.digest), sampleBytes: largest.size))
            }
        }
        return result
    }

    // MARK: - Files

    /// The folder's entries, sorted by name, hidden ones skipped. Links are followed to read sizes.
    private static func children(of folder: URL, relative: [String] = []) -> [Entry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
        else { return [] }
        return urls.map { url in
            let resolved = url.resolvingSymlinksInPath()
            let values = try? resolved.resourceValues(forKeys: Set(keys))
            return Entry(
                url: url, resolved: resolved, isDirectory: values?.isDirectory ?? false, bytes: Int64(values?.fileSize ?? 0),
                relative: relative + [url.lastPathComponent])
        }
        .sorted { $0.name < $1.name }
    }

    /// Every file below `folder`, following links but never visiting a folder twice.
    private static func allFiles(under folder: URL) -> [Entry] {
        var result: [Entry] = []
        var visited = Set<String>()
        func walk(_ url: URL, _ relative: [String]) {
            guard visited.insert(url.resolvingSymlinksInPath().path).inserted else { return }
            for entry in children(of: url, relative: relative) {
                if entry.isDirectory {
                    walk(entry.url, entry.relative)
                } else {
                    result.append(entry)
                }
            }
        }
        walk(folder, [])
        return result
    }

    private static func magic(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// MLX writes `"quantization": {"bits": 4, "group_size": 64}` into `config.json`.
    private static func mlxBits(in config: URL) -> Int? {
        guard let data = try? Data(contentsOf: config),
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let quantization = json["quantization"] as? [String: Any]
        else { return nil }
        return quantization["bits"] as? Int
    }

    // MARK: - Duplicates

    /// Marks each model whose weights match an earlier model's: same size, same first and last MiB.
    private static func markDuplicates(_ candidates: inout [Candidate]) {
        let groups = Dictionary(grouping: candidates.indices) { candidates[$0].sampleBytes }.values.filter { $0.count > 1 }
        for group in groups {
            var first: [UInt64: Int] = [:]
            for index in group.sorted() {
                guard let print = fingerprint(candidates[index].sample) else { continue }
                if let original = first[print] {
                    candidates[index].model.duplicateOf = candidates[original].model.path
                } else {
                    first[print] = index
                }
            }
        }
    }

    /// FNV-1a over the first and last MiB.
    static func fingerprint(_ url: URL) -> UInt64? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let mib = 1 << 20
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ data: Data) {
            data.withUnsafeBytes { bytes in
                for byte in bytes {
                    hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
                }
            }
        }
        guard let head = try? handle.read(upToCount: mib) else { return nil }
        mix(head)
        if let end = try? handle.seekToEnd(), end > UInt64(mib) {
            try? handle.seek(toOffset: max(UInt64(mib), end - UInt64(mib)))
            if let tail = try? handle.read(upToCount: mib) { mix(tail) }
        }
        return hash
    }
}

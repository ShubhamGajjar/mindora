import Foundation

/// A GGUF model recommended for autocomplete (M3.3), with where to download it.
public struct AutocompleteModelSpec: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// The file name in `models/llm/`.
    public var file: String
    public var url: URL
    public var bytes: Int64
    /// The file's sha256, checked after download.
    public var sha256: String
    /// The least memory it's recommended for.
    public var minimumMemoryGB: Int
    /// One line on what it's like.
    public var note: String
    public var license: String

    public init(
        id: String, name: String, file: String, url: URL, bytes: Int64, sha256: String, minimumMemoryGB: Int, note: String, license: String
    ) {
        self.id = id
        self.name = name
        self.file = file
        self.url = url
        self.bytes = bytes
        self.sha256 = sha256
        self.minimumMemoryGB = minimumMemoryGB
        self.note = note
        self.license = license
    }
}

/// A model on disk that autocomplete can load.
public struct InstalledCompletionModel: Sendable, Equatable, Identifiable {
    public var name: String
    public var path: String
    public var bytes: Int64
    /// Who keeps it: Mindora, Ollama, LM Studio, Cotypist…
    public var source: String
    /// A plain transformer reuses its KV cache as you type; a hybrid (Qwen3.5's linear attention)
    /// decodes the whole field again on every request (M3.1).
    public var plainTransformer: Bool
    /// The recommended model it is, when it's one.
    public var specID: String?

    public var id: String { path }

    public init(name: String, path: String, bytes: Int64, source: String, plainTransformer: Bool, specID: String? = nil) {
        self.name = name
        self.path = path
        self.bytes = bytes
        self.source = source
        self.plainTransformer = plainTransformer
        self.specID = specID
    }
}

/// Autocomplete's models (M3.3): what to recommend for this Mac, what's already on disk, and which
/// one to use when you haven't picked.
public enum AutocompleteModels {
    private static func hf(_ repo: String, _ file: String) -> URL {
        URL(string: "https://huggingface.co/\(repo)/resolve/main/\(file)")!
    }

    /// Best first. ggml-org's conversions where they exist (llama.cpp's own), Q4. Sizes and hashes
    /// from Hugging Face's file listing (2026-12-17).
    public static let recommended: [AutocompleteModelSpec] = [
        // The base model, not the instruct one: it's trained to continue text, which is all
        // autocomplete asks (R5a). ggml-org has no base conversion; mradermacher's imatrix Q4_K_M.
        AutocompleteModelSpec(
            id: "gemma-4-e2b", name: "Gemma 4 E2B", file: "gemma-4-E2B.i1-Q4_K_M.gguf",
            url: hf("mradermacher/gemma-4-E2B-i1-GGUF", "gemma-4-E2B.i1-Q4_K_M.gguf"), bytes: 3_427_862_240,
            sha256: "3cc0e9c2b4bbffea7f3f6cfe1ffd1591f4dafe02c43f78952f1142a24172df65", minimumMemoryGB: 12,
            note: "Fast and fluent; the best balance on most Macs.", license: "Gemma Terms of Use"),
        AutocompleteModelSpec(
            id: "gemma-4-e4b", name: "Gemma 4 E4B", file: "gemma-4-E4B-it-Q4_0.gguf",
            url: hf("ggml-org/gemma-4-E4B-it-GGUF", "gemma-4-E4B-it-Q4_0.gguf"), bytes: 4_590_807_392,
            sha256: "a555b900214b477d8880e7832e0b8925e139b0159640036b09fe472b6f2097f2", minimumMemoryGB: 24,
            note: "Bigger and a little slower; better phrasing.", license: "Gemma Terms of Use"),
        AutocompleteModelSpec(
            id: "llama-3.2-3b", name: "Llama 3.2 3B", file: "Llama-3.2-3B-Instruct-Q4_K_M.gguf",
            url: hf("bartowski/Llama-3.2-3B-Instruct-GGUF", "Llama-3.2-3B-Instruct-Q4_K_M.gguf"), bytes: 2_019_377_696,
            sha256: "6c1a2b41161032677be168d354123594c0e6e67d2b9227c84f296ad037c728ff", minimumMemoryGB: 8,
            note: "Measured at 102 ms p50 on an M5 Pro (M3.1).", license: "Llama 3.2 Community License"),
        AutocompleteModelSpec(
            id: "qwen3-4b", name: "Qwen3 4B", file: "Qwen3-4B-Q4_K_M.gguf",
            url: hf("ggml-org/Qwen3-4B-GGUF", "Qwen3-4B-Q4_K_M.gguf"), bytes: 2_497_280_640,
            sha256: "ab27b9bfa375a178d6cba48f3ad892b94b7739659dcc7aae8058ce0ffed6b328", minimumMemoryGB: 16,
            note: "Strong in many languages.", license: "Apache-2.0"),
        AutocompleteModelSpec(
            id: "gemma-3-4b", name: "Gemma 3 4B", file: "gemma-3-4b-it-Q4_K_M.gguf",
            url: hf("ggml-org/gemma-3-4b-it-GGUF", "gemma-3-4b-it-Q4_K_M.gguf"), bytes: 2_489_757_856,
            sha256: "882e8d2db44dc554fb0ea5077cb7e4bc49e7342a1f0da57901c0802ea21a0863", minimumMemoryGB: 16,
            note: "The previous Gemma; steady and well tested.", license: "Gemma Terms of Use"),
        AutocompleteModelSpec(
            id: "qwen3-1.7b", name: "Qwen3 1.7B", file: "Qwen3-1.7B-Q4_K_M.gguf",
            url: hf("ggml-org/Qwen3-1.7B-GGUF", "Qwen3-1.7B-Q4_K_M.gguf"), bytes: 1_282_439_264,
            sha256: "d2387ca2dbfee2ffabce7120d3770dadca0b293052bc2f0e138fdc940d9bc7b5", minimumMemoryGB: 8,
            note: "Small and quick.", license: "Apache-2.0"),
        AutocompleteModelSpec(
            id: "gemma-3-1b", name: "Gemma 3 1B", file: "gemma-3-1b-it-Q4_K_M.gguf",
            url: hf("ggml-org/gemma-3-1b-it-GGUF", "gemma-3-1b-it-Q4_K_M.gguf"), bytes: 806_058_240,
            sha256: "8ccc5cd1f1b3602548715ae25a66ed73fd5dc68a210412eea643eb20eb75a135", minimumMemoryGB: 0,
            note: "The lightest; for Macs with 8 GB.", license: "Gemma Terms of Use"),
        // The instruct model, kept so a copy already downloaded is still recognized. It's sent a
        // chat turn whose reply starts with your text, thinking off (R5a).
        AutocompleteModelSpec(
            id: "gemma-4-e2b-it", name: "Gemma 4 E2B (chat)", file: "gemma-4-E2B-it-Q4_0.gguf",
            url: hf("ggml-org/gemma-4-E2B-it-GGUF", "gemma-4-E2B-it-Q4_0.gguf"), bytes: 2_841_481_184,
            sha256: "8e30dff3ac4c8434c49a7036fa15564bdbb6044e42bf04550bf1a096ad7e6a52", minimumMemoryGB: 12,
            note: "The chat version of Gemma 4 E2B; the base model continues text better.", license: "Gemma Terms of Use"),
    ]

    public static func spec(_ id: String) -> AutocompleteModelSpec? { recommended.first { $0.id == id } }

    /// The one to recommend for a Mac with `memoryBytes`: Gemma 4 E2B from 12 GB (plain
    /// transformer, fast), Gemma 3 1B below.
    public static func recommendation(memoryBytes: Int64) -> AutocompleteModelSpec {
        let gigabytes = Double(memoryBytes) / 1_073_741_824
        return gigabytes >= 12 ? spec("gemma-4-e2b")! : spec("gemma-3-1b")!
    }

    /// Names of models whose architecture is hybrid or recurrent: they can't reuse the KV cache.
    static let hybridMarkers = ["qwen3.5", "qwen35", "qwen3-next", "qwen3next", "lfm", "granite-4", "granite4", "jamba", "mamba", "rwkv", "falcon-h1"]

    public static func isPlainTransformer(_ name: String) -> Bool {
        let lower = name.lowercased().replacingOccurrences(of: "_", with: "-")
        return !hybridMarkers.contains { lower.contains($0) }
    }

    /// The largest model autocomplete offers: bigger ones are too slow per keystroke.
    public static let largestBytes: Int64 = 6 << 30
    /// Smaller files are tokenizers and other pieces, not models.
    static let smallestBytes: Int64 = 200 << 20

    /// Chat GGUFs from a discovery scan that autocomplete can load, smallest first.
    public static func installed(from report: DiscoveryReport) -> [InstalledCompletionModel] {
        report.models
            .filter { $0.format == .gguf && $0.role == .chat && $0.bytes >= smallestBytes && $0.bytes <= largestBytes && $0.duplicateOf == nil }
            .map { model in
                let file = URL(filePath: model.path).lastPathComponent
                let spec = recommended.first { $0.file.caseInsensitiveCompare(file) == .orderedSame }
                let name = spec?.name ?? model.name
                return InstalledCompletionModel(
                    name: name, path: model.path, bytes: model.bytes, source: model.source,
                    plainTransformer: isPlainTransformer(model.name) && isPlainTransformer(file), specID: spec?.id)
            }
            .sorted { $0.bytes < $1.bytes }
    }

    /// Whether `model` is Ollama's llama3.2:3b.
    static func isOllamaLlama32(_ model: InstalledCompletionModel) -> Bool {
        let name = model.name.lowercased()
        return model.source == "Ollama" && name.hasPrefix("llama3.2") && name.contains("3b")
    }

    /// What to use without a choice: Ollama's llama3.2:3b (measured in M3.1), else the recommended
    /// plain transformers in order, else the smallest plain transformer, else anything.
    ///
    /// With `specs` (M3.4, the user's call): the installed model that fits this Mac best
    /// (`bestInstalled`) comes first, and the rest is the fallback.
    public static func automatic(_ installed: [InstalledCompletionModel], specs: MacSpecs? = nil) -> InstalledCompletionModel? {
        if let specs, let best = bestInstalled(installed.filter(\.plainTransformer), specs: specs) { return best }
        if let llama = installed.first(where: isOllamaLlama32) { return llama }
        for spec in recommended {
            if let model = installed.first(where: { $0.specID == spec.id }) { return model }
        }
        return installed.first(where: \.plainTransformer) ?? installed.first
    }

    /// The smallest plain transformer smaller than the model at `path` (M3.8, on battery); nil when
    /// none is smaller.
    public static func smaller(than path: String?, in installed: [InstalledCompletionModel]) -> String? {
        let current = installed.first { $0.path == path }?.bytes ?? Int64.max
        return installed.filter { $0.plainTransformer && $0.bytes < current }.min { $0.bytes < $1.bytes }?.path
    }

    /// Your choice when it's still on disk, else `automatic`.
    public static func resolve(
        choice: String?, installed: [InstalledCompletionModel], specs: MacSpecs? = nil, fileExists: (String) -> Bool
    ) -> String? {
        if let choice, fileExists(choice) { return choice }
        return automatic(installed, specs: specs)?.path
    }
}

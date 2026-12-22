import Foundation
import Testing
@testable import MindoraCore

@Suite struct ModelDiscoveryTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "mindora-discovery-\(UUID().uuidString)", directoryHint: .isDirectory)

    func write(_ path: String, _ data: Data) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// A fake weights file: a magic number, then `fill` repeated.
    func weights(_ path: String, magic: String = "GGUF", bytes: Int, fill: UInt8 = 1) throws {
        try write(path, Data(magic.utf8) + Data(repeating: fill, count: bytes - magic.utf8.count))
    }

    func text(_ path: String, _ content: String) throws {
        try write(path, Data(content.utf8))
    }

    func link(_ path: String, to destination: String) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: destination)
    }

    func makeFixtures() throws -> [ModelLocation] {
        // Ollama: a GGUF model, an embedding model, a safetensors (MLX) model, and the same GGUF model again in manifests-v2.
        let gemma = #"{"config":{"mediaType":"application/vnd.docker.container.image.v1+json","digest":"sha256:c1","size":60},"layers":[{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:m1","size":3000},{"mediaType":"application/vnd.ollama.image.license","digest":"sha256:l1","size":20}]}"#
        try text("ollama/manifests/registry.ollama.ai/library/gemma4/26b", gemma)
        try text("ollama/blobs/sha256-c1", #"{"model_format":"gguf","model_family":"gemma4","file_type":"Q4_K_M"}"#)
        try weights("ollama/blobs/sha256-m1", bytes: 3000)
        try text("ollama/blobs/sha256-gemma-manifest", gemma)
        try link("ollama/manifests-v2/ollama.com/library/gemma4/26b", to: "../../../../blobs/sha256-gemma-manifest")
        try text(
            "ollama/manifests/registry.ollama.ai/library/nomic-embed-text/latest",
            #"{"config":{"mediaType":"x","digest":"sha256:c2","size":60},"layers":[{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:m2","size":500}]}"#)
        try text("ollama/blobs/sha256-c2", #"{"model_format":"gguf","model_family":"nomic-bert","file_type":"F16"}"#)
        try weights("ollama/blobs/sha256-m2", bytes: 500)
        try text(
            "ollama/manifests/registry.ollama.ai/library/gemma4/12b-mlx",
            #"{"config":{"mediaType":"x","digest":"sha256:c3","size":60},"layers":[{"mediaType":"application/vnd.ollama.image.tensor","digest":"sha256:t1","size":1000},{"mediaType":"application/vnd.ollama.image.tensor","digest":"sha256:t2","size":2000}]}"#)
        try text("ollama/blobs/sha256-c3", #"{"model_format":"safetensors","file_type":""}"#)
        try weights("ollama/blobs/sha256-t2", magic: "", bytes: 2000)

        // LM Studio: a GGUF with its vision add-on, a sharded GGUF and an MLX folder.
        try weights("lmstudio/lmstudio-community/Qwen3.6-35B-A3B-GGUF/Qwen3.6-35B-A3B-Q4_K_M.gguf", bytes: 4000)
        try weights("lmstudio/lmstudio-community/Qwen3.6-35B-A3B-GGUF/mmproj-Qwen3.6-35B-A3B-BF16.gguf", bytes: 800)
        try weights("lmstudio/big/Big-Model-Q8_0-00001-of-00002.gguf", bytes: 2500)
        try weights("lmstudio/big/Big-Model-Q8_0-00002-of-00002.gguf", magic: "", bytes: 2500)
        try text("lmstudio/mlx-community/Qwen3-8B-4bit/config.json", #"{"quantization":{"bits":4,"group_size":64}}"#)
        try weights("lmstudio/mlx-community/Qwen3-8B-4bit/model.safetensors", magic: "", bytes: 1500)

        // Hugging Face: a snapshot whose files link into blobs/.
        let repo = "hf/models--Systran--faster-whisper-base"
        try text("\(repo)/refs/main", "abc\n")
        try weights("\(repo)/blobs/b1", magic: "\u{6}\0\0\0", bytes: 900)
        try text("\(repo)/blobs/b2", "{}")
        try link("\(repo)/snapshots/abc/model.bin", to: "../../blobs/b1")
        try link("\(repo)/snapshots/abc/config.json", to: "../../blobs/b2")

        // Yogurt: whisper.cpp ggml with a marker file, an exact copy of LM Studio's Qwen, and a same-size file that differs.
        try weights("yogurt/asr/ggml-base-q5_1.bin", magic: "lmgg", bytes: 600)
        try text("yogurt/asr/ggml-base-q5_1.bin.ok", "")
        try weights("yogurt/llm/copy.gguf", bytes: 4000)
        try weights("yogurt/llm/other.gguf", bytes: 4000, fill: 2)

        // Cotypist: its own format under a .gguf name.
        try weights("cotypist/gemma-4-E2B-Q4_C.gguf", magic: "\u{9f}-\u{c0}(", bytes: 700)

        // FluidAudio: a Core ML model folder.
        try weights("fluidaudio/Models/parakeet-tdt-0.6b-v2-coreml/Encoder.mlmodelc/weights/weight.bin", magic: "", bytes: 700)
        try text("fluidaudio/Models/parakeet-tdt-0.6b-v2-coreml/config.json", "{}")

        return [
            ModelLocation(source: "Ollama", folder: root.appending(path: "ollama"), layout: .ollama),
            ModelLocation(source: "LM Studio", folder: root.appending(path: "lmstudio"), layout: .files),
            ModelLocation(source: "Hugging Face", folder: root.appending(path: "hf"), layout: .huggingFace),
            ModelLocation(source: "Yogurt", folder: root.appending(path: "yogurt"), layout: .files),
            ModelLocation(source: "Cotypist", folder: root.appending(path: "cotypist"), layout: .files),
            ModelLocation(source: "FluidAudio", folder: root.appending(path: "fluidaudio"), layout: .files),
            ModelLocation(source: "Nowhere", folder: root.appending(path: "missing"), layout: .files),
        ]
    }

    @Test func findsModelsInEveryLayout() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let report = ModelDiscovery.scan(try makeFixtures(), memoryBytes: 64 << 30, minimumBytes: 1)
        let byName = Dictionary(report.models.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        func describe(_ name: String) -> String? {
            byName[name].map { [$0.source, $0.format.rawValue, $0.role.rawValue, $0.quantization ?? "-", "\($0.bytes)"].joined(separator: " ") }
        }

        #expect(report.models.count == 13)  // gemma4:26b once, though two manifests name it.
        #expect(describe("gemma4:26b") == "Ollama gguf chat Q4_K_M 3020")
        #expect(byName["gemma4:26b"]?.path == root.appending(path: "ollama/blobs/sha256-m1").path)
        #expect(describe("nomic-embed-text:latest") == "Ollama gguf embedding F16 500")
        #expect(describe("gemma4:12b-mlx") == "Ollama mlx chat - 3000")
        #expect(describe("Qwen3.6-35B-A3B-Q4_K_M") == "LM Studio gguf chat Q4_K_M 4000")
        #expect(describe("mmproj-Qwen3.6-35B-A3B-BF16") == "LM Studio gguf projector BF16 800")
        #expect(describe("Big-Model-Q8_0") == "LM Studio gguf chat Q8_0 5000")
        #expect(describe("Qwen3-8B-4bit") == "LM Studio mlx chat 4-bit 1543")
        #expect(describe("Systran/faster-whisper-base") == "Hugging Face other speech - 902")
        #expect(describe("ggml-base-q5_1") == "Yogurt ggml speech Q5_1 600")
        #expect(describe("gemma-4-E2B-Q4_C") == "Cotypist other chat Q4_C 700")
        #expect(describe("parakeet-tdt-0.6b-v2-coreml") == "FluidAudio coreML speech - 702")
    }

    @Test func flagsCopiesButNotLookalikes() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let report = ModelDiscovery.scan(try makeFixtures(), memoryBytes: 64 << 30, minimumBytes: 1)
        let qwen = try #require(report.models.first { $0.name == "Qwen3.6-35B-A3B-Q4_K_M" })
        #expect(report.models.first { $0.name == "copy" }?.duplicateOf == qwen.path)
        #expect(report.models.first { $0.name == "other" }?.duplicateOf == nil)  // Same size, different bytes.
        #expect(qwen.duplicateOf == nil)
        #expect(report.duplicateBytes == 4000)
    }

    @Test func skipsSmallFilesAndComputesFit() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let report = ModelDiscovery.scan(try makeFixtures(), memoryBytes: 64 << 30, minimumBytes: 2000)
        #expect(report.models.allSatisfy { $0.bytes >= 2000 })
        let gib: Int64 = 1 << 30
        #expect(abs(ModelDiscovery.headroom(modelBytes: 20 * gib, memoryBytes: 64 * gib) - 26 * gib) < 1_000)  // 48 GB usable − 22 GB.
        #expect(ModelDiscovery.headroom(modelBytes: 60 * gib, memoryBytes: 64 * gib) < 0)
        #expect(report.models.first { $0.name == "gemma4:26b" }?.headroomBytes == 48 * gib - Int64(Double(3020) * 1.1))
    }

    @Test func readsQuantizationFromNames() {
        let cases: [(String, String?)] = [
            ("Qwen3.6-35B-A3B-Q4_K_M", "Q4_K_M"),
            ("gemma-4-26B_q4_0-it", "Q4_0"),
            ("embeddinggemma-300M-Q8_0", "Q8_0"),
            ("Llama-3-8B-IQ3_XXS", "IQ3_XXS"),
            ("gemma-4-E2B-it-qat-assistant-bf16-mlx-mtp", "BF16"),
            ("fluid-1-nvfp4-mlx", "NVFP4"),
            ("Qwen3-8B-4bit", "4-bit"),
            ("gemma4:26b", nil),
            ("qwen3.6", nil),
        ]
        for (name, expected) in cases {
            #expect(ModelDiscovery.quantization(in: name) == expected, "\(name)")
        }
    }

    @Test func guessesRolesFromNamesAndFolders() {
        #expect(ModelDiscovery.role(name: "nomic-embed-text:latest") == .embedding)
        #expect(ModelDiscovery.role(name: "embeddinggemma-300M-Q8_0") == .embedding)
        #expect(ModelDiscovery.role(name: "ggml-large-v3-turbo-q5_0", folders: ["asr"]) == .speech)
        #expect(ModelDiscovery.role(name: "silero-vad-unified-256ms-v6.2.1") == .vad)
        #expect(ModelDiscovery.role(name: "nemo_en_titanet_large") == .speaker)
        #expect(ModelDiscovery.role(name: "mmproj-Qwen3.6-35B-A3B-BF16") == .projector)
        #expect(ModelDiscovery.role(name: "gemma-4-26B_q4_0-it", folders: ["llm"]) == .chat)
    }

    @Test func namesOllamaModelsTheWayOllamaDoes() {
        #expect(ModelDiscovery.ollamaName(["registry.ollama.ai", "library", "gemma4", "26b"]) == "gemma4:26b")
        #expect(ModelDiscovery.ollamaName(["registry.ollama.ai", "someone", "tool", "latest"]) == "someone/tool:latest")
        #expect(ModelDiscovery.ollamaName(["hf.co", "org", "repo", "Q4_K_M"]) == "hf.co/org/repo:Q4_K_M")
        let shard = ModelDiscovery.shard("Big-Model-Q8_0-00002-of-00003")
        #expect(shard?.prefix == "Big-Model-Q8_0")
        #expect(shard?.index == 2)
        #expect(shard?.count == 3)
        #expect(ModelDiscovery.shard("Big-Model-Q8_0") == nil)
    }

    @Test func standardLocationsHonourTheEnvironment() {
        let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)
        let locations = ModelDiscovery.standardLocations(home: home, environment: ["OLLAMA_MODELS": "/Volumes/Models/ollama", "HF_HOME": "/Volumes/Models/hf"])
        #expect(locations.first?.source == "Mindora")
        #expect(locations.first { $0.layout == .ollama }?.folder.path == "/Volumes/Models/ollama")
        #expect(locations.first { $0.layout == .huggingFace }?.folder.path == "/Volumes/Models/hf/hub")
        #expect(locations.contains { $0.source == "Cotypist" && $0.folder.path.hasSuffix("app.cotypist.Cotypist/Models") })
    }
}

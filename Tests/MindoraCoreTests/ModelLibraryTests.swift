import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// `StubURLProtocol` with its own handler, so these tests don't race `ChatClientTests` for it.
final class OllamaStubProtocol: URLProtocol {
    static let handler = Mutex<StubURLProtocol.Handler?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let handler = Self.handler.withLock({ $0 }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request, request.httpBody ?? request.httpBodyStream.map(StubURLProtocol.readAll))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct OllamaLibraryClientTests {
    func client(_ handler: @escaping StubURLProtocol.Handler) -> OllamaLibraryClient {
        OllamaStubProtocol.handler.withLock { $0 = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OllamaStubProtocol.self]
        return OllamaLibraryClient(session: URLSession(configuration: configuration))
    }

    @Test func listsModelsWithSizes() async throws {
        let client = client { request, _ in
            #expect(request.url?.path == "/api/tags")
            let body = #"{"models":[{"name":"llama3.2:3b","model":"llama3.2:3b","size":2019393189,"details":{"family":"llama","parameter_size":"3.2B","quantization_level":"Q4_K_M"}},{"name":"gemma4:12b-mlx","size":6773358208,"details":{"parameter_size":"","quantization_level":""}}]}"#
            return (200, Data(body.utf8))
        }
        let models = try await client.models()
        #expect(models.map(\.name) == ["llama3.2:3b", "gemma4:12b-mlx"])
        #expect(models[0].size == 2_019_393_189)
        #expect(models[0].summary == "3.2B · Q4_K_M")
        #expect(models[1].summary == "")
        let listed = try await client.provider.list()
        #expect(listed[0].source == .ollama && listed[0].isInstalled && listed[0].bytes == 2_019_393_189)
    }

    @Test func parsesPullProgressLines() throws {
        #expect(try OllamaLibraryClient.parsePullLine(#"{"status":"pulling manifest"}"#) == ModelDownloadProgress(status: "pulling manifest"))
        let downloading = try #require(try OllamaLibraryClient.parsePullLine(
            #"{"status":"pulling 6a0746a1ec1a","digest":"sha256:6a07","total":4000,"completed":1000}"#))
        #expect(downloading.total == 4000 && downloading.completed == 1000)
        #expect(downloading.fraction == 0.25)
        #expect(try OllamaLibraryClient.parsePullLine(#"{"status":"success"}"#)?.fraction == 1)
        #expect(try OllamaLibraryClient.parsePullLine("  ") == nil)
        #expect(throws: ModelLibraryError("pull model manifest: file does not exist")) {
            try OllamaLibraryClient.parsePullLine(#"{"error":"pull model manifest: file does not exist"}"#)
        }
    }

    @Test func streamsAPull() async throws {
        let client = client { request, body in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/api/pull")
            let json = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any]
            #expect(json?["model"] as? String == "qwen3:8b")
            let lines = [
                #"{"status":"pulling manifest"}"#,
                #"{"status":"pulling abc","total":200,"completed":100}"#,
                #"{"status":"success"}"#,
            ]
            return (200, Data((lines.joined(separator: "\n") + "\n").utf8))
        }
        var seen: [ModelDownloadProgress] = []
        for try await progress in client.pull("qwen3:8b") { seen.append(progress) }
        #expect(seen.map(\.status) == ["pulling manifest", "pulling abc", "success"])
        #expect(seen[1].fraction == 0.5)
    }

    @Test func aFailedPullThrowsOllamasMessage() async throws {
        let client = client { _, _ in (500, Data(#"{"error":"model not found"}"#.utf8)) }
        await #expect(throws: ModelLibraryError("model not found")) {
            for try await _ in client.pull("nope") {}
        }
    }

    @Test func deleteSendsTheModelsName() async throws {
        let client = client { request, body in
            #expect(request.httpMethod == "DELETE")
            #expect(request.url?.path == "/api/delete")
            let json = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any]
            #expect(json?["model"] as? String == "llama3.2:3b")
            return (200, Data())
        }
        try await client.delete("llama3.2:3b")
    }

    @Test func aMissingModelFailsToDelete() async throws {
        let client = client { _, _ in (404, Data(#"{"error":"model 'x' not found"}"#.utf8)) }
        await #expect(throws: ModelLibraryError("model 'x' not found")) { try await client.delete("x") }
    }
}

struct SpeechModelCatalogTests {
    @Test func listsEveryFolderFluidAudioWrites() {
        #expect(Set(SpeechModelCatalog.all.map(\.folder)) == [
            "localvqe", "nemotron-multilingual", "parakeet-ctc-110m-coreml", "parakeet-tdt-0.6b-v2",
            "parakeet-unified-en-0.6b", "silero-vad", "speaker-diarization",
        ])
        #expect(SpeechModelCatalog.all.allSatisfy { $0.downloadBytes > 0 && !$0.name.isEmpty && !$0.job.isEmpty })
    }

    @Test func reportsAnInstalledModelWithItsSize() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-catalog-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vad = folder.appending(path: "silero-vad/model.mlmodelc", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: vad, withIntermediateDirectories: true)
        try Data(count: 50_000).write(to: vad.appending(path: "weights.bin"))
        try FileManager.default.createDirectory(at: folder.appending(path: "localvqe"), withIntermediateDirectories: true)

        let models = SpeechModelCatalog.models(in: folder)
        let silero = try #require(models.first { $0.key == "silero-vad" })
        #expect(silero.isInstalled)
        #expect((silero.bytes ?? 0) >= 50_000)
        let echo = try #require(models.first { $0.key == "localvqe" })
        #expect(!echo.isInstalled, "an empty folder isn't a model")
        #expect(echo.bytes == SpeechModelCatalog.spec("localvqe")?.downloadBytes)
        #expect(models.filter(\.isInstalled).count == 1)
    }
}

struct LMStudioListingTests {
    static let output = Data(#"""
        Starting local model service...
        [{"type":"llm","modelKey":"qwen/qwen3.6-35b-a3b","format":"gguf","displayName":"Qwen3.6 35B A3B","publisher":"qwen","path":"qwen/qwen3.6-35b-a3b","sizeBytes":22069768080,"paramsString":"35B-A3B","quantization":{"name":"Q4_K_M","bits":4},"vision":true},{"type":"embedding","modelKey":"text-embedding-nomic-embed-text-v1.5","format":"gguf","displayName":"Nomic Embed Text v1.5","path":"nomic-ai/nomic-embed-text-v1.5-GGUF/nomic-embed-text-v1.5.Q4_K_M.gguf","sizeBytes":84106624,"quantization":{"name":"Q4_K_M","bits":4}}]
        """#.utf8)

    @Test func parsesTheListing() throws {
        let models = try LMStudioListing.parse(Self.output)
        #expect(models.map(\.modelKey) == ["qwen/qwen3.6-35b-a3b", "text-embedding-nomic-embed-text-v1.5"])
        #expect(models[0].sizeBytes == 22_069_768_080)
        #expect(models[0].summary == "LLM · 35B-A3B · Q4_K_M · gguf")
        #expect(throws: ModelLibraryError.self) { try LMStudioListing.parse(Data("no models".utf8)) }
    }

    @Test func findsTheModelsFolder() throws {
        let models = try LMStudioListing.parse(Self.output)
        let folders = ["lmstudio-community/Qwen3.6-35B-A3B-GGUF", "lmstudio-community/gemma-3-12b-GGUF"]
        #expect(LMStudioListing.folder(for: models[0], among: folders) == "lmstudio-community/Qwen3.6-35B-A3B-GGUF")
        // Bundled with LM Studio, not in the downloads folder: nothing to delete.
        #expect(LMStudioListing.folder(for: models[1], among: folders) == nil)
        #expect(LMStudioListing.folder(for: models[1], among: ["nomic-ai/nomic-embed-text-v1.5-GGUF"]) == "nomic-ai/nomic-embed-text-v1.5-GGUF")
        // Two candidates: ambiguous, so none.
        #expect(LMStudioListing.folder(for: models[0], among: folders + ["bartowski/qwen3.6-35b-a3b-GGUF"]) == nil)
    }

    @Test func readsProgressFromTheOutput() {
        #expect(LMStudioListing.progress(in: "Downloading  [=====>    ] 45.5% | 10 GB / 22 GB") == 0.455)
        #expect(LMStudioListing.progress(in: "12% ... 13%") == 0.13)
        #expect(LMStudioListing.progress(in: "Resolving model") == nil)
    }
}

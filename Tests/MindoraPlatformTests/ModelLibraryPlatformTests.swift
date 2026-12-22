import FluidAudio
import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

struct SpeechModelLibraryTests {
    /// The catalog's folders are the ones FluidAudio writes, so sizes and deletes find them.
    @Test func catalogFoldersMatchFluidAudios() {
        let fluid: Set<String> = [
            Repo.parakeetUnified.folderName, Repo.nemotronMultilingual.folderName, Repo.vad.folderName,
            Repo.diarizer.folderName, Repo.localVqe.folderName, Repo.parakeetCtc110m.folderName,
            SpeechModels.asrFolder.lastPathComponent,
        ]
        #expect(Set(SpeechModelCatalog.all.map(\.folder)) == fluid)
        #expect(CtcModels.defaultCacheDirectory(for: .ctc110m).lastPathComponent == "parakeet-ctc-110m-coreml")
    }

    @Test func refusesToDeleteWhileBusy() async {
        let library = SpeechModelLibrary(isBusy: { true })
        await #expect(throws: ModelLibraryError.self) { try await library.delete("silero-vad") }
    }

    @Test func refusesToDownloadWhileBusy() async {
        let library = SpeechModelLibrary(isBusy: { true })
        await #expect(throws: ModelLibraryError.self) {
            for try await _ in library.download("silero-vad") {}
        }
    }

    @Test func refusesUnknownFolders() async {
        let library = SpeechModelLibrary(isBusy: { false })
        await #expect(throws: ModelLibraryError.self) { try await library.delete("../../meetings") }
        await #expect(throws: ModelLibraryError.self) {
            for try await _ in library.download("whisper") {}
        }
    }
}

struct LMStudioLibraryTests {
    /// A temporary `.lmstudio` with a fake `lms` script and a downloads folder.
    func fixture(script: String) throws -> (home: URL, library: LMStudioLibrary) {
        let home = FileManager.default.temporaryDirectory.appending(path: "mindora-lms-\(UUID().uuidString)", directoryHint: .isDirectory)
        let bin = home.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: home.appending(path: "models/lmstudio-community/Qwen3.6-35B-A3B-GGUF"), withIntermediateDirectories: true)
        let lms = bin.appending(path: "lms")
        try ("#!/bin/sh\n" + script).write(to: lms, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lms.path)
        return (home, LMStudioLibrary(command: lms, home: home))
    }

    static let listing = #"""
        echo "Starting local model service..." >&2
        echo '[{"type":"llm","modelKey":"qwen/qwen3.6-35b-a3b","format":"gguf","displayName":"Qwen3.6 35B A3B","path":"qwen/qwen3.6-35b-a3b","sizeBytes":22069768080,"paramsString":"35B-A3B","quantization":{"name":"Q4_K_M"}},{"type":"embedding","modelKey":"text-embedding-nomic-embed-text-v1.5","displayName":"Nomic Embed Text v1.5","path":"nomic-ai/nomic-embed-text-v1.5-GGUF/nomic-embed-text-v1.5.Q4_K_M.gguf","sizeBytes":84106624}]'
        """#

    @Test func listsModelsAndWhichCanBeDeleted() async throws {
        let (home, library) = try fixture(script: Self.listing)
        defer { try? FileManager.default.removeItem(at: home) }
        let models = try await library.models()
        #expect(models.map(\.name) == ["Qwen3.6 35B A3B", "Nomic Embed Text v1.5"])
        #expect(models[0].bytes == 22_069_768_080 && models[0].undeletableReason == nil)
        #expect(models[1].undeletableReason != nil, "bundled with LM Studio: not in the downloads folder")
    }

    @Test func refusesToDeleteABundledModel() async throws {
        let (home, library) = try fixture(script: Self.listing)
        defer { try? FileManager.default.removeItem(at: home) }
        await #expect(throws: ModelLibraryError.self) { try await library.delete("text-embedding-nomic-embed-text-v1.5") }
        await #expect(throws: ModelLibraryError.self) { try await library.delete("not-listed") }
    }

    @Test func downloadReportsProgress() async throws {
        let (home, library) = try fixture(script: #"""
            [ "$1" = get ] && [ "$3" = --yes ] || exit 2
            printf 'Resolving %s\n' "$2"
            printf '\033[32mDownloading 40%%\033[0m\r'
            printf 'Downloading 100%%\n'
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        var seen: [ModelDownloadProgress] = []
        for try await progress in library.download("qwen/qwen3-8b") { seen.append(progress) }
        #expect(seen.last == ModelDownloadProgress(status: "Downloaded", fraction: 1))
        #expect(seen.contains { $0.fraction != nil && $0.fraction! < 1 } || seen.count >= 2)
        #expect(!seen.contains { $0.status.contains("\u{1B}") })
    }

    @Test func aFailedDownloadThrows() async throws {
        let (home, library) = try fixture(script: "echo 'No model found'\nexit 1\n")
        defer { try? FileManager.default.removeItem(at: home) }
        await #expect(throws: ModelLibraryError.self) {
            for try await _ in library.download("nope/nothing") {}
        }
        await #expect(throws: ModelLibraryError.self) {
            for try await _ in library.download("--help") {}
        }
    }
}

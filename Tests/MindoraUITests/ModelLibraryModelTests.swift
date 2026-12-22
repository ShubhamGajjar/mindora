import Foundation
import MindoraCore
import Synchronization
import Testing
@testable import MindoraUI

@MainActor
@Suite struct ModelLibraryModelTests {
    /// A source over a list it changes: downloads add the model, deletes remove it.
    final class FakeSource: Sendable {
        let models: Mutex<[LibraryModel]>
        let deleted = Mutex<[String]>([])
        let failure: String?

        init(_ models: [LibraryModel], failure: String? = nil) {
            self.models = Mutex(models)
            self.failure = failure
        }

        func provider(_ source: ModelLibrarySource) -> ModelLibraryProvider {
            ModelLibraryProvider(
                source: source,
                list: { self.models.withLock { $0 } },
                download: { key in
                    AsyncThrowingStream { continuation in
                        if let failure = self.failure {
                            continuation.finish(throwing: ModelLibraryError(failure))
                            return
                        }
                        continuation.yield(ModelDownloadProgress(status: "downloading", completed: 1, total: 2))
                        self.models.withLock {
                            $0.append(LibraryModel(key: key, name: key, job: "", source: source, bytes: 2, isInstalled: true))
                        }
                        continuation.finish()
                    }
                },
                delete: { model in
                    if let failure = self.failure { throw ModelLibraryError(failure) }
                    self.deleted.withLock { $0.append(model.key) }
                    self.models.withLock { $0.removeAll { $0.key == model.key } }
                })
        }
    }

    static let gemma = LibraryModel(key: "gemma4:26b", name: "gemma4:26b", job: "", source: .ollama, bytes: 17_000_000_000, isInstalled: true)

    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func listsEverySource() async {
        let offline = ModelLibraryProvider(
            source: .ollama, list: { throw URLError(.cannotConnectToHost) },
            download: { _ in AsyncThrowingStream { $0.finish() } }, delete: { _ in })
        let model = ModelLibraryModel(
            speech: FakeSource(SpeechModelCatalog.models(in: URL(filePath: "/nonexistent"))).provider(.speech),
            ollama: offline, lmStudio: FakeSource([]).provider(.lmStudio))
        await model.refresh()
        #expect(model.state(.speech).models.count == SpeechModelCatalog.all.count)
        #expect(model.state(.speech).models.allSatisfy { !$0.isInstalled })
        #expect(model.state(.ollama).unavailable?.contains("isn't running") == true)
        #expect(model.state(.lmStudio).isLoaded && model.state(.lmStudio).models.isEmpty)
    }

    @Test func downloadsThenListsTheModel() async {
        let source = FakeSource([Self.gemma])
        let model = ModelLibraryModel(speech: .empty(.speech), ollama: source.provider(.ollama), lmStudio: .empty(.lmStudio))
        await model.refresh(.ollama)
        model.drafts[.ollama] = "qwen3:8b"
        model.download(" qwen3:8b ", from: .ollama)
        #expect(model.downloads["ollama/qwen3:8b"] != nil)
        #expect(model.drafts[.ollama] == "")
        #expect(await eventually { model.state(.ollama).models.map(\.key) == ["gemma4:26b", "qwen3:8b"] && model.downloads.isEmpty })
        #expect(model.state(.ollama).problem == nil)
    }

    @Test func aFailedDownloadSaysWhy() async {
        let model = ModelLibraryModel(
            speech: .empty(.speech), ollama: FakeSource([], failure: "model not found").provider(.ollama), lmStudio: .empty(.lmStudio))
        model.download("nope", from: .ollama)
        #expect(await eventually { model.state(.ollama).problem == "Couldn't download nope: model not found" })
        #expect(model.downloads.isEmpty)
    }

    @Test func deletesAfterAsking() async {
        let source = FakeSource([Self.gemma])
        let model = ModelLibraryModel(speech: .empty(.speech), ollama: source.provider(.ollama), lmStudio: .empty(.lmStudio))
        await model.refresh(.ollama)
        model.askToDelete(Self.gemma)
        #expect(model.pendingDelete == Self.gemma)
        #expect(source.deleted.withLock { $0 }.isEmpty, "asking deletes nothing")
        await model.delete(Self.gemma)
        #expect(model.pendingDelete == nil)
        #expect(source.deleted.withLock { $0 } == ["gemma4:26b"])
        #expect(model.state(.ollama).models.isEmpty)
    }

    @Test func aRefusedDeleteSaysWhy() async {
        let busy = FakeSource([Self.gemma], failure: "Mindora is recording a meeting")
        let model = ModelLibraryModel(speech: .empty(.speech), ollama: busy.provider(.ollama), lmStudio: .empty(.lmStudio))
        await model.delete(Self.gemma)
        #expect(model.state(.ollama).problem == "Couldn't delete gemma4:26b: Mindora is recording a meeting")
    }

    @Test func theConfirmationNamesTheModelAndItsSize() {
        #expect(ModelLibraryModel.deleteTitle(Self.gemma) == "Delete gemma4:26b (17 GB)?")
        let lms = LibraryModel(key: "q", name: "Qwen", job: "", source: .lmStudio, bytes: nil, isInstalled: true)
        #expect(ModelLibraryModel.deleteTitle(lms) == "Delete Qwen?")
        #expect(ModelLibraryModel.deleteMessage(lms).contains("Trash"))
    }
}

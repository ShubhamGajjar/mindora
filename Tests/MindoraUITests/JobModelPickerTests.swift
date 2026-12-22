import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

/// The Models page's job dropdowns: download-then-select, live specs, and Automatic's label.
@MainActor
@Suite struct JobModelPickerTests {
    typealias FakeSource = ModelLibraryModelTests.FakeSource

    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func aFinishedDownloadRunsItsSelection() async {
        let source = FakeSource([])
        let model = ModelLibraryModel(speech: .empty(.speech), ollama: source.provider(.ollama), lmStudio: .empty(.lmStudio))
        var selected: String?
        model.download("llama3.2:3b", from: .ollama) { selected = "llama3.2:3b" }
        #expect(model.isDownloading("llama3.2:3b", from: .ollama))
        #expect(await eventually { selected == "llama3.2:3b" })
        #expect(!model.isDownloading("llama3.2:3b", from: .ollama))
        #expect(model.state(.ollama).models.map(\.key) == ["llama3.2:3b"])
    }

    @Test func aFailedDownloadSelectsNothing() async {
        let source = FakeSource([], failure: "no space left")
        let model = ModelLibraryModel(speech: .empty(.speech), ollama: source.provider(.ollama), lmStudio: .empty(.lmStudio))
        var selected = false
        model.download("gemma4:26b", from: .ollama) { selected = true }
        #expect(await eventually { model.state(.ollama).problem != nil })
        #expect(!selected)
    }

    @Test func specsAreReadThroughTheGivenReader() async {
        let specs = MacSpecs(memoryBytes: 16 << 30, chip: "Apple M2", freeDiskBytes: 5_000_000_000, onBattery: true)
        let model = ModelLibraryModel(speech: .empty(.speech), ollama: .empty(.ollama), lmStudio: .empty(.lmStudio), specs: { specs })
        #expect(model.specs == nil)
        await model.refresh()
        #expect(model.specs == specs)
    }

    @Test func automaticLabelsUseFriendlyNames() {
        #expect(TextJobModelPicker.friendly(label: "Ollama · qwen3.6:35b-a3b") == "Qwen 3.6 Large")
        #expect(TextJobModelPicker.friendly(label: "LM Studio · google/gemma-4-26b-a4b") == "Gemma 4 Large")
        #expect(TextJobModelPicker.friendly(label: "Ollama · mistral-small") == "mistral-small")
        #expect(TextJobModelPicker.friendly(label: "Anthropic · claude-opus-5-5 (cloud)") == "Anthropic · claude-opus-5-5 (cloud)")
    }

    @Test func automaticPerJobOnTheStatusCard() {
        let ollama = MainWindowSectionsTests.server("ollama", "Ollama", kind: "local", reachable: true, models: ["gemma4:26b", "llama3.2:3b"])
        let models = MindoraConfig.Models(routing: .localOnly)
        let big: Int64 = 64 << 30
        #expect(AssistantStatus.activeModel(config: models, providers: [ollama], purpose: .chat, memoryBytes: big) == "Ollama · gemma4:26b")
        #expect(AssistantStatus.activeModel(config: models, providers: [ollama], privacy: .local, purpose: .dictation, memoryBytes: big) == "Ollama · llama3.2:3b")
        #expect(AssistantStatus.activeModel(config: models, providers: [ollama], privacy: .local, purpose: .transcript, memoryBytes: big) == "Ollama · llama3.2:3b")
        // On 16 GB the large Gemma doesn't fit, so chats get the small one too.
        #expect(AssistantStatus.activeModel(config: models, providers: [ollama], purpose: .chat, memoryBytes: 16 << 30) == "Ollama · llama3.2:3b")
    }

    @Test func speechPickerMapsChoicesToFolders() {
        #expect(SpeechJobModelPicker.folder(.parakeet) == "parakeet-unified-en-0.6b")
        #expect(SpeechJobModelPicker.folder(.nemotron) == "nemotron-multilingual")
        #expect(SpeechJobModelPicker.languageName("gu") == "Gujarati")
    }

    @Test func manageModelsRowsSayWhatAModelIsFor() {
        func row(_ key: String, _ job: String, _ source: ModelLibrarySource = .ollama) -> String {
            LibraryModelRowDescription.text(LibraryModel(key: key, name: key, job: job, source: source, bytes: 1, isInstalled: true))
        }
        #expect(row("llama3.2:3b", "3.2B · Q4_K_M") == "Llama 3.2 Small: Very fast: tidies text in a blink.")
        #expect(row("nomic-embed-text", "137M · F16") == "Used for search, not for chat")
        #expect(row("mistral-small", "24B · Q4_K_M") == "")
        #expect(row("silero-vad", "Finds where speech starts and stops", .speech) == "Finds where speech starts and stops")
    }
}

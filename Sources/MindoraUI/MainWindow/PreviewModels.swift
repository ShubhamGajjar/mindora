import Foundation
import MindoraCore
import SwiftUI

/// Models over `SampleMeetingStore` for `#Preview`s.
enum PreviewModels {
    static func store(recording: Bool = false, empty: Bool = false) -> SampleMeetingStore {
        SampleMeetingStore(records: empty ? [] : nil, recording: recording)
    }

    static func library(recording: Bool = false, empty: Bool = false) -> MeetingLibraryModel {
        MeetingLibraryModel(store: store(recording: recording, empty: empty))
    }

    static func window(recording: Bool = false, empty: Bool = false) -> MainWindowModel {
        MainWindowModel(store: store(recording: recording, empty: empty), status: .sample)
    }

    /// Real services over throwaway state: a config file in a temporary folder, an in-memory
    /// database, no cloud keys and no model servers, granted permissions. No notch controller,
    /// so the Notch section shows its placement and mirror without a hub.
    static func services(vault: String? = nil) -> MainWindowServices {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-preview-\(UUID().uuidString)", directoryHint: .isDirectory)
        let config = try! ConfigStore(url: folder.appending(path: "config.json")) {
            var config = MindoraConfig()
            config.vault.path = vault
            config.meetings.language = "hi"
            return config
        }
        let store = try! Store.inMemory()
        let secrets = InMemorySecretStore()
        let catalog = ProviderCatalog(secrets: secrets)
        let router = ModelRouter(config: config, store: store) { _ in [] }
        let permissions = PreviewPermissions()
        return MainWindowServices(
            config: config, router: router,
            models: ModelSettingsModel(
                config: config, router: router, store: store, secrets: secrets, catalog: catalog,
                discover: { DiscoveryReport(memoryBytes: Int64(ProcessInfo.processInfo.physicalMemory), models: []) }),
            vault: VaultSettingsModel(config: config), shell: ShellModel(config: config), notch: nil, permissions: permissions,
            meetings: MeetingsSettings(config: config, store: store, permissions: permissions),
            mcpTools: { [] }, yogurt: nil, speechStatus: { "ready" }, modelLibrary: modelLibrary())
    }

    /// A model library with sample models: two speech models downloaded, one downloading, and a
    /// few Ollama and LM Studio models. Downloads finish at once; deletes do nothing.
    static func modelLibrary() -> ModelLibraryModel {
        let speech = SpeechModelCatalog.all.enumerated().map { index, spec in
            LibraryModel(key: spec.folder, name: spec.name, job: spec.job, source: .speech, bytes: spec.downloadBytes, isInstalled: index < 4)
        }
        let ollama = [
            LibraryModel(key: "gemma4:26b", name: "gemma4:26b", job: "25.8B · Q4_K_M", source: .ollama, bytes: 17_000_000_000, isInstalled: true),
            LibraryModel(key: "llama3.2:3b", name: "llama3.2:3b", job: "3.2B · Q4_K_M", source: .ollama, bytes: 2_019_393_189, isInstalled: true),
        ]
        let lmStudio = [
            LibraryModel(key: "qwen/qwen3.6-35b-a3b", name: "Qwen3.6 35B A3B", job: "LLM · 35B-A3B · Q4_K_M · gguf", source: .lmStudio, bytes: 22_069_768_080, isInstalled: true),
            LibraryModel(
                key: "text-embedding-nomic-embed-text-v1.5", name: "Nomic Embed Text v1.5", job: "Embedding · Q4_K_M · gguf", source: .lmStudio,
                bytes: 84_106_624, isInstalled: true, undeletableReason: "Comes with LM Studio."),
        ]
        func provider(_ source: ModelLibrarySource, _ models: [LibraryModel]) -> ModelLibraryProvider {
            ModelLibraryProvider(
                source: source, list: { models },
                download: { _ in AsyncThrowingStream { $0.finish() } }, delete: { _ in })
        }
        return ModelLibraryModel(speech: provider(.speech, speech), ollama: provider(.ollama, ollama), lmStudio: provider(.lmStudio, lmStudio))
    }

    /// Every permission granted.
    struct PreviewPermissions: PermissionProvider {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func noteSystemAudioWorked() {}
    }

    /// The Weekly sync, loaded already so the preview draws at once.
    static func weeklySync() -> MeetingDetailModel {
        MeetingDetailModel(id: SampleMeetings.weeklySyncID, store: store(), preloaded: SampleMeetings.weeklySync())
    }

    static let liveMeeting: LiveMeeting = {
        var live = LiveMeeting(
            id: "preview-live", title: "Export sheet review", app: .teams, startedAt: .now.addingTimeInterval(-12 * 60 - 5),
            participants: SampleMeetings.liveParticipants)
        for (index, cue) in SampleMeetings.liveScript.prefix(4).enumerated() {
            let time = Double(index) * 40 + 8
            if var slide = cue.slide {
                slide.shownAt = time - 1
                live.slides.append(slide)
            }
            live.transcript.append(TranscriptLine(id: "preview-\(index)", speakerID: cue.speaker.id, start: time, text: cue.text))
        }
        return live
    }()

    /// The meetings screens with their model running, as in the window.
    struct LibraryHost: View {
        @State private var model: MeetingLibraryModel
        private let opensLive: Bool

        init(recording: Bool = false, empty: Bool = false, opensLive: Bool = false) {
            _model = State(initialValue: PreviewModels.library(recording: recording, empty: empty))
            self.opensLive = opensLive
        }

        var body: some View {
            MeetingsScreen(model: model)
                .task {
                    if opensLive { model.path = [.live] }
                    await model.run()
                }
        }
    }
}

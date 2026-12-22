import Foundation
import MindoraCore
import Testing

@testable import MindoraUI

// UI2: one Settings with search and Elsewhere links, and the menu-bar menu's status line.

@MainActor
@Suite struct SettingsSearchTests {
    typealias Pane = SettingsSectionView.Pane

    @Test func searchFindsTheGroupThatOwnsASetting() {
        #expect(Pane.allCases.filter { $0.matches("zoom") } == [.meetings])
        #expect(Pane.allCases.filter { $0.matches("Hindi") } == [.transcription])
        #expect(Pane.allCases.filter { $0.matches("input monitoring") } == [.permissions])
        #expect(Pane.allCases.filter { $0.matches("template") } == [.summaries])
        #expect(Pane.allCases.filter { $0.matches("") } == Pane.allCases)
        #expect(Pane.allCases.filter { $0.matches("nothing like this") }.isEmpty)
    }

    @Test func elsewhereLinksToTheOwningSection() {
        let vault = SettingsSectionView.Elsewhere.all.filter { $0.matches("vault") }
        #expect(vault.map(\.section) == [.context])
        #expect(SettingsSectionView.Elsewhere.all.filter { $0.matches("hey mindora") }.map(\.section) == [.dictation])
        #expect(SettingsSectionView.Elsewhere.all.filter { $0.matches("gateway") }.map(\.section) == [.agents])
    }

    @Test func inputMonitoringIsAPermission() {
        #expect(PermissionKind.allCases.contains(.inputMonitoring))
        #expect(PermissionKind.inputMonitoring.settingsURL.hasSuffix("Privacy_ListenEvent"))
    }

    /// B16: no status line at rest; the pause item is plain until a timed pause runs.
    @Test func theMenusPauseItem() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-menu-\(UUID().uuidString)")
        let config = try ConfigStore(url: folder.appending(path: "config.json"))
        let menu = MenuBarMenu(
            window: MainWindowModel(store: PreviewModels.store()), menu: MenuBarModel(config: config, autocomplete: nil),
            engine: EngineStatusModel(client: EngineClient(transport: UnavailableEngineTransport(reason: "test"))))
        #expect(menu.pauseTitle == "Pause Autocomplete Everywhere")
    }

    @Test func theMenusAppVerdictIsThePolicys() {
        // The menu shows `AutocompleteController.allows`, the policy's own verdict (review fix):
        // terminals and bank apps are off by default, an ordinary app on, listed-only mode off.
        let policy = AutocompletePolicy(settings: MindoraConfig.Autocomplete())
        #expect(policy.denial(bundleID: "com.apple.Terminal", secure: false) != nil)
        #expect(policy.denial(bundleID: "com.example.mybank", secure: false) != nil)
        #expect(policy.denial(bundleID: "com.apple.Notes", secure: false) == nil)
        var listed = MindoraConfig.Autocomplete()
        listed.enabled = false
        #expect(AutocompletePolicy(settings: listed).denial(bundleID: "com.apple.Notes", secure: false) != nil)
    }

    @Test func aJobsOwnModelChoiceCounts() {
        var config = MindoraConfig.Models()
        config.setJob(.summary, ModelChoice(provider: .ollama, model: "qwen3:8b"))
        let servers = [ProviderStatus(id: .ollama, kind: .local, reachable: true, models: ["gemma4:26b", "qwen3:8b"])]
        var status = AssistantStatus.sample
        status.localModel = AssistantStatus.activeModel(config: config, providers: servers, privacy: .local, purpose: .summary)
        status.dictationModel = "Ollama · qwen3:8b"
        #expect(status.localModel == "Ollama · qwen3:8b")
        #expect(status.jobs(for: "qwen3:8b") == "summaries and dictation clean-up")
    }
}

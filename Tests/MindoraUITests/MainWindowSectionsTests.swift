import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

@MainActor
@Suite("Main window sections")
struct MainWindowSectionsTests {
    static let gigabyte: Int64 = 1_073_741_824

    static func status(_ loaded: [LoadedModel], total: Int64 = 64 * gigabyte, checked: Bool = true) -> AssistantStatus {
        AssistantStatus(routing: .localOnly, activeModel: nil, loaded: loaded, totalMemory: total, checked: checked)
    }

    /// `ProviderStatus` has no public initialiser; it's Codable, as `models.list` sends it.
    static func server(_ id: String, _ name: String, kind: String, reachable: Bool, models: [String]) -> ProviderStatus {
        let json = #"{"id":"\#(id)","name":"\#(name)","kind":"\#(kind)","allowed":true,"reachable":\#(reachable),"models":[\#(models.map { "\"\($0)\"" }.joined(separator: ","))]}"#
        return try! JSONDecoder().decode(ProviderStatus.self, from: Data(json.utf8))
    }

    @Test func routingLabelsSayWhatTheRouterDoes() {
        #expect(RoutingMode.localOnly.displayName == "Local only")
        #expect(RoutingMode.auto.displayName == "Auto")
        #expect(RoutingMode.manual.displayName == "Manual")  // A pinned model, not "Ask first".
        #expect(RoutingMode.manual.summary.contains("pinned"))
        #expect(Set(RoutingMode.allCases.map(\.displayName)).count == RoutingMode.allCases.count)
    }

    @Test func memoryReadsLikeAboutThisMac() {
        #expect(Self.status([], checked: false).memoryText == "Checking…")
        #expect(Self.status([]).memoryText == "No model loaded")
        #expect(Self.status([.init(provider: .ollama, name: "gemma4:26b", bytes: 21 * Self.gigabyte)]).memoryText == "21 of 64 GB for models")
        #expect(Self.status([.init(provider: .ollama, name: "qwen3:4b", bytes: 4_509_715_660)]).memoryText == "4.2 of 64 GB for models")
        let two = Self.status([
            .init(provider: .ollama, name: "a", bytes: 10 * Self.gigabyte), .init(provider: .lmStudio, name: "b", bytes: 11 * Self.gigabyte),
        ])
        #expect(two.memoryText == "21 of 64 GB for models")
        #expect(abs(two.memoryFraction - 21.0 / 64) < 0.0001)
        #expect(Self.status([.init(provider: .lmStudio, name: "c", bytes: nil)]).memoryText == "Size unknown of 64 GB for models")
        #expect(AssistantStatus.sample.memoryText == "21 of 48 GB for models")
    }

    @Test func activeModelFollowsTheRoutersOrder() {
        let ollama = Self.server("ollama", "Ollama", kind: "local", reachable: true, models: ["nomic-embed", "gemma4:26b"])
        let lmStudio = Self.server("lmStudio", "LM Studio", kind: "local", reachable: false, models: [])
        var config = MindoraConfig.Models()
        #expect(AssistantStatus.activeModel(config: config, providers: [lmStudio, ollama]) == "Ollama · gemma4:26b")

        config.preferredLocal = ModelChoice(provider: .ollama, model: "nomic-embed")
        #expect(AssistantStatus.activeModel(config: config, providers: [lmStudio, ollama]) == "Ollama · nomic-embed")
        config.preferredLocal = ModelChoice(provider: .lmStudio, model: "qwen3")  // Its server is down.
        #expect(AssistantStatus.activeModel(config: config, providers: [lmStudio, ollama]) == "Ollama · gemma4:26b")

        config.routing = .manual
        #expect(AssistantStatus.activeModel(config: config, providers: [ollama]) == nil)  // Nothing pinned.
        config.pinned = ModelChoice(provider: .anthropic, model: "claude-sonnet")
        #expect(AssistantStatus.activeModel(config: config, providers: [ollama]) == "Anthropic · claude-sonnet")

        config = MindoraConfig.Models(routing: .auto, cloudFallback: ModelChoice(provider: .anthropic, model: "claude-sonnet"))
        let anthropic = Self.server("anthropic", "Anthropic", kind: "cloud", reachable: true, models: [])
        #expect(AssistantStatus.activeModel(config: config, providers: [lmStudio, anthropic]) == "Anthropic · claude-sonnet (cloud)")
        #expect(AssistantStatus.activeModel(config: config, providers: [lmStudio]) == nil)
    }

    @Test func rolesFollowTheMeetingSettings() {
        var config = MindoraConfig()
        var roles = ModelRole.all(config: config, status: .sample, speech: "ready")
        #expect(roles.first { $0.job == "Transcript clean-up" }?.inUse == false)
        #expect(roles.first { $0.job == "Meeting transcription" }?.model == "Parakeet (on device, for this language)")
        #expect(roles.first { $0.job == "Echo cancellation" }?.model == "LocalVQE (on device)")

        config.meetings.language = "hi"
        config.meetings.cancelEcho = false
        roles = ModelRole.all(config: config, status: Self.status([]), speech: "")
        #expect(roles.first { $0.job == "Transcript clean-up" }?.model == "No local model running")
        #expect(roles.first { $0.job == "Meeting transcription" }?.model == "Nemotron (on device, for this language)")
        config.meetings.speechModel = .parakeet
        config.models.setJob(.transcript, ModelChoice(provider: .lmStudio, model: "qwen3-8b"))
        roles = ModelRole.all(config: config, status: Self.status([]), speech: "")
        #expect(roles.first { $0.job == "Meeting transcription" }?.model == "Parakeet (on device)")
        #expect(roles.first { $0.job == "Transcript clean-up" }?.model == "Off: Parakeet writes English")
        config.meetings.speechModel = .nemotron
        roles = ModelRole.all(config: config, status: Self.status([]), speech: "")
        #expect(roles.first { $0.job == "Transcript clean-up" }?.model == "LM Studio · qwen3-8b")
        #expect(roles.first { $0.job == "Transcript clean-up" }?.choice == .text(.transcript))
        #expect(roles.first { $0.job == "Echo cancellation" }?.inUse == false)
    }

    @Test func eachTextJobGetsTheModelTheRouterWouldPick() {
        let ollama = Self.server("ollama", "Ollama", kind: "local", reachable: true, models: ["gemma4:26b"])
        let anthropic = Self.server("anthropic", "Anthropic", kind: "cloud", reachable: true, models: [])
        let servers = [ollama, anthropic]
        func pick(_ models: MindoraConfig.Models, _ servers: [ProviderStatus], _ privacy: ChatPrivacy, _ purpose: ChatPurpose) -> String? {
            AssistantStatus.activeModel(config: models, providers: servers, privacy: privacy, purpose: purpose)
        }
        func status(_ models: MindoraConfig.Models, _ servers: [ProviderStatus]) -> AssistantStatus {
            AssistantStatus(
                routing: models.routing, activeModel: pick(models, servers, .normal, .chat), localModel: pick(models, servers, .local, .summary),
                cleanupModel: pick(models, servers, .local, .transcript), loaded: [], totalMemory: 64 * Self.gigabyte)
        }
        func model(_ job: String, _ config: MindoraConfig, _ servers: [ProviderStatus]) -> String? {
            ModelRole.all(config: config, status: status(config.models, servers), speech: "").first { $0.job == job }?.model
        }

        // Manual, pinned to a cloud model: chats use it; summaries can't while the cloud isn't
        // allowed for meetings; clean-up falls back to the local model, as ModelRouter.plan does.
        var config = MindoraConfig()
        config.models.routing = .manual
        config.models.pinned = ModelChoice(provider: .anthropic, model: "claude-sonnet")
        config.meetings.language = "hi"
        #expect(config.meetings.romanizes)
        #expect(model("Chat", config, servers) == "Anthropic · claude-sonnet")
        #expect(model("Meeting summaries", config, servers) == "None: the pinned model is a cloud model")
        #expect(model("Transcript clean-up", config, servers) == "Ollama · gemma4:26b")
        config.meetings.allowCloud = true
        #expect(model("Meeting summaries", config, servers) == "Anthropic · claude-sonnet")
        #expect(model("Transcript clean-up", config, servers) == "Ollama · gemma4:26b")
        #expect(model("Transcript clean-up", config, [anthropic]) == "No local model running")

        // Manual, pinned to a local model: every job uses the pin.
        config.meetings.allowCloud = false
        config.models.pinned = ModelChoice(provider: .ollama, model: "qwen3:4b")
        #expect(model("Meeting summaries", config, servers) == "Ollama · qwen3:4b")
        #expect(model("Transcript clean-up", config, servers) == "Ollama · qwen3:4b")

        // Auto with a cloud fallback and no local server: only chats may reach the cloud.
        config.models = MindoraConfig.Models(routing: .auto, cloudFallback: ModelChoice(provider: .anthropic, model: "claude-sonnet"))
        #expect(model("Chat", config, [anthropic]) == "Anthropic · claude-sonnet (cloud)")
        #expect(model("Meeting summaries", config, [anthropic]) == "No local model running")
        #expect(model("Transcript clean-up", config, [anthropic]) == "No local model running")
        config.meetings.allowCloud = true
        #expect(model("Meeting summaries", config, [anthropic]) == "Anthropic · claude-sonnet (cloud)")
    }

    @Test func vaultRowsCountAndPluralise() {
        var inventory = VaultInventory()
        inventory.mainFolderExists = true
        inventory.meetingNotes = 1
        inventory.peopleNotes = 1_200
        inventory.assetFiles = 2
        inventory.assetBytes = 3_000_000
        let rows = VaultInventoryRow.rows(inventory)
        #expect(rows.first?.value == "1 note")
        #expect(rows.first { $0.title == "People" }?.value == "1,200 notes")
        #expect(rows.last?.value.hasPrefix("2 files, 3") == true)
    }

    @Test func transcriptLanguagesComeFromTheText() {
        func line(_ text: String) -> TranscriptLine { TranscriptLine(id: text, speakerID: "a", start: 0, text: text) }
        let mixed = [line("Let’s lock the Q1 roadmap today."), line("Review ko Thursday pe shift karte hain, same time pe.")]
        #expect(TranscriptLanguages.label(mixed) == "English · Hinglish")
        #expect(TranscriptLanguages.label([line("Morning, both. Let's start with the release.")]) == "English")
        #expect(TranscriptLanguages.label([line("मैं आज शाम तक PR डाल दूँगा")]) == "Hindi")
        #expect(TranscriptLanguages.label([line("12:30")]) == nil)
        #expect(TranscriptLanguages.label([]) == nil)
        // Short words English shares with Hindi need company.
        #expect(TranscriptLanguages.language(of: "Go to the main screen and ask Ko about it") == "English")
        #expect(TranscriptLanguages.language(of: "Slide ko dekho, numbers pe focus") == "Hinglish")
    }

    @Test func actionItemsLeadWithTheirOwner() {
        #expect(ActionItemsList.text(MeetingActionItem(id: "1", task: "confirm the vendor call", owner: "Priya")) == "Priya: confirm the vendor call")
        #expect(ActionItemsList.text(MeetingActionItem(id: "2", task: "Ship it", owner: "")) == "Ship it")
        #expect(ActionItemsList.text(MeetingActionItem(id: "3", task: "Ship it")) == "Ship it")
        #expect(MeetingFormat.people(1) == "1 person")
        #expect(MeetingFormat.people(4) == "4 people")
    }

    @Test func onlyThreeSectionsAreStillComingSoon() {
        #expect(SidebarSection.allCases.filter { !$0.isBuilt }.isEmpty)
        #expect(SidebarSection.meetings.number == 1)
        #expect(SidebarSection.notch.number == 8)
    }

    @Test func mcpToolsSplitByReadOnlyHint() {
        let read = MCPTool(name: "r", description: "", inputSchema: .object([:]), annotations: .object(["readOnlyHint": .bool(true)])) { _ in "" }
        let change = MCPTool(name: "c", description: "", inputSchema: .object([:]), annotations: .object(["readOnlyHint": .bool(false)])) { _ in "" }
        let bare = MCPTool(name: "b", description: "", inputSchema: .object([:])) { _ in "" }
        #expect(read.isReadOnly && !change.isReadOnly && !bare.isReadOnly)
    }
}

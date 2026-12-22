import Foundation
import MindoraCore

/// The app's services the non-meeting sections read and change: the same config, router, store
/// and shell the menu and Settings use, so the window shows the real state. Meetings stays on its
/// own `MeetingStore` and never sees these. Without them (previews, tests) the sections show a
/// note instead of their content.
public struct MainWindowServices {
    public struct YogurtActions: Sendable {
        /// How many meetings Yogurt has, and how many aren't in Mindora yet (a dry run).
        public var pending: @Sendable () async throws -> (found: Int, new: Int)
        /// Queues the background import.
        public var start: @Sendable () async throws -> Void
        /// Whether Yogurt is installed, so there's something to import.
        public var isInstalled: @Sendable () -> Bool

        public init(
            pending: @escaping @Sendable () async throws -> (found: Int, new: Int), start: @escaping @Sendable () async throws -> Void,
            isInstalled: @escaping @Sendable () -> Bool
        ) {
            self.pending = pending
            self.start = start
            self.isInstalled = isInstalled
        }
    }

    let config: ConfigStore
    let router: ModelRouter
    let models: ModelSettingsModel
    let vault: VaultSettingsModel
    let shell: ShellModel
    let notch: NotchController?
    let permissions: any PermissionProvider
    let meetings: MeetingsSettings
    /// The MCP tools `mindora mcp` offers, for their count and names.
    let mcpTools: @MainActor () -> [MCPTool]
    /// The Yogurt import, for Settings → Import.
    let yogurt: YogurtActions?
    /// The live speech models' state ("ready", "loading Nemotron…"), for the Models section.
    let speechStatus: @Sendable () async -> String
    /// Dictation's settings and state (M2.1), for the Dictation section.
    public var dictation: DictationSettings?
    /// What dictation and the voice assistant are doing now, for the status well and Today (B2).
    public var dictationHUD: DictationHUDModel?
    /// Today's events, for Today's Next up (B3); nil in previews.
    public var calendar: (any CalendarProvider)?
    /// The database, for Today › Statistics' counts (B4); nil in previews.
    public var store: Store?
    /// The notch hub, whose Join and record Today's Next up uses (B3).
    public weak var hub: HubModel?
    /// Autocomplete's settings, controller and model library (M3.3), for the Autocomplete section.
    public var autocomplete: AutocompleteSettings?
    /// Speech, Ollama and LM Studio models to download and delete (M1.9), for the Models section.
    let modelLibrary: ModelLibraryModel
    /// The engine helper's health, for the status card (UI1); nil in previews.
    public var engineHealth: (@Sendable () async -> EngineHealth)?
    /// The agent and Phase 4–5's parts (Assistant, Agents and Context sections); nil in previews.
    public var agentFeatures: AgentFeatures?
    /// Settings › General › Updates (U1); nil in previews and tests.
    public var updates: UpdatesModel?
    /// The Assistant section's conversation, kept while the window's sections change.
    public var assistant: AssistantChatModel?
    /// Imports meetings from picked files or folders (Settings → Import), off the main actor;
    /// the progress closure gets (done, total). Nil in previews: the file sources are disabled.
    public var importFiles: (@Sendable (_ urls: [URL], _ kind: FileImportKind, _ progress: @escaping @Sendable (Int, Int) -> Void) async -> FileImporter.Report)?

    public init(
        config: ConfigStore, router: ModelRouter, models: ModelSettingsModel, vault: VaultSettingsModel, shell: ShellModel,
        notch: NotchController?, permissions: any PermissionProvider, meetings: MeetingsSettings,
        mcpTools: @escaping @MainActor () -> [MCPTool], yogurt: YogurtActions?, speechStatus: @escaping @Sendable () async -> String,
        modelLibrary: ModelLibraryModel = ModelLibraryModel()
    ) {
        self.config = config
        self.router = router
        self.models = models
        self.vault = vault
        self.shell = shell
        self.notch = notch
        self.permissions = permissions
        self.meetings = meetings
        self.mcpTools = mcpTools
        self.yogurt = yogurt
        self.speechStatus = speechStatus
        self.modelLibrary = modelLibrary
    }

    /// Keeps the status card current: on every model-settings change (the full router status,
    /// which may list cloud models once), then every 15 seconds the local servers only: models
    /// load and unload on their own, and the cloud isn't asked on a timer.
    func monitorStatus(into window: MainWindowModel) async {
        let (config, router) = (config, router)
        let completer = autocomplete?.controller
        let engine = engineHealth
        let cache = CloudCache()
        let changes = Task { @MainActor in
            var last: MindoraConfig.Models?
            for await settings in await config.changes() {
                if window.listeningForCalls != settings.meetings.detection.enabled {
                    window.listeningForCalls = settings.meetings.detection.enabled
                }
                guard settings.models != last else { continue }
                last = settings.models
                window.status.routing = settings.models.routing
                let servers = await router.status()
                cache.servers = servers.filter { $0.kind == .cloud }
                await Self.refresh(window, config: settings.models, servers: servers, autocomplete: completer, engine: engine)
            }
        }
        defer { changes.cancel() }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { break }
            let settings = await config.config.models
            await Self.refresh(
                window, config: settings, servers: await LoadedModels.localServers(settings) + cache.servers, autocomplete: completer, engine: engine)
        }
    }

    private static func refresh(
        _ window: MainWindowModel, config: MindoraConfig.Models, servers: [ProviderStatus], autocomplete: AutocompleteController?,
        engine: (@Sendable () async -> EngineHealth)?
    ) async {
        // Only the newest refresh may write (review fix: two run at once, the settings change's and
        // the 15 s loop's, and a slow one finishing last put an old status back).
        window.statusGeneration += 1
        let generation = window.statusGeneration
        // Built whole, then shown once, so the card doesn't flicker through half-known states.
        var status = AssistantStatus(
            routing: config.routing, activeModel: AssistantStatus.activeModel(config: config, providers: servers),
            localModel: AssistantStatus.activeModel(config: config, providers: servers, privacy: .local, purpose: .summary),
            cleanupModel: AssistantStatus.activeModel(config: config, providers: servers, privacy: .local, purpose: .transcript),
            loaded: await LoadedModels.fetch(), totalMemory: AssistantStatus.modelMemoryBudget)
        status.dictationModel = AssistantStatus.activeModel(config: config, providers: servers, privacy: .local, purpose: .dictation)
        if let path = await autocomplete?.loadedModelPath { status.autocomplete = .file(path) }
        // The engine's last health stays until the new check is in, and only that field is written
        // from it (review fix: a slow helper made an older refresh overwrite a newer one).
        guard window.statusGeneration == generation else { return }
        status.engine = window.status.engine
        window.status = status
        guard let engine else { return }
        let health = await engine()
        if window.statusGeneration == generation { window.status.engine = health }
    }
}

/// The cloud providers' last status, between settings changes.
private final class CloudCache {
    var servers: [ProviderStatus] = []
}

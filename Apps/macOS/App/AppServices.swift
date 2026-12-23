import AVFoundation
import AppKit
import ApplicationServices
import Foundation
import Logging
import Synchronization
import MindoraCore
import MindoraPlatform
import MindoraUI

/// The app's composition root: one store, config, event bus, job queue and
/// meeting service, plus the local API socket (M0.2).
@MainActor
final class AppServices {
    nonisolated static let folder = URL.applicationSupportDirectory.appending(path: "Mindora", directoryHint: .isDirectory)

    let store: Store
    let config: ConfigStore
    let events = EventBus()
    let jobs: JobQueue
    /// Every change to notes in the vault goes through this one writer.
    let writer = VaultWriter()
    let permissions = PermissionCenter()
    /// Live activity and the notch or pill that shows it (M0.6).
    let shell: ShellModel
    let notch: NotchController
    /// Notices calls and announces them (M1.1).
    let calls: CallWatcher
    let secrets: any SecretStore = KeychainSecretStore()
    let catalog: ProviderCatalog
    /// Every model call goes through here, so the routing mode is enforced in one place.
    let models: ModelRouter
    let meetings: MeetingService
    /// Dictation (M2.1–M2.3), and what it learned works in each app.
    let dictation: DictationController
    let insertionMemory: InsertionMemory
    /// Autocomplete (M3.3): ghost text, accept keys and shortcuts.
    let autocomplete: AutocompleteController
    /// The agent (M4.1): tools, your policy, approvals, the audit log and undo.
    let agent: AgentService
    /// The voice assistant (M5.1): its hotkey's question answered by the agent, aloud.
    let voiceAssistant: VoiceAssistant
    /// "Hey Mindora" (M5.2): off unless `dictation.wakeWord`.
    private(set) var wakeListener: WakeWordListener?
    /// The menu bar's ear and Settings' line for it.
    let wakeIndicator = WakeIndicatorModel()
    /// The knowledge index (M4.3): notes, meetings and documents, searched with citations.
    let knowledge: KnowledgeIndex
    /// Tells the index when the vault changes.
    private var vaultWatcher: FolderWatcher?
    /// Memory (M4.4): your profile, facts and the review queue, in the vault's Memory folder.
    let memory: AgentMemory
    /// MCP servers' tools for the agent (M4.6a), from `agent.mcpServers`.
    let mcpClients: MCPClients
    /// Skills in the vault's `Mindora/Skills` (M4.6c).
    let skills: Skills
    /// The local model gateway for other agents (M4.6c).
    private var gatewayServer: GatewayServer?
    /// Schedules and automations in `Mindora/Schedules` (M4.7).
    private(set) var scheduler: Scheduler?
    private var scheduleWatchers: [String: FolderWatcher] = [:]
    nonisolated static let gatewayTokens = KeychainSecretStore(service: "dev.mindora.gateway")
    /// Model quality (MQ1–MQ5): counts (numbers only), your dictation profiles, and the replay.
    let qualityStats: StatBatcher
    let profiles: PersonalProfiles
    private(set) var quality: QualityService?
    /// The local API's methods.
    let api = JSONRPCRouter()
    /// One engine connection for the whole app; `status` and `doctor` reuse it.
    let engine = MindoraApp.engineClient()
    private var socket: UnixSocketServer?
    /// The menu's recording controls, set once the menu's model exists; the meeting tools use them (M1.7).
    var recording: RecordingControl?
    private let log = Logger(label: "app")

    /// The database `MindoraMain` opened before the menu bar started (R3).
    static var launchStore: Store?
    /// Whether `config.json` was there before this launch (first run, UI7).
    nonisolated(unsafe) static var configExistedAtLaunch = false

    init() {
        let log = Logger(label: "app")
        // Never a silent in-memory database: opened (or asked about) before SwiftUI started.
        store = Self.launchStore ?? Self.openDatabase()
        // Dictated text is encrypted at rest like typed text, with its own Keychain key, so deleting
        // the typing history doesn't take dictations with it. The key is made on first use.
        store.useDictationCrypto(KeychainHistoryCrypto(service: "dev.mindora.dictation-history"))
        config = Self.openConfig(log: log)
        jobs = JobQueue(store: store, events: events)
        shell = ShellModel(config: config)
        notch = NotchController(model: shell)
        calls = CallWatcher(microphone: SharedMicrophoneUsers.shared, calendar: EventKitCalendar(), config: config, store: store, events: events)
        let catalog = ProviderCatalog(secrets: secrets)
        self.catalog = catalog
        // Every Accessibility call Mindora makes gives up after 0.3 s unless its element sets its own
        // (Q4): an app that stops answering mustn't hold up a reading, an insert or Stop. This used to
        // be set as a side effect of the Teams reader, so it changed partway through a run.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3)
        // The chip, for Automatic's model choices (Q4: they assumed the slowest Mac without it).
        MacSpecs.localChip = MacSpecsReader.read(modelsFolder: CompletionModelDownloader.defaultFolder).chip
        models = ModelRouter(config: config, store: store) { config in catalog.providers(for: config) }
        // Model quality (MQ1, MQ5): counts in one write now and then; your style, examples and
        // spellings from what you kept (sealed), with your typing for the spellings.
        let qualityStats = StatBatcher(store: store)
        self.qualityStats = qualityStats
        let profiles = PersonalProfiles(
            store: store, settings: { [config] in await config.config.quality },
            typing: { [store] in await Self.typingHistory(store: store).openedTexts().map(\.text) }, stats: qualityStats)
        self.profiles = profiles
        // Hinglish and Gujlish: each line through a local model, reasoning off (M1.3), in your spellings (MQ5).
        let romanizer = Romanizer(complete: { [models] request in try await models.complete(request) }, respell: { text in await profiles.respellLine(text) })
        let insertionMemory = InsertionMemory(file: Self.folder.appending(path: "insertion.json"))
        self.insertionMemory = insertionMemory
        // The voice assistant (M5.1): made before dictation, which hands it what you asked; the
        // agent it asks is made below, so it's reached through a box filled then.
        let agentBox = AgentBox()
        let voiceAssistant = VoiceAssistant(
            ask: { [config] task in
                let model = await config.config.dictation.assistantModel
                return await agentBox.agent?.runToEnd(task, model: model == "usual" ? nil : model) ?? (false, "The agent isn't ready yet.")
            },
            fast: { said in await VoiceCommands(system: MacSystemServices()).handle(said) },
            voice: MacSpeechSynthesizer())
        self.voiceAssistant = voiceAssistant
        // Made before the meeting service, whose background speech jobs wait while it listens (R3).
        dictation = Self.makeDictation(
            config: config, store: store, models: models, writer: writer, memory: insertionMemory, assistant: voiceAssistant, personal: profiles)
        meetings = MeetingService(
            store: store, config: config, events: events, jobs: jobs,
            meetingsFolder: Self.folder.appending(path: "meetings", directoryHint: .isDirectory),
            makeRecorder: { config, captureApp, folder, store, events in
                MeetingRecorder(
                    app: config.meetings.app,
                    meetingsFolder: folder,
                    me: MicrophoneCapture(voiceProcessing: config.meetings.voiceProcessing),
                    them: CallAudioTap(app: .forCall(captureApp)),
                    transcriber: { () -> any SpeechTranscriber in
                        if config.meetings.transcription == .live {
                            // The meeting's own word list, grown with its slides' terms (MQ2).
                            return LiveTranscriber(
                                language: config.meetings.recognizerLanguage, customWords: config.meetings.customWords, vocabulary: Self.liveTerms(config))
                        }
                        return SilentTranscriber()
                    },
                    clock: HostClock.now,
                    store: store,
                    events: events,
                    polish: config.meetings.romanizes ? romanizer.polish(language: config.meetings.recognizerLanguage, timeout: MeetingService.liveRomanizeTimeout) : nil,
                    // Who's speaking, from Teams' window (M1.4); other call apps come later.
                    speaking: captureApp == "teams"
                        ? SpeakingWatcher(reader: TeamsCallReader(), clock: HostClock.now, myNames: TeamsCallReader.myNames) : nil,
                    // Shared screens, from the call window (M1.5).
                    slides: config.meetings.captureSlides
                        ? SlideRecorder(
                            source: Self.callWindowCapture(captureApp),
                            store: store, events: events)
                        : nil,
                    // The call's sound out of the mic (M1.8). Voice processing already does its own.
                    echo: config.meetings.cancelEcho && !config.meetings.voiceProcessing ? LocalVqeEchoCanceller() : nil)
            },
            summarizer: MeetingService.routed(models),
            writer: writer,
            finalizeAudio: { folder in try await AudioFinalizer.finalizeInBackground(folder: folder) },
            audioDuration: { folder in AudioFinalizer.duration(folder: folder) },
            transcribeRecording: { folder, config in try await Self.transcribe(folder: folder, config: config) },
            romanizer: romanizer,
            diarize: { folder, speakers in try await SpeakerDiarizer.shared.diarize(folder: folder, speakers: speakers) },
            mixAudio: { folder, output in try await AudioMixer.mixInBackground(folder: folder, to: output) },
            speechBusy: { [dictation] in await Self.isDictating(dictation) })
        // Suggestions show in the notch, or at the cursor (M3.14).
        let suggestions = NotchSuggestionModel()
        suggestions.follow(config)
        notch.suggestion = suggestions
        autocomplete = Self.makeAutocomplete(config: config, store: store, engine: engine, models: models, notch: suggestions)
        // The Mac tools (M4.2): files, convert, apps and system, clipboard, screen, camera.
        let macTools = MacTools(
            files: MacFileServices(), convert: MacConverter(), system: MacSystemServices(), paths: AgentService.paths(config: config))
        // The knowledge index (M4.3): embedded by a local model, paused while a meeting records.
        let knowledge = KnowledgeIndex(
            store: store, embed: { [models] texts, use in try await models.embed(texts, as: use) },
            settings: { [config] in
                let now = await config.config
                return (Vault(now.vault), now.agent.wholeVault, now.knowledge.enabled)
            },
            pages: { url in try await MacConverter().extractPages(from: url) },
            busy: { [meetings] in await meetings.currentMeetingID != nil })
        self.knowledge = knowledge
        let knowledgeTools = KnowledgeTools(
            index: knowledge, convert: MacConverter(), writer: writer,
            settings: { [config] in
                let now = await config.config
                return (Vault(now.vault), now.meetings.allowCloud)
            }, paths: AgentService.paths(config: config))
        // MCP servers' tools (M4.6a): stdio programs or streamable HTTP, a token from the Keychain.
        let mcpTokens = KeychainSecretStore(service: "dev.mindora.mcp-tokens")
        let mcpClients = MCPClients(servers: { [config] in await config.config.agent.mcpServers }) { name, server in
            if let address = server.url {
                guard let url = URL(string: address), ["http", "https"].contains(url.scheme ?? "") else { throw MCPToolError("\(address) isn't a web address") }
                return HTTPMCPConnection(url: url, token: try? mcpTokens.secret(name))
            }
            guard let command = server.command else { throw MCPToolError("give a command or a url") }
            return try StdioMCPClient.server(command: command, args: server.args, env: server.env)
        }
        self.mcpClients = mcpClients
        // Skills (M4.6c): the agent sees their names and reads one in full when it needs it.
        let skills = Skills(vault: { [config] in Vault(await config.config.vault) })
        self.skills = skills
        // Coding agents over ACP (M4.6b): `code_task`.
        let acpTools = ACPTools(
            launcher: MacACPLauncher(), agents: { [config] in await config.config.agent.allACPAgents }, paths: AgentService.paths(config: config))
        // Memory (M4.4): facts and the review queue in the vault; your profile in every run.
        let memory = AgentMemory(vault: { [config] in Vault(await config.config.vault) }, writer: writer, store: store)
        self.memory = memory
        let memoryTools = MemoryTools(memory: memory, meetingsAllowCloud: { [config] in await config.config.meetings.allowCloud })
        // Reminders, Calendar, Contacts, messages, Shortcuts, scripts and the shell (M4.2b).
        let personalTools = PersonalTools(
            personal: MacPersonalData(), messaging: MacMessaging(), automation: MacAutomation(), paths: AgentService.paths(config: config))
        agent = AgentService(
            router: models, store: store, config: config, writer: writer,
            meetings: MeetingTools(service: meetings, calendar: EventKitCalendar(), router: models),
            extraTools: macTools.tools() + personalTools.tools() + knowledgeTools.tools() + memoryTools.tools() + acpTools.tools() + skills.tools(),
            memory: memory, skills: skills,
            liveTools: { await mcpClients.tools() })
        agentBox.agent = agent
    }

    /// The recording's live word list for its transcriber (MQ2), when contextual words are on.
    nonisolated static func liveTerms(_ config: MindoraConfig) -> (@Sendable () -> (terms: [String], version: Int)?)? {
        guard config.quality.contextualWords else { return nil }
        return { LiveMeetingTerms.shared.current() }
    }

    /// Dictation is listening or finishing, so it needs the speech models now (R3).
    nonisolated static func isDictating(_ dictation: DictationController) async -> Bool {
        switch await dictation.phase {
        case .listening, .finishing: true
        default: false
        }
    }

    /// Yogurt's MCP binary relays only to a running Yogurt, so the importer opens it first, in the background.
    nonisolated static let openYogurt: @Sendable () async -> Void = {
        await StdioMCPClient.openApp(bundleID: YogurtImporter.bundleID)
    }

    /// MCP on the socket (M1.7): Yogurt-compatible meeting tools for Claude Code and other AI apps,
    /// through `mindora mcp`.
    private func installMeetingTools() async {
        let version = MindoraApp.appVersion
        let (meetings, calendar, models) = (meetings, EventKitCalendar(), models)
        // The agent's reads of your knowledge, memory and vault join them while "Let the terminal run
        // the agent" is on (M4.6a): the same trust as running the agent from a script.
        let (shared, config) = (agent.shared, config)
        await MCPServer.install(on: api, version: version, instructions: MeetingTools.instructions) { @MainActor [weak self] in
            let tools = MeetingTools(
                service: meetings, calendar: calendar, router: models, recording: self?.recording,
                yogurt: { YogurtImporter(client: StdioMCPClient(executable: YogurtImporter.binary), service: meetings, prepare: Self.openYogurt) }
            ).all()
            return await config.config.agent.allowFromScripts ? tools + shared : tools
        }
    }

    /// The gateway's token, read once and kept: made (random, 32 bytes) only when the Keychain has
    /// none, never when it just couldn't be read (review fix: a failed read replaced it), one at a time.
    nonisolated static func gatewayToken() -> String? {
        gatewayTokenCache.withLock { cached in
            if let cached { return cached }
            switch Result(catching: { try gatewayTokens.secret("token") }) {
            case .success(let token?) where !token.isEmpty:
                cached = token
            case .success:
                var bytes = [UInt8](repeating: 0, count: 32)
                guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
                let token = "mindora-" + bytes.map { String(format: "%02x", $0) }.joined()
                guard (try? gatewayTokens.setSecret(token, for: "token")) != nil else { return nil }
                cached = token
            case .failure:
                return nil
            }
            return cached
        }
    }

    nonisolated static let gatewayTokenCache = Mutex<String?>(nil)

    /// Schedules (M4.7): due ones every minute, "after a meeting" a minute after one stops, "new
    /// files" when their folder changes. Answers go to Mindora's daily note or the notch.
    private func startSchedules() {
        let (agent, config, shell) = (agent, config, shell)
        let scheduler = Scheduler(
            vault: { Vault(await config.config.vault) }, store: store, writer: writer,
            run: { task, name, mayWrite in await agent.runToEnd(task, agent: name, allowWrites: mayWrite) },
            notify: { title, detail in await MainActor.run { shell.notify(ShellNotice(title: title, detail: detail)) } },
            paths: AgentService.paths(config: config), mayWrite: { await config.config.agent.schedulesMayWrite })
        self.scheduler = scheduler
        Task { await api.installScheduleAPI(scheduler: scheduler, config: config) }
        let events = events
        Task.detached(priority: .utility) {
            for await event in await events.subscribe() {
                guard case .meetingStopped(let id) = event else { continue }
                Task {
                    try? await Task.sleep(for: .seconds(60))
                    await scheduler.meetingStopped(id)
                }
            }
        }
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await scheduler.tick()
                let folders = await scheduler.watchedFolders()
                self?.watchScheduleFolders(folders, scheduler: scheduler)
                // A look each minute too (review fix): a new schedule notes what's already there
                // before its first event, files added while Mindora was quit are found at launch,
                // and a missed folder event costs a minute at most.
                if !folders.isEmpty { await scheduler.filesChanged() }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// A watcher for each folder a "new files" schedule watches.
    private func watchScheduleFolders(_ folders: Set<String>, scheduler: Scheduler) {
        for (folder, watcher) in scheduleWatchers where !folders.contains(folder) {
            watcher.stop()
            scheduleWatchers[folder] = nil
        }
        for folder in folders where scheduleWatchers[folder] == nil {
            let watcher = FolderWatcher { Task { await scheduler.filesChanged() } }
            watcher.watch(URL(filePath: folder, directoryHint: .isDirectory))
            scheduleWatchers[folder] = watcher
        }
    }

    /// "Hey Mindora" (M5.2). It checks every 2 s whether it may listen; another app's use of the
    /// microphone comes from `SharedMicrophoneUsers`, shared with call detection.
    private func startWakeWord() {
        let (config, meetings, dictation, calls) = (config, meetings, dictation, calls)
        let present = Mutex(true)
        // When power became short, so a flicker (heat, the charge at 20%) doesn't stop and start
        // the microphone (D5 review).
        let shortSince = Mutex<Date?>(nil)
        let voice = voiceAssistant
        Task.detached(priority: .utility) {
            for await now in ScreenPresence.changes() { present.withLock { $0 = now } }
        }
        // Dictation's warm recognizer when the listener hears in the same language; its own otherwise
        // (Hindi dictation, multilingual listening), so neither rebuilds the other's model.
        let wakeRecognizers = WakeRecognizers()
        // Kept current the moment dictation's language changes, not at the listener's next read
        // (review fix: a stale value could warm the wrong model in dictation's recognizer).
        Task.detached(priority: .utility) {
            for await now in await config.changes() {
                wakeRecognizers.dictationLanguage.withLock { $0 = now.dictation.recognizerLanguage }
            }
        }
        let listener = WakeWordListener(
            microphone: { MicrophoneCapture() },
            detector: SileroWakeDetector(),
            recognizer: wakeRecognizers,
            assistant: voiceAssistant,
            blocked: {
                if await meetings.currentMeetingID != nil { return "a meeting is recording" }
                if await Self.isDictating(dictation) { return "you're dictating" }
                if !present.withLock({ $0 }) { return "the screen is locked" }
                if await calls.currentCall != nil { return "you're on a call" }
                // Low Power Mode, heat or a low battery for a minute: the always-open microphone
                // waits (D5), but never in the middle of a question.
                let short = MotionTierModel.readPower().savingPower
                let since = shortSince.withLock { since -> Date? in
                    since = short ? (since ?? Date()) : nil
                    return since
                }
                if let since, Date().timeIntervalSince(since) > 60, !(await voice.isBusy) { return "saving power" }
                // Shared with call detection, and read at most every 3 s while this microphone is open.
                return SharedMicrophoneUsers.shared.bundleIDsUsingMicrophone().isEmpty ? nil : "another app is using the microphone"
            },
            settings: {
                let now = await config.config
                wakeRecognizers.dictationLanguage.withLock { $0 = now.dictation.recognizerLanguage }
                return WakeWordListener.Settings(
                    enabled: now.dictation.wakeWord, language: WakeWordListener.Settings.language(forDictation: now.dictation.recognizerLanguage),
                    customWords: DictationController.recognitionWords(now.meetings.customWords), dictationLanguage: now.dictation.recognizerLanguage)
            },
            cue: {
                DispatchQueue.main.async {
                    guard let sound = NSSound(named: NSSound.Name("Tink"))?.copy() as? NSSound else { return }
                    sound.volume = 0.35
                    sound.play()
                }
            },
            now: { HostClock.now() })
        wakeListener = listener
        wakeIndicator.follow(listener)
        Task.detached(priority: .utility) {
            for await state in await listener.states() {
                SharedMicrophoneUsers.shared.setOwnInput(state == .listening || state == .awake)
            }
        }
        Task { await listener.start(interval: .seconds(2)) }
        // Dictation takes the microphone at once, and gives it back as soon as it's done.
        Task.detached(priority: .utility) {
            var dictating = false
            for await phase in await dictation.phases() {
                let now: Bool = switch phase {
                case .listening, .finishing: true
                default: false
                }
                if now != dictating { await listener.refresh() }
                dictating = now
            }
        }
    }

    /// Model quality (MQ1–MQ5), before the job queue starts: the meeting hooks (the router for
    /// rule 7's pick and the second look, your profile, the counts, the battery), the dictation
    /// readback, autocomplete's counts, the replay job and the local API's `quality.*` methods.
    private func startQuality() async {
        let (models, memory, stats, profiles, store, config) = (models, memory, qualityStats, profiles, store, config)
        await meetings.useQuality(MeetingQualityHooks(
            complete: { request in try await models.complete(request) }, profile: { await memory.profile() }, stats: stats,
            onBattery: { PowerPlan.mode.onBattery(MacSpecsReader.onBattery() ?? false) }))
        await dictation.observeEdits(with: DictationEditTracker(
            store: store, stats: stats, settings: { await config.config.quality }, kept: { await profiles.changed() }))
        await autocomplete.useQuality(stats)
        let (meetings, dictation, autocomplete) = (meetings, dictation, autocomplete)
        let quality = QualityService(
            store: store, config: config, jobs: jobs, events: events, meetings: meetings, stats: stats,
            parts: QualityService.Parts(
                conditions: { MacReplayConditions.read() },
                busy: { (await meetings.currentMeetingID != nil, await Self.isDictating(dictation)) },
                typing: { await Self.typingHistory(store: store).openedTexts() },
                suggest: { before in await autocomplete.preview(before) },
                model: { await autocomplete.currentStatus.model }))
        self.quality = quality
        await quality.registerJobs()
        await api.installQualityAPI(store: store, meetings: meetings, profiles: profiles)
        Task.detached(priority: .utility) { await profiles.refresh() }
    }

    /// Why the model gateway isn't listening, if it isn't.
    var gatewayProblem: String? { gatewayServer?.problem }

    /// The model gateway (M4.6c): listening while `agent.gateway.enabled`, on its port.
    /// Home › Power's mode (`power.mode`) and Home › Memory's Auto unload (`models.autoUnload`):
    /// applied at launch and on every change, so motion, autocomplete, Hey Mindora, personal replay
    /// and model memory follow what the user chose.
    private func startPowerMode() {
        let (config, autocomplete) = (config, autocomplete)
        Task { @MainActor in
            @MainActor func follow(_ now: MindoraConfig) async {
                MotionTierModel.shared.setMode(now.power.mode)
                let wasOn = ModelMemoryPolicy.autoUnload
                let released = ModelMemoryPolicy.setAutoUnload(now.models.autoUnload)
                guard wasOn != now.models.autoUnload else { return }
                await autocomplete.applyIdleTime()
                if now.models.autoUnload {
                    await ModelMemoryPolicy.release(released)
                } else {
                    await ModelMemoryPolicy.keepLoaded()
                }
            }
            await follow(await config.config)
            for await now in await config.changes() { await follow(now) }
        }
    }

    private func startGateway() {
        let gateway = Gateway(router: models, token: { Self.gatewayToken() })
        let server = GatewayServer { request in await gateway.handle(request) }
        gatewayServer = server
        let config = config
        Task.detached(priority: .utility) {
            func follow(_ now: MindoraConfig) { server.listen(on: now.agent.gateway.enabled ? now.agent.gateway.port : nil) }
            follow(await config.config)
            for await now in await config.changes() { follow(now) }
        }
    }

    /// Keeps the knowledge index up to date (M4.3): a first scan a minute after launch (not while
    /// everything else starts), then on every vault change (coalesced) and every 30 minutes for
    /// meetings, which change outside the vault.
    private func startKnowledge() {
        let knowledge = knowledge
        let memory = memory
        let watcher = FolderWatcher {
            Task {
                await knowledge.changed()
                await memory.changed()
            }
        }
        vaultWatcher = watcher
        let config = config
        Task.detached(priority: .utility) {
            var watched: String?
            var settings: String?
            func follow(_ now: MindoraConfig, first: Bool) async {
                // Watched whenever there's a vault: memory's review queue needs it even with the
                // index off (review fix); the index checks its own switch.
                let path = now.vault.path
                if path != watched {
                    watched = path
                    watcher.watch(path.flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) })
                }
                // What the index holds depends on these: a change scans soon (review fix: a narrower
                // scope or a new model waited up to 30 minutes).
                let current = "\(now.vault.path ?? "")|\(now.vault.mainFolder)|\(now.agent.wholeVault)|\(now.knowledge.enabled)|\(now.knowledge.embeddingModel?.description ?? "")"
                if current != settings {
                    if !first { await knowledge.changed(after: .seconds(2)) }
                    settings = current
                }
            }
            await follow(await config.config, first: true)
            for await now in await config.changes() { await follow(now, first: false) }
        }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(60))
            while !Task.isCancelled {
                // Meetings' proposed memories join the review queue; ticked ones become facts.
                await memory.processReview()
                await knowledge.scan()
                try? await Task.sleep(for: .seconds(1_800))
            }
        }
    }

    /// Starts the background parts: the job queue (resuming pending summaries) and the local API.
    func start() async {
        await meetings.registerJobs()
        await startQuality()
        // Before anything records: save meetings an unexpected quit left open.
        await meetings.recoverInterruptedMeetings()
        watchSpeechSettings()
        await jobs.start()
        await quality?.start()
        await calls.start()
        await api.installLocalAPI(
            status: { [self] in await status() },
            doctor: { [self] in await doctor() })
        await api.installModelAPI(router: models, config: config, store: store) { await Self.discoverModels() }
        await api.installVaultAPI(config: config)
        await api.installChatAPI(config: config, writer: writer)
        let mcpClients = mcpClients
        await api.installAgentAPI(agent: agent, config: config, servers: { await mcpClients.status() })
        await api.installAssistantAPI(assistant: voiceAssistant, config: config)
        startWakeWord()
        // The agent's MCP servers are closed when Mindora quits (a moment at most).
        // Waiting quality counts are written too, not lost with the quit (MQ review fix).
        let qualityStats = qualityStats
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                async let closed: Void = mcpClients.closeAll()
                async let flushed: Void = qualityStats.flush()
                _ = await (closed, flushed)
                done.signal()
            }
            _ = done.wait(timeout: .now() + 1)
        }
        await api.installKnowledgeAPI(index: knowledge, config: config)
        startGateway()
        startPowerMode()
        startSchedules()
        let server = gatewayServer
        await api.installSkillsAndGatewayAPI(skills: skills, config: config, token: { Self.gatewayToken() }, problem: { server?.problem })
        // Mindora as an ACP agent, for Zed, JetBrains and T3 Code through `mindora acp` (M4.6b).
        await api.installACP(agent: agent, config: config, version: MindoraApp.appVersion)
        startKnowledge()
        await api.installSpeakerAPI(meetings: meetings)
        await api.installSummaryAPI(meetings: meetings)
        await installMeetingTools()
        await installDictationAPI()
        // Autocomplete's probe, overlay, Tab test and context watcher (S2, M3.2); no field text is returned.
        await api.installAutocompleteAPI(AutocompletePlatform.parts(), config: config)
        await dictation.start()
        await startAutocomplete()
        // Ten meetings a run, then queued again: summaries of new recordings run in between.
        await jobs.register(YogurtImporter.job) { [meetings, jobs] _ in
            let client = StdioMCPClient(executable: YogurtImporter.binary)
            let report: YogurtImporter.Report
            do {
                report = try await YogurtImporter(client: client, service: meetings, prepare: Self.openYogurt).run(limit: 10)
            } catch {
                await client.close()
                throw error
            }
            await client.close()
            // Yogurt went away mid-run: retried later with the queue's backoff, not reopened at once (review fix).
            if report.stoppedEarly { throw MCPConnectionClosed("Yogurt closed during the import; it continues later.") }
            if report.remaining > 0 { try await jobs.enqueue(YogurtImporter.job, payload: "") }
        }
        if let queued = try? await meetings.queueMissingRecordings(), queued > 0 { log.notice("Mixing recordings for \(queued) meetings") }
        // Recordings finished before the fix were CAF files named .m4a, which no player opens:
        // rewritten once as real MPEG-4, in the background.
        let meetingsFolder = Self.folder.appending(path: "meetings", directoryHint: .isDirectory)
        let repairSettings = config
        let sealing = store
        Task.detached(priority: .utility) {
            // Dictations stored before encryption.
            if let sealed = try? await sealing.sealPlainDictations(), sealed > 0 {
                Logger(label: "app").notice("Encrypted \(sealed) earlier dictations")
            } else if !UserDefaults.standard.bool(forKey: "mindora.dictationsCompacted") {
                // Sealed by a build before compaction: their plain text is cleared out once.
                await sealing.compact()
            }
            UserDefaults.standard.set(true, forKey: "mindora.dictationsCompacted")
            // Today's week and Statistics count dictations from before B4 too: counted once.
            _ = try? await sealing.backfillDictationCounts()
        }
        Task.detached(priority: .utility) {
            let folders = (try? FileManager.default.contentsOfDirectory(at: meetingsFolder, includingPropertiesForKeys: nil)) ?? []
            var repaired = folders.reduce(0) { $0 + AudioFinalizer.repairContainers(in: $1) }
            // Voice notes saved before the fix are the same kind of CAF named .m4a, in the vault's
            // Inbox/_assets. Only those are rewritten, each kept until its copy is checked (Q2).
            if let vault = Vault(await repairSettings.config.vault) {
                let assets = vault.mainFolderURL.appending(path: "Inbox/_assets", directoryHint: .isDirectory)
                let voiceNotes = AudioFinalizer.repairContainers(in: assets)
                if voiceNotes > 0 { Logger(label: "app").notice("Repaired \(voiceNotes) voice notes that were CAF files named .m4a") }
                repaired += voiceNotes
            }
            if repaired > 0 { Logger(label: "app").notice("Repaired \(repaired) recordings that were CAF files named .m4a") }
        }
        if let purged = try? await meetings.purgeTrash(), purged > 0 { log.notice("Deleted \(purged) meetings 30 days in the Trash") }
        // Every day, not only at launch (Q5): an always-on app kept trashed meetings far past 30 days,
        // and the usage, job, call and autocomplete tables only ever grew.
        let (dailyMeetings, dailyStore) = (meetings, store)
        Task.detached(priority: .utility) {
            while !Task.isCancelled {
                _ = try? await dailyStore.pruneHistory()
                try? await Task.sleep(for: .seconds(24 * 3_600))
                _ = try? await dailyMeetings.purgeTrash()
            }
        }
        let (shell, notch, calls, store) = (shell, notch, calls, store)
        // What Teams' window shows right now (who's in the call, who's speaking), to check speaker names live.
        let meetings = meetings
        await api.register("calls.reading") { () async -> CallReading? in
            let reader = TeamsCallReader()
            let reading = await reader.read()
            // Leaves Teams' enhanced accessibility on while a recording is reading it too.
            if await meetings.currentMeetingID == nil { await reader.finish() }
            return reading
        }
        await api.register("calls.list") { () async throws -> CallsReport in
            CallsReport(current: await calls.currentCall, recent: try await store.recentCalls(limit: 50))
        }
        // The agent's approval prompts are left out: what they show is for you, not for other
        // processes (review fix).
        await api.register("shell.status") { @MainActor in
            ShellStatus(setting: shell.setting, placement: shell.placement, reason: shell.reason, screens: notch.screenInfo, activities: shell.stack.activities.filter { !$0.id.hasPrefix(AgentApprovalsModel.prefix) })
        }
        await api.register("shell.demo", params: DemoParams.self) { @MainActor params in
            shell.demo(seconds: min(max(params.seconds ?? 10, 1), 120), placement: params.placement)
            return ShellStatus(setting: shell.setting, placement: shell.placement, reason: shell.reason, screens: notch.screenInfo, activities: shell.stack.activities.filter { !$0.id.hasPrefix(AgentApprovalsModel.prefix) })
        }
        // Opens the notch hub for a few seconds without hovering, to check how it looks (M1.8).
        await api.register("shell.hub", params: HubDemoParams.self) { @MainActor params in
            notch.openHub(seconds: min(max(params.seconds ?? 8, 1), 60), tab: params.tab.flatMap(HubTab.init(rawValue:)))
            return ShellStatus(setting: shell.setting, placement: shell.placement, reason: shell.reason, screens: notch.screenInfo, activities: shell.stack.activities.filter { !$0.id.hasPrefix(AgentApprovalsModel.prefix) })
        }
        let api = api
        // The control methods answer only while Settings allows them (Q5); off by default.
        let settings = config
        await api.allowControl { await settings.config.mcp.allowControl }
        let socket = UnixSocketServer(path: UnixSocketServer.defaultPath) { line, send in await api.handle(line: line, send: send) }
        do {
            try socket.start()
            self.socket = socket
        } catch {
            log.error("The local API socket couldn't start", metadata: ["error": "\(error)"])
        }
    }

    /// Opens `mindora.db`. When it won't open, a blocking alert says what failed and offers Retry,
    /// Quit, or moving it aside (`mindora.broken-<time>.db*`, never deleted) to start fresh (R3).
    static func openDatabase() -> Store {
        let url = folder.appending(path: "mindora.db")
        let log = Logger(label: "app")
        let outcome = DatabaseRecovery.open(at: url) { problem in
            log.critical("The database couldn't open", metadata: ["problem": "\(problem)"])
            return askAboutDatabase(problem)
        }
        switch outcome {
        case .opened(let store):
            return store
        case .quit:
            exit(0)
        }
    }

    /// The alert (UI7): a plain title, the reassurance, the details on demand, and Start Fresh only
    /// after it says what happens to the old file. It runs before the menu bar starts, so Mindora
    /// (an agent app) is brought forward first.
    private static func askAboutDatabase(_ problem: String) -> DatabaseRecovery.Choice {
        NSApplication.shared.activate()
        while true {
            let alert = NSAlert()
            // Warning, not critical: a critical alert shrinks its icon to a badge on AppKit's
            // caution triangle, and the amber mark is the icon here (B16).
            alert.alertStyle = .warning
            alert.icon = MarkIcon.nsImage(.error)
            alert.messageText = "Mindora can't open its database"
            alert.informativeText = "Another app may have it open, or the file is damaged. Notes in your vault aren't affected. Close anything else using it and Try Again, or Start Fresh, which keeps the old file aside."
            alert.addButton(withTitle: "Try Again")
            alert.addButton(withTitle: "Start Fresh…")
            alert.addButton(withTitle: "Quit")
            // The raw problem, for whoever wants it, under a disclosure.
            let details = NSTextField(wrappingLabelWithString: problem)
            details.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            details.textColor = .secondaryLabelColor
            details.isSelectable = true
            details.preferredMaxLayoutWidth = 320
            details.frame = NSRect(x: 0, y: 0, width: 320, height: details.fittingSize.height)
            alert.accessoryView = details
            alert.window.level = .floating  // An agent app's alert could open behind the frontmost app.
            switch alert.runModal() {
            case .alertFirstButtonReturn: return .retry
            case .alertSecondButtonReturn:
                let confirm = NSAlert()
                confirm.alertStyle = .warning
                confirm.icon = MarkIcon.nsImage(.idle)
                confirm.messageText = "Start fresh?"
                confirm.informativeText = """
                    The old database is kept, renamed mindora.broken-… in ~/Library/Application Support/Mindora. \
                    Mindora starts with no meetings; your vault's notes stay as they are.
                    """
                confirm.addButton(withTitle: "Cancel")
                confirm.addButton(withTitle: "Start Fresh")
                confirm.window.level = .floating
                if confirm.runModal() == .alertSecondButtonReturn { return .startFresh }
            default: return .quit
            }
        }
    }

    /// `config.json`; seeded from P1's settings, and a broken file is set aside rather than overwritten.
    private static func openConfig(log: Logger) -> ConfigStore {
        let url = folder.appending(path: "config.json")
        if let store = try? ConfigStore(url: url, legacy: { LegacyMeetingPreferences.config() }) {
            return store
        }
        if FileManager.default.fileExists(atPath: url.path) {
            let aside = folder.appending(path: "config.broken-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: url, to: aside)
            log.error("config.json couldn't be read; moved it to \(aside.lastPathComponent) and started fresh")
        }
        if let store = try? ConfigStore(url: url) { return store }
        // Mindora's folder can't be written (a full disk, permissions): run with settings that last
        // until quit rather than crash at every launch (Q2).
        log.error("config.json couldn't be written; settings last until Mindora quits")
        return ConfigStore.memoryOnly(url: url)
    }

    nonisolated private func status() async -> StatusReport {
        let engineState: String
        if let info = try? await engine.info() {
            engineState = "running (pid \(info.pid), protocol \(info.protocolVersion))"
        } else {
            engineState = "unavailable"
        }
        let config = await config.config
        let server = await DoctorChecks.models(models, mode: config.models.routing, contactCloud: false).detail
        return StatusReport(
            version: MindoraApp.appVersion,
            engine: engineState,
            speech: Self.describe(await LiveSpeech.shared.status),
            recording: await meetings.currentMeetingID,
            vault: config.vault.path,
            modelServer: server,
            queuedJobs: (try? await store.jobs(state: .queued).count) ?? 0,
            failedJobs: (try? await store.jobs(state: .failed).count) ?? 0,
            routing: config.models.routing)
    }

    nonisolated private func doctor() async -> DoctorReport {
        let config = await config.config
        let speech = await LiveSpeech.shared.status
        var checks = [
            await DoctorChecks.engine(engine),
            DoctorReport.Check(name: "speech models", ok: speech == .ready, detail: Self.describe(speech)),
            DoctorChecks.vault(config),
            await DoctorChecks.models(models, mode: config.models.routing),
            DoctorChecks.freeSpace(at: Self.folder),
        ]
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        checks.append(.init(
            name: "microphone", ok: microphone == .authorized,
            detail: microphone == .authorized ? "allowed" : "not allowed: Privacy & Security → Microphone"))
        // The real status (Q5, R4 1.4): both were reported as passing whatever their state.
        let trusted = AXIsProcessTrusted()
        checks.append(.init(
            name: "accessibility", ok: trusted,
            detail: trusted
                ? "on (autocomplete, dictation, speaker names, the call window)"
                : "off: autocomplete, typing dictation, Teams speaker names and slides need it. Privacy & Security → Accessibility"))
        let screen = CGPreflightScreenCaptureAccess()
        checks.append(.init(
            name: "screen recording", ok: screen,
            detail: screen ? "allowed (slides from shared screens)" : "not allowed: no slides. Privacy & Security → Screen & System Audio Recording, then reopen Mindora"))
        return DoctorReport(checks: checks)
    }

    /// The call window's capture for slides: Teams by its call window's title, a browser by the
    /// window whose page is on Meet (M1.5).
    nonisolated static func callWindowCapture(_ app: String) -> CallWindowCapture {
        switch app {
        case "teams":
            return CallWindowCapture(app: app, titles: { await TeamsCallReader().callWindowTitles() })
        case "browser", "meet":
            let browsers = BrowserMeetWindows()
            return CallWindowCapture(app: app, frames: { await browsers.frames() }, finishHints: { await browsers.finish() })
        default:
            return CallWindowCapture(app: app)
        }
    }

    /// A meeting's saved tracks through the live recognizer, as fast as they read (M1.3).
    /// Throws (so the job retries) while no speech model can load; skips a track that can't be
    /// read, which the audio job then sets aside as `.broken`.
    nonisolated static func transcribe(folder: URL, config: MindoraConfig) async throws -> [TranscriptSegment] {
        let (language, words) = (config.meetings.recognizerLanguage, config.meetings.customWords)
        try await SpeechEngine.shared.prepareVoice()
        do {
            try await LiveSpeech.shared.prepare(language: language, customWords: words)
        } catch {
            try await SpeechEngine.shared.prepare()  // The per-line fallback.
        }
        // Background priority: a live meeting's captions and dictation go first for the speech models (R3).
        let transcriber = LiveTranscriber(language: language, customWords: words, priority: .background)
        var lines: [TranscriptSegment] = []
        // The call track starts when its tap did, a moment after the mic (Q3): its lines are timed
        // from the recording's start, as the live path, the mixer and speaker naming all do.
        let themStart = TrackStarts.load(from: folder)?.them ?? 0
        for (name, speaker) in [("me", Speaker.me), ("them", Speaker.them)] {
            guard let url = ["caf", "m4a"].map({ folder.appending(path: "\(name).\($0)") }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
                let chunks = try? AudioFileSource(url: url, startTime: speaker == .them ? themStart : 0).start(recording: nil)
            else { continue }
            for await line in transcriber.transcribe(chunks, speaker: speaker, origin: 0) where !line.isPartial {
                lines.append(line)
            }
        }
        return lines.sorted { $0.start < $1.start }
    }

    /// Loads live transcription for the configured language and words, now and whenever they change.
    /// A change during a recording applies once it ends: the meeting keeps its recognizers, and
    /// loading new ones (maybe downloading) mustn't hold up its captions.
    func watchSpeechSettings() {
        let (config, meetings) = (config, meetings)
        Task.detached(priority: .utility) {
            var current: (String, [String])?
            for await settings in await config.changes() {
                let wanted = (settings.meetings.recognizerLanguage, settings.meetings.customWords)
                guard settings.meetings.transcription == .live || current == nil, current.map({ $0 != wanted }) ?? true else { continue }
                while await meetings.currentMeetingID != nil {
                    try? await Task.sleep(for: .seconds(2))
                }
                current = wanted
                try? await LiveSpeech.shared.prepare(language: wanted.0, customWords: wanted.1)
            }
        }
    }

    /// Models already on this Mac, scanned off the main actor.
    nonisolated static func discoverModels() async -> DiscoveryReport {
        await Task.detached(priority: .utility) {
            ModelDiscovery.scan(ModelDiscovery.standardLocations(
                home: FileManager.default.homeDirectoryForCurrentUser, environment: ProcessInfo.processInfo.environment))
        }.value
    }

    nonisolated private static func describe(_ status: LiveSpeech.Status) -> String {
        switch status {
        case .notLoaded: "not loaded yet"
        case .loading(let message): message
        case .ready: "ready (live: Parakeet Unified or Nemotron, with Silero VAD)"
        case .failed(let reason): "failed: \(reason)"
        }
    }
}

/// `shell.status`: where live activity shows and why, each screen's notch, and the activities.
nonisolated struct ShellStatus: Encodable, Sendable {
    var setting: NotchPlacement
    var placement: NotchPlacement
    var reason: String
    var screens: [NotchController.ScreenInfo]
    var activities: [Activity]
}

/// `shell.demo`'s params: how long to show the sample activities.
nonisolated struct DemoParams: Decodable, Sendable {
    var seconds: Int?
    /// Show the demo in this placement without changing the setting.
    var placement: NotchPlacement?
}

/// `calls.list`: the call happening now, and recent calls with what happened (M1.1).
nonisolated struct CallsReport: Encodable, Sendable {
    var current: DetectedCall?
    var recent: [CallRecord]
}

nonisolated struct HubDemoParams: Codable, Sendable {
    var seconds: Int?
    /// "meeting", "home" or "shelf".
    var tab: String?
}

/// The agent, once it's made: the voice assistant is made before it (M5.1).
final class AgentBox: Sendable {
    private let value = Mutex<AgentService?>(nil)
    var agent: AgentService? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

/// The wake listener's recognizer (2026-12-20): dictation's warm one when the languages match, a
/// recognizer of its own when they don't.
final class WakeRecognizers: DictationRecognizing {
    /// Dictation's recognizer language now, set as the listener reads its settings.
    let dictationLanguage = Mutex("en")
    private let own = DictationSpeech()

    private func pick(_ language: String) -> any DictationRecognizing {
        language == dictationLanguage.withLock({ $0 }) ? DictationSpeech.shared : own
    }

    func prepare(language: String, customWords: [String]) async throws {
        try await pick(language).prepare(language: language, customWords: customWords)
    }

    func recognize(_ audio: AsyncStream<AudioChunk>, language: String, customWords: [String]) -> AsyncStream<DictationText> {
        pick(language).recognize(audio, language: language, customWords: customWords)
    }
}

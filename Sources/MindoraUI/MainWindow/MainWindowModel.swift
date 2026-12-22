import Metal
import Foundation
import MindoraCore
import Observation

/// The main window's sections, in sidebar order. ⌘0 is Home (2026-12-21), and ⌘1 to ⌘9 follow the order
/// after it, so they kept their places.
public enum SidebarSection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case home
    case meetings, dictation, autocomplete, assistant, context, statistics
    case models, agents, notch, settings

    public var id: Self { self }

    /// The sections above the divider; the rest are below it.
    static let primary: [SidebarSection] = [.home, .meetings, .dictation, .autocomplete, .assistant, .context, .statistics]
    static let secondary: [SidebarSection] = [.models, .agents, .notch, .settings]

    public var title: String {
        switch self {
        case .home: "Home"
        case .statistics: "Statistics"
        case .meetings: "Meetings"
        case .dictation: "Dictation"
        case .autocomplete: "Autocomplete"
        case .assistant: "Assistant"
        case .context: "Context"
        case .notch: "Notch"
        case .models: "Models"
        case .agents: "Agents"
        case .settings: "Settings"
        }
    }

    /// The SF Symbol for menus and placeholders (the sidebar draws `icon`).
    public var systemImage: String {
        switch self {
        case .home: "house"
        case .statistics: "chart.bar.xaxis"
        case .meetings: "waveform"
        case .dictation: "mic"
        case .autocomplete: "character.cursor.ibeam"
        case .assistant: "bubble.left.and.text.bubble.right"
        case .context: "square.3.layers.3d"
        case .notch: "macbook"
        case .models: "cpu"
        case .agents: "point.3.connected.trianglepath.dotted"
        case .settings: "gearshape"
        }
    }

    /// The sidebar's icon: a symbol, or Mindora's own line icon where no symbol fits.
    var icon: SidebarIcon {
        switch self {
        case .home: .symbol("house")
        case .statistics: .symbol("chart.bar.xaxis")
        case .meetings: .symbol("waveform")
        case .dictation: .symbol("mic")
        case .autocomplete: .ibeam
        // A line-drawn m, as BShell draws it: the status well keeps the sidebar's one brand mark.
        case .assistant: .mLine
        case .context: .symbol("square.3.layers.3d")
        case .models: .symbol("cpu")
        case .agents: .agents
        case .notch: .notch
        case .settings: .symbol("gearshape")
        }
    }

    /// ⌘0 for Home, ⌘1 to ⌘9 for the rest as before; Statistics has no number (2026-12-21: Home
    /// came in on ⌘0 and the ten keys were taken).
    public var number: Int? {
        switch self {
        case .home: 0
        case .meetings: 1
        case .dictation: 2
        case .autocomplete: 3
        case .assistant: 4
        case .context: 5
        case .statistics: nil
        case .models: 6
        case .agents: 7
        case .notch: 8
        case .settings: 9
        }
    }

    /// Built today, on the app's real services; the rest show a "Coming soon" placeholder. Every
    /// section is built since the Assistant (Phase 5).
    var isBuilt: Bool { true }

    /// One line on what the section does or will do.
    var promise: String {
        switch self {
        case .home: "Every feature at a glance, each with its switch, and this Mac's battery and memory."
        case .statistics: "What Mindora saved you: meetings, dictation, autocomplete, the assistant and models."
        case .meetings: "Record, transcribe and summarise your Teams, Meet and Zoom calls."
        case .dictation: "Speak anywhere on your Mac in English, Hindi or Hinglish, and Mindora types it out."
        case .autocomplete: "Quiet, local suggestions as you type, in any app."
        case .assistant: "Talk or chat with an assistant whose memory is your Obsidian vault."
        case .context: "What Mindora may use and do in each app: meetings, autocomplete, what it reads, and your Obsidian vault."
        case .notch: "Live activity, now playing, your calendar, a file shelf and a camera mirror, at the notch."
        case .models: "Local models from Ollama and LM Studio, cloud keys, and when the cloud may be used."
        case .agents: "Your agents, the tools and coding agents they use, skills, schedules, and AI apps that use Mindora."
        case .settings: "Meetings, notch, permissions, models and vault, in one place."
        }
    }

    /// What's still coming for the section (the whole promise, for a placeholder).
    var upcoming: [String] {
        switch self {
        case .home, .statistics: []
        case .meetings: []
        case .dictation: ["Push-to-talk from any text field", "Hindi in Devanagari or romanised", "Your custom words and names"]
        case .autocomplete: ["Inline suggestions in any app", "Learns your phrasing, on device", "Never sends what you type anywhere"]
        case .assistant: ["Voice and chat in this window", "Answers with links to your notes", "Proposes memories for you to approve"]
        case .context: ["Clipboard as context, read locally", "Browse notes Mindora wrote", "Choose which vault folders stay private"]
        case .notch: ["Dictation and approvals in the notch", "Timers and quick actions"]
        case .models: ["A model per task", "llama.cpp servers", "Ask before each cloud request"]
        case .agents: ["ACP agents: OpenCode, Hermes, Claude Code", "Approvals when it matters", "A log of everything done"]
        case .settings: ["Keyboard shortcuts", "Data and privacy"]
        }
    }
}

/// How the routing mode reads in the sidebar's status card. The labels say what `ModelRouter`
/// really does: there's no "ask first" mode, Manual means one pinned model.
extension RoutingMode {
    public var displayName: String {
        switch self {
        case .localOnly: "Local only"
        case .auto: "Auto"
        case .manual: "Manual"
        }
    }

    /// One line on what the mode does.
    public var summary: String {
        switch self {
        case .localOnly: "Everything stays on this Mac"
        case .auto: "Local first, cloud fallback when none answers"
        case .manual: "Every request uses the pinned model"
        }
    }

    var systemImage: String {
        switch self {
        case .localOnly: "lock.laptopcomputer"
        case .auto: "arrow.triangle.branch"
        case .manual: "pin"
        }
    }
}

/// The sidebar's status card: the routing mode, the model requests go to, and how much memory
/// the local servers' loaded models take.
public struct AssistantStatus: Sendable, Equatable {
    public var routing: RoutingMode
    /// The model a chat would use now ("Ollama · gemma4:26b"); nil when none is available.
    public var activeModel: String?
    /// The model a request whose data stays on this Mac would use (meeting summaries while
    /// `meetings.allowCloud` is off); nil when no local model can take it.
    public var localModel: String?
    /// The model transcript clean-up would use: always local, even when Manual pins a cloud model.
    public var cleanupModel: String?
    /// The model dictation clean-up would use: always local.
    public var dictationModel: String?
    /// What Ollama and LM Studio hold in memory.
    public var loaded: [LoadedModel]
    /// Mindora's own autocomplete model, when it's in memory (in the engine helper): counted with
    /// the servers' models, so the card doesn't say nothing is loaded while it is.
    public var autocomplete: AutocompleteMemory?
    /// The Mac's memory, in bytes.
    public var totalMemory: Int64
    /// False until the first look at the servers, so the card doesn't claim "No model loaded" early.
    public var checked: Bool
    /// The engine helper's health, for the status card (UI1).
    public var engine = EngineHealth.unknown

    public init(
        routing: RoutingMode, activeModel: String?, localModel: String? = nil, cleanupModel: String? = nil, loaded: [LoadedModel],
        totalMemory: Int64, checked: Bool = true
    ) {
        self.routing = routing
        self.activeModel = activeModel
        self.localModel = localModel
        self.cleanupModel = cleanupModel
        self.loaded = loaded
        self.totalMemory = totalMemory
        self.checked = checked
    }

    /// Before anything is known: the default mode and this Mac's memory.
    public static var initial: AssistantStatus {
        AssistantStatus(routing: .localOnly, activeModel: nil, loaded: [], totalMemory: AssistantStatus.modelMemoryBudget, checked: false)
    }

    /// For previews and tests: 21 GB loaded on a 48 GB Mac.
    public static let sample = AssistantStatus(
        routing: .localOnly, activeModel: "Ollama · gemma4:26b", localModel: "Ollama · gemma4:26b", cleanupModel: "Ollama · gemma4:26b",
        loaded: [LoadedModel(provider: .ollama, name: "gemma4:26b", bytes: 21 * gigabyte)], totalMemory: 48 * gigabyte)

    static let gigabyte: Int64 = 1_073_741_824

    public var modelMemory: Int64 { LoadedModels.totalBytes(loaded) + (autocomplete?.bytes ?? 0) }

    /// How many models are in memory: the servers' and autocomplete's.
    public var loadedCount: Int { loaded.count + (autocomplete == nil ? 0 : 1) }

    /// "Engine ready · 2 models in memory", the status card's middle line.
    public var engineLine: String {
        let models = loadedCount == 0 ? "no model in memory" : loadedCount == 1 ? "1 model in memory" : "\(loadedCount) models in memory"
        switch engine {
        case .unknown: return checked ? models.prefix(1).uppercased() + models.dropFirst() : "Checking…"
        case .ready: return "Engine ready · \(models)"
        case .failed: return "Engine not answering · \(models)"
        }
    }

    /// What a loaded model does, from which jobs use it now ("chats and summaries"); nil when
    /// none do (it's loaded for something else, or left over).
    public func jobs(for model: String) -> String? {
        func uses(_ label: String?) -> Bool {
            guard let label else { return false }
            return label == model || label.hasSuffix(" · \(model)") || label.hasSuffix(" · \(model) (cloud)")
        }
        var jobs: [String] = []
        if uses(activeModel) { jobs.append("chats") }
        if uses(localModel) { jobs.append("summaries") }
        if uses(cleanupModel) { jobs.append("transcript clean-up") }
        if uses(dictationModel) { jobs.append("dictation clean-up") }
        guard !jobs.isEmpty else { return nil }
        return jobs.count == 1 ? jobs[0] : jobs.dropLast().joined(separator: ", ") + " and " + jobs.last!
    }

    /// Whether any model is in memory: a server's or autocomplete's.
    public var anyLoaded: Bool { !loaded.isEmpty || autocomplete != nil }

    /// What models may use on this Mac: the GPU's memory budget (Metal's recommended working set,
    /// about three quarters of the memory on Apple silicon), not the whole memory. Apple silicon has
    /// no separate VRAM; past this budget models spill and slow down, so it's the ceiling that
    /// matters (the user's question, 2026-12-19).
    public static let modelMemoryBudget: Int64 = {
        if let device = MTLCreateSystemDefaultDevice(), device.recommendedMaxWorkingSetSize > 0 {
            return Int64(device.recommendedMaxWorkingSetSize)
        }
        return Int64(Double(ProcessInfo.processInfo.physicalMemory) * 0.75)
    }()

    /// "21 of 48 GB for models", or "No model loaded".
    public var memoryText: String {
        guard checked else { return "Checking…" }
        guard anyLoaded else { return "No model loaded" }
        let total = Self.gigabytes(totalMemory, digits: 0)
        guard modelMemory > 0 else { return "Size unknown of \(total) GB for models" }
        let usedGB = Double(modelMemory) / Double(Self.gigabyte)
        return "\(Self.gigabytes(modelMemory, digits: usedGB < 9.95 ? 1 : 0)) of \(total) GB for models"
    }

    var memoryFraction: Double {
        totalMemory > 0 ? min(1, Double(modelMemory) / Double(totalMemory)) : 0
    }

    private static func gigabytes(_ bytes: Int64, digits: Int) -> String {
        (Double(bytes) / Double(gigabyte)).formatted(.number.precision(.fractionLength(digits)))
    }

    /// The model a request would go to, as `ModelRouter.plan` picks it: the pin in Manual;
    /// otherwise the preferred local model while its server lists it, then the first running
    /// local server's usual chat model, then (Auto) the cloud fallback. A `.local` request never
    /// gets a cloud model: a cloud pin blocks it, except for transcript clean-up, which then uses
    /// the local models as the router does.
    public static func activeModel(
        config: MindoraConfig.Models, providers: [ProviderStatus], privacy: ChatPrivacy = .normal, purpose: ChatPurpose = .chat,
        memoryBytes: Int64 = Int64(ProcessInfo.processInfo.physicalMemory)
    ) -> String? {
        func label(_ choice: ModelChoice) -> String { "\(choice.provider.displayName) · \(choice.model)" }
        let cloudAllowed = config.routing != .localOnly && privacy != .local
        func isLocal(_ id: ProviderID) -> Bool {
            if let server = providers.first(where: { $0.id == id }) { return server.kind == .local }
            return id == .lmStudio || id == .ollama
        }
        // A model chosen for the job goes first while it may be used (M1.9; every job, not only
        // chats: the popover names what each loaded model does, UI1 review fix).
        if let job = config.job(purpose), cloudAllowed || isLocal(job.provider) { return label(job) }
        if config.routing == .manual {
            let pinUsable = config.pinned.map { cloudAllowed || isLocal($0.provider) } ?? false
            if ![.transcript, .dictation].contains(purpose) || pinUsable { return pinUsable ? config.pinned.map(label) : nil }
        }
        let locals = providers.filter { $0.kind == .local && $0.reachable }
        if let preferred = config.preferredLocal, locals.contains(where: { $0.id == preferred.provider && $0.models.contains(preferred.model) }) {
            return label(preferred)
        }
        for server in locals {
            if let model = JobModelRecommendations.automaticModel(for: purpose, from: server.models, memoryBytes: memoryBytes) {
                return label(ModelChoice(provider: server.id, model: model))
            }
        }
        if config.routing == .auto, cloudAllowed, let fallback = config.cloudFallback,
            providers.contains(where: { $0.id == fallback.provider && $0.allowed })
        {
            return label(fallback) + " (cloud)"
        }
        return nil
    }
}

/// The main window's state: which section is showing, the meetings screens and the status card.
@Observable
public final class MainWindowModel {
    /// Home is the front door (2026-12-21).
    public var section: SidebarSection = .home
    /// Call detection is on, so the status well says "listening for calls" (B2).
    public var listeningForCalls = true
    public let meetings: MeetingLibraryModel
    /// Bumped by each status refresh; only the newest one writes `status`.
    @ObservationIgnored var statusGeneration = 0
    public var status: AssistantStatus

    public init(store: any MeetingStore, status: AssistantStatus = .initial) {
        meetings = MeetingLibraryModel(store: store)
        self.status = status
    }

    /// ⌘F: show the library and put the cursor in its search field.
    public func focusSearch() {
        section = .meetings
        meetings.path = []
        meetings.view = .meetings
        meetings.searchFocusRequest += 1
    }

    /// ⌘R: start or stop recording (sample data for now) and show it.
    public func toggleRecording() {
        section = .meetings
        Task { await meetings.toggleRecording() }
    }
}

/// The autocomplete model in memory: its file's name and size.
public struct AutocompleteMemory: Sendable, Equatable {
    public var name: String
    public var bytes: Int64?

    public init(name: String, bytes: Int64?) {
        self.name = name
        self.bytes = bytes
    }

    /// For the model file at `path`.
    public static func file(_ path: String) -> AutocompleteMemory {
        AutocompleteMemory(
            name: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
            bytes: (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value)
    }
}

/// The engine helper's health (UI1): its round trip when it answers, or why not.
public enum EngineHealth: Sendable, Equatable {
    case unknown
    case ready(milliseconds: Int)
    case failed(String)

    /// "Engine ready · 4 ms round trip", for the models popover.
    public var line: String {
        switch self {
        case .unknown: "Engine not checked yet"
        case .ready(let ms): "Engine ready · \(ms) ms round trip"
        case .failed(let reason): "Engine not answering: \(reason)"
        }
    }
}

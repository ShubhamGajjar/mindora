import AppKit
import MindoraCore
import SwiftUI

/// What Setup's Models step shows (REL1): whether summaries and the Assistant have a model, and
/// what downloads on first use. The app fills it in; the defaults say nothing is ready.
public struct SetupModels: Sendable, Equatable {
    /// A chat model answers (a local server, or the cloud when the user chose it).
    public var chatReady: Bool
    /// The check's own words: "localOnly: Ollama, gemma4:26b", or why nothing answers.
    public var chatDetail: String
    /// Ollama is installed (the app or the command), even if it isn't running.
    public var ollamaInstalled: Bool
    /// What the speech models download, in bytes, the first time a meeting or dictation needs them.
    public var speechBytes: Int64
    /// The autocomplete model picked for this Mac, and its size.
    public var autocompleteModel: String?
    public var autocompleteBytes: Int64?

    public init(
        chatReady: Bool = false, chatDetail: String = "", ollamaInstalled: Bool = false, speechBytes: Int64 = 0, autocompleteModel: String? = nil,
        autocompleteBytes: Int64? = nil
    ) {
        self.chatReady = chatReady
        self.chatDetail = chatDetail
        self.ollamaInstalled = ollamaInstalled
        self.speechBytes = speechBytes
        self.autocompleteModel = autocompleteModel
        self.autocompleteBytes = autocompleteBytes
    }
}

/// First run's Setup (UI7, redesigned for 1.5.0, REL1): after the intro, six short steps, always
/// skippable. Welcome; pick features (no permission asked yet); only the permissions those features
/// need, each with its reason; the models (what downloads, and what summaries and the Assistant
/// need); your notes (the Obsidian vault, or later); done, with the keys to remember.
public struct OnboardingView: View {
    public static let windowID = "welcome"
    /// Set once first run is done or skipped; an install with meetings or a vault never shows it.
    public static let doneKey = "onboardingDone"

    enum Step: Int, CaseIterable { case welcome, features, permissions, models, notes, done }

    let config: ConfigStore
    let permissions: any PermissionProvider
    let shell: ShellModel
    let version: String
    let checkModels: () async -> SetupModels
    var finish: () -> Void = {}
    @State private var step = Step.welcome
    @State private var forward = true
    @State private var meetings = true
    @State private var dictation = true
    @State private var autocomplete = true
    @State private var states: [PermissionKind: PermissionState] = [:]
    /// Permissions put off with Later (B16): Allow… stays, and they don't hold up Continue.
    @State private var later: Set<PermissionKind> = []
    /// The mark runs its light along the echoes once when Welcome is first in front (B16), then
    /// rests: not at launch, when the first-run intro still covers it (review fix).
    @State private var welcomeMark = MindoraMarkState.idle
    @State private var welcomePlayed = false
    @State private var dictationKey = "Right ⌥"
    @State private var models = SetupModels()
    @State private var checkingModels = false
    @State private var vaultPath: String?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.motionTier) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        config: ConfigStore, permissions: any PermissionProvider, shell: ShellModel, version: String = "",
        checkModels: @escaping () async -> SetupModels = { SetupModels() }, finish: @escaping () -> Void = {}
    ) {
        self.init(config: config, permissions: permissions, shell: shell, version: version, checkModels: checkModels, step: .welcome, finish: finish)
    }

    /// Opening on a given step: the gallery's pictures of each.
    init(
        config: ConfigStore, permissions: any PermissionProvider, shell: ShellModel, version: String, checkModels: @escaping () async -> SetupModels,
        step: Step, finish: @escaping () -> Void = {}
    ) {
        _step = State(initialValue: step)
        self.config = config
        self.permissions = permissions
        self.shell = shell
        self.version = version
        self.checkModels = checkModels
        self.finish = finish
    }

    public var body: some View {
        VStack(spacing: 0) {
            progress
                .padding(.top, 18)
            ZStack {
                page
                    .id(step)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                        removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()
            Divider()
            bottomBar
                .padding(.horizontal, 28)
                .padding(.vertical, 14)
        }
        .frame(width: 620, height: 540)
        .task {
            let now = await config.config
            // From your settings, not all on: opened again from Help, Continue mustn't turn on a
            // feature you'd turned off (B16).
            meetings = now.meetings.detection.enabled
            dictation = now.dictation.enabled
            autocomplete = now.autocomplete.enabled
            dictationKey = now.dictation.hotkey.label
            vaultPath = now.vault.path
            refreshStates()
        }
    }

    // MARK: Frame

    /// One dash per step, the current one long and blue.
    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(Step.allCases, id: \.self) { item in
                Capsule()
                    .fill(item.rawValue <= step.rawValue ? Brand.blue : Color.secondary.opacity(0.25))
                    .frame(width: item == step ? 22 : 7, height: 7)
            }
        }
        .animation(motion.snap, value: step)
        .accessibilityElement()
        .accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")
    }

    @ViewBuilder private var page: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch step {
            case .welcome: welcome
            case .features: features
            case .permissions: permissionsStep
            case .models: modelsStep
            case .notes: notesStep
            case .done: done
            }
        }
        .padding(.horizontal, 36)
        .padding(.top, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var bottomBar: some View {
        HStack {
            switch step {
            case .welcome:
                Button("Skip Setup") { complete() }
            case .done:
                EmptyView()
            default:
                Button("Back") { go(back(from: step)) }
            }
            Spacer()
            switch step {
            case .welcome:
                Button("Set Up Mindora") { go(.features) }.keyboardShortcut(.defaultAction)
            case .features:
                Button("Continue") {
                    apply()
                    go(needed.isEmpty ? .models : .permissions)
                }
                .keyboardShortcut(.defaultAction)
            case .permissions:
                Button(needed.allSatisfy { states[$0.kind] == .granted || later.contains($0.kind) } ? "Continue" : "Skip for Now") { go(.models) }
                    .keyboardShortcut(.defaultAction)
            case .models:
                Button("Continue") { go(.notes) }.keyboardShortcut(.defaultAction)
            case .notes:
                Button(vaultPath == nil ? "Skip for Now" : "Continue") { go(.done) }.keyboardShortcut(.defaultAction)
            case .done:
                Button("Open Mindora") { complete() }.keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
    }

    /// The step before, skipping Permissions when the chosen features need none.
    private func back(from step: Step) -> Step {
        if step == .models, needed.isEmpty { return .features }
        return Step(rawValue: step.rawValue - 1) ?? .welcome
    }

    private func go(_ next: Step) {
        forward = next.rawValue > step.rawValue
        withAnimation(reduceMotion ? nil : motion.glide) { step = next }
    }

    // MARK: Steps

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            MindoraMark(state: welcomeMark).frame(width: 64, height: 64)
                .padding(.top, 8)
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                    guard !welcomePlayed, let window = note.object as? NSWindow,
                        window.identifier?.rawValue.hasPrefix(Self.windowID) == true
                    else { return }
                    welcomePlayed = true
                    welcomeMark = .thinking
                }
                .task(id: welcomeMark) {
                    guard welcomeMark == .thinking else { return }
                    try? await Task.sleep(for: .seconds(MarkLook.thinkingRun))
                    welcomeMark = .idle
                }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Welcome to Mindora").font(.system(size: 30, weight: .bold))
                if !version.isEmpty {
                    Text(version)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Brand.blue)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Brand.blue.opacity(0.12)))
                }
            }
            Text("Meeting notes, dictation in the languages you speak, and suggestions as you type, all running on this Mac. Nothing you say or type leaves it unless you allow the cloud.")
                .font(.title3)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Setup takes about a minute. You can change everything later.")
                .font(.callout)
                .foregroundStyle(.tertiary)
        }
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: 14) {
            title("What would you like to use?", "Pick any; each has its own section later.")
            SetupCard(symbol: "waveform", tint: .red, title: "Meetings", detail: "Records your calls and writes the notes: summary, decisions, action items.") {
                Toggle("Meetings", isOn: $meetings).labelsHidden()
            }
            SetupCard(symbol: "mic.fill", tint: Brand.blue, title: "Dictation", detail: "Hold \(dictationKey) and speak, in English, Hindi, Gujarati or a mix of them.") {
                Toggle("Dictation", isOn: $dictation).labelsHidden()
            }
            SetupCard(symbol: "text.cursor", tint: .purple, title: "Autocomplete", detail: "Suggests the rest of your sentence as you type; Tab takes it.") {
                Toggle("Autocomplete", isOn: $autocomplete).labelsHidden()
            }
            Label("The Assistant and the notch are always there: hover over the notch, or press ⌃⌥M.", systemImage: "sparkles")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .toggleStyle(.switch)
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title(needed.count == 1 ? "One permission for your choices" : "\(needed.count) permissions for your choices",
                  "macOS asks once. Mindora only uses them for what you turned on.")
            ForEach(needed, id: \.kind) { item in
                SetupCard(symbol: symbol(for: item.kind), tint: Brand.blue, title: item.kind.title, detail: item.why) {
                    permissionControl(item.kind)
                }
            }
            if meetings {
                Label("Screen and system audio recording are asked the first time you record a call.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .task {
            // Grants happen in System Settings: look again every couple of seconds.
            while !Task.isCancelled {
                refreshStates()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    @ViewBuilder private func permissionControl(_ kind: PermissionKind) -> some View {
        switch states[kind] {
        case .granted:
            Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(Brand.success).labelStyle(.titleAndIcon)
        case .denied:
            Button("Open Settings") { if let url = URL(string: kind.settingsURL) { NSWorkspace.shared.open(url) } }
        default:
            HStack(spacing: 8) {
                if later.contains(kind) {
                    Text("Later").foregroundStyle(.secondary)
                } else {
                    Button("Later") { later.insert(kind) }
                }
                Button("Allow…") {
                    later.remove(kind)
                    Task { states[kind] = await permissions.request(kind) }
                }
            }
        }
    }

    private var modelsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title("Your models", "Everything runs on this Mac. These download when a feature first needs them.")
            if meetings || dictation {
                SetupCard(symbol: "waveform.badge.mic", tint: .red, title: "Speech", detail: "For meetings and dictation: \(Self.size(models.speechBytes)), downloaded the first time you record or dictate.") {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                }
            }
            if autocomplete {
                SetupCard(
                    symbol: "text.cursor", tint: .purple, title: "Autocomplete",
                    detail: (models.autocompleteModel.map { "\($0), picked for this Mac" } ?? "A model picked for this Mac")
                        + (models.autocompleteBytes.map { ": \(Self.size($0)), downloaded when autocomplete first runs." } ?? ", downloaded when autocomplete first runs.")
                ) {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
                }
            }
            SetupCard(
                symbol: "sparkles", tint: .orange, title: "Summaries and the Assistant",
                detail: models.chatReady
                    ? "Ready: \(models.chatDetail)."
                    : "These need a local model server. Install Ollama (free), and Mindora picks a model for this Mac in Models. Prefer the cloud? Add a key in Settings → Models; Local only is the default."
            ) {
                if models.chatReady {
                    Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(Brand.success)
                } else if checkingModels {
                    ProgressView().controlSize(.small)
                } else {
                    VStack(alignment: .trailing, spacing: 6) {
                        if !models.ollamaInstalled {
                            Button("Get Ollama") { if let url = URL(string: "https://ollama.com/download") { NSWorkspace.shared.open(url) } }
                        }
                        Button("Check Again") { Task { await refreshModels() } }
                    }
                }
            }
        }
        .task { await refreshModels() }
    }

    private var notesStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title("Your notes", "Mindora writes meeting notes, and what it learns about your work, into a folder of Markdown notes: your Obsidian vault.")
            SetupCard(
                symbol: "book.closed.fill", tint: .indigo, title: vaultPath == nil ? "No vault yet" : "Vault",
                detail: vaultPath.map { Self.shortPath($0) } ?? "Choose your Obsidian vault, or any folder you'd like the notes in. Its own notes are never changed; Mindora works in a Mindora folder inside it."
            ) {
                Button(vaultPath == nil ? "Choose Folder…" : "Change…") { chooseVault() }
            }
            Label("No vault? Skip this: meetings are still recorded, transcribed and summarised in the app. Add one later in Context → Vault.", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var done: some View {
        VStack(alignment: .leading, spacing: 16) {
            MindoraMark(state: .success).frame(width: 52, height: 52)
            title("You're all set", "A few keys to remember:")
            VStack(alignment: .leading, spacing: 10) {
                if dictation { keyRow(dictationKey, "hold to dictate, in any of your languages") }
                if autocomplete { keyRow("Tab", "take the next word of a suggestion;  ` for all of it") }
                if meetings { keyRow("⌘R", "record a meeting") }
                keyRow("⌃⌥M", "open the notch hub (or hover over the notch)")
            }
            Text("Mindora lives in your menu bar and your notch. The window is for settings, meetings and the Assistant.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Parts

    private func title(_ text: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.title2.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 2)
    }

    private func keyRow(_ key: String, _ action: String) -> some View {
        HStack(spacing: 12) {
            Text(key)
                .font(.callout.monospaced().weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .frame(minWidth: 54)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.secondary.opacity(0.5)))
            Text(action)
        }
    }

    private func symbol(for kind: PermissionKind) -> String {
        switch kind {
        case .microphone: "mic.fill"
        case .accessibility: "accessibility"
        case .inputMonitoring: "keyboard"
        default: "lock.shield"
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// "~/Documents/Notes": the home folder shortened, for the vault card.
    static func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func refreshModels() async {
        checkingModels = true
        models = await checkModels()
        checkingModels = false
    }

    private func chooseVault() {
        guard let path = VaultPicker.choose(mainFolder: "Mindora") else { return }
        vaultPath = path
        Task { try? await config.update { $0.vault.path = path } }
    }

    /// The permissions the chosen features need, each with who needs it.
    var needed: [(kind: PermissionKind, why: String)] {
        Self.permissions(meetings: meetings, dictation: dictation, autocomplete: autocomplete)
    }

    static func permissions(meetings: Bool, dictation: Bool, autocomplete: Bool) -> [(kind: PermissionKind, why: String)] {
        var list: [(PermissionKind, String)] = []
        let mic = [meetings ? "Meetings" : nil, dictation ? "Dictation" : nil].compactMap { $0 }
        if !mic.isEmpty { list.append((.microphone, mic.joined(separator: ", ") + " hear you")) }
        let typing = [dictation ? "Dictation" : nil, autocomplete ? "Autocomplete" : nil, meetings ? "speaker names" : nil].compactMap { $0 }
        if !typing.isEmpty { list.append((.accessibility, typing.joined(separator: ", "))) }
        if autocomplete { list.append((.inputMonitoring, "Autocomplete's accept keys, if Accessibility isn't enough")) }
        return list.map { (kind: $0.0, why: $0.1) }
    }

    private func refreshStates() {
        for kind in [PermissionKind.microphone, .accessibility, .inputMonitoring] { states[kind] = permissions.state(kind) }
    }

    /// Turns the chosen features on and the others off.
    private func apply() {
        let (meetings, dictation, autocomplete) = (meetings, dictation, autocomplete)
        Task {
            try? await config.update { config in
                config.meetings.detection.enabled = meetings
                config.dictation.enabled = dictation
                config.autocomplete.enabled = autocomplete
            }
        }
    }

    private func complete() {
        UserDefaults.standard.set(true, forKey: Self.doneKey)
        finish()
        openWindow(id: MainWindowView.windowID)
        dismissWindow(id: Self.windowID)
    }

    /// Whether to show first run: not done yet, never set up (no settings file before this launch,
    /// review fix), and nothing recorded. An existing install never sees it.
    public static func isFirstRun(meetingsFolder: URL, setUpBefore: Bool = false) -> Bool {
        if UserDefaults.standard.bool(forKey: doneKey) { return false }
        let recorded = ((try? FileManager.default.contentsOfDirectory(atPath: meetingsFolder.path)) ?? []).contains { !$0.hasPrefix(".") }
        if recorded || setUpBefore {
            UserDefaults.standard.set(true, forKey: doneKey)
            return false
        }
        return true
    }
}

/// One row of Setup: a coloured symbol tile, a title and a line, and its control on the right.
private struct SetupCard<Control: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.gradient))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            control
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.5)))
        .accessibilityElement(children: .contain)
    }
}

import AppKit
import Foundation
import MindoraCore
import SwiftUI

/// What the Dictation settings need (M2.1–M2.3).
public struct DictationSettings {
    let config: ConfigStore
    let store: Store
    let controller: DictationController
    let memory: InsertionMemory
    let permissions: any PermissionProvider
    /// Whether "Hey Mindora" is listening (M5.2).
    let wake: WakeIndicatorModel?

    public init(
        config: ConfigStore, store: Store, controller: DictationController, memory: InsertionMemory, permissions: any PermissionProvider,
        wake: WakeIndicatorModel? = nil
    ) {
        self.config = config
        self.store = store
        self.controller = controller
        self.memory = memory
        self.permissions = permissions
        self.wake = wake
    }
}

/// Settings → Dictation, and the main window's Dictation section: the keys, how they behave, the
/// language, tidying and styles, your dictionary, what's worked where, and recent dictations.
public struct DictationSettingsView: View {
    let settings: DictationSettings
    @State private var dictation = MindoraConfig.Dictation()
    /// The model that tidies dictation, chosen in Models (D3: shown here, owned there).
    @State private var cleanupModel: ModelChoice?
    @State private var status: DictationStatus?
    @State private var recent: [StoredDictation] = []
    @State private var learned: [String: InsertionMethod] = [:]
    @State private var accessibility = PermissionState.unknown
    @State private var microphone = PermissionState.unknown
    @State private var newHeard = ""
    @State private var newWrite = ""
    @State private var newStyleKey = ""
    @State private var newStyle = DictationStyle.casual
    @State private var tryIt = ""
    @State private var search = ""
    @SceneStorage("dictation.tab") private var tab = Tab.setup

    /// Setup first; reference lists in their own tabs so they don't lengthen the settings (UI4).
    enum Tab: String, CaseIterable, Identifiable {
        case setup, dictionary, history
        var id: Self { self }
        var title: String {
            switch self {
            case .setup: "Setup"
            case .dictionary: "Dictionary"
            case .history: "History"
            }
        }
    }

    public init(settings: DictationSettings) {
        self.settings = settings
    }

    /// The whole section page: its tabs sit in the middle of the header (D2).
    public var body: some View {
        SectionPage(.dictation, tabs: AnyView(ToolbarTabs("Dictation tab", selection: $tab, options: Tab.allCases) { $0.title })) {
            Form {
                switch tab {
                case .setup:
                    readyCard
                    Section {
                        Toggle("Dictation", isOn: binding(\.enabled))
                        LabeledContent("Dictation key") {
                            HotkeyRecorder(hotkey: dictation.hotkey, allowsNone: false, controller: settings.controller) { key in
                                if let key { save { $0.dictation.hotkey = key } }
                            }
                        }
                        Picker("The key", selection: binding(\.mode)) {
                            ForEach(DictationMode.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        if dictation.hotkey.code == 63 {
                            Text("For Fn, set System Settings → Keyboard → \"Press 🌐 key to\" to \"Do Nothing\", or macOS uses it too.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Toggle("Sounds when it starts and stops", isOn: binding(\.sounds))
                    } header: {
                        Text("Dictation")
                    } footer: {
                        Text("Speak, let go, and the words are typed where you are. Esc cancels. Text that can't be typed goes on the clipboard. Audio stays on this Mac.")
                            .foregroundStyle(.secondary)
                    }
                    Section {
                        LabeledContent("Command key") {
                            HotkeyRecorder(hotkey: dictation.commandHotkey, allowsNone: true, controller: settings.controller) { key in
                                save { $0.dictation.commandHotkey = key }
                            }
                        }
                        LabeledContent("Voice note key") {
                            HotkeyRecorder(hotkey: dictation.voiceNoteHotkey, allowsNone: true, controller: settings.controller) { key in
                                save { $0.dictation.voiceNoteHotkey = key }
                            }
                        }
                        LabeledContent("Ask Mindora key") {
                            HotkeyRecorder(hotkey: dictation.assistantHotkey, allowsNone: true, controller: settings.controller) { key in
                                save { $0.dictation.assistantHotkey = key }
                            }
                        }
                        // The model is chosen in Models › Voice answers (D5: one owner per choice).
                        LabeledContent("Ask Mindora answers with") {
                            HStack(spacing: 6) {
                                Text(ModelRole.voiceLabel(dictation.assistantModel)).foregroundStyle(.secondary)
                                ElsewhereLink(title: "Change in Models", section: .models)
                            }
                        }
                        Toggle("Listen for \u{201C}Hey Mindora\u{201D}", isOn: binding(\.wakeWord))
                        if dictation.wakeWord, let wake = settings.wake {
                            Text(wake.summary).font(.caption).foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Command mode, voice notes and Ask Mindora")
                    } footer: {
                        Text("Command: select text, hold the key and say what to do (\"make this polite\", \"translate to Hindi\"); with nothing selected, it writes at the cursor. Voice note: what you say goes into your vault's Inbox, from anywhere. Ask Mindora: hold the key and ask; the agent answers aloud in a few sentences and the notch shows it. Press the key again to stop it. \u{201C}Hey Mindora\u{201D} keeps the microphone open but reads only the first seconds of speech, drops anything that doesn't start with the phrase, and keeps nothing; it pauses during meetings and dictation, with the screen locked, and while another app uses the microphone. An ear in the menu bar shows while it listens.")
                            .foregroundStyle(.secondary)
                    }
                    Section {
                        // One menu, named as people say it: Hinglish, Gujlish, Mixed… (each sets the
                        // language and how it's written together).
                        Picker("Language", selection: binding(\.languageChoice)) {
                            ForEach(MindoraConfig.Dictation.LanguageChoice.allCases) { Text($0.title).tag($0) }
                        }
                    } header: {
                        Text("Language")
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(dictation.languageChoice.detail).foregroundStyle(.secondary)
                            // English only hears English: Hinglish said to it came out as nonsense (2026-12-20).
                            if dictation.languageChoice == .english {
                                Text("Speak Hindi or Gujarati too? Choose Mixed: English still comes out right, and Hinglish and Gujlish are typed in Roman letters.")
                                    .foregroundStyle(.secondary)
                            } else if dictation.recognizerLanguage == "en" {
                                // The English-only speech model was chosen in Models: it can't hear Hindi.
                                Label("The speech model chosen in Models only knows English. Choose Automatic there for Hindi and Gujarati.", systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(Brand.needsApproval)
                            }
                        }
                    }
                    Section {
                        Toggle(isOn: binding(\.cleanup)) {
                            Text("Tidy with the fast local model")
                            ModelLine(choice: cleanupModel)
                        }
                        ForEach(dictation.styles.keys.sorted(), id: \.self) { key in
                            LabeledContent(key) {
                                HStack {
                                    Text(dictation.styles[key]?.label ?? "")
                                    Button(role: .destructive) { save { $0.dictation.styles[key] = nil } } label: { Image(systemName: "minus.circle") }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel("Remove the style for \(key)")
                                }
                            }
                        }
                        HStack {
                            TextField("App bundle ID or website", text: $newStyleKey, prompt: Text("com.tinyspeck.slackmacgap or mail.google.com"))
                            Picker("Style", selection: $newStyle) {
                                ForEach(DictationStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Button("Add") {
                                let key = newStyleKey.trimmingCharacters(in: .whitespaces)
                                guard !key.isEmpty else { return }
                                let style = newStyle
                                save { $0.dictation.styles[key] = style }
                                newStyleKey = ""
                            }
                            .disabled(newStyleKey.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    } header: {
                        Text("Cleanup and styles")
                    } footer: {
                        Text("Fillers, punctuation and spoken lists are fixed; the words stay yours. Chat apps get a casual style, email a formal one, terminals and code editors exactly what you said. Add an app or site to choose its style.")
                            .foregroundStyle(.secondary)
                    }
                    Section("Try it") {
                        TextEditor(text: $tryIt)
                            .frame(minHeight: 60)
                            .font(.body)
                            .accessibilityLabel("A place to try dictation")
                        Text("Click here, then \(dictation.mode == .hold ? "hold" : "tap") \(dictation.hotkey.label) and speak.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .dictionary:
                    Section {
                        Toggle("Learn from my corrections", isOn: binding(\.learnCorrections))
                        Toggle(isOn: binding(\.copyAfterTyping)) {
                            Text("Also copy each dictation")
                            Text("On the clipboard too, in case it didn't land where you meant. Never a password field's.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(dictation.dictionary, id: \.self) { entry in
                            LabeledContent {
                                HStack {
                                    Text(entry.write).fontWeight(.medium)
                                    if entry.learned { Text("learned").font(.caption2).foregroundStyle(.secondary) }
                                    Button(role: .destructive) { save { $0.dictation.dictionary.removeAll { $0 == entry } } } label: { Image(systemName: "minus.circle") }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel("Remove \(entry.write)")
                                }
                            } label: {
                                Text(entry.heard).foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            TextField("Heard", text: $newHeard, prompt: Text("mind ora"))
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            TextField("Write", text: $newWrite, prompt: Text("Mindora"))
                            Button("Add") {
                                let entry = DictionaryEntry(heard: newHeard.trimmingCharacters(in: .whitespaces), write: newWrite.trimmingCharacters(in: .whitespaces))
                                guard !entry.heard.isEmpty, !entry.write.isEmpty else { return }
                                save { $0.dictation.dictionary.append(entry) }
                                newHeard = ""
                                newWrite = ""
                            }
                            .disabled(newHeard.trimmingCharacters(in: .whitespaces).isEmpty || newWrite.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    } header: {
                        Text("Your dictionary")
                    } footer: {
                        Text("Words written your way, in every dictation. When you fix the same word twice right after dictating, Mindora adds it here.")
                            .foregroundStyle(.secondary)
                    }
                    if !learned.isEmpty {
                        Section {
                            ForEach(learned.keys.sorted(), id: \.self) { app in
                                LabeledContent(Self.appName(app)) {
                                    Text(learned[app]?.label ?? "")
                                }
                            }
                            Button("Forget these") {
                                Task {
                                    await settings.memory.forget()
                                    learned = await settings.memory.all()
                                }
                            }
                        } header: {
                            Text("How text goes in, per app")
                        } footer: {
                            Text("Mindora remembers which way of typing worked in each app and tries it first next time.")
                                .foregroundStyle(.secondary)
                        }
                    }
                case .history:
                    historySection
                }
            }
        .formStyle(.grouped)
        // A link from Settings may ask for a tab (D2 review).
        .onAppear { if let asked = SectionTabRequest.take(.dictation, as: Tab.self) { tab = asked } }
        .task {
            accessibility = settings.permissions.state(.accessibility)
            microphone = settings.permissions.state(.microphone)
            await reload()
            for await config in await settings.config.changes() {
                dictation = config.dictation
                cleanupModel = config.models.job(.dictation)
                try? await Task.sleep(for: .milliseconds(150))  // Let the controller restart its watch first.
                status = await settings.controller.status
            }
        }
        .task {
            // Recent dictations and learned methods refresh as you dictate.
            for await phase in await settings.controller.phases() {
                switch phase {
                case .typed, .copied, .saved:
                    await reload()
                default: break
                }
            }
        }
        }
    }

    /// Whether dictation works, first (UI4): the key to hold, the microphone and Accessibility,
    /// and the button that fixes what's missing.
    private var readyCard: some View {
        Section {
            if !dictation.enabled {
                Label("Dictation is off.", systemImage: "mic.slash").foregroundStyle(.secondary)
            } else if let problem = status?.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Brand.needsApproval)
            } else if status?.active == true {
                Label {
                    Text("Ready. \(dictation.mode == .hold ? "Hold" : "Tap") \(dictation.hotkey.label) and speak.")
                    Text("The words are typed where you are. Esc cancels. Audio stays on this Mac.")
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Brand.success)
                }
            }
            HStack(spacing: 18) {
                permissionTick("Microphone", microphone) { allow(.microphone) }
                permissionTick("Accessibility", accessibility) { allow(.accessibility) }
            }
        }
    }

    /// Asks macOS, or after a refusal (macOS won't ask twice) opens the exact Privacy pane (review fix).
    private func allow(_ kind: PermissionKind) {
        let state = kind == .microphone ? microphone : accessibility
        if state == .denied {
            if let url = URL(string: kind.settingsURL) { NSWorkspace.shared.open(url) }
            return
        }
        Task {
            let now = await settings.permissions.request(kind)
            if kind == .microphone { microphone = now } else { accessibility = now }
        }
    }

    private func permissionTick(_ title: String, _ state: PermissionState, allow: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: state == .granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(state == .granted ? Brand.success : Brand.needsApproval)
            Text(title)
            if state != .granted {
                Button(state == .denied ? "Open Settings" : "Allow…", action: allow).controlSize(.small)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(state == .granted ? "allowed" : "not allowed")")
    }

    /// History (UI4): recent dictations, searchable, each to copy.
    private var historySection: some View {
        let shown = recent.filter { search.isEmpty || $0.text.localizedCaseInsensitiveContains(search) }
        return Section {
            TextField("Search dictations", text: $search).textFieldStyle(.roundedBorder)
            if shown.isEmpty {
                Text(recent.isEmpty ? "Nothing dictated yet." : "No dictation matches.").foregroundStyle(.secondary)
            }
            ForEach(shown) { item in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.text).lineLimit(3)
                        Text(Self.caption(item)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.text, forType: .string)
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text("Recent")
        } footer: {
            Text("Kept on this Mac, encrypted.").foregroundStyle(.secondary)
        }
    }

    private func reload() async {
        recent = (try? await settings.store.recentDictations(limit: 100)) ?? []
        learned = await settings.memory.all()
        status = await settings.controller.status
    }

    private func binding<Value: Equatable & Sendable>(_ path: any WritableKeyPath<MindoraConfig.Dictation, Value> & Sendable) -> Binding<Value> {
        Binding(get: { dictation[keyPath: path] }, set: { value in save { $0.dictation[keyPath: path] = value } })
    }

    private func save(_ change: @escaping @Sendable (inout MindoraConfig) -> Void) {
        Task { try? await settings.config.update(change) }
    }

    static func caption(_ item: StoredDictation) -> String {
        var parts = [item.created.formatted(date: .omitted, time: .shortened)]
        if let app = item.appName { parts.append(app) }
        if let method = item.method { parts.append(method.label) } else if let note = item.note { parts.append(note.hasPrefix("/") ? "Voice note" : "Copied: \(note)") }
        if let latency = item.latency { parts.append("\(latency) ms") }
        return parts.joined(separator: " · ")
    }

    /// "Slack" for com.tinyspeck.slackmacgap, when the app is installed.
    static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

private struct PermissionBadge: View {
    let state: PermissionState
    let request: () -> Void

    var body: some View {
        switch state {
        case .granted:
            Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(Brand.success)
        case .notDetermined, .unknown:
            Button("Allow…", action: request)
        case .denied:
            Button("Open System Settings") {
                if let url = URL(string: PermissionKind.accessibility.settingsURL) { NSWorkspace.shared.open(url) }
            }
        }
    }
}

/// Records a hotkey: a modifier on its own (press and release it), a key with modifiers, or a
/// mouse button. Dictation pauses while it records, so pressing the key doesn't start one.
/// Autocomplete (M3.3) records keys only, plain ones allowed for its accept keys, and pauses its
/// own shortcuts instead.
struct HotkeyRecorder: View {
    let hotkey: Hotkey?
    let allowsNone: Bool
    /// Pauses whatever listens for keys while recording.
    let suspend: @Sendable (Bool) async -> Void
    /// Keys only: no lone modifier, no mouse button.
    var keysOnly = false
    /// A key without ⌘, ⌃ or ⌥ (Tab, \`) may be recorded.
    var allowsPlainKeys = false
    /// How the key is shown.
    var label: (Hotkey) -> String = { $0.label }
    let changed: (Hotkey?) -> Void

    init(hotkey: Hotkey?, allowsNone: Bool, controller: DictationController, changed: @escaping (Hotkey?) -> Void) {
        self.hotkey = hotkey
        self.allowsNone = allowsNone
        self.suspend = { await controller.suspend($0) }
        self.changed = changed
    }

    init(
        hotkey: Hotkey?, allowsNone: Bool, keysOnly: Bool, allowsPlainKeys: Bool, label: @escaping (Hotkey) -> String,
        suspend: @escaping @Sendable (Bool) async -> Void, changed: @escaping (Hotkey?) -> Void
    ) {
        self.hotkey = hotkey
        self.allowsNone = allowsNone
        self.keysOnly = keysOnly
        self.allowsPlainKeys = allowsPlainKeys
        self.label = label
        self.suspend = suspend
        self.changed = changed
    }
    @State private var recording = false
    @State private var monitor: Any?
    @State private var pendingModifier: Int?

    var body: some View {
        HStack(spacing: 6) {
            Text(recording ? "Press a key…" : hotkey.map(label) ?? "Off")
                .monospacedDigit()
                .foregroundStyle(recording ? Color.accentColor : hotkey == nil ? .secondary : .primary)
                .frame(minWidth: 110, alignment: .trailing)
            Button(recording ? "Cancel" : "Change…") { recording ? stop() : start() }
            if allowsNone, hotkey != nil, !recording {
                Button("Turn off") { changed(nil) }
            }
        }
        .onDisappear { stop() }
        .accessibilityElement(children: .contain)
    }

    private func start() {
        recording = true
        pendingModifier = nil
        Task { await suspend(true) }
        // Only the window you're recording in (Q4): keys typed in Mindora's other windows meanwhile
        // were swallowed too.
        let window = NSApp.keyWindow
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .otherMouseDown]) { event in
            guard event.window == nil || event.window === window else { return event }
            handle(event)
            return nil  // Swallowed while recording.
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { Task { await suspend(false) } }
        recording = false
        pendingModifier = nil
    }

    private func finish(_ key: Hotkey) {
        stop()
        changed(key)
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .flagsChanged:
            guard !keysOnly else { return }
            let code = Int(event.keyCode)
            guard let modifier = Hotkey.modifierKeys[code] else { return }
            let down = event.modifierFlags.rawValue & UInt(modifier.flag.rawValue) != 0
            if down {
                pendingModifier = code
            } else if pendingModifier == code {
                finish(Hotkey(kind: .modifier, code: code))  // Pressed and released alone.
            }
        case .keyDown:
            pendingModifier = nil
            if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                stop()  // Esc cancels.
                return
            }
            var modifiers: Hotkey.Modifiers = []
            let flags = event.modifierFlags
            if flags.contains(.command) { modifiers.insert(.command) }
            if flags.contains(.option) { modifiers.insert(.option) }
            if flags.contains(.control) { modifiers.insert(.control) }
            if flags.contains(.shift) { modifiers.insert(.shift) }
            let functionKeys: Set<UInt16> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80]
            // A plain letter would type nothing ever again: a key needs a modifier, unless it's an F-key.
            guard allowsPlainKeys || !modifiers.subtracting(.shift).isEmpty || functionKeys.contains(event.keyCode) else {
                NSSound.beep()
                return
            }
            finish(Hotkey(kind: .key, code: Int(event.keyCode), modifiers: modifiers))
        case .otherMouseDown:
            guard !keysOnly else { return }
            finish(Hotkey(kind: .mouse, code: event.buttonNumber))
        default:
            break
        }
    }
}

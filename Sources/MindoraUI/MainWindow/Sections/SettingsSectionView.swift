import MindoraCore
import SwiftUI

/// Settings (UI2): the one place for settings, in the main window (⌘, opens it; the separate
/// Settings window is gone). A System Settings-style list of groups named for what they change,
/// with search, and "Elsewhere" links to the sections that own the rest instead of copies.
struct SettingsSectionView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general, meetings, transcription, summaries, permissions, imports, keyboard

        var id: Self { self }

        var title: String {
            switch self {
            case .general: "General"
            case .meetings: "Meetings and calls"
            case .transcription: "Transcription"
            case .summaries: "Summaries"
            case .permissions: "Permissions"
            case .imports: "Import"
            case .keyboard: "Keyboard"
            }
        }

        var systemImage: String {
            switch self {
            case .general: "gearshape"
            case .meetings: "phone"
            case .transcription: "text.bubble"
            case .summaries: "doc.text"
            case .permissions: "hand.raised"
            case .imports: "square.and.arrow.down"
            case .keyboard: "keyboard"
            }
        }

        /// Words a search finds the group by: its settings' names.
        var keywords: [String] {
            switch self {
            case .general: [
                "startup", "login", "open at login", "appearance", "dark", "light", "transparency", "reduce transparency", "menu bar", "menu bar icon",
                "sounds", "sound", "earcons", "this mac", "chip", "memory", "disk", "engine", "diagnostics",
                "updates", "update", "beta", "stable", "channel", "version", "check for updates", "sparkle",
                "acknowledgments", "licence", "license", "gpl", "open source", "third-party", "credits",
            ]
            case .meetings: ["calls", "teams", "zoom", "meet", "webex", "slack", "facetime", "discord", "whatsapp", "browser", "record", "ask", "never", "stop", "slides", "calendar", "recording in the note"]
            case .transcription: ["language", "hindi", "gujarati", "hinglish", "script", "devanagari", "live", "captions", "after the call", "echo", "voice processing", "custom words"]
            case .summaries: ["template", "1:1", "standup", "client", "interview", "lecture", "my notes"]
            // The AI apps rows live here too (B12): what other apps may do through Mindora.
            case .permissions: PermissionKind.allCases.map { $0.title.lowercased() } + ["ai apps", "mcp", "changes", "control", "scripts", "terminal", "agent", "allow"]
            case .imports: ["yogurt", "granola", "markdown", "text", "vtt", "srt", "files"]
            case .keyboard: ["keys", "shortcuts", "hotkey", "dictation key", "command key", "voice note", "ask mindora", "tab", "accept"]
            }
        }

        func matches(_ query: String) -> Bool {
            let query = query.trimmingCharacters(in: .whitespaces).lowercased()
            guard !query.isEmpty else { return true }
            return title.lowercased().contains(query) || keywords.contains { $0.contains(query) }
        }
    }

    /// Settings another section owns, linked rather than repeated.
    struct Elsewhere: Identifiable {
        var title: String
        var section: SidebarSection
        /// The section's tab the link opens, by its raw value (D2 review).
        var tab: String?
        var keywords: [String]
        /// Listed while not searching; the narrower links show only as search results.
        var primary = true
        var id: String { title }

        static let all = [
            Elsewhere(title: "Models and routing", section: .models, keywords: ["models", "routing", "local only", "cloud", "keys", "api", "ollama", "lm studio"]),
            Elsewhere(title: "Apps and vault", section: .context, tab: "apps", keywords: ["apps", "vault", "obsidian", "private", "incognito", "sources", "calls", "websites"]),
            Elsewhere(title: "Knowledge and memory", section: .context, tab: "knowledge", keywords: ["knowledge", "memory", "index"], primary: false),
            Elsewhere(title: "Dictation and voice", section: .dictation, tab: "setup", keywords: ["dictation", "voice", "hey mindora", "wake word", "ask mindora", "styles"]),
            Elsewhere(title: "Dictionary", section: .dictation, tab: "dictionary", keywords: ["dictionary", "words", "corrections"], primary: false),
            Elsewhere(title: "Notch and pill", section: .notch, keywords: ["notch", "pill", "hub", "captions", "placement"]),
            Elsewhere(title: "AI apps and agents", section: .agents, tab: "overview", keywords: ["ai apps", "mcp", "claude", "agents", "terminal", "control", "gateway"]),
            Elsewhere(title: "Skills", section: .agents, tab: "skills", keywords: ["skills"], primary: false),
            Elsewhere(title: "Schedules", section: .agents, tab: "schedules", keywords: ["schedules", "cron"], primary: false),
        ]

        func matches(_ query: String) -> Bool {
            let query = query.trimmingCharacters(in: .whitespaces).lowercased()
            guard !query.isEmpty else { return true }
            return title.lowercased().contains(query) || keywords.contains { $0.contains(query) }
        }
    }

    let services: MainWindowServices
    var openSection: (SidebarSection) -> Void = { _ in }
    @SceneStorage("settings.pane") private var pane = Pane.general
    @State private var search = ""
    /// Where each group's heading is, so the index shows where you are (B12); not observed, so
    /// scrolling sets only the pane, and only when it changes.
    @State private var headings = HeadingTracker()
    /// A group to scroll to: from the index, or a link from elsewhere.
    @State private var jump: Pane?
    @State private var missingPermissions = 0
    @Environment(\.motionTier) private var motion

    private var panes: [Pane] { Pane.allCases.filter { $0.matches(search) } }
    private var elsewhere: [Elsewhere] { Elsewhere.all.filter { search.trimmingCharacters(in: .whitespaces).isEmpty ? $0.primary : $0.matches(search) } }

    var body: some View {
        // B12: one long page with an index on the left; search centred in the toolbar finds a
        // setting in any group, and lists matching settings that live in other sections.
        SectionPage(
            .settings,
            tabs: AnyView(SearchField(text: $search, prompt: "Search settings", fixedWidth: 300, label: "Search settings by name", shortcut: nil)),
            centerHasOwnGlass: true,
            banner: missingPermissions > 0
                ? AnyView(BannerSlot(
                    .attention, title: "\(missingPermissions) permission\(missingPermissions == 1 ? "" : "s") missing.",
                    detail: "It also shows in Today › Attention until it's allowed."
                ) {
                    Button("Show") { jump = .permissions }
                })
                : nil
        ) {
            HStack(spacing: 0) {
                index
                    .frame(width: 220)
                Divider()
                ScrollViewReader { proxy in
                    Form {
                        ForEach(panes) { group in
                            Section {
                                EmptyView()
                            } header: {
                                Text(group.title)
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(Palette.text)
                                    .textCase(nil)
                                    .accessibilityAddTraits(.isHeader)
                                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { y in
                                        headings.y[group] = y
                                        follow()
                                    }
                                    .onDisappear {
                                        headings.y[group] = nil
                                        follow()
                                    }
                            }
                            .id(group)
                            content(for: group)
                        }
                        if !search.trimmingCharacters(in: .whitespaces).isEmpty, !elsewhere.isEmpty {
                            Section("Also matching \u{201C}\(search)\u{201D}") {
                                ForEach(elsewhere) { link in
                                    LabeledContent(link.title) {
                                        Button("Go \u{203A}") {
                                            if let tab = link.tab { SectionTabRequest.request(link.section, tab: tab) }
                                            openSection(link.section)
                                        }
                                        .buttonStyle(.link)
                                    }
                                }
                            }
                        }
                        if panes.isEmpty, elsewhere.isEmpty {
                            Text("No settings match \u{201C}\(search)\u{201D}.").foregroundStyle(.secondary)
                        }
                    }
                    .formStyle(.grouped)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { headings.top = $0 }
                    .onChange(of: jump) { _, target in
                        guard let target else { return }
                        // The scroll that follows doesn't move the index: a short last group can't
                        // reach the top, so the headings above it would win (review fix).
                        headings.quietUntil = Date().addingTimeInterval(0.8)
                        withAnimation(motion.travel) { proxy.scrollTo(target, anchor: .top) }
                        pane = target
                        jump = nil
                    }
                }
            }
        }
        .onChange(of: search) {
            // The first match comes into view as you type, as in System Settings.
            if let first = panes.first, !search.isEmpty { jump = first }
        }
        // A link from elsewhere (Today's Attention, an Elsewhere row) opens its group (B3 review).
        .onAppear {
            if let requested = SectionTabRequest.take(.settings, as: Pane.self) {
                pane = requested
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    jump = requested
                }
            }
        }
        .task {
            // Counted again every 2 s, as Permissions' rows are: granting one clears the banner
            // without leaving the page (review fix).
            let kinds: [PermissionKind] = [.microphone, .accessibility, .calendar, .screenRecording]
            while !Task.isCancelled {
                let missing = kinds.filter {
                    services.permissions.state($0) == .denied || ($0 != .screenRecording && services.permissions.state($0) == .notDetermined)
                }.count
                if missing != missingPermissions { missingPermissions = missing }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// The index follows the scroll: the group whose heading is nearest above the page's top.
    private func follow() {
        guard Date() >= headings.quietUntil else { return }
        if let current = HeadingTracker.current(order: panes, headings: headings.y, top: headings.top), current != pane { pane = current }
    }

    /// The groups, as an index: where you are, and a click jumps there.
    private var index: some View {
        List {
            ForEach(panes) { item in
                Button {
                    jump = item
                } label: {
                    Label(item.title, systemImage: item.systemImage)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 3.5)
                .listRowBackground(item == pane ? Palette.selectionFill.clipShape(RoundedRectangle(cornerRadius: 7)) : nil)
                .foregroundStyle(item == pane ? Palette.selectionText : Palette.text)
                .accessibilityAddTraits(item == pane ? [.isSelected] : [])
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .padding(.top, -Self.listLift)
        .mask { Rectangle() }
    }

    /// How far the index moves up toward the sidebar's rows: 2 pt short of level, so the selected
    /// first row's highlight clears the hairline.
    static let listLift: CGFloat = 13

    /// One group's settings, as sections of the one page.
    @ViewBuilder private func content(for group: Pane) -> some View {
        switch group {
        case .general:
            AppearanceSection(shell: services.shell)
            StartupSection(shell: services.shell)
            if let updates = services.updates { UpdatesSection(model: updates) }
            SoundsSection(shell: services.shell)
            ThisMacSection(library: services.modelLibrary)
            DiagnosticsSection(health: services.engineHealth)
            AcknowledgmentsSection()
        case .meetings: MeetingsSettingsView(settings: services.meetings, parts: [.calls, .calendar], bare: true)
        case .transcription: MeetingsSettingsView(settings: services.meetings, parts: [.transcription], bare: true)
        case .summaries: MeetingsSettingsView(settings: services.meetings, parts: [.summaries], bare: true)
        case .permissions:
            PermissionsSettingsView(permissions: services.permissions, bare: true)
            AIAppsSection(config: services.config)
        case .imports:
            Section {
                LabeledContent("Meetings from Yogurt, Granola, Markdown and captions are imported in Meetings.") {
                    Button("Meetings \u{203A} Import \u{203A}") { openSection(.meetings) }.buttonStyle(.link)
                }
            }
        case .keyboard: KeyboardSettingsView(config: services.config, openSection: openSection, bare: true)
        }
    }
}

/// Where Settings' group headings are on screen (B12 review): a plain class, so a scroll updates
/// it without redrawing the page.
final class HeadingTracker {
    var y: [SettingsSectionView.Pane: CGFloat] = [:]
    var top: CGFloat = 0
    /// After a jump, until its scroll has settled.
    var quietUntil = Date.distantPast

    /// The group you're reading: the last whose heading has reached the top (within `slack`); when
    /// every heading drawn is still below it, the group before the first of them, whose heading
    /// has scrolled off above.
    static func current(
        order: [SettingsSectionView.Pane], headings: [SettingsSectionView.Pane: CGFloat], top: CGFloat, slack: CGFloat = 48
    ) -> SettingsSectionView.Pane? {
        let drawn = order.filter { headings[$0] != nil }
        guard let first = drawn.first else { return nil }
        if let reached = drawn.last(where: { (headings[$0] ?? .infinity) <= top + slack }) { return reached }
        guard let index = order.firstIndex(of: first), index > 0 else { return first }
        return order[index - 1]
    }
}

/// Settings › Permissions › AI apps (B12): what other apps may do through Mindora. Reading over MCP
/// is always on; changes, script control and the terminal agent are off until you allow them here.
struct AIAppsSection: View {
    let config: ConfigStore
    @State private var settings = MindoraConfig()
    /// A switch that couldn't be saved: shown as it really is, and why.
    @State private var failure: String?

    var body: some View {
        Section {
            LabeledContent {
                Text("Always").foregroundStyle(.secondary)
            } label: {
                Text("Read meetings over MCP")
                Text("Claude and other AI apps can read meetings and notes")
            }
            Toggle(isOn: binding(\.mcp.allowChanges)) {
                Text("Let AI apps make changes")
                Text("Rename, notes, summaries, recording, Trash")
            }
            Toggle(isOn: binding(\.mcp.allowControl)) {
                Text("Allow control from scripts")
                Text("Typing into apps, test taps, routing")
            }
            Toggle(isOn: binding(\.agent.allowFromScripts)) {
                Text("Let the terminal run the agent")
                Text("`mindora agent` and the socket's agent methods")
            }
        } header: {
            Text("AI apps · what other apps may do through Mindora")
        } footer: {
            if let failure {
                Text(failure).foregroundStyle(.red)
            } else {
                Text("Off until you turn them on here. Agents › Overview shows what they allow.").foregroundStyle(.secondary)
            }
        }
        .task {
            for await now in await config.changes() { settings = now }
        }
    }

    private func binding(_ path: WritableKeyPath<MindoraConfig, Bool> & Sendable) -> Binding<Bool> {
        Binding(get: { settings[keyPath: path] }, set: { value in
            settings[keyPath: path] = value
            failure = nil
            Task {
                do {
                    _ = try await config.update { $0[keyPath: path] = value }
                } catch {
                    // Show the setting as it really is, not as it was asked to be.
                    settings[keyPath: path] = !value
                    failure = "Mindora couldn't save this setting: \(error.localizedDescription)"
                }
            }
        })
    }
}

/// Settings → General → Diagnostics: the engine helper's health, moved here from the menu bar (UI2).
struct DiagnosticsSection: View {
    let health: (@Sendable () async -> EngineHealth)?
    @State private var state = EngineHealth.unknown
    @State private var checking = false

    var body: some View {
        Section {
            LabeledContent("Engine") {
                HStack(spacing: 8) {
                    Text(state.line).foregroundStyle(.secondary)
                    Button(checking ? "Checking…" : "Check Again") { Task { await check() } }
                        .disabled(checking || health == nil)
                }
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("The engine is Mindora's helper process for local models and autocomplete; macOS starts it when needed.").foregroundStyle(.secondary)
        }
        .task { await check() }
    }

    private func check() async {
        guard let health else { return }
        checking = true
        state = await health()
        checking = false
    }
}

/// Settings → Keyboard: every key Mindora listens for, in one list, each changed where it lives.
struct KeyboardSettingsView: View {
    let config: ConfigStore
    var openSection: (SidebarSection) -> Void = { _ in }
    /// Only its sections, for Settings' one page (B12).
    var bare = false
    @State private var dictation = MindoraConfig.Dictation()

    var body: some View {
        FormUnlessBare(bare: bare) {
            Section {
                row("Dictate", dictation.hotkey.label, "Hold or tap, then speak")
                row("Command", dictation.commandHotkey?.label, "Select text and say what to do")
                row("Voice note", dictation.voiceNoteHotkey?.label, "What you say goes to your vault's Inbox")
                row("Ask Mindora", dictation.assistantHotkey?.label, "The assistant answers aloud")
                Button("Change in Dictation…") {
                    SectionTabRequest.request(.dictation, tab: "setup")
                    openSection(.dictation)
                }
            } header: {
                Text("Voice")
            }
            Section {
                row("Accept the next word", "Tab", "While a suggestion shows")
                row("Accept the whole suggestion", "`", "While a suggestion shows")
                row("Dismiss", "Esc", "While a suggestion shows")
                Button("Change in Autocomplete…") { openSection(.autocomplete) }
            } header: {
                Text("Autocomplete")
            }
            Section {
                row("Sections", "⌘1 – ⌘9", "In sidebar order")
                row("Settings", "⌘,", nil)
                row("Search", "⌘F", "In any list")
                row("Start or stop recording", "⌘R", nil)
            } header: {
                Text("In the window")
            }
            Section {
                row("Open the notch hub", "⌃⌥M", "From any app")
            } header: {
                Text("Anywhere")
            }
        }
        .formStyle(.grouped)
        .task {
            for await now in await config.changes() { dictation = now.dictation }
        }
    }

    private func row(_ title: String, _ key: String?, _ detail: String?) -> some View {
        LabeledContent {
            Text(key ?? "Off")
                .font(.callout.monospaced())
                .foregroundStyle(key == nil ? .secondary : .primary)
        } label: {
            Text(title)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// Settings → General: the Mac the model recommendations are made for, said once here rather than
/// beside every recommendation.
struct ThisMacSection: View {
    let library: ModelLibraryModel

    var body: some View {
        Section {
            if let specs = library.specs {
                LabeledContent("Chip", value: specs.chip ?? "Unknown")
                LabeledContent("Memory", value: "\(specs.memoryGB) GB")
                if let free = specs.freeDiskBytes {
                    LabeledContent("Free disk space", value: ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
                }
            } else {
                LabeledContent("Memory", value: "\(Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())) GB")
            }
        } header: {
            Text("This Mac")
        } footer: {
            Text("Model recommendations across Mindora are picked for this Mac.").foregroundStyle(.secondary)
        }
        .task { if library.specs == nil { await library.refreshSpecs() } }
    }
}

// MARK: - Previews

private struct SettingsPreview: View {
    var body: some View {
        NavigationStack {
            SettingsSectionView(services: PreviewModels.services())
        }
        .frame(width: 760, height: 800)
    }
}

#Preview("Settings") { SettingsPreview() }
#Preview("Settings, dark") { SettingsPreview().preferredColorScheme(.dark) }
#Preview("Settings, large text") { SettingsPreview().dynamicTypeSize(.accessibility2) }

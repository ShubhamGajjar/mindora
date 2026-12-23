import AppKit
import Foundation
import MindoraCore
import SwiftUI

/// What the Autocomplete section needs (M3.3, M3.4): the settings, the controller's state, the
/// model library (models on disk, the recommended downloads), this Mac's specs and the typing history.
public struct AutocompleteSettings {
    let config: ConfigStore
    let controller: AutocompleteController
    let installedModels: @Sendable () async -> [InstalledCompletionModel]
    let download: @Sendable (AutocompleteModelSpec) -> AsyncThrowingStream<ModelDownloadProgress, any Error>
    let isDownloaded: @Sendable (AutocompleteModelSpec) -> Bool
    /// `models/llm/`, for Reveal in Finder and where downloads land.
    let modelsFolder: URL
    /// \` or §, for the key above Tab.
    let keyAboveTabSymbol: String
    /// Grammarly, Cotypist and other tools that take the same keys.
    let conflicts: @Sendable () async -> [AutocompleteConflict]
    let permissions: any PermissionProvider
    /// The typing history (M3.4); nil hides its window.
    let history: TypingHistory?
    /// This Mac's memory, chip, free disk and power, read live.
    let specs: @Sendable () -> MacSpecs
    /// The daily per-app counts of the last N days (M3.10's Statistics).
    let stats: @Sendable (Int) async -> [AutocompleteStatsRow]

    public init(
        config: ConfigStore, controller: AutocompleteController, installedModels: @escaping @Sendable () async -> [InstalledCompletionModel],
        download: @escaping @Sendable (AutocompleteModelSpec) -> AsyncThrowingStream<ModelDownloadProgress, any Error>,
        isDownloaded: @escaping @Sendable (AutocompleteModelSpec) -> Bool, modelsFolder: URL, keyAboveTabSymbol: String,
        conflicts: @escaping @Sendable () async -> [AutocompleteConflict], permissions: any PermissionProvider,
        history: TypingHistory? = nil,
        specs: @escaping @Sendable () -> MacSpecs = { MacSpecs(memoryBytes: Int64(ProcessInfo.processInfo.physicalMemory)) },
        stats: @escaping @Sendable (Int) async -> [AutocompleteStatsRow] = { _ in [] }
    ) {
        self.config = config
        self.controller = controller
        self.installedModels = installedModels
        self.download = download
        self.isDownloaded = isDownloaded
        self.modelsFolder = modelsFolder
        self.keyAboveTabSymbol = keyAboveTabSymbol
        self.conflicts = conflicts
        self.permissions = permissions
        self.history = history
        self.specs = specs
        self.stats = stats
    }
}

/// The main window's Autocomplete section: General, Shortcuts, Personalization, and the panes still to come.
struct AutocompleteSectionView: View {
    enum Pane: String, CaseIterable, Identifiable {
        // App settings live in Context (one place for every app list) and unbuilt panes stay
        // out until they ship (UI4).
        case general, shortcuts, personalization, emoji, battery, statistics, labs

        var id: Self { self }

        var title: String {
            switch self {
            case .general: "General"
            case .shortcuts: "Shortcuts"
            case .personalization: "Personalization"
            case .emoji: "Emoji"
            case .battery: "Battery"
            case .statistics: "Statistics"
            case .labs: "Labs"
            }
        }
    }

    let settings: AutocompleteSettings
    @SceneStorage("autocomplete.pane") private var pane = Pane.general

    var body: some View {
        SectionPage(.autocomplete, tabs: AnyView(ToolbarTabs("Autocomplete pane", selection: $pane, options: Pane.allCases) { $0.title })) {
            EmptyView()
        } content: {
            Group {
                switch pane {
                case .general: AutocompleteGeneralPane(settings: settings)
                case .shortcuts: AutocompleteShortcutsPane(settings: settings)
                case .personalization: AutocompletePersonalizationPane(settings: settings)
                case .emoji: AutocompleteEmojiPane(settings: settings)
                case .battery: AutocompleteBatteryPane(settings: settings)
                case .statistics: AutocompleteStatisticsPane(settings: settings)
                case .labs: AutocompleteLabsPane(settings: settings)
                }
            }
            .id(pane)
        }
    }
}

/// Reads and saves one `autocomplete` setting for a pane. Only that key is written (M3.3 review
/// fix: saving the whole section from the pane's copy wiped per-app rules, the model and shortcuts
/// when the copy was still the defaults or stale).
@MainActor
func autocompleteBinding<Value>(
    _ state: Binding<MindoraConfig.Autocomplete>, _ path: WritableKeyPath<MindoraConfig.Autocomplete, Value>, config: ConfigStore
) -> Binding<Value> where Value: Sendable {
    Binding(
        get: { state.wrappedValue[keyPath: path] },
        set: { value in
            state.wrappedValue[keyPath: path] = value
            nonisolated(unsafe) let path = path
            Task { _ = try? await config.update { $0.autocomplete[keyPath: path] = value } }
        })
}

// MARK: - General

struct AutocompleteGeneralPane: View {
    let settings: AutocompleteSettings
    @State private var autocomplete = MindoraConfig.Autocomplete()
    @State private var status = AutocompleteController.Status()
    @State private var quitFailed: String?
    @State private var installed: [InstalledCompletionModel] = []
    @State private var specs: MacSpecs?
    @State private var conflicts: [AutocompleteConflict] = []
    /// The preview field's text and its suggestion (D7).
    @State private var previewText = ""
    @State private var previewSuggestion: String?
    /// The download lives for the app's life (Q2): kept in the pane, it was lost on a pane switch
    /// while it went on, and a second copy of the same file could start.
    private let downloads = AutocompleteDownloads.shared
    private var downloading: (spec: AutocompleteModelSpec, progress: ModelDownloadProgress)? { downloads.current }
    private var downloadError: String? { downloads.error }
    @State private var accessibility = PermissionState.unknown

    var body: some View {
        Form {
            Section {
                Toggle("Suggest as you type", isOn: binding(\.enabled))
                SuggestionPlaceRow(config: settings.config)
                stateRow
                if accessibility != .granted {
                    Button("Allow Accessibility…") { Task { accessibility = await settings.permissions.request(.accessibility) } }
                        .adaptiveGlassButton()
                }
                ForEach(conflicts, id: \.tool) { conflict in
                    Label(conflict.warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Brand.needsApproval)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Autocomplete")
            } footer: {
                Text("Suggestions appear as you type. Tab takes the next word, \(settings.keyAboveTabSymbol) takes the rest, Esc pauses. When this is off, only apps you turn on get suggestions. What you type stays on this Mac.")
                    .foregroundStyle(.secondary)
            }

            previewSection

            modelSection

            Section {
                Picker("Length", selection: binding(\.length)) {
                    ForEach(CompletionLength.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Suggest in the middle of a line", isOn: binding(\.insideText))
                Toggle(isOn: binding(\.fixSpelling)) {
                    Text("Fix spelling as you type")
                    Text("Shows a likely fix for a misspelled word; Tab swaps it in.")
                }
                Toggle("Wait while a word looks misspelled", isOn: binding(\.typoGuard))
                Toggle(isOn: binding(\.selectionActions)) {
                    Text("Actions for selected text")
                    Text("Select text for a toolbar: a word's synonyms, or Rewrite, Casual, Formal, Shorter and Fix. Rewrites use a local model.")
                }
                Toggle("Show a button by the text field", isOn: binding(\.accessoryButton))
            } header: {
                Text("Suggestions")
            } footer: {
                Text("The button opens a menu to pause suggestions in that app or everywhere.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(isOn: binding(\.conversationContext)) {
                    Text("Use the conversation above the text box")
                    Text("In chats and message boxes, the messages above help suggest your reply. Read when you pause, kept in memory only.")
                }
                Toggle(isOn: binding(\.privateWindows)) {
                    Text("Use private browsing windows")
                    Text("Safari Private, Chrome and Dia Incognito, Edge InPrivate.")
                }
            } header: {
                Text("Context")
            } footer: {
                Text("Private windows stay off unless you turn them on: nothing typed in them is read, suggested or learned from.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            // Settings first, so nothing is shown (or saved) from defaults while the scans run (review fix).
            for await config in await settings.config.changes() { autocomplete = config.autocomplete }
        }
        .task { await load() }
        .task { await poll() }
        .onChange(of: downloads.finished) {
            Task {
                installed = await settings.installedModels()
                specs = await readSpecs()
            }
        }
    }

    /// Try it (D7): type here and see the suggestion your settings give, from the same model.
    private var previewSection: some View {
        Section {
            TextField("Type the start of a sentence", text: $previewText, axis: .vertical)
                .lineLimit(1...3)
            if let previewSuggestion {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    (Text(String(previewText.suffix(40))).foregroundStyle(.primary)
                        + Text(previewSuggestion).foregroundStyle(.secondary))
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text("Tab takes a word").font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Suggestion: \(previewSuggestion)")
            }
        } header: {
            Text("Try it")
        } footer: {
            Text("The same model, length and instructions as in your apps. Nothing typed here is kept.")
                .foregroundStyle(.secondary)
        }
        .task(id: previewText) {
            // Asked a moment after you stop typing; a newer request cancels this one.
            previewSuggestion = nil
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            previewSuggestion = await settings.controller.preview(previewText)
        }
    }

    @ViewBuilder private var stateRow: some View {
        if let quitFailed {
            Text("\(quitFailed) didn't quit. Quit it from its own menu, then come back.")
                .font(.caption)
                .foregroundStyle(Brand.needsApproval)
        }
        if let problem = status.problem {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Brand.needsApproval)
                .fixedSize(horizontal: false, vertical: true)
        } else if let tool = status.blockedBy {
            // The conflict and the one button that fixes it (UI4), as the shared banner (D3).
            Banner(title: "Paused while \(tool) is running", detail: "Both would take the Tab key.", actionTitle: "Quit \(tool)") {
                let apps = NSWorkspace.shared.runningApplications.filter {
                    ConflictDetector.isTool(tool, bundleID: $0.bundleIdentifier, name: $0.localizedName)
                }
                if apps.isEmpty || !apps.map({ $0.terminate() }).contains(true) { quitFailed = tool }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowBackground(Color.clear)
        } else if status.pausedEverywhere {
            HStack {
                Label("Paused everywhere", systemImage: "pause.circle")
                Spacer()
                Button("Resume") { Task { await settings.controller.setPausedEverywhere(false) } }.adaptiveGlassButton()
            }
        } else if autocomplete.enabled {
            HStack {
                Label(readyText, systemImage: "checkmark.circle.fill").foregroundStyle(Brand.success)
                Spacer()
                Button("Pause everywhere") { Task { await settings.controller.setPausedEverywhere(true) } }.adaptiveGlassButton()
            }
        }
    }

    private var readyText: String {
        switch status.modelState {
        case "ready": "Ready" + (status.lastLatencyMilliseconds.map { String(format: " · last suggestion in %.0f ms", $0) } ?? "")
        case "loading": "Getting the model ready…"
        default: "Ready: the model starts when you first type"
        }
    }

    // MARK: Model

    private var ranked: [ModelRecommendation] {
        specs.map { AutocompleteModels.ranked(for: $0) } ?? []
    }

    private var automaticModel: InstalledCompletionModel? {
        AutocompleteModels.automatic(installed, specs: specs)
    }

    /// The model suggestions come from now: your pick, else the automatic one.
    private var effectivePath: String? {
        autocomplete.model ?? automaticModel?.path
    }

    private func installedModel(for spec: AutocompleteModelSpec) -> InstalledCompletionModel? {
        installed.first { AutocompleteModels.family(of: $0) == spec.id }
    }

    private func title(_ model: InstalledCompletionModel) -> String {
        "\(AutocompleteModels.displayName(model)) · \(Self.size(model.bytes))" + (model.plainTransformer ? "" : " · slower in long text")
    }

    private var pickerLabel: String {
        if let path = autocomplete.model {
            if let model = installed.first(where: { $0.path == path }) { return title(model) }
            return URL(filePath: path).deletingPathExtension().lastPathComponent
        }
        return "Automatic" + (automaticModel.map { ": \(title($0))" } ?? "")
    }

    private var modelSection: some View {
        Section {
            LabeledContent("Model") {
                Menu {
                    Button {
                        select(nil)
                    } label: {
                        menuLabel("Automatic (best for this Mac)", checked: autocomplete.model == nil)
                    }
                    if !installed.isEmpty {
                        Section("On this Mac") {
                            ForEach(installed) { model in
                                Button {
                                    select(model.path)
                                } label: {
                                    menuLabel(title(model), checked: autocomplete.model == model.path)
                                }
                            }
                        }
                    }
                    let downloads = ranked.filter { $0.fits && installedModel(for: $0.spec) == nil }
                    if !downloads.isEmpty {
                        Section("Download") {
                            ForEach(downloads) { recommendation in
                                if recommendation.lacksDisk {
                                    Text("\(recommendation.spec.name) · needs \(Self.size(recommendation.spec.bytes)) free").foregroundStyle(.secondary)
                                } else {
                                    Button {
                                        download(recommendation.spec)
                                    } label: {
                                        Label("\(recommendation.spec.name) · \(Self.size(recommendation.spec.bytes))", systemImage: "arrow.down.circle")
                                    }
                                    .disabled(downloading != nil)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Show Model Folder in Finder") { revealFolder() }
                } label: {
                    Text(pickerLabel).lineLimit(1)
                }
                .menuStyle(.button)
                .fixedSize()
            }
            if let downloading {
                HStack(spacing: 10) {
                    if let fraction = downloading.progress.fraction {
                        ProgressView(value: fraction).frame(maxWidth: 160)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(downloadText(downloading)).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    Button("Cancel") { downloads.cancel() }.adaptiveGlassButton()
                }
            }
            recommendationRow
            if let downloadError {
                Label(downloadError, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
            }
        } header: {
            Text("Model")
        } footer: {
            Text("Suggestions come from a model that runs on this Mac. Bigger models write better but use more memory. Models other apps already downloaded, such as Ollama's, are used where they are.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func menuLabel(_ text: String, checked: Bool) -> some View {
        if checked {
            Label(text, systemImage: "checkmark")
        } else {
            Text(text)
        }
    }

    @ViewBuilder private var recommendationRow: some View {
        if let specs, let best = ranked.first {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("★ Recommended for your Mac: \(best.spec.name) · \(Self.size(best.spec.bytes))")
                        .fixedSize(horizontal: false, vertical: true)
                    Text(best.lacksDisk ? "Not enough free space to download it: it needs \(Self.size(best.spec.bytes)) plus some room to spare." : best.reason)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if specs.onBattery == true {
                        Text("On battery: a smaller model uses less power.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let model = installedModel(for: best.spec) {
                    if effectivePath == model.path {
                        Text("In use").foregroundStyle(.secondary)
                    } else {
                        Button("Use") { select(model.path) }.adaptiveGlassButton()
                    }
                } else if !best.lacksDisk {
                    Button("Download") { download(best.spec) }.adaptiveGlassButton().disabled(downloading != nil)
                }
            }
        }
    }

    private func downloadText(_ downloading: (spec: AutocompleteModelSpec, progress: ModelDownloadProgress)) -> String {
        let percent = downloading.progress.fraction.map { " \(Int(($0 * 100).rounded()))%" } ?? ""
        if downloading.progress.status.hasPrefix("Checking") { return "Checking \(downloading.spec.name)…" }
        return "Downloading \(downloading.spec.name)…\(percent)"
    }

    private func select(_ path: String?) {
        binding(\.model).wrappedValue = path
    }

    private func revealFolder() {
        try? FileManager.default.createDirectory(at: settings.modelsFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([settings.modelsFolder])
    }

    /// Downloads, then selects the model once its checksum passes.
    private func download(_ spec: AutocompleteModelSpec) {
        let destination = settings.modelsFolder.appending(path: spec.file).path
        let settings = settings
        let config = settings.config
        downloads.start(spec, stream: settings.download(spec)) {
            // Selected even if this pane has gone: the setting is written straight to the config.
            let installed = await settings.installedModels()
            let path = installed.first { $0.path == destination }?.path ?? destination
            _ = try? await config.update { $0.autocomplete.model = path }
            await settings.controller.modelsChanged()
        }
    }

    private func binding<Value: Sendable>(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Value>) -> Binding<Value> {
        autocompleteBinding($autocomplete, path, config: settings.config)
    }

    private func readSpecs() async -> MacSpecs {
        let read = settings.specs
        return await Task.detached(priority: .utility) { read() }.value
    }

    private func load() async {
        accessibility = settings.permissions.state(.accessibility)
        specs = await readSpecs()
        installed = await settings.installedModels()
        conflicts = await settings.conflicts()
    }

    private func poll() async {
        while !Task.isCancelled {
            status = await settings.controller.currentStatus
            try? await Task.sleep(for: .seconds(1))
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Shortcuts

struct AutocompleteShortcutsPane: View {
    let settings: AutocompleteSettings
    @State private var autocomplete = MindoraConfig.Autocomplete()

    var body: some View {
        Form {
            Section {
                LabeledContent("Next word") { recorder(\.shortcuts.acceptWord, optional: false) }
                Toggle("Also take the space after it", isOn: binding(\.shortcuts.wordAddsSpace))
                LabeledContent("Whole suggestion") { recorder(\.shortcuts.acceptAll, optional: false) }
                Picker("Trailing punctuation", selection: binding(\.shortcuts.punctuation)) {
                    ForEach(TrailingPunctuation.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Accepting")
            } footer: {
                Text("⌥Tab types a real Tab while a suggestion shows. Punctuation left out stays in the suggestion for the next key. These keys are taken only while a suggestion is on screen.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Escape", selection: binding(\.shortcuts.escape)) {
                    ForEach(EscapeAction.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if autocomplete.shortcuts.escape == .pause {
                    Stepper("Pause for \(autocomplete.shortcuts.pauseSeconds) seconds", value: binding(\.shortcuts.pauseSeconds), in: AutocompleteShortcuts.pauseRange)
                }
            } header: {
                Text("Escape")
            } footer: {
                Text("A second Escape goes to the app.").foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Suggest now") { recorder(\.shortcuts.force, optional: true) }
                LabeledContent("Turn off in this app for a while") { recorder(\.shortcuts.appToggle, optional: true) }
                Stepper("For \(autocomplete.shortcuts.appToggleMinutes) minutes", value: binding(\.shortcuts.appToggleMinutes), in: AutocompleteShortcuts.minutesRange, step: 5)
                LabeledContent("Turn on or off everywhere") { recorder(\.shortcuts.globalToggle, optional: true) }
            } header: {
                Text("Anywhere")
            } footer: {
                Text("Suggest now works even where Mindora didn't see you type. The app toggle turns an app on for a while too, if it's off.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            for await config in await settings.config.changes() { autocomplete = config.autocomplete }
        }
    }

    private func recorder(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Hotkey>, optional: Bool) -> some View {
        HotkeyRecorder(
            hotkey: autocomplete[keyPath: path], allowsNone: false, keysOnly: true, allowsPlainKeys: true,
            label: { [symbol = settings.keyAboveTabSymbol] in $0.label(keyAboveTab: symbol) },
            suspend: { [controller = settings.controller] in await controller.suspendShortcuts($0) }
        ) { key in
            if let key { binding(path).wrappedValue = key }
        }
    }

    private func recorder(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Hotkey?>, optional: Bool) -> some View {
        HotkeyRecorder(
            hotkey: autocomplete[keyPath: path], allowsNone: true, keysOnly: true, allowsPlainKeys: false,
            label: { [symbol = settings.keyAboveTabSymbol] in $0.label(keyAboveTab: symbol) },
            suspend: { [controller = settings.controller] in await controller.suspendShortcuts($0) }
        ) { key in
            binding(path).wrappedValue = key
        }
    }

    private func binding<Value: Sendable>(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Value>) -> Binding<Value> {
        autocompleteBinding($autocomplete, path, config: settings.config)
    }
}

// MARK: - Coming next


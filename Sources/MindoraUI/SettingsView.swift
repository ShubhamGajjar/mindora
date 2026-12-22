import AppKit
import Foundation
import MindoraCore
import SwiftUI

/// The vault: where it is, Mindora's main folder in it and its conventions (Context → Vault).
struct VaultSettingsView: View {
    @Bindable var model: VaultSettingsModel
    /// More sections after these, for the main window's Vault section.
    var trailing: AnyView?

    var body: some View {
        Form {
            Section {
                LabeledContent("Vault") {
                    HStack {
                        Text(model.vault.path.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "None chosen")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(model.vault.path == nil ? .secondary : .primary)
                        Button("Choose…") { model.chooseVault() }
                    }
                }
                TextField("Main folder", text: $model.mainFolderDraft, prompt: Text("Mindora"))
                    .onSubmit { model.saveMainFolder() }
                if let status = model.status {
                    ForEach(status.problems, id: \.self) { problem in
                        Label(problem, systemImage: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(status.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let enclosing = status.enclosingVault {
                        Button("Use \((enclosing as NSString).lastPathComponent) instead") { model.useEnclosingVault() }
                    }
                    if status.ready, status.warnings.isEmpty {
                        Label("Ready: notes go to \(status.mainFolder) in this vault.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
                HStack {
                    Button("Open in Obsidian") { model.openInObsidian() }
                    Button("Show in Finder") { model.showInFinder() }
                    Spacer()
                    Button("Check Again") { Task { await model.refresh() } }
                        .disabled(model.isChecking)
                }
                .disabled(model.vault.path == nil)
            } header: {
                Text("Vault")
            } footer: {
                Text("Mindora writes only inside the main folder: in its own marked sections, which are invisible in reading view, and in a few properties it owns. Text you write is never changed, and a section you edit keeps your version.")
                    .foregroundStyle(.secondary)
            }
            if model.status?.conventions != nil {
                Section {
                    LabeledContent("Links", value: model.linksDescription ?? "")
                    LabeledContent("Attachments", value: model.attachmentsDescription ?? "")
                    LabeledContent("Daily notes", value: model.dailyNotesDescription ?? "")
                    LabeledContent("Plugins", value: model.pluginsDescription ?? "")
                } header: {
                    Text("Your vault's conventions")
                } footer: {
                    Text("Read from the vault's Obsidian settings; links Mindora writes follow them.")
                        .foregroundStyle(.secondary)
                }
            }
            trailing
        }
        .formStyle(.grouped)
        .task { await model.watch() }
        .problemAlert(
            "That vault setting didn't change", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } }),
            message: (model.problem ?? "") + "\n\nYour notes aren't touched. Try again; Settings › Diagnostics shows what's wrong if it keeps happening."
        ) {
            Button("OK") { model.problem = nil }
        }
    }
}

struct ModelSettingsView: View {
    @Bindable var model: ModelSettingsModel
    /// Sections before these, for the main window's Models section.
    var leading: AnyView?
    /// Download and delete (M1.9), after the models found on this Mac.
    var library: ModelLibraryModel?

    var body: some View {
        Form {
            // Routing first: it decides where every job's text model comes from.
            routing
            leading
            localServers
            cloudProviders
            meetings
            if let library { ModelLibrarySection(model: library) }
            onThisMac
            usage
        }
        .formStyle(.grouped)
        .modelLibraryHost(library)
        .task { await model.watch() }
        .task { await model.refreshUsage() }
        .task {
            if model.discovery == nil { await model.scan() }
        }
        .problemAlert(
            "That model setting didn't change", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } }),
            message: (model.problem ?? "") + "\n\nYour other settings and keys are as they were. Try again; Settings › Diagnostics shows what's wrong if it keeps happening."
        ) {
            Button("OK") { model.problem = nil }
        }
    }

    // MARK: - Routing

    private var routing: some View {
        Section {
            LabeledContent("Mode") {
                GlassSegmented(selection: binding(\.models.routing), options: [.localOnly, .auto, .manual], accessibilityTitle: "Routing mode") { mode in
                    mode == .localOnly ? "Local only" : mode == .auto ? "Auto" : "Manual"
                }
            }
            switch model.config.models.routing {
            case .manual:
                modelPicker("Pinned model", value: \.models.pinned, choices: model.pinnableModels, none: "None")
            case .auto:
                modelPicker("Cloud fallback", value: \.models.cloudFallback, choices: model.cloudModels, none: "None: local only")
            case .localOnly:
                EmptyView()
            }
        } header: {
            Text("Routing")
        } footer: {
            Text(routingExplanation).foregroundStyle(.secondary)
        }
    }

    private var routingExplanation: String {
        switch model.config.models.routing {
        case .localOnly:
            "Everything stays on this Mac. Cloud providers are never contacted."
        case .auto:
            "Local models first. The cloud fallback is used only when no local model answers, and never for meeting transcripts unless you allow it below. A request that names a model gets that model; Local only is the switch that blocks the cloud entirely."
        case .manual:
            "Requests use the pinned model unless they name one themselves. Meeting transcripts never go to a cloud model unless you allow it below."
        }
    }

    // MARK: - Local servers

    private var localServers: some View {
        Section {
            ForEach(model.localProviders, id: \.id) { status in
                LabeledContent {
                    Text(status.reachable ? "\(status.models.count) models" : "Not running")
                        .foregroundStyle(.secondary)
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(status.reachable ? Color.green : Color.secondary.opacity(0.5))
                            .frame(width: 8, height: 8)
                            .accessibilityLabel(status.reachable ? "Running" : "Not running")
                        Text(status.name)
                    }
                }
            }
            modelPicker("Preferred model", value: \.models.preferredLocal, choices: model.localChatModels, none: "Automatic")
        } header: {
            HStack {
                Text("Local servers")
                Spacer()
                Button("Refresh") { Task { await model.refreshProviders() } }
                    .disabled(model.isRefreshing)
            }
        } footer: {
            Text("Start LM Studio's local server or Ollama; Mindora finds them on their usual ports. Automatic picks a chat model from whichever is running.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Cloud providers

    private var cloudProviders: some View {
        Section {
            ForEach(CloudProviders.all, id: \.id) { entry in
                CloudKeyRow(model: model, entry: entry)
            }
        } header: {
            Text("Cloud providers")
        } footer: {
            Text("Keys stay in your login Keychain, never in config.json. In Local only, requests never use them. Test contacts the provider only when you click it: it lists the models, sends none of your data and costs nothing.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Meetings

    private var meetings: some View {
        Section {
            Toggle("Allow cloud for meeting summaries", isOn: binding(\.meetings.allowCloud))
        } header: {
            Text("Meetings")
        } footer: {
            Text(
                model.config.meetings.allowCloud
                    ? "When no local model answers, a transcript may go to a cloud model (Auto) or the pinned one (Manual)."
                    : "Transcripts never leave this Mac. A summary waits in the queue until a local model answers."
            )
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - On this Mac

    private var onThisMac: some View {
        Section {
            if let report = model.discovery {
                if report.models.isEmpty {
                    Text("No models found in the usual places.").foregroundStyle(.secondary)
                }
                ForEach(report.models) { found in
                    DiscoveredModelRow(found: found, report: report)
                }
            } else {
                ProgressView("Looking for models…")
            }
        } header: {
            HStack {
                Text("On this Mac")
                Spacer()
                Button("Rescan") { Task { await model.scan() } }
                    .disabled(model.isScanning)
            }
        } footer: {
            if let report = model.discovery {
                Text(Self.summary(report)).foregroundStyle(.secondary)
            }
        }
    }

    private static func summary(_ report: DiscoveryReport) -> String {
        let total = report.models.reduce(0) { $0 + $1.bytes }
        var text = "\(report.models.count) models, \(Self.bytes(total)) in all."
        if report.duplicateBytes > 0 {
            text += " Likely copies take \(Self.bytes(report.duplicateBytes))."
        }
        text += " Fit assumes about three quarters of this Mac's \(Self.memory(report.memoryBytes)) of memory is available to models."
        return text
    }

    /// File sizes, as Finder shows them.
    static func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file))
    }

    /// Memory, as About This Mac shows it ("64 GB").
    static func memory(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .memory))
    }

    // MARK: - Usage

    private var usage: some View {
        Section {
            if model.usage.isEmpty {
                Text("No model calls yet.").foregroundStyle(.secondary)
            }
            ForEach(Array(model.usage.enumerated()), id: \.offset) { _, total in
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text((total.calls == 1 ? "1 call" : "\(total.calls) calls") + (total.failures > 0 ? ", \(total.failures) failed" : ""))
                        Text("\(total.inputTokens.formatted()) in · \(total.outputTokens.formatted()) out tokens")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                } label: {
                    Text("\(ProviderID(rawValue: total.provider).displayName) · \(total.model)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        } header: {
            HStack {
                Text("Usage, last 30 days")
                Spacer()
                Button("Refresh") { Task { await model.refreshUsage() } }
            }
        }
    }

    // MARK: - Helpers

    /// A binding that saves each change to `config.json`.
    private func binding<Value: Sendable>(_ path: any WritableKeyPath<MindoraConfig, Value> & Sendable) -> Binding<Value> {
        Binding(
            get: { model.config[keyPath: path] },
            set: { value in model.update { $0[keyPath: path] = value } })
    }

    private func modelPicker(
        _ title: String, value: any WritableKeyPath<MindoraConfig, ModelChoice?> & Sendable, choices: [ModelChoice], none: String
    ) -> some View {
        let current = model.config[keyPath: value]
        return Picker(title, selection: binding(value)) {
            Text(none).tag(ModelChoice?.none)
            ForEach(model.options(choices, keeping: current), id: \.self) { choice in
                Text(model.label(choice)).tag(Optional(choice))
            }
        }
    }
}

/// One cloud provider: its key field, Save, Test and Remove.
struct CloudKeyRow: View {
    @Bindable var model: ModelSettingsModel
    let entry: CloudProviders.Entry

    private var saved: Bool { model.savedKeys.contains(entry.id) }
    private var draft: Binding<String> {
        Binding(get: { model.keyDrafts[entry.id] ?? "" }, set: { model.keyDrafts[entry.id] = $0 })
    }
    private var hasDraft: Bool { !(model.keyDrafts[entry.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(entry.name)
                Spacer()
                if saved {
                    Label("Saved in Keychain", systemImage: "key.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                SecureField(
                    "\(entry.name) API key", text: draft,
                    prompt: Text(saved ? "Paste a new key to replace it" : "API key from \(entry.keyPage)"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit { Task { await model.saveKey(entry.id) } }
                Button("Save") { Task { await model.saveKey(entry.id) } }
                    .disabled(!hasDraft)
                Button("Test") { Task { await model.testKey(entry.id) } }
                    .disabled(!(hasDraft || saved) || model.testing.contains(entry.id))
                if saved {
                    Button("Remove", role: .destructive) { Task { await model.removeKey(entry.id) } }
                }
            }
            if model.testing.contains(entry.id) {
                ProgressView().controlSize(.small)
            } else if let test = model.keyTests[entry.id] {
                Label(test.message, systemImage: test.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(test.ok ? Color.green : Color.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

/// A model found on disk: what it is, where, its size and whether it fits.
private struct DiscoveredModelRow: View {
    let found: DiscoveredModel
    let report: DiscoveryReport

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(found.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let original {
                    Text("Same weights as \(original.name) (\(original.source))")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(ModelSettingsView.bytes(found.bytes))
                    .monospacedDigit()
                if let fit {
                    Text(fit)
                        .font(.caption)
                        .foregroundStyle(found.headroomBytes >= 0 ? Color.secondary : Color.red)
                }
            }
        }
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: found.path)])
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(found.path, forType: .string)
            }
        }
        .help(found.path)
    }

    private var details: String {
        [found.source, Self.formatName(found.format), found.quantization, Self.roleName(found.role)]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private var original: DiscoveredModel? {
        found.duplicateOf.flatMap { path in report.models.first { $0.path == path } }
    }

    /// Fit matters for the big ones: chat and embedding models.
    private var fit: String? {
        guard [.chat, .embedding].contains(found.role) else { return nil }
        return found.headroomBytes >= 0 ? "fits, \(ModelSettingsView.memory(found.headroomBytes)) spare" : "too big for this Mac"
    }

    private static func formatName(_ format: DiscoveredModel.Format) -> String {
        switch format {
        case .gguf: "GGUF"
        case .ggml: "ggml"
        case .mlx: "MLX"
        case .safetensors: "safetensors"
        case .coreML: "Core ML"
        case .onnx: "ONNX"
        case .other: "app-specific format"
        }
    }

    private static func roleName(_ role: DiscoveredModel.Role) -> String {
        switch role {
        case .chat: "text"
        case .embedding: "embeddings"
        case .speech: "speech"
        case .vad: "voice detection"
        case .speaker: "speaker ID"
        case .projector: "vision add-on"
        }
    }
}

/// Light, dark, or the system's look, for every Mindora window.
struct AppearanceSection: View {
    let shell: ShellModel

    var body: some View {
        Section {
            LabeledContent {
                // Three pictures (B12): System, Light, Dark.
                HStack(spacing: 12) {
                    ForEach(AppAppearance.allCases, id: \.self) { appearance in
                        AppearancePicture(appearance: appearance, selected: shell.appearance == appearance) {
                            shell.setAppearance(appearance)
                        }
                    }
                }
            } label: {
                Text("Appearance")
                Text("Mindora's windows")
            }
            Toggle("Reduce transparency", isOn: Binding(get: { shell.reduceTransparency }, set: { shell.setReduceTransparency($0) }))
        } header: {
            Text("Appearance")
        } footer: {
            Text("System follows macOS's Light or Dark setting. The notch stays black either way. Reduce transparency swaps Liquid Glass for solid surfaces in Mindora's windows, the pill and the notch hub; macOS's own Reduce transparency (Accessibility → Display) does too.")
                .foregroundStyle(.secondary)
        }
    }
}

/// One appearance as a small window picture, with its name under it (B12).
struct AppearancePicture: View {
    let appearance: AppAppearance
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            VStack(spacing: 5) {
                ZStack {
                    switch appearance {
                    case .light: window(light: true)
                    case .dark: window(light: false)
                    case .system:
                        HStack(spacing: 0) {
                            window(light: true).frame(width: 32, alignment: .leading).clipped()
                            window(light: false).frame(width: 32, alignment: .trailing).clipped()
                        }
                    }
                }
                .frame(width: 64, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(selected ? Brand.blue : Palette.cardBorder, lineWidth: selected ? 2 : 1))
                Text(appearance == .system ? "System" : appearance == .light ? "Light" : "Dark")
                    .font(.caption)
                    .foregroundStyle(selected ? Palette.selectionText : Palette.text)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(appearance == .system ? "System appearance" : appearance == .light ? "Light appearance" : "Dark appearance")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func window(light: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            (light ? Color(white: 0.97) : Color(white: 0.16))
            HStack(spacing: 0) {
                (light ? Color(red: 0.84, green: 0.87, blue: 0.96) : Color(red: 0.16, green: 0.2, blue: 0.29)).frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    RoundedRectangle(cornerRadius: 1.5).fill(light ? Color(white: 0.8) : Color(white: 0.35)).frame(width: 26, height: 3)
                    RoundedRectangle(cornerRadius: 1.5).fill(light ? Color(white: 0.86) : Color(white: 0.28)).frame(width: 34, height: 3)
                }
                .padding(6)
            }
        }
        .frame(width: 64, height: 42)
    }
}

/// Settings → General → Sounds (B1): one switch for the three earcons, off by default. Turning it
/// on plays each once, so you know what you chose.
struct SoundsSection: View {
    let shell: ShellModel

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { shell.sounds }, set: { shell.setSounds($0) })) {
                Text("Sounds")
                Text("Record start, record stop, error")
            }
        } footer: {
            Text("Three short sounds, made on this Mac. Haptics come only when something is decided, such as recording starting or stopping, on a Force Touch trackpad.")
                .foregroundStyle(.secondary)
        }
    }
}

/// Settings → Permissions: each permission, what it's for, and how to grant it (PLAN.md §14).
struct PermissionsSettingsView: View {
    let permissions: any PermissionProvider
    @State private var states: [PermissionKind: PermissionState] = [:]
    /// Only its sections, for a form that holds more (Settings → Permissions with the meetings rules).
    var bare = false

    var body: some View {
        FormUnlessBare(bare: bare) {
            Section {
                ForEach(PermissionKind.allCases, id: \.self) { kind in
                    let state = states[kind] ?? .unknown
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: icon(state))
                            .foregroundStyle(state == .granted ? .green : state == .denied ? .red : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(kind.title)
                            Text(kind.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if state == .notDetermined, kind != .systemAudio {
                            Button("Allow…") { Task { states[kind] = await permissions.request(kind) } }
                        } else if state != .granted {
                            Button("Open Settings") { if let url = URL(string: kind.settingsURL) { NSWorkspace.shared.open(url) } }
                        }
                    }
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("Mindora asks for each one only when a feature first needs it, with the reason. Changes made in System Settings show here within a few seconds.")
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            // Grants happen in System Settings, so look again every couple of seconds while this is open.
            while !Task.isCancelled {
                for kind in PermissionKind.allCases { states[kind] = permissions.state(kind) }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func icon(_ state: PermissionState) -> String {
        switch state {
        case .granted: "checkmark.circle.fill"
        case .denied: "xmark.octagon.fill"
        case .notDetermined: "circle"
        case .unknown: "questionmark.circle"
        }
    }
}

/// What the Meetings tab needs.
public struct MeetingsSettings {
    let config: ConfigStore
    let store: Store
    let permissions: any PermissionProvider

    public init(config: ConfigStore, store: Store, permissions: any PermissionProvider) {
        self.config = config
        self.store = store
        self.permissions = permissions
    }
}

/// Settings → Meetings: noticing calls, what to do about them, and the calendar (M1.1). Settings
/// shows its parts in separate groups (UI2): calls and the calendar, transcription, summaries.
struct MeetingsSettingsView: View {
    enum Part: Hashable, CaseIterable {
        case calls, transcription, summaries, calendar
    }

    let settings: MeetingsSettings
    var parts: Set<Part> = Set(Part.allCases)
    @State private var detection = MindoraConfig.Detection()
    @State private var meetings = MindoraConfig.Meetings()
    @State private var wordsText = ""
    /// The custom words' save, waiting for typing to pause, and which edit it's for.
    @State private var wordsSave: Task<Void, Never>?
    @State private var wordsSaveID = 0
    @State private var calendar = PermissionState.unknown
    @State private var templateNames: [String] = []
    @State private var mainFolder = "Mindora"
    private static let apps: [CallApp] = [.teams, .zoom, .meet, .webex, .slack, .facetime, .discord, .whatsapp, .browser]
    /// Only its sections, for a form that holds more (Settings → Permissions).
    var bare = false

    var body: some View {
        FormUnlessBare(bare: bare) {
            if parts.contains(.calls) { callsSection }
            if parts.contains(.transcription) { transcriptionSection }
            if parts.contains(.summaries) { summariesSection }
            if parts.contains(.calendar) { calendarSection }
        }
        .task { await follow() }
    }

    private var callsSection: some View {
        Section {
            Toggle("Notice when a call starts", isOn: binding(\.enabled))
            ForEach(Self.apps, id: \.self) { app in
                Picker(app == .browser ? "Calls in a browser (no calendar link)" : app.name, selection: Binding(
                    get: { detection.rules[app.id] ?? .ask },
                    set: { rule in save { $0.meetings.detection.rules[app.id] = rule } })) {
                    Text("Ask").tag(CallRule.ask)
                    Text("Record automatically").tag(CallRule.auto)
                    Text("Never").tag(CallRule.never)
                }
                .disabled(!detection.enabled)
            }
            Toggle("Record calendar meetings with a call link without asking", isOn: binding(\.autoRecordCalendarMeetings))
                .disabled(!detection.enabled)
            Toggle("Stop recording when the call ends", isOn: binding(\.autoStop))
            Toggle("Put the recording in the note, to play in Obsidian", isOn: Binding(
                get: { meetings.embedRecording }, set: { value in save { $0.meetings.embedRecording = value } }))
            Toggle("Capture shared screens as slides", isOn: Binding(
                get: { meetings.captureSlides }, set: { value in save { $0.meetings.captureSlides = value } }))
        } header: {
            Text("Calls")
        } footer: {
            Text("Mindora notices a call when a call app (or a browser, for Meet) starts using the microphone. Recording without asking is off by default, because some places require everyone's consent.")
                .foregroundStyle(.secondary)
        }
    }

    private var transcriptionSection: some View {
        Section {
            Picker("Language", selection: Binding(get: { meetings.language }, set: { value in save { $0.meetings.language = value } })) {
                Text("English").tag("en")
                Text("Hindi").tag("hi")
                Text("Gujarati (preview)").tag("gu")
                Text("Automatic (English, Hindi, Gujarati and 118 more)").tag("auto")
            }
            if meetings.language != "en" {
                Picker("Write as", selection: Binding(get: { meetings.script }, set: { value in save { $0.meetings.script = value } })) {
                    Text("Roman letters (Hinglish, Gujlish)").tag(MindoraConfig.TranscriptScript.roman)
                    Text("Devanagari or Gujarati script").tag(MindoraConfig.TranscriptScript.native)
                }
            }
            Picker("Transcribe", selection: Binding(get: { meetings.transcription }, set: { value in save { $0.meetings.transcription = value } })) {
                Text("Live, with captions").tag(MindoraConfig.TranscriptionTiming.live)
                Text("After the call").tag(MindoraConfig.TranscriptionTiming.afterCall)
            }
            Toggle("Remove the call's sound from your microphone", isOn: Binding(
                get: { meetings.cancelEcho }, set: { value in save { $0.meetings.cancelEcho = value } }))
            Toggle("Clean mic with voice processing (experimental, lowers call volume)", isOn: Binding(
                get: { meetings.voiceProcessing }, set: { value in save { $0.meetings.voiceProcessing = value } }))
            VStack(alignment: .leading, spacing: 4) {
                Text("Custom words")
                TextEditor(text: $wordsText)
                    .font(.body.monospaced())
                    .frame(minHeight: 70)
                    .scrollContentBackground(.hidden)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.background.secondary))
                    .onChange(of: wordsText) { _, text in
                        let words = Self.words(in: text)
                        // Any edit replaces the save waiting, even one back to what's saved (review
                        // fix: an undone edit was saved a second later and came back).
                        wordsSave?.cancel()
                        wordsSave = nil
                        guard words != meetings.customWords else { return }
                        // Saved once typing pauses (Q4): every keystroke rebuilt the speech
                        // recognizers, under the lock captions and dictation need.
                        wordsSaveID += 1
                        let id = wordsSaveID
                        wordsSave = Task {
                            try? await Task.sleep(for: .seconds(1))
                            guard !Task.isCancelled else { return }
                            _ = try? await settings.config.update { $0.meetings.customWords = words }
                            // Only this save's own slot (review fix): a newer edit's save stays.
                            if wordsSaveID == id { wordsSave = nil }
                        }
                    }
            }
        } header: {
            Text("Transcription")
        } footer: {
            Text("English uses Parakeet; Hindi, Gujarati and Automatic use Nemotron, which downloads once (about 600 MB). Roman letters: your local model rewrites each finished line as you'd type it, with English words in English; captions show the original script while someone is speaking, and the transcript never leaves this Mac. Custom words, one per line, help with names, products and acronyms; \"Mindora: Mind ora\" also lists how it's often misheard. After the call means less work while you talk: the saved audio is transcribed once you stop. Removing the call's sound helps when you take calls without headphones: an on-device model (downloaded once, about 20 MB) takes the other side's voices out of your microphone before it's transcribed and saved. Clean mic uses macOS's voice processing instead: a cleaner microphone track, but it turns the call down while you record, and it replaces echo removal. A change applies from the next recording.")
                .foregroundStyle(.secondary)
        }
    }

    private var summariesSection: some View {
        Section {
            Picker("Template", selection: Binding(get: { meetings.template }, set: { value in save { $0.meetings.template = value } })) {
                Text("Automatic, from the meeting's title").tag("auto")
                ForEach(templateNames, id: \.self) { Text($0).tag($0) }
                if meetings.template != "auto", !templateNames.contains(meetings.template) {
                    Text("\(meetings.template) (not found)").tag(meetings.template)
                }
            }
        } header: {
            Text("Summaries")
        } footer: {
            Text("Templates shape the summary: General, 1:1, Standup, Client call, Interview and Lecture are built in. Add your own as Markdown files in your vault's \(mainFolder)/Templates/Meeting/ folder; one with a built-in's name replaces it. What you type under My notes during a call stays word for word, and the summary adds the details under each line.")
                .foregroundStyle(.secondary)
        }
    }

    private var calendarSection: some View {
        Section {
            LabeledContent("Calendar") {
                switch calendar {
                case .granted: Text("Connected").foregroundStyle(.secondary)
                case .notDetermined: Button("Connect…") { Task { calendar = await settings.permissions.request(.calendar) } }
                default: Button("Open Settings") { if let url = URL(string: PermissionKind.calendar.settingsURL) { NSWorkspace.shared.open(url) } }
                }
            }
        } footer: {
            Text(PermissionKind.calendar.reason).foregroundStyle(.secondary)
        }
    }

    private func follow() async {
        calendar = settings.permissions.state(.calendar)
        var first = true
        var templatesVault: MindoraConfig.Vault?
        for await config in await settings.config.changes() {
            detection = config.meetings.detection
            meetings = config.meetings
            // Read off the main thread, and only when the vault setting changes (Q4: every config
            // change, from any window, listed and read the template files here).
            if config.vault != templatesVault {
                templatesVault = config.vault
                let vault = config.vault
                templateNames = await Task.detached(priority: .utility) { MeetingService.templates(Vault(vault)).map(\.name) }.value
            }
            mainFolder = config.vault.mainFolder
            // The draft follows a change made elsewhere (another window, MCP), unless you're mid-edit.
            if first || (wordsSave == nil && Self.words(in: wordsText) != config.meetings.customWords) {
                wordsText = config.meetings.customWords.joined(separator: "\n")
                first = false
            }
        }
    }

    private func binding(_ path: any WritableKeyPath<MindoraConfig.Detection, Bool> & Sendable) -> Binding<Bool> {
        Binding(get: { detection[keyPath: path] }, set: { value in save { $0.meetings.detection[keyPath: path] = value } })
    }

    private func save(_ change: @escaping @Sendable (inout MindoraConfig) -> Void) {
        Task { try? await settings.config.update(change) }
    }

    /// One word per line, trimmed, blank lines left out.
    static func words(in text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}


/// A grouped form, or only its sections when `bare` (inside another form).
struct FormUnlessBare<Content: View>: View {
    let bare: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if bare {
            content()
        } else {
            Form { content() }.formStyle(.grouped)
        }
    }
}

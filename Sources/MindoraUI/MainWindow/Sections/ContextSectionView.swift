import AppKit
import MindoraCore
import SwiftUI

/// Context (C1): what Mindora may use and do, app by app, in one place. It replaces the Vault
/// section, which is one of its tabs.
/// - Apps: one row per app, with its autocomplete, call and dictation rules (D4).
/// - Websites: the websites autocomplete runs on or never does, and the built-in categories.
/// - Sources: what autocomplete may read (the conversation above a box, private windows) and the
///   permissions the meeting and screen sources need.
/// - Knowledge: the agent's index of notes, meetings and documents, and its memory (M4.3, M4.4).
/// - Vault: the vault, its main folder and conventions, and what Mindora keeps there.
struct ContextSectionView: View {
    let services: MainWindowServices
    @SceneStorage("context.tab") private var tab = Tab.apps

    enum Tab: String, CaseIterable, Identifiable {
        case apps, websites, sources, knowledge, vault
        var id: Self { self }
        var title: String {
            switch self {
            case .apps: "Apps"
            case .websites: "Websites"
            case .sources: "Sources"
            case .knowledge: "Knowledge"
            case .vault: "Vault"
            }
        }
    }

    var body: some View {
        SectionPage(.context, tabs: AnyView(ToolbarTabs("Context tab", selection: $tab, options: Tab.allCases) { $0.title })) {
            Group {
                switch tab {
                case .apps: ContextAppsTab(config: services.config)
                case .websites:
                    if let autocomplete = services.autocomplete {
                        AutocompleteAppSettingsPane(settings: autocomplete, showsApps: false)
                    } else {
                        Text("Autocomplete isn't running.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .sources: ContextSourcesTab(config: services.config, permissions: services.permissions)
                case .knowledge:
                    if let features = services.agentFeatures {
                        ContextKnowledgeTab(config: services.config, features: features)
                    } else {
                        Text("The knowledge index isn't running.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .vault: VaultSettingsView(model: services.vault, trailing: AnyView(VaultInventorySection(model: services.vault)))
                }
            }
            .id(tab)
        }
        // A link from Settings may ask for a tab (D2 review).
        .onAppear { if let asked = SectionTabRequest.take(.context, as: Tab.self) { tab = asked } }
    }
}

/// Context → Sources: what autocomplete may read, and the permissions the other sources need.
struct ContextSourcesTab: View {
    let config: ConfigStore
    let permissions: any PermissionProvider
    @State private var autocomplete = MindoraConfig.Autocomplete()
    @State private var calendar = PermissionState.unknown
    @State private var screen = PermissionState.unknown

    @State private var vaultPath: String?

    var body: some View {
        Form {
            // Where Mindora reads from, at a glance (UI4): green ready, amber needs you.
            Section {
                sourceRow("Vault", vaultPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "Not chosen: choose one in the Vault tab", vaultPath != nil)
                sourceRow("Calendar", calendar == .granted ? "Connected" : "Needs access", calendar == .granted) {
                    if calendar == .denied { openPane(.calendar) } else { Task { calendar = await permissions.request(.calendar) } }
                }
                sourceRow("Shared screens", screen == .granted ? "Slides from the call window only" : "Needs screen recording access", screen == .granted) {
                    if screen == .denied { openPane(.screenRecording) } else { Task { screen = await permissions.request(.screenRecording) } }
                }
                sourceRow("Private windows", autocomplete.privateWindows ? "Read" : "Never read", true)
            } header: {
                Text("Sources")
            } footer: {
                Text("Mindora never changes text you wrote; a section you edit keeps your version.").foregroundStyle(Brand.success)
            }
            Section {
                Toggle(isOn: binding(\.conversationContext)) {
                    Text("The conversation above a text box")
                    Text("Chat messages above a reply box help suggest the reply. Read on a pause, kept in memory only.")
                }
                Toggle(isOn: binding(\.privateWindows)) {
                    Text("Private browsing windows")
                    Text("Safari Private, Chrome and Dia Incognito, Edge InPrivate. Off: nothing in them is read, suggested or learned from.")
                }
            } header: {
                Text("Autocomplete may read")
            }

            Section {
                status("Calendar", calendar, detail: "Matches a call to its meeting, for the note's title and attendees.")
                status("Screen recording", screen, detail: "Shared screens become slides; autocomplete reads text above a box only when nothing else can.")
            } header: {
                Text("Meetings and screen")
            } footer: {
                Text("Change permissions in System Settings → Privacy & Security.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            for await settings in await config.changes() {
                autocomplete = settings.autocomplete
                vaultPath = settings.vault.path
            }
        }
        .task {
            calendar = permissions.state(.calendar)
            screen = permissions.state(.screenRecording)
        }
    }

    /// After a refusal macOS won't ask again: the exact Privacy pane instead (review fix).
    private func openPane(_ kind: PermissionKind) {
        if let url = URL(string: kind.settingsURL) { NSWorkspace.shared.open(url) }
    }

    private func sourceRow(_ title: String, _ detail: String, _ ready: Bool, allow: (() -> Void)? = nil) -> some View {
        HStack(spacing: 10) {
            StatusDot(on: true, color: ready ? Brand.success : Brand.needsApproval)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !ready, let allow { Button("Allow…", action: allow) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(detail)")
    }

    private func status(_ title: String, _ state: PermissionState, detail: String) -> some View {
        LabeledContent {
            Text(state == .granted ? "Allowed" : state == .denied ? "Not allowed" : "Not asked yet").foregroundStyle(.secondary)
        } label: {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func binding<Value: Sendable>(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Value>) -> Binding<Value> {
        autocompleteBinding($autocomplete, path, config: config)
    }
}

/// Context → Knowledge: what the agent's index holds and the memory it keeps (M4.3, M4.4).
struct ContextKnowledgeTab: View {
    let config: ConfigStore
    let features: AgentFeatures
    @State private var status: KnowledgeStatus?
    @State private var facts: [MemoryFact] = []
    @State private var review = 0
    @State private var enabled = true
    @State private var vault: Vault?

    var body: some View {
        Form {
            Section {
                Toggle("Keep the index up to date", isOn: Binding(get: { enabled }, set: { value in
                    enabled = value
                    Task { try? await config.update { $0.knowledge.enabled = value } }
                }))
                if let status {
                    LabeledContent("Holds") {
                        Text("\(status.counts.notes) notes · \(status.counts.meetings) meetings · \(status.counts.documents) documents")
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Searchable by meaning") {
                        Text("\(status.counts.embedded) of \(status.counts.chunks) passages" + (status.model.map { " · \($0)" } ?? ""))
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Last scan") {
                        HStack(spacing: 8) {
                            if status.scanning { ProgressView().controlSize(.small) }
                            Text(status.scanning ? "Scanning…" : status.lastScan?.formatted(date: .abbreviated, time: .shortened) ?? "Not yet")
                                .foregroundStyle(.secondary)
                            Button("Scan now") {
                                Task {
                                    await features.reindex()
                                    await load()
                                }
                            }
                            .disabled(status.scanning || !enabled)
                        }
                    }
                    if let problem = status.problem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Brand.needsApproval)
                    }
                }
            } header: {
                Text("Knowledge index")
            } footer: {
                Text("Your notes in the agent's scope, meeting transcripts and documents you add, searched with citations. Embeddings come from a local model only; nothing leaves this Mac. `mindora search` uses it too.")
                    .foregroundStyle(.secondary)
            }

            Section {
                if facts.isEmpty {
                    Text("Nothing remembered yet.").foregroundStyle(.secondary)
                }
                ForEach(facts.prefix(30), id: \.path) { fact in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fact.text).fixedSize(horizontal: false, vertical: true)
                        Text([fact.from.map { "from \($0)" }, fact.confidence.map { "confidence \(Int($0 * 100))%" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Waiting for your review") {
                    HStack(spacing: 8) {
                        Text("\(review)").foregroundStyle(.secondary)
                        Button("Open in Obsidian") { open("Memory/Review.md") }.disabled(vault == nil)
                    }
                }
                Button("Open your profile") { open("Memory/Profile.md") }.disabled(vault == nil)
            } header: {
                Text("Memory")
            } footer: {
                Text("Facts the agent keeps in your vault's Memory folder, each with where it came from. Sensitive facts, ones from someone else's text and meetings' suggestions wait in Review.md: tick a line to keep it.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        .task {
            for await now in await config.changes() {
                enabled = now.knowledge.enabled
                vault = Vault(now.vault)
            }
        }
    }

    private func load() async {
        async let status = features.knowledge()
        async let facts = features.memoryFacts()
        async let review = features.reviewCount()
        self.status = await status
        self.facts = await facts
        self.review = await review
    }

    /// A note in the vault's main folder, in Obsidian.
    private func open(_ path: String) {
        guard let vault, let file = vault.url(for: "\(vault.mainFolder)/\(path)"), let url = ObsidianLink.open(file) else { return }
        NSWorkspace.shared.open(url)
    }
}

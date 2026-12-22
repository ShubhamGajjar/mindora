import AppKit
import Foundation
import MindoraCore
import SwiftUI

// MARK: - Personalization (M3.4)

/// Autocomplete → Personalization: the typing history, word choice, notes about you, and the vault.
struct AutocompletePersonalizationPane: View {
    let settings: AutocompleteSettings
    @State private var autocomplete = MindoraConfig.Autocomplete()
    @State private var vaultPath: String?
    @State private var draft = ""
    @State private var draftLoaded = false
    @State private var saveDraft: Task<Void, Never>?
    @State private var showingHistory = false
    @State private var confirmingDeleteAll = false
    @State private var historySummary: (apps: Int, entries: Int)?
    /// What word choice has learned: distinct words, and pairs seen often enough to nudge.
    @State private var learned: (words: Int, pairs: Int)?

    static let retentionChoices = [7, 30, 90, 365]
    static let entryChoices = [100, 500, 2_000]

    var body: some View {
        Form {
            historySection
            wordChoiceSection
            instructionsSection
            vaultSection
        }
        .formStyle(.grouped)
        .task {
            for await config in await settings.config.changes() {
                autocomplete = config.autocomplete
                vaultPath = config.vault.path
                if !draftLoaded {
                    draft = config.autocomplete.personalization.instructions
                    draftLoaded = true
                }
            }
        }
        .task { await refreshSummary() }
        .sheet(isPresented: $showingHistory, onDismiss: { Task { await refreshSummary() } }) {
            if let history = settings.history {
                TypingHistoryView(history: history, config: settings.config)
            }
        }
        .confirmationDialog("Delete your whole typing history?", isPresented: $confirmingDeleteAll) {
            Button("Delete All", role: .destructive) {
                Task {
                    try? await settings.history?.deleteAll()
                    await refreshSummary()
                }
            }
        } message: {
            Text("Every app's entries are deleted and the key that locked them is thrown away. This can't be undone.")
        }
    }

    // MARK: Typing history

    private var historySection: some View {
        Section {
            Toggle("Remember what I write", isOn: binding(\.personalization.record))
            Toggle("Even when I don't take a suggestion", isOn: binding(\.personalization.recordWithoutAccept))
                .disabled(!autocomplete.personalization.record)
            Picker("Keep entries for", selection: binding(\.personalization.retentionDays)) {
                ForEach(Self.choices(Self.retentionChoices, current: autocomplete.personalization.retentionDays), id: \.self) { days in
                    Text(Self.daysLabel(days)).tag(days)
                }
            }
            Picker("Most entries per app", selection: binding(\.personalization.maxEntriesPerApp)) {
                ForEach(Self.choices(Self.entryChoices, current: autocomplete.personalization.maxEntriesPerApp), id: \.self) { count in
                    Text(count.formatted()).tag(count)
                }
            }
            HStack {
                if let historySummary {
                    Text(historySummary.entries == 0 ? "Nothing recorded yet" : "\(historySummary.entries.formatted()) entries from \(historySummary.apps) apps")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Show Typing History…") { showingHistory = true }
                    .adaptiveGlassButton()
                    .disabled(settings.history == nil)
                Button("Delete All…", role: .destructive) { confirmingDeleteAll = true }
                    .adaptiveGlassButton()
                    .disabled((historySummary?.entries ?? 0) == 0)
            }
        } header: {
            Text("Typing history")
        } footer: {
            Text("""
                When this is on, Mindora keeps what you write in fields where suggestions appear (up to the last 2,000 characters, saved when you pause or leave the field), so suggestions sound like you. Never passwords, password managers, banking apps, or apps you turn off in the history window. \
                It's encrypted with a key in your Keychain and never leaves this Mac. When "Even when I don't take a suggestion" is off, only fields where you took one are kept.
                """)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Word choice

    private var wordChoiceSection: some View {
        Section {
            LabeledContent("Personalize word choice") {
                HStack(spacing: 10) {
                    Text("Off").font(.caption).foregroundStyle(.secondary)
                    Slider(value: binding(\.personalization.wordChoice), in: 0...1, step: 0.25)
                        .frame(width: 180)
                        .accessibilityValue(WordChoice.label(autocomplete.personalization.wordChoice))
                    Text("Max").font(.caption).foregroundStyle(.secondary)
                    Text(WordChoice.label(autocomplete.personalization.wordChoice))
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }
            }
            // What it has to go on (the user asked to see it, 2026-12-20).
            if let learned {
                LabeledContent("Learned") {
                    Text(Self.learnedLabel(learned, entries: historySummary?.entries ?? 0)).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Word choice")
        } footer: {
            Text("Leans suggestions toward words and phrases you use often, learned from your typing history and the suggestions you take. It's a gentle nudge, never a rewrite; Off leaves suggestions exactly as they were.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: About you

    private var wordCount: Int { draft.split(whereSeparator: \.isWhitespace).count }

    private var instructionsSection: some View {
        Section {
            TextEditor(text: $draft)
                .font(.body)
                .frame(minHeight: 90, maxHeight: 160)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Palette.cardBorder))
                .accessibilityLabel("Notes about you")
                .onChange(of: draft) { _, text in save(text) }
            HStack {
                Text("\(wordCount) of \(WriterPreamble.wordLimit) words")
                    .font(.caption)
                    .foregroundStyle(wordCount > WriterPreamble.wordLimit ? Brand.needsApproval : Palette.secondaryText)
                    .monospacedDigit()
                Spacer()
                Button("Reset to Default") { draft = "" }
                    .adaptiveGlassButton()
                    .disabled(draft.isEmpty)
            }
        } header: {
            Text("About you")
        } footer: {
            Text("Your name, what you do, and how you like to sound, for example \"I'm Sam, a product manager. I write short, friendly emails.\" The model reads this before each suggestion. Empty by default; it stays on this Mac.")
                .foregroundStyle(.secondary)
        }
    }

    private func save(_ text: String) {
        saveDraft?.cancel()
        let config = settings.config
        let limited = String(text.prefix(MindoraConfig.Autocomplete.Personalization.instructionsLimit))
        saveDraft = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            _ = try? await config.update { $0.autocomplete.personalization.instructions = limited }
        }
    }

    // MARK: Vault

    private var vaultSection: some View {
        Section {
            Toggle("Learn from my vault writing", isOn: binding(\.personalization.learnFromVault))
                .disabled(vaultPath == nil)
        } header: {
            Text("Your notes")
        } footer: {
            Text(vaultPath == nil
                ? "Choose your vault in Vault first."
                : "Reads your own notes in your vault on this Mac to learn the words you use. Mindora's meeting notes aren't included. Nothing is copied or stored, and it's off by default.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Helpers

    private func binding<Value: Sendable>(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Value>) -> Binding<Value> {
        autocompleteBinding($autocomplete, path, config: settings.config)
    }

    private func refreshSummary() async {
        guard let history = settings.history, let apps = try? await history.apps() else { return }
        historySummary = (apps.count, apps.reduce(0) { $0 + $1.entries })
        learned = await history.wordCounts.learned
    }

    /// "From 88 entries: 4,210 words, 1,032 word pairs you repeat".
    static func learnedLabel(_ learned: (words: Int, pairs: Int), entries: Int) -> String {
        guard learned.words > 0 else { return "Nothing yet: turn on the typing history, or learn from your notes" }
        let source = entries > 0 ? "From \(entries.formatted()) \(entries == 1 ? "entry" : "entries"): " : ""
        return source + "\(learned.words.formatted()) words, \(learned.pairs.formatted()) word \(learned.pairs == 1 ? "pair" : "pairs") you repeat"
    }

    /// The standard choices, plus the current value when it was set by hand.
    static func choices(_ standard: [Int], current: Int) -> [Int] {
        standard.contains(current) ? standard : (standard + [current]).sorted()
    }

    static func daysLabel(_ days: Int) -> String {
        switch days {
        case 7: "1 week"
        case 30: "30 days"
        case 365: "1 year"
        default: "\(days) days"
        }
    }
}

// MARK: - Typing history window

/// "Show typing history": apps with counts and dates; an app's entries, opened only while they're
/// shown. Delete an entry, an app's history, or turn recording off for an app.
struct TypingHistoryView: View {
    let history: TypingHistory
    let config: ConfigStore
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [TypingHistoryApp] = []
    @State private var selected: String?
    @State private var entries: [TypingHistoryEntry] = []
    @State private var rules: [String: MindoraConfig.Autocomplete.AppRule] = [:]
    @State private var confirmingApp: TypingHistoryApp?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Typing history").windowText(.heading)
                Spacer()
                Button("Done") { dismiss() }.adaptiveGlassButton(prominent: true).keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            HStack(spacing: 0) {
                appList.frame(width: 240)
                Divider()
                entryList.frame(maxWidth: .infinity)
            }
        }
        .frame(width: 760, height: 520)
        .background(Palette.surface)
        .task { await reload() }
        .task {
            for await config in await config.changes() { rules = config.autocomplete.apps }
        }
        .onChange(of: selected) { _, _ in Task { await loadEntries() } }
        .confirmationDialog(
            "Delete everything recorded in \(confirmingApp.map(name) ?? "this app")?", isPresented: Binding(
                get: { confirmingApp != nil }, set: { if !$0 { confirmingApp = nil } })
        ) {
            Button("Delete", role: .destructive) {
                if let app = confirmingApp {
                    Task {
                        try? await history.delete(bundleID: app.bundleID)
                        await reload()
                    }
                }
            }
        }
    }

    private var appList: some View {
        List(selection: $selected) {
            if apps.isEmpty {
                Text("Nothing recorded yet").foregroundStyle(.secondary)
            }
            ForEach(apps) { app in
                VStack(alignment: .leading, spacing: 2) {
                    Text(name(app))
                    Text("\(app.entries) \(app.entries == 1 ? "entry" : "entries") · \(app.last.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .tag(app.bundleID)
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder private var entryList: some View {
        if let bundleID = selected, let app = apps.first(where: { $0.bundleID == bundleID }) {
            VStack(spacing: 0) {
                HStack {
                    Toggle("Record in \(name(app))", isOn: recordBinding(bundleID))
                    Spacer()
                    Button("Delete App's History…", role: .destructive) { confirmingApp = app }.adaptiveGlassButton()
                }
                .padding(12)
                Divider()
                List {
                    ForEach(entries) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.updatedAt.formatted(date: .abbreviated, time: .shortened)
                                    + (entry.accepted ? " · took a suggestion" : ""))
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(entry.text ?? "This entry can't be opened any more.")
                                    .lineLimit(6)
                                    .textSelection(.enabled)
                                    .foregroundStyle(entry.text == nil ? Palette.secondaryText : Palette.text)
                            }
                            Spacer()
                            Button {
                                Task {
                                    try? await history.delete(id: entry.id)
                                    await reload()
                                }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete entry")
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        } else {
            Text(apps.isEmpty ? "When typing history is on, what you write shows here." : "Choose an app")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func name(_ app: TypingHistoryApp) -> String {
        app.appName ?? app.bundleID
    }

    /// `autocomplete.apps[bundleID].record`: off stops recording there.
    private func recordBinding(_ bundleID: String) -> Binding<Bool> {
        Binding(
            get: { rules[bundleID]?.record ?? true },
            set: { on in
                rules[bundleID, default: MindoraConfig.Autocomplete.AppRule()].record = on ? nil : false
                Task {
                    _ = try? await config.update { config in
                        var rule = config.autocomplete.apps[bundleID] ?? MindoraConfig.Autocomplete.AppRule()
                        rule.record = on ? nil : false
                        if rule == MindoraConfig.Autocomplete.AppRule() {
                            config.autocomplete.apps[bundleID] = nil
                        } else {
                            config.autocomplete.apps[bundleID] = rule
                        }
                    }
                }
            })
    }

    private func reload() async {
        apps = (try? await history.apps()) ?? []
        if selected == nil || !apps.contains(where: { $0.bundleID == selected }) { selected = apps.first?.bundleID }
        await loadEntries()
    }

    private func loadEntries() async {
        guard let asked = selected else {
            entries = []
            return
        }
        let found = (try? await history.entries(for: asked)) ?? []
        // Quick clicks: only the app still selected shows (Q2), never one app's text under another's name.
        guard selected == asked else { return }
        entries = found
    }
}

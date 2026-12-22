import AppKit
import MindoraCore
import SwiftUI
import UniformTypeIdentifiers

/// Context › Apps (D4): one row per app, with what Mindora does there. Autocomplete's app rules,
/// the call rules and dictation's styles used to be three lists of the same apps; each column
/// still writes to the setting it always did (`AppRulesTable`).
struct ContextAppsTab: View {
    let config: ConfigStore
    @State private var settings = MindoraConfig()
    @State private var selection: AppRuleRow.ID?
    @State private var search = ""

    private var rows: [AppRuleRow] {
        AppRulesTable.rows(settings, isApp: Self.isInstalled)
            .filter { search.isEmpty || Self.name($0).localizedCaseInsensitiveContains(search) }
            .sorted { Self.name($0).localizedCaseInsensitiveCompare(Self.name($1)) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "lock.fill").foregroundStyle(Brand.success).accessibilityHidden(true)
                Text("Password fields and private browsing windows are never read, whatever this table says.")
                    .windowText(.meta).foregroundStyle(Palette.text)
                Spacer()
                Toggle("Notice when a call starts", isOn: Binding(
                    get: { settings.meetings.detection.enabled },
                    set: { value in save { $0.meetings.detection.enabled = value } }))
                .toggleStyle(.switch).controlSize(.small)
            }
            Table(rows, selection: $selection) {
                TableColumn("App") { row in
                    HStack(spacing: 8) {
                        Self.icon(row).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
                        Text(Self.name(row)).lineLimit(1)
                    }
                }
                .width(min: 150, ideal: 200)
                TableColumn("Suggest") { row in
                    if row.isCallOnly {
                        Text("·").foregroundStyle(.secondary)
                    } else if row.locked {
                        // A password manager or a bank: never, and not a choice (D4 review).
                        Label("Never", systemImage: "lock.fill").foregroundStyle(.secondary)
                            .help("Autocomplete never runs in password managers or banking apps")
                    } else {
                        Picker("Suggest in \(Self.name(row))", selection: edit(row, \.suggest)) {
                            Text("Default").tag(AppRuleRow.Suggest.default)
                            Text("On").tag(AppRuleRow.Suggest.on)
                            Text("Off").tag(AppRuleRow.Suggest.off)
                        }
                        .labelsHidden()
                    }
                }
                .width(min: 80, ideal: 90)
                TableColumn("Card") { row in
                    if !row.isCallOnly {
                        Toggle("Always the card in \(Self.name(row))", isOn: edit(row, \.card)).labelsHidden()
                    }
                }
                .width(44)
                TableColumn("Remember typing") { row in
                    if !row.isCallOnly {
                        Picker("Remember typing in \(Self.name(row))", selection: edit(row, \.remember)) {
                            Text("Default").tag(Bool?.none)
                            Text("Yes").tag(Bool?.some(true))
                            Text("No").tag(Bool?.some(false))
                        }
                        .labelsHidden()
                    }
                }
                .width(min: 80, ideal: 90)
                TableColumn("When a call starts") { row in
                    if row.callApp != nil {
                        Picker("When a call starts in \(Self.name(row))", selection: edit(row, \.call)) {
                            Text("Ask").tag(CallRule?.some(.ask))
                            Text("Record automatically").tag(CallRule?.some(.auto))
                            Text("Never").tag(CallRule?.some(.never))
                        }
                        .labelsHidden()
                        .disabled(!settings.meetings.detection.enabled)
                    } else {
                        Text("·").foregroundStyle(.secondary)
                    }
                }
                .width(min: 120, ideal: 150)
                TableColumn("Dictation style") { row in
                    if !row.isCallOnly {
                        Picker("Dictation style in \(Self.name(row))", selection: edit(row, \.style)) {
                            Text("Default").tag(DictationStyle?.none)
                            ForEach(DictationStyle.allCases, id: \.self) { Text($0.label).tag(DictationStyle?.some($0)) }
                        }
                        .labelsHidden()
                    }
                }
                .width(min: 90, ideal: 110)
            }
            .frame(minHeight: 260)
            HStack(spacing: 8) {
                Button { addApp() } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add an app")
                Button { resetSelected() } label: { Image(systemName: "minus") }
                    .accessibilityLabel("Return the selected app to Mindora's defaults")
                    .disabled(selection == nil)
                Text("+ adds an app; − returns the selected one to Mindora's defaults. Terminals, password managers and banking apps are off by default (see Websites).")
                    .windowText(.meta).foregroundStyle(Palette.secondaryText)
                Spacer()
                TextField("Find an app", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 180)
            }
        }
        .padding(20)
        .task {
            for await config in await config.changes() { settings = config }
        }
    }

    // MARK: Editing

    /// A binding to one column of a row: setting it writes the whole row back through the table.
    private func edit<Value>(_ row: AppRuleRow, _ path: WritableKeyPath<AppRuleRow, Value>) -> Binding<Value> where Value: Sendable {
        Binding(
            get: { row[keyPath: path] },
            set: { value in
                var changed = row
                changed[keyPath: path] = value
                save { AppRulesTable.apply(changed, to: &$0) }
            })
    }

    private func save(_ change: @escaping @Sendable (inout MindoraConfig) -> Void) {
        change(&settings)
        Task { _ = try? await config.update(change) }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url, let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        // A new app is added with autocomplete off, as the old never-list did; one already in the
        // table is only selected, never changed (D4 review).
        let existing = AppRulesTable.rows(settings, isApp: Self.isInstalled).first { $0.id.lowercased() == bundleID.lowercased() }
        if existing == nil {
            save { $0.autocomplete.apps[bundleID] = .init(enabled: false) }
        }
        selection = existing?.id ?? bundleID
    }

    private func resetSelected() {
        guard let id = selection else { return }
        save { AppRulesTable.reset(id, in: &$0) }
        selection = nil
    }

    // MARK: Names and icons

    /// Whether a bundle ID names an app on this Mac (LaunchServices).
    static func isInstalled(_ bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    static func name(_ row: AppRuleRow) -> String {
        switch row.id {
        case "call:meet": return "Google Meet, in a browser"
        case "call:browser": return "Calls in a browser"
        default: return AutocompleteAppSettingsPane.appName(row.id)
        }
    }

    static func icon(_ row: AppRuleRow) -> Image {
        if !row.isCallOnly, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: row.id) {
            return Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
        }
        return Image(systemName: "globe")
    }
}

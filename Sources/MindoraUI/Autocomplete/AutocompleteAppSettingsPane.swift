import AppKit
import MindoraCore
import SwiftUI
import UniformTypeIdentifiers

/// App settings (M3.9): your rules per app and per website, on top of the built-in ones. Each rule
/// can turn completions on or off there and stop your writing being recorded. Built-in
/// categories (terminals, code editors, password managers, banking, remote desktop) are off unless
/// an app's own rule turns it on; password fields are never read.
struct AutocompleteAppSettingsPane: View {
    let settings: AutocompleteSettings
    /// False in Context › Websites: apps have their own table there (D4).
    var showsApps = true
    @State private var autocomplete = MindoraConfig.Autocomplete()
    @State private var search = ""
    @State private var newSite = ""
    @State private var recentSites: [String] = []

    /// A rule's on/off choice, with Default for "follow the built-in rules".
    enum Choice: String, CaseIterable, Identifiable {
        case `default`, on, off
        var id: Self { self }
        var title: String {
            switch self {
            case .default: "Default"
            case .on: "On"
            case .off: "Off"
            }
        }
        init(_ enabled: Bool?) { self = enabled.map { $0 ? .on : .off } ?? .default }
        var enabled: Bool? { self == .default ? nil : self == .on }
    }

    var body: some View {
        Form {
            if showsApps { appsSection }
            sitesAndBuiltIn
        }
        .formStyle(.grouped)
        .task {
            for await config in await settings.config.changes() { autocomplete = config.autocomplete }
        }
        .task { recentSites = await settings.controller.recentSites() }
    }

    private var appsSection: some View {
            Section {
                ForEach(filteredApps, id: \.self) { bundleID in appRow(bundleID) }
                if filteredApps.isEmpty {
                    Text(search.isEmpty ? "No app rules yet: autocomplete runs everywhere except the built-in categories below." : "No app matches.")
                        .foregroundStyle(.secondary)
                }
                Button("Add App…", action: addApp)
            } header: {
                HStack {
                    Text("Apps")
                    Spacer()
                    TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                }
            } footer: {
                Text("On and Off beat the built-in categories; Default follows them. Record off keeps that app out of your typing history.")
                    .foregroundStyle(.secondary)
            }

    }

    @ViewBuilder private var sitesAndBuiltIn: some View {
            Section {
                ForEach(filteredSites, id: \.self) { domain in siteRow(domain) }
                if filteredSites.isEmpty {
                    Text(search.isEmpty ? "No website rules yet." : "No website matches.").foregroundStyle(.secondary)
                }
                HStack {
                    TextField("example.com", text: $newSite).textFieldStyle(.roundedBorder).onSubmit { addSite(newSite) }
                    Button("Add Website") { addSite(newSite) }
                        .disabled(MindoraConfig.Autocomplete.SiteRule.domain(newSite) == nil)
                    if !suggestedSites.isEmpty {
                        Menu("Recent") {
                            ForEach(suggestedSites, id: \.self) { site in Button(site) { addSite(site) } }
                        }
                        .fixedSize()
                    }
                }
            } header: {
                Text("Websites")
            } footer: {
                Text("A website covers its subdomains, and its rule beats the browser's. Banking and password sites are never recorded, whatever you choose.")
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(builtInCategories, id: \.name) { category in
                    LabeledContent {
                        Text("Off").foregroundStyle(.secondary)
                    } label: {
                        Text(category.name)
                        Text(category.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                LabeledContent {
                    Text(autocomplete.privateWindows ? "On" : "Off").foregroundStyle(.secondary)
                } label: {
                    Text("Private browsing windows")
                    Text("Change it in General → Context.").font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Built in")
            } footer: {
                Text("Turn one app on above to use autocomplete there anyway. Password fields are never read. An app's typing history can be deleted in Personalization → Show Typing History.")
                    .foregroundStyle(.secondary)
            }
    }

    // MARK: Rows

    private func appRow(_ bundleID: String) -> some View {
        let rule = autocomplete.apps[bundleID] ?? .init()
        return HStack(spacing: 10) {
            Image(nsImage: Self.icon(for: bundleID)).resizable().frame(width: 22, height: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(Self.appName(bundleID))
                Text(bundleID).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Autocomplete in \(Self.appName(bundleID))", selection: Binding(
                get: { Choice(rule.enabled) },
                set: { choice in updateApp(bundleID) { $0.enabled = choice.enabled } })
            ) {
                ForEach(Choice.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 110)
            Toggle("Record", isOn: Binding(get: { rule.record ?? true }, set: { value in updateApp(bundleID) { $0.record = value ? nil : false } }))
                .toggleStyle(.checkbox)
            Button(role: .destructive) { removeApp(bundleID) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove the rule for \(Self.appName(bundleID))")
        }
    }

    private func siteRow(_ domain: String) -> some View {
        let rule = autocomplete.sites[domain] ?? .init()
        return HStack(spacing: 10) {
            Image(systemName: "globe").frame(width: 22).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(domain)
            Spacer()
            Picker("Autocomplete on \(domain)", selection: Binding(
                get: { Choice(rule.enabled) },
                set: { choice in updateSite(domain) { $0.enabled = choice.enabled } })
            ) {
                ForEach(Choice.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .frame(width: 110)
            Toggle("Record", isOn: Binding(get: { rule.record ?? true }, set: { value in updateSite(domain) { $0.record = value ? nil : false } }))
                .toggleStyle(.checkbox)
            Button(role: .destructive) { removeSite(domain) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove the rule for \(domain)")
        }
    }

    // MARK: Lists

    private var filteredApps: [String] {
        let query = search.lowercased()
        return autocomplete.apps.keys
            .filter { query.isEmpty || $0.lowercased().contains(query) || Self.appName($0).lowercased().contains(query) }
            .sorted { Self.appName($0).localizedCaseInsensitiveCompare(Self.appName($1)) == .orderedAscending }
    }

    private var filteredSites: [String] {
        let query = search.lowercased()
        return autocomplete.sites.keys.filter { query.isEmpty || $0.contains(query) }.sorted()
    }

    private var suggestedSites: [String] { recentSites.filter { autocomplete.sites[$0] == nil } }

    private var builtInCategories: [(name: String, detail: String)] {
        AppAdapter.builtIn.compactMap { adapter in
            guard adapter.denyCategory != nil else { return nil }
            let what = adapter.bundleIDs.isEmpty ? "\(adapter.hosts.count) websites" : "\(adapter.bundleIDs.count) apps"
            return (adapter.name, what)
        }
    }

    // MARK: Changes

    /// Changes one app's rule; a rule left with nothing in it is removed.
    private func updateApp(_ bundleID: String, _ change: @escaping @Sendable (inout MindoraConfig.Autocomplete.AppRule) -> Void) {
        var rule = autocomplete.apps[bundleID] ?? .init()
        change(&rule)
        autocomplete.apps[bundleID] = rule
        Task { _ = try? await settings.config.update { config in
            var saved = config.autocomplete.apps[bundleID] ?? .init()
            change(&saved)
            config.autocomplete.apps[bundleID] = saved
        } }
    }

    private func removeApp(_ bundleID: String) {
        autocomplete.apps[bundleID] = nil
        Task { _ = try? await settings.config.update { $0.autocomplete.apps[bundleID] = nil } }
    }

    private func updateSite(_ domain: String, _ change: @escaping @Sendable (inout MindoraConfig.Autocomplete.SiteRule) -> Void) {
        var rule = autocomplete.sites[domain] ?? .init()
        change(&rule)
        autocomplete.sites[domain] = rule
        Task { _ = try? await settings.config.update { config in
            var saved = config.autocomplete.sites[domain] ?? .init()
            change(&saved)
            config.autocomplete.sites[domain] = saved
        } }
    }

    private func removeSite(_ domain: String) {
        autocomplete.sites[domain] = nil
        Task { _ = try? await settings.config.update { $0.autocomplete.sites[domain] = nil } }
    }

    /// An app picked from Applications, added turned off (the usual reason to add one).
    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url, let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        if autocomplete.apps[bundleID] == nil { updateApp(bundleID) { $0.enabled = false } }
    }

    /// A website added turned off.
    private func addSite(_ text: String) {
        guard let domain = MindoraConfig.Autocomplete.SiteRule.domain(text) else { return }
        newSite = ""
        if autocomplete.sites[domain] == nil { updateSite(domain) { $0.enabled = false } }
    }

    // MARK: Apps on this Mac

    static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    static func icon(for bundleID: String) -> NSImage {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}

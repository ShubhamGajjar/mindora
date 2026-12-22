import AppKit
import Foundation
import MindoraCore
import Observation

/// The folder chooser for the vault, used by the menu and Settings.
enum VaultPicker {
    /// Asks for the vault's root folder; nil when cancelled.
    static func choose(mainFolder: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use This Vault"
        panel.message = "Choose your Obsidian vault's folder. Mindora writes only inside \(mainFolder) there."
        NSApplication.shared.activate()
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

/// Settings → Vault (M0.4): which vault, the main folder, what's wrong, and the vault's conventions.
@Observable
public final class VaultSettingsModel {
    public private(set) var vault = MindoraConfig.Vault()
    public private(set) var status: VaultStatus?
    public private(set) var isChecking = false
    /// The main folder as typed, saved on Return.
    public var mainFolderDraft = ""
    public var problem: String?

    private let configStore: ConfigStore

    public init(config: ConfigStore) {
        configStore = config
    }

    /// Follows the config while the window is open, checking the vault again when it changes.
    public func watch() async {
        for await config in await configStore.changes() where config.vault != vault || status == nil {
            vault = config.vault
            mainFolderDraft = config.vault.mainFolder
            await refresh()
        }
    }

    /// Checks the vault off the main actor: it reads folders and `.obsidian` settings.
    public func refresh() async {
        isChecking = true
        let vault = vault
        status = await Task.detached { VaultStatus.check(vault) }.value
        isChecking = false
    }

    public func chooseVault() {
        guard let path = VaultPicker.choose(mainFolder: vault.mainFolder) else { return }
        save { $0.vault.path = path }
    }

    /// Switches to the vault that holds the chosen folder.
    public func useEnclosingVault() {
        guard let enclosing = status?.enclosingVault else { return }
        save { $0.vault.path = enclosing }
    }

    /// Saves the main folder when it's a plain folder path inside the vault.
    public func saveMainFolder() {
        guard let folder = Vault.cleanFolder(mainFolderDraft) else {
            problem = "The main folder has to be a folder inside the vault, like Mindora or Areas/Mindora."
            mainFolderDraft = vault.mainFolder
            return
        }
        mainFolderDraft = folder
        guard folder != vault.mainFolder else { return }
        save { $0.vault.mainFolder = folder }
    }

    public func openInObsidian() {
        guard let root = Vault(vault)?.root, let url = ObsidianLink.openVault(root) else { return }
        NSWorkspace.shared.open(url)
    }

    public func showInFinder() {
        guard let vault = Vault(vault) else { return }
        let folder = FileManager.default.fileExists(atPath: vault.mainFolderURL.path) ? vault.mainFolderURL : vault.root
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    private func save(_ change: @escaping @Sendable (inout MindoraConfig) -> Void) {
        Task {
            do {
                try await configStore.update(change)
            } catch {
                problem = "Settings couldn't be saved, so nothing changed: \(error)"
            }
        }
    }

    // MARK: - Descriptions

    public var linksDescription: String? {
        guard let conventions = status?.conventions else { return nil }
        let style = conventions.linkStyle == .wikilink ? "Wikilinks" : "Markdown links"
        let path = switch conventions.linkPath {
        case .shortest: "shortest path"
        case .relative: "relative path"
        case .absolute: "full path"
        }
        return "\(style), \(path)"
    }

    public var attachmentsDescription: String? {
        guard let setting = status?.conventions?.attachmentFolder else { return nil }
        switch setting {
        case "/", "": return "Vault root"
        case "./", ".": return "Next to each note"
        default:
            return setting.hasPrefix("./") ? "\(setting.dropFirst(2)) folder next to each note" : setting
        }
    }

    public var dailyNotesDescription: String? {
        guard let daily = status?.conventions?.dailyNotes else { return nil }
        guard daily.enabled else { return "Off" }
        let folder = daily.folder.isEmpty ? "vault root" : daily.folder
        return "\(folder), named \(daily.format) (\(daily.source))"
    }

    public var pluginsDescription: String? {
        guard let conventions = status?.conventions else { return nil }
        let found = [
            conventions.hasTasks ? "Tasks" : nil, conventions.hasDataview ? "Dataview" : nil,
            conventions.hasTemplater ? "Templater" : nil, conventions.hasBases ? "Bases" : nil,
        ].compactMap { $0 }
        return found.isEmpty ? "None that Mindora uses yet" : found.joined(separator: ", ")
    }
}

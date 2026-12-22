import MindoraCore
import SwiftUI

/// What Mindora keeps in the main folder. Counted again when the vault setting changes, or on Count Again.
struct VaultInventorySection: View {
    let model: VaultSettingsModel
    @State private var inventory: VaultInventory?
    @State private var counting = false

    var body: some View {
        Section {
            if let inventory, model.vault.path != nil {
                if !inventory.mainFolderExists {
                    Text("Nothing yet: Mindora creates \(model.vault.mainFolder) with the first meeting note.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(VaultInventoryRow.rows(inventory), id: \.title) { row in
                        LabeledContent(row.title) {
                            Text(row.value).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            } else if model.vault.path == nil {
                Text("Choose a vault to see what Mindora keeps there.").foregroundStyle(.secondary)
            } else {
                ProgressView("Counting…").controlSize(.small)
            }
        } header: {
            HStack {
                Text("What Mindora keeps in \(model.vault.mainFolder)")
                Spacer()
                Button("Count Again") { Task { await count() } }
                    .disabled(counting || model.vault.path == nil)
            }
        } footer: {
            Text("Counted from file names and sizes; no note is opened.")
                .foregroundStyle(.secondary)
        }
        .task(id: model.vault) { await count() }
    }

    private func count() async {
        guard let vault = Vault(model.vault) else {
            inventory = nil
            return
        }
        counting = true
        inventory = await Task.detached(priority: .utility) { VaultInventory.count(vault) }.value
        counting = false
    }
}

/// The inventory as label and value rows.
struct VaultInventoryRow: Equatable {
    var title: String
    var value: String

    static func rows(_ inventory: VaultInventory) -> [VaultInventoryRow] {
        func notes(_ count: Int) -> String { count == 1 ? "1 note" : "\(count.formatted()) notes" }
        func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count.formatted()) files" }
        return [
            VaultInventoryRow(title: "Meeting notes", value: notes(inventory.meetingNotes)),
            VaultInventoryRow(title: "People", value: notes(inventory.peopleNotes)),
            VaultInventoryRow(title: "Templates", value: notes(inventory.templates)),
            VaultInventoryRow(title: "Saved chats", value: notes(inventory.chats)),
            VaultInventoryRow(title: "Inbox", value: files(inventory.inboxFiles)),
            VaultInventoryRow(
                title: "Slides and recordings",
                value: "\(files(inventory.assetFiles)), \(inventory.assetBytes.formatted(.byteCount(style: .file)))"),
        ]
    }
}

// MARK: - Previews

private struct ContextPreview: View {
    var body: some View {
        ContextSectionView(services: PreviewModels.services()).frame(width: 760, height: 700)
    }
}

#Preview("Context") { ContextPreview() }
#Preview("Context, dark") { ContextPreview().preferredColorScheme(.dark) }
#Preview("Context, large text") { ContextPreview().dynamicTypeSize(.accessibility2) }

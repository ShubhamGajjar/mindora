import MindoraCore
import SwiftUI

/// Battery (M3.8): on battery power, suggestions only when you ask, a smaller model, or shorter
/// suggestions, each when turned on. Plugged in, nothing changes.
struct AutocompleteBatteryPane: View {
    let settings: AutocompleteSettings
    @State private var autocomplete = MindoraConfig.Autocomplete()
    @State private var installed: [InstalledCompletionModel] = []
    @State private var onBattery: Bool?

    var body: some View {
        Form {
            Section {
                LabeledContent("Now") {
                    Text(onBattery == nil ? "This Mac has no battery" : onBattery == true ? "On battery" : "On the power adapter")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(isOn: binding(\.battery.onDemandOnly)) {
                    Text("Suggest only when I ask")
                    Text("Nothing is suggested until you press the force-activate shortcut, and no model runs ahead of it.")
                }
                Toggle(isOn: binding(\.battery.smallerModel)) {
                    Text("Use a smaller model")
                    Text("Faster and lighter on the battery; switches back when you plug in.")
                }
                if autocomplete.battery.smallerModel {
                    Picker("Model on battery", selection: binding(\.battery.model)) {
                        Text("Smallest installed").tag(String?.none)
                        ForEach(installed.filter(\.plainTransformer)) { model in
                            Text("\(AutocompleteModels.displayName(model)) · \(model.bytes.formatted(.byteCount(style: .file)))").tag(Optional(model.path))
                        }
                    }
                }
                Toggle(isOn: binding(\.battery.shorter)) {
                    Text("Shorter suggestions")
                    Text("One step shorter than your length setting: a sentence becomes a few words.")
                }
            } header: {
                Text("On battery")
            } footer: {
                Text("Plugged in, autocomplete works as set in General.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            for await config in await settings.config.changes() { autocomplete = config.autocomplete }
        }
        .task {
            installed = await settings.installedModels()
            let read = settings.specs
            onBattery = await Task.detached(priority: .utility) { read().onBattery }.value
        }
    }

    private func binding<Value: Sendable>(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Value>) -> Binding<Value> {
        autocompleteBinding($autocomplete, path, config: settings.config)
    }
}

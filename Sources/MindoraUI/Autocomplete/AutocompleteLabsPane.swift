import MindoraCore
import SwiftUI

/// Labs (M3.11): experiments, each off until turned on.
struct AutocompleteLabsPane: View {
    let settings: AutocompleteSettings
    @State private var autocomplete = MindoraConfig.Autocomplete()

    var body: some View {
        Form {
            Section {
                Toggle(isOn: binding(\.labs.alternatives)) {
                    Text("Show alternatives")
                    Text("Up to three other suggestions are listed under the one shown. Press ⌥1, ⌥2 or ⌥3 to take one whole.")
                }
            } header: {
                Text("Experiments")
            } footer: {
                Text("These may change or go away. ⌥ and a number are taken only while a list shows; otherwise they type as usual. Synonyms moved to General → Actions for selected text.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            for await config in await settings.config.changes() { autocomplete = config.autocomplete }
        }
    }

    private func binding<Value: Sendable>(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Value>) -> Binding<Value> {
        autocompleteBinding($autocomplete, path, config: settings.config)
    }
}

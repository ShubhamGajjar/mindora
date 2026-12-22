import MindoraCore
import SwiftUI

/// Settings › General › Updates (U1): automatic checks and installs, the beta channel, and Check
/// for Updates… with when it last looked.
struct UpdatesSection: View {
    let model: UpdatesModel
    @State private var checks = true
    @State private var installs = true
    @State private var beta = false

    var body: some View {
        Section {
            Toggle("Check for updates automatically", isOn: $checks)
                .disabled(!model.isConfigured)
            Toggle("Download and install automatically", isOn: $installs)
                .disabled(!model.isConfigured || !checks)
            LabeledContent {
                GlassSegmented(selection: $beta, options: [false, true], accessibilityTitle: "Update channel") { $0 ? "Beta" : "Stable" }
                    .fixedSize()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Update channel")
                    Text(model.betaFootnote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!model.isConfigured)
            LabeledContent {
                Button("Check for Updates\u{2026}") { model.checkForUpdates() }
                    .disabled(!model.canCheck)
            } label: {
                Text(model.statusLine).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Updates")
        } footer: {
            Text("Updates install when Mindora next quits, never during a recording. Each one is signed, so only real Mindora releases install.")
                .foregroundStyle(.secondary)
        }
        // Bound straight to state (no hand-made Bindings; see HomeScreen), applied on change.
        .onAppear(perform: load)
        .onChange(of: checks) { _, on in if on != model.automaticallyChecks { model.setAutomaticallyChecks(on) } }
        .onChange(of: installs) { _, on in if on != model.automaticallyInstalls { model.setAutomaticallyInstalls(on) } }
        .onChange(of: beta) { _, on in if on != model.includeBeta { model.setIncludeBeta(on) } }
    }

    private func load() {
        model.refresh()
        checks = model.automaticallyChecks
        installs = model.automaticallyInstalls
        beta = model.includeBeta
    }
}

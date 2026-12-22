import ServiceManagement
import SwiftUI

/// Settings → General → Startup: launch at login and the menu bar icon.
struct StartupSection: View {
    let shell: ShellModel
    /// Read on appear (Q4): as the initial value, the status (an XPC call) was asked each time
    /// SwiftUI made this view's struct.
    @State private var loginStatus = SMAppService.Status.notRegistered
    @State private var problem: String?

    var body: some View {
        Section {
            Toggle("Launch automatically at login", isOn: Binding(get: { loginStatus == .enabled }, set: setLaunchAtLogin))
            if loginStatus == .requiresApproval {
                Button("Allow in System Settings…") { SMAppService.openSystemSettingsLoginItems() }
            }
            Toggle(isOn: Binding(get: { shell.showMenuBarIcon }, set: { shell.setShowMenuBarIcon($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Show menu bar icon")
                    Text("Quick access to Mindora, its engine status and Quit.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Startup")
        } footer: {
            Text("With the menu bar icon hidden, open Mindora from Applications or Spotlight to get back to this window.")
                .foregroundStyle(.secondary)
        }
        .onAppear { loginStatus = SMAppService.mainApp.status }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            problem = nil
        } catch {
            problem = "Couldn't change it: \(error.localizedDescription)"
        }
        loginStatus = SMAppService.mainApp.status
    }
}

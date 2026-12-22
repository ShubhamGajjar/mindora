import AppKit
import MindoraCore
import SwiftUI

/// "Notch shows on" / "Pill shows on": every screen, the one you're working on, or one display.
/// A saved display that isn't connected stays listed, marked, so the choice isn't lost.
struct ShellScreensPicker: View {
    let shell: ShellModel
    /// `.notch` or `.pill`: which of the two choices this edits.
    let placement: NotchPlacement

    var body: some View {
        let names = NSScreen.screens.map(\.localizedName)
        let current = shell.screens(for: placement)
        Picker(placement == .pill ? "Pill shows on" : "Notch shows on", selection: Binding(
            get: { current }, set: { shell.setScreens($0, for: placement) }
        )) {
            Text("All screens").tag(ShellScreens.all)
            Text("The screen you're working on").tag(ShellScreens.active)
            Divider()
            ForEach(Array(Set(names)).sorted(), id: \.self) { Text($0).tag(ShellScreens.named($0)) }
            if case .named(let saved) = current, !names.contains(saved) {
                Text("\(saved) (not connected)").tag(current)
            }
        }
    }
}

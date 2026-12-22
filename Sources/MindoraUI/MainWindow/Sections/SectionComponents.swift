import AppKit
import SwiftUI

/// A shell command to copy: monospaced, selectable, with a Copy button.
struct CommandRow: View {
    let command: String
    var label = "Command"
    @State private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(command)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
            .accessibilityLabel(copied ? "Copied" : "Copy \(label.lowercased())")
            .help("Copy to the clipboard")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(label): \(command)")
    }
}

/// Green when something is up, grey when it isn't. Colour is never the only signal: the row's
/// text says the same.
struct StatusDot: View {
    let on: Bool
    var color: Color = .green

    var body: some View {
        Circle()
            .fill(on ? color : Color.secondary.opacity(0.5))
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

/// "Coming soon", as a small capsule.
struct ComingSoonBadge: View {
    var body: some View {
        Text("Coming soon")
            .windowText(.chip)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .foregroundStyle(Palette.secondaryText)
            .background(Palette.chip, in: Capsule())
    }
}

/// What the assistant can do today: chat in the terminal.
struct AssistantTodayNote: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Works today in the terminal", systemImage: "terminal")
                .windowText(.label)
                .foregroundStyle(Palette.text)
            Text("Chat with your local models, with streaming replies and saved chats, from the `mindora` command. It talks to this app over its socket.")
                .windowText(.body)
                .foregroundStyle(Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            CommandRow(command: "mindora", label: "Terminal command")
        }
        .padding(18)
        .frame(maxWidth: 440, alignment: .leading)
        .windowCard()
    }
}

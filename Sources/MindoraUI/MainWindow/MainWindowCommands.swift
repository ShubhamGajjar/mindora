import AppKit
import SwiftUI

/// Menu commands for the main window: ⌘1–⌘9 for the sections (View menu), ⌘F to search
/// meetings (Edit menu), ⌘R to start or stop recording (a Meeting menu), and About.
/// The menus show while the main window is open, when Mindora is a regular app.
public struct MainWindowCommands: Commands {
    private let model: MainWindowModel
    @Environment(\.openWindow) private var openWindow

    /// Check for Updates… after About (U1); nil hides it.
    var updates: UpdatesModel?

    public init(model: MainWindowModel, updates: UpdatesModel? = nil) {
        self.model = model
        self.updates = updates
    }

    public var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Mindora") { openWindow(id: AboutView.windowID) }
            if let updates {
                Button("Check for Updates\u{2026}") { updates.checkForUpdates() }
                    .disabled(!updates.isConfigured)
            }
        }
        // One Settings (UI2): ⌘, opens the main window's Settings section; there's no second window.
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                model.section = .settings
                showWindow()
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(after: .sidebar) {
            Divider()
            ForEach(SidebarSection.allCases) { section in
                if let number = section.number {
                    Button(section.title) {
                        model.section = section
                        showWindow()
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                } else {
                    Button(section.title) {
                        model.section = section
                        showWindow()
                    }
                }
            }
        }
        CommandGroup(after: .textEditing) {
            Button("Find Meetings") {
                showWindow()
                model.focusSearch()
            }
            .keyboardShortcut("f", modifiers: .command)
        }
        // The first-launch intro again (REL1), silent while a meeting records so it never hears it.
        CommandGroup(replacing: .help) {
            Button("Replay Introduction") {
                IntroController.shared.play(sound: !model.meetings.isRecording)
            }
            // Setup again (B16): it starts from your settings, so stepping through changes nothing
            // you don't change.
            Button("Show Welcome\u{2026}") {
                openWindow(id: OnboardingView.windowID)
                NSApplication.shared.activate()
            }
        }
        CommandMenu("Meeting") {
            Button(model.meetings.isRecording ? "Stop Recording" : "Start Recording") {
                showWindow()
                model.toggleRecording()
            }
            .keyboardShortcut("r", modifiers: .command)
        }
    }

    private func showWindow() {
        openWindow(id: MainWindowView.windowID)
    }
}

extension View {
    /// Makes Mindora a regular app (Dock icon, menu bar) while this view's window is open, and a
    /// menu-bar-only accessory again when it closes. AppKit: SwiftUI has no activation-policy API,
    /// and Mindora is an LSUIElement app so it starts as an accessory.
    func activatesAppWhileOpen() -> some View {
        modifier(RegularWhileOpen())
    }
}

private struct RegularWhileOpen: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear {
                NSApplication.shared.setActivationPolicy(.regular)
                NSApplication.shared.activate()
            }
            .onDisappear {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
    }
}

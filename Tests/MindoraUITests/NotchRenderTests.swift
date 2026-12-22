import AppKit
import Foundation
import MindoraCore
import SwiftUI
import Testing
@testable import MindoraUI

/// Renders each notch scene to a PNG, to compare with the design (the reference's six states).
/// Runs only with `MINDORA_RENDER_DIR` set: `MINDORA_RENDER_DIR=/tmp/notch swift test --filter NotchRenderTests`.
@MainActor
@Suite struct NotchRenderTests {
    static let folder = ProcessInfo.processInfo.environment["MINDORA_RENDER_DIR"].map { URL(fileURLWithPath: $0) }

    func state(_ configure: (NotchState) -> Void) -> NotchState {
        let state = NotchState()
        state.notchWidth = 185
        state.notchHeight = 32
        state.isReal = true
        configure(state)
        return state
    }

    func render(_ name: String, _ state: NotchState) throws {
        guard let folder = Self.folder else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A purple wash like the design's wallpaper, with a menu-bar strip, so the black reads.
        let view = ZStack(alignment: .top) {
            LinearGradient(colors: [Color(red: 0.55, green: 0.62, blue: 0.95), Color(red: 0.78, green: 0.62, blue: 0.95)], startPoint: .leading, endPoint: .trailing)
            Rectangle().fill(.white.opacity(0.25)).frame(height: 32)
            NotchView(state: state).frame(width: 640, height: 240)
        }
        .frame(width: 640, height: 240)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
            let png = bitmap.representation(using: .png, properties: [:])
        else { throw MCPToolError("render failed") }
        try png.write(to: folder.appending(path: "\(name).png"))
    }

    @Test func rendersEachScene() throws {
        // 1 · Meeting detected.
        try render("1-meeting-detected", state { state in
            var stack = ActivityStack()
            stack.set(Activity(
                id: "call.1", kind: .approval, title: "Teams call detected", detail: "Weekly sync · 4 people", symbol: "phone.fill",
                actions: [ActivityAction(id: "dismiss", title: "Not now"), ActivityAction(id: "record", title: "Record", isPrimary: true)],
                badge: "Teams"))
            state.stack = stack
        })
        // 3 · Dictation.
        let hud = DictationHUDModel.preview(.listening(DictationLive(
            kind: .dictate, text: "Review", level: 0.5, since: .now, language: "Hinglish", hint: "Right ⌥ to stop · Esc to cancel")))
        try render("3-dictation", state { $0.dictation = hud })
        // 6 · Quick notice.
        try render("6-notice", state { $0.notice = ShellNotice(title: "Slide 3", detail: "Captured") })
        // Ears while recording (captions off).
        try render("ears-recording", state { state in
            var stack = ActivityStack()
            stack.set(Activity(
                id: "meeting", kind: .recording, title: "Recording", started: Date().addingTimeInterval(-1458), symbol: "record.circle.fill",
                badge: "Teams"))
            state.stack = stack
            state.captions = false
        })
    }
}

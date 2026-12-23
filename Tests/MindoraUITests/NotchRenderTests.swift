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
        // Through a hosting view, never shown: ImageRenderer leaves out the notch's blur and all on it.
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 240)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw MCPToolError("render failed") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw MCPToolError("render failed") }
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
        // Autocomplete's suggestions (M3.14).
        for (name, display) in [
            ("suggestion", GallerySamples.suggestionDisplay), ("suggestion-spelling", GallerySamples.spellingDisplay),
            ("suggestion-long", SuggestionDisplay(
                text: " revised deck by Friday, along with the numbers from last week's review and a short summary of what the design team asked us to change", caret: nil, fieldFrame: nil, placement: .mirror)),
        ] {
            let model = NotchSuggestionModel()
            model.canShow = { true }
            #expect(model.take(display))
            try render(name, state { state in
                state.suggestion = model
                if name == "suggestion-long" {
                    state.stack.set(Activity(
                        id: "meeting", kind: .recording, title: "Recording", started: Date().addingTimeInterval(-1458), symbol: "record.circle.fill",
                        badge: "Teams"))
                }
            })
        }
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

    static func save(_ view: some View, size: CGSize, _ name: String) async throws {
        guard let folder else { return }
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        try await Task.sleep(for: .milliseconds(400))
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "\(name).png"))
    }

    /// Autocomplete's place row (M3.14), on each page.
    @Test func rendersThePlaceRow() async throws {
        guard let folder = Self.folder else { return }
        for pill in [false, true] {
            let store = try ConfigStore(url: folder.appending(path: "place-\(UUID().uuidString).json"))
            let form = Form { Section("Autocomplete") { SuggestionPlaceRow(config: store, pill: pill) } }.formStyle(.grouped)
            try await Self.save(form, size: CGSize(width: 640, height: 210), "place-\(pill ? "pill" : "notch")")
        }
    }

    /// The pill's suggestion island (M3.14): closed behind the camera, open, long, and while recording.
    @Test func rendersTheIsland() async throws {
        guard Self.folder != nil else { return }
        let notch = CGSize(width: 185, height: 32), hole = CGSize(width: 40, height: 28)
        let short = " revised deck by Friday", long = short + ", along with the numbers from last week's review"
        for (name, text, open, recording, camera) in [
            ("closed", short, false, false, notch), ("notch", short, true, false, notch), ("hole", short, true, false, hole),
            ("long", long, true, true, notch), ("none", short, true, false, nil),
        ] as [(String, String, Bool, Bool, CGSize?)] {
            let model = NotchSuggestionModel()
            model.canShow = { true }
            _ = model.take(SuggestionDisplay(text: text, caret: nil, fieldFrame: nil, placement: .mirror, lead: "Thanks for the notes, I'll send the"))
            let state = SuggestionIslandState()
            state.suggestion = model
            state.open = open
            state.camera = camera
            state.menuBarHeight = 32
            if recording {
                state.recording = Activity(id: "meeting", kind: .recording, title: "Recording", started: Date().addingTimeInterval(-1458), symbol: "record.circle.fill")
            }
            let desk = ZStack(alignment: .top) {
                LinearGradient(colors: [Color(red: 0.3, green: 0.4, blue: 0.66), Color(red: 0.6, green: 0.45, blue: 0.7)], startPoint: .top, endPoint: .bottomTrailing)
                Rectangle().fill(.black.opacity(0.18)).frame(height: 32)
                SuggestionIslandView(state: state).frame(width: SuggestionIslandView.panelSize.width, height: SuggestionIslandView.panelSize.height)
                if camera == notch {
                    UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10).fill(.black).frame(width: 185, height: 32)
                } else if camera == hole {
                    // The camera's hole, ringed so the picture shows where it is.
                    Circle().fill(.black).overlay(Circle().strokeBorder(.white.opacity(0.3))).frame(width: 16, height: 16).padding(.top, 10)
                }
            }
            .frame(width: 640, height: 190, alignment: .top)
            try await Self.save(desk, size: CGSize(width: 640, height: 190), "island-\(name)")
        }
    }
}

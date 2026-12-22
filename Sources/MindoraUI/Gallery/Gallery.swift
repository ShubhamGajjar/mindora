import AppKit
import MindoraCore
import SwiftUI

/// D10: the real notch, hub, pill, dictation, overlay and mark views on sample data, each driven
/// through its states, for the design canvas's pictures. macOS can't capture the real panels
/// (hidden from screen capture on purpose), so the harness shows these in ordinary windows and
/// records them. Sample data only: nothing of the person's meetings, vault, calendar or screen.
@MainActor
public struct GalleryScene {
    public let name: String
    /// The window's content size, in points.
    public let size: CGSize
    public let view: AnyView
    /// Plays the scene's states in real time while it's recorded; returns when it's done.
    public let play: @MainActor () async -> Void
}

@MainActor
public enum Gallery {
    /// Every scene, built on throwaway state in a temporary folder.
    public static func scenes() async throws -> [GalleryScene] {
        let samples = try await GallerySamples.make()
        return [
            notchTour(samples), notchRecording(samples), callPrompt(samples), dictation(samples), notices(samples), pill(samples),
            marks(), suggestions(), selectionToolbar(),
        ]
    }

    /// The main window on sample meetings and throwaway services, for its snapshots: every section
    /// shows sample data, nothing personal.
    public static func mainWindow(recording: Bool = false) -> (view: AnyView, model: MainWindowModel) {
        let model = PreviewModels.window(recording: recording)
        return (AnyView(MainWindowView(model: model, services: PreviewModels.services())), model)
    }

    // MARK: Notch scenes

    /// Closed → the hub on Home → Meeting → Shelf → closed.
    static func notchTour(_ samples: GallerySamples) -> GalleryScene {
        let state = samples.notch()
        let hub = samples.hub
        return GalleryScene(name: "notch-tour", size: deskSize, view: AnyView(GalleryDesk { NotchView(state: state) })) {
            await pause(1.2)
            open(state, hub)
            await pause(3)
            hub.tab = .meeting
            await pause(2.4)
            hub.tab = .shelf
            await pause(2.4)
            hub.tab = .home
            await pause(1.6)
            close(state, hub)
            await pause(1.4)
        }
    }

    /// The recording's timer in the ears, then the Meeting tab with live lines and Ask.
    static func notchRecording(_ samples: GallerySamples) -> GalleryScene {
        let state = samples.notch()
        let hub = samples.hub
        let since = Date().addingTimeInterval(-754)
        return GalleryScene(name: "notch-recording", size: deskSize, view: AnyView(GalleryDesk { NotchView(state: state) })) {
            hub.meetings.showSampleRecording(since: since, transcript: [])
            state.stack.set(GallerySamples.recordingActivity(since: since))
            await pause(2.6)
            open(state, hub)
            hub.tab = .meeting
            for count in 1...GallerySamples.transcript.count {
                hub.meetings.showSampleRecording(since: since, transcript: Array(GallerySamples.transcript.prefix(count)))
                await pause(1.4)
            }
            await pause(1.2)
            close(state, hub)
            await pause(1.6)
        }
    }

    /// A call detected: the prompt in the ears, with Record and Not now.
    static func callPrompt(_ samples: GallerySamples) -> GalleryScene {
        let state = samples.notch(hub: false)
        return GalleryScene(name: "notch-call-prompt", size: deskSize, view: AnyView(GalleryDesk { NotchView(state: state) })) {
            NotchController.expandedSize = NotchController.activitySize
            await pause(1)
            withAnimation(NotchView.morph) { state.stack.set(GallerySamples.callActivity) }
            await pause(4)
            withAnimation(NotchView.morph) { state.stack.remove("call.sample") }
            await pause(1.2)
        }
    }

    /// Dictation: an English sentence typed into Slack, then shorter ones in Spanish, Hindi and
    /// Hinglish, each with its language in the badge.
    static func dictation(_ samples: GallerySamples) -> GalleryScene {
        let state = samples.notch(hub: false)
        let hud = DictationHUDModel()
        let passes: [(language: String, text: String, app: String, perWord: Int)] = [
            ("English", "Let's move the review to Thursday afternoon, I'll update the invite.", "Slack", 3),
            ("Spanish", "Movemos la revisión al jueves por la tarde.", "Mail", 2),
            ("Hindi", "समीक्षा गुरुवार दोपहर को करते हैं।", "Notes", 2),
            ("Hinglish", "Review Thursday afternoon pe karte hain.", "WhatsApp", 2),
        ]
        return GalleryScene(name: "notch-dictation", size: deskSize, view: AnyView(GalleryDesk { NotchView(state: state) })) {
            NotchController.expandedSize = NotchController.activitySize
            await pause(0.8)
            withAnimation(NotchView.morph) { state.dictation = hud }
            for (number, pass) in passes.enumerated() {
                let start = Date()
                let words = pass.text.split(separator: " ").map(String.init)
                let steps = words.count * pass.perWord + 4
                for step in 0..<steps {
                    let shown = words.prefix(min(words.count, step / pass.perWord)).joined(separator: " ")
                    let level = 0.25 + 0.6 * abs(sin(Double(step) * 0.55)) * (step % 7 == 0 ? 0.3 : 1)
                    hud.show(.listening(DictationLive(
                        kind: .dictate, text: shown, level: level, since: start, language: pass.language, hint: "Right ⌥ to stop · Esc to cancel")))
                    await pause(0.12)
                }
                hud.show(.typed(text: pass.text, app: pass.app))
                await pause(number == 0 ? 1.8 : 1.1)
            }
            withAnimation(NotchView.morph) { state.dictation = nil }
            await pause(1.2)
        }
    }

    /// Notices at the notch: charging, then a volume level replacing macOS's own overlay.
    static func notices(_ samples: GallerySamples) -> GalleryScene {
        let state = samples.notch(hub: false)
        return GalleryScene(name: "notch-notices", size: deskSize, view: AnyView(GalleryDesk { NotchView(state: state) })) {
            NotchController.expandedSize = NotchController.activitySize
            await pause(0.8)
            withAnimation(NotchView.morph) { state.notice = ShellNotice(title: "Charging", detail: "64%", symbol: "bolt.fill") }
            await pause(2.2)
            withAnimation(NotchView.morph) { state.notice = nil }
            await pause(0.8)
            for step in 0..<16 {
                let level = 0.35 + Double(step) * 0.04
                withAnimation(.easeOut(duration: 0.1)) {
                    state.notice = ShellNotice(title: "Volume", detail: "", symbol: "speaker.wave.2.fill", level: min(level, 1))
                }
                await pause(0.12)
            }
            await pause(1.2)
            withAnimation(NotchView.morph) { state.notice = nil }
            await pause(1)
        }
    }

    /// The pill, for Macs without a notch: an activity in it, then dictation.
    static func pill(_ samples: GallerySamples) -> GalleryScene {
        let state = samples.notch(hub: false)
        state.pill = true
        let hud = DictationHUDModel()
        let since = Date().addingTimeInterval(-322)
        return GalleryScene(
            name: "pill", size: CGSize(width: 560, height: 220),
            view: AnyView(GalleryDesk(size: CGSize(width: 560, height: 220), pill: true) { PillView(state: state) })
        ) {
            await pause(0.8)
            withAnimation(NotchView.morph) { state.stack.set(GallerySamples.recordingActivity(since: since)) }
            await pause(2.6)
            withAnimation(NotchView.morph) {
                state.dictation = hud
                hud.show(.listening(DictationLive(kind: .dictate, text: "Let's lock the Q1 roadmap", level: 0.5, since: .now, language: "English", hint: "")))
            }
            await pause(2.4)
            withAnimation(NotchView.morph) { state.dictation = nil }
            await pause(1.4)
        }
    }

    // MARK: Brand and autocomplete

    /// The mark's states side by side, animating.
    static func marks() -> GalleryScene {
        GalleryScene(name: "mark-states", size: CGSize(width: 760, height: 260), view: AnyView(GalleryMarkSheet())) { await pause(6) }
    }

    /// The suggestion card: its keys, then a spelling fix.
    static func suggestions() -> GalleryScene {
        let model = GalleryCardModel()
        return GalleryScene(name: "autocomplete-card", size: CGSize(width: 640, height: 260), view: AnyView(GalleryCardStage(model: model))) {
            await pause(2.6)
            model.display = GallerySamples.spellingDisplay
            await pause(2.6)
            model.display = GallerySamples.suggestionDisplay
            await pause(0.6)
        }
    }

    /// The selection toolbar: a word's synonyms; a sentence's rewrites, Casual working, its answer.
    static func selectionToolbar() -> GalleryScene {
        let model = GalleryToolbarModel()
        return GalleryScene(name: "selection-toolbar", size: CGSize(width: 680, height: 320), view: AnyView(GalleryToolbarStage(model: model))) {
            await pause(2.4)
            model.selection = .sentence
            model.display = GallerySamples.toolbar(.sentence, state: .ready)
            await pause(1.8)
            model.display = GallerySamples.toolbar(.sentence, state: .working(.casual))
            await pause(1.6)
            model.display = GallerySamples.toolbar(.sentence, state: .result(.casual, "Hey, can we push the review to Thursday afternoon?"))
            await pause(2.8)
        }
    }

    // MARK: Helpers

    static func open(_ state: NotchState, _ hub: HubModel) {
        // The size the controller gives a notch with a hub (the gallery has no controller).
        NotchController.expandedSize = NotchController.hubSize
        withAnimation(NotchView.morph) { state.expanded = true }
        hub.opened()
    }

    static func close(_ state: NotchState, _ hub: HubModel) {
        withAnimation(NotchView.morph) { state.expanded = false }
        hub.closed()
    }

    /// The desk's size, around the notch and its open hub.
    /// A recording harness may make it larger (the product video uses a 16:9 desk); the notch and hub keep their size.
    public static var deskSize = CGSize(width: 760, height: 340)

    static func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }
}

/// A desk behind the notch: a wallpaper and the menu bar, the notch hanging from its top.
struct GalleryDesk<Content: View>: View {
    var size = Gallery.deskSize
    var pill = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(
                colors: [Color(red: 0.16, green: 0.2, blue: 0.36), Color(red: 0.36, green: 0.26, blue: 0.45), Color(red: 0.74, green: 0.5, blue: 0.47)],
                startPoint: .top, endPoint: .bottomTrailing)
            // The menu bar.
            Rectangle().fill(.black.opacity(0.18)).frame(height: 32).frame(maxHeight: .infinity, alignment: .top)
            content()
                .frame(width: pill ? 420 : 640, height: pill ? 140 : 300, alignment: .top)
                .padding(.top, pill ? 40 : 0)
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .dark)
    }
}

/// The mark in each state, large enough to see its motion.
struct GalleryMarkSheet: View {
    @State private var level = 0.6

    var body: some View {
        HStack(spacing: 22) {
            ForEach(MindoraMarkState.allCases, id: \.self) { state in
                VStack(spacing: 10) {
                    MindoraMark(state: state, level: $level).frame(width: 64, height: 64)
                    Text(state.rawValue.capitalized).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(28)
        .frame(width: 760, height: 260)
        .background(Color(white: 0.11))
        .environment(\.colorScheme, .dark)
        .task {
            // The listening echo follows a voice-like level.
            var t = 0.0
            while !Task.isCancelled {
                level = 0.35 + 0.5 * abs(sin(t * 2.3)) * abs(sin(t * 0.7 + 1))
                t += 0.05
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}

@MainActor @Observable
final class GalleryCardModel {
    var display = GallerySamples.suggestionDisplay
}

/// A message field with the suggestion card under it, as it shows in Slack or a browser.
struct GalleryCardStage: View {
    let model: GalleryCardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GalleryField(text: "Thanks for the notes, I'll send the", selected: nil)
            SuggestionCard(display: model.display) { _ in }
                .padding(.leading, 30)
                .padding(.top, -6)
        }
        .padding(30)
        .frame(width: 640, height: 260, alignment: .topLeading)
        .background(Color(red: 0.93, green: 0.94, blue: 0.96))
        .environment(\.colorScheme, .light)
    }
}

@MainActor @Observable
final class GalleryToolbarModel {
    enum Selection { case word, sentence }
    var selection = Selection.word
    var display = GallerySamples.toolbar(.word, state: .ready)
}

/// A field with a selection and the toolbar under it.
struct GalleryToolbarStage: View {
    let model: GalleryToolbarModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GalleryField(
                text: "can we move the review to thursday afternoon", selected: model.selection == .word ? "move" : "can we move the review to thursday afternoon")
            SelectionToolbar(display: model.display) { _ in }
                .padding(.leading, 18)
                .padding(.top, -4)
        }
        .padding(30)
        .frame(width: 680, height: 320, alignment: .topLeading)
        .background(Color(white: 0.12))
        .environment(\.colorScheme, .dark)
        .animation(.snappy(duration: 0.25), value: model.display)
    }
}

/// A text field drawn with its text, a caret, and a selection.
struct GalleryField: View {
    let text: String
    let selected: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            if let selected, let range = text.range(of: selected) {
                Text(text[..<range.lowerBound])
                Text(selected).background(Color.accentColor.opacity(0.35))
                Text(text[range.upperBound...])
            } else {
                Text(text)
                Rectangle().fill(Color.accentColor).frame(width: 2, height: 18)
            }
        }
        .font(.system(size: 15))
        .padding(.horizontal, 16)
        .frame(width: 560, height: 46, alignment: .leading)
        .background(scheme == .dark ? Color(white: 0.17) : .white, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(scheme == .dark ? Color.white.opacity(0.1) : Color.black.opacity(0.08)))
    }
}

extension Gallery {
    /// Frames of the first-launch intro (REL1) at the given seconds, drawn exactly and offscreen,
    /// on a 14-inch MacBook Pro's screen with its notch.
    public static func introFrames(at times: [Double], size: CGSize = CGSize(width: 1512, height: 982), scale: CGFloat = 1) -> [CGImage] {
        let notch = CGRect(x: (size.width - 185) / 2, y: 0, width: 185, height: 32)
        return times.compactMap { time in
            let renderer = ImageRenderer(content: IntroView(time: time, size: size, notch: notch)
                .background(Color(white: 0.55)))  // A mid-grey "desktop", so the curtain's edges show.
            renderer.scale = scale
            return renderer.cgImage
        }
    }
}

extension Gallery {
    /// Setup's six steps (REL1), drawn offscreen over throwaway settings, every permission granted
    /// and sample models: a local model ready, and not.
    public static func setupFrames(dark: Bool = false) -> [(String, CGImage)] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-gallery-setup-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let config = try? ConfigStore(url: folder.appending(path: "config.json")) else { return [] }
        let shell = ShellModel(config: config)
        let models = SetupModels(
            chatReady: false, chatDetail: "", ollamaInstalled: false, speechBytes: 1_361_000_000, autocompleteModel: "Gemma 4 E2B",
            autocompleteBytes: 3_427_862_240)
        return OnboardingView.Step.allCases.compactMap { step in
            let view = OnboardingView(
                config: config, permissions: PreviewModels.PreviewPermissions(), shell: shell, version: "1.5.0 Beta 1",
                checkModels: { models }, step: step)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, dark ? .dark : .light)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            return renderer.cgImage.map { ("setup-\(step.rawValue)-\(dark ? "dark" : "light")", $0) }
        }
    }
}

extension Gallery {
    /// The disk image window's background (REL1): 660 × 400, light, with the line to follow and an
    /// arrow from where Mindora's icon sits (180, 190) to Applications (480, 190); the Read Me sits
    /// at (330, 318). `scripts/make-dmg.sh` places the icons on these spots.
    public static func diskImageBackground(version: String, scale: CGFloat) -> CGImage? {
        let renderer = ImageRenderer(content: DiskImageBackground(version: version))
        renderer.scale = scale
        return renderer.cgImage
    }
}

private struct DiskImageBackground: View {
    let version: String

    var body: some View {
        // Every part placed on the window's own grid, so nothing pushes the rest around.
        ZStack {
            LinearGradient(colors: [Color(red: 0.975, green: 0.98, blue: 0.99), Color(red: 0.93, green: 0.945, blue: 0.97)], startPoint: .top, endPoint: .bottom)
            // A faint echo of the mark behind everything.
            MindoraMarkLayer(.echoOuter)
                .fill(Brand.blue.opacity(0.05))
                .frame(width: 520, height: 520)
                .position(x: 330, y: 250)
            VStack(spacing: 6) {
                Text("Drag Mindora to Applications")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color(white: 0.12))
                Text("Then open it from Applications. The Read Me explains the first open.")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(white: 0.4))
            }
            .position(x: 330, y: 62)
            // The arrow between the two icons' spots.
            ArrowShape()
                .stroke(Brand.blue, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                .frame(width: 150, height: 26)
                .position(x: 330, y: 190)
            Text("Mindora \(version)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(white: 0.5))
                .position(x: 590, y: 384)
        }
        .frame(width: 660, height: 400)
        .clipped()
    }
}

/// A long arrow pointing right, drawn in its frame.
private struct ArrowShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        let y = rect.midY
        path.move(to: CGPoint(x: rect.minX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
        path.move(to: CGPoint(x: rect.maxX - rect.height * 0.55, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: y))
        path.addLine(to: CGPoint(x: rect.maxX - rect.height * 0.55, y: rect.maxY))
        return path
    }
}

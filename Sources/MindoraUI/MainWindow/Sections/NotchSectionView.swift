import AppKit
import MindoraCore
import SwiftUI

/// Notch (UI4, D9, B15): Notch or Pill and the on/off switch in the toolbar; a live preview of the
/// real hub in your style; Look (style and Liquid Glass, each with a swatch); then Behaviour (the
/// hub's tabs, captions, screens), what's at the notch; Show Demo sits under the preview. The camera lives
/// in the hub's Home, where it's used.
struct NotchSectionView: View {
    let services: MainWindowServices

    private var shell: ShellModel { services.shell }
    private var screens: [NotchController.ScreenInfo] { services.notch?.screenInfo ?? [] }

    var body: some View {
        SectionPage(.notch, tabs: AnyView(placementTabs)) {
            // Live activity on or off, for the notch and the pill alike (the user's ask, 2026-12-21).
            Toggle("Notch", isOn: Binding(get: { shell.setting != .off }, set: { turn($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .help(shell.setting == .off
                    ? "Off: recordings, summaries, dictation and approvals show nowhere"
                    : "On: recordings, summaries, dictation and approvals show at the \(shell.placement == .pill ? "pill" : "notch")")
                .accessibilityLabel("Show live activity")
        } content: {
            // Live activity is either at the notch or in the pill, never both: the page shows what
            // applies to the one chosen in the toolbar, plus what both share (the user's ask, 2026-12-21).
            Form {
                // The live preview of the place chosen (the notch with its hub, or the pill), then its
                // demo right under the picture (the user's ask, 2026-12-21).
                Section {
                    NotchLivePreview(shell: shell)
                        .frame(maxWidth: .infinity)
                        .listRowInsets(EdgeInsets())
                    if pillMode { pillDemoRow } else { demoRow }
                }
                lookSection
                behaviourSection
                // Where suggestions show: only here, the notch's choice and the pill's each on its
                // own page (the user's ask, 2026-12-23).
                Section("Autocomplete") { SuggestionPlaceRow(config: services.config, pill: pillMode).id(pillMode) }
                if !pillMode { shelfSection }
                // The hub's settings live on the Notch page only (the user's choice, 2026-12-21); they
                // still apply to the hub that opens from the pill.
                featuresSection
                if !pillMode {
                    mediaSection
                    CalendarChoices(calendar: services.calendar, shell: shell)
                }
            }
            .formStyle(.grouped)
        }
    }

    /// The place you'd see now: an old "Automatic" setting shows where it resolved to. While off,
    /// the place it comes back to, greyed.
    private var placementTabs: some View {
        let options = [NotchPlacement.notch, .pill]
        let shown = NotchSectionView.place(setting: shell.setting, placement: shell.placement, lastOn: lastOn)
        // Every click saves, even on the place already shown: an old Automatic setting shows Notch,
        // and clicking Notch must pin it there (D9 review). Not the section tabs' deferred control,
        // which skips a value it already holds.
        return NativeSegmented(
            titles: options.map(NotchSectionView.shortName), selected: options.firstIndex(of: shown) ?? 0, label: "Show live activity in",
            onSelect: { index in
                let place = options[index]
                lastOnSetting = place.rawValue
                if shell.setting != place { shell.setPlacement(place) }
            })
        .disabled(shell.setting == .off)
    }

    /// The pill is the place chosen (or the place it comes back to, while off): the page shows the
    /// pill's settings and hides the notch's.
    private var pillMode: Bool {
        NotchSectionView.place(setting: shell.setting, placement: shell.placement, lastOn: lastOn) == .pill
    }

    /// Where live activity came back to after Off: the last place it showed.
    @AppStorage("notch.lastOnSetting") private var lastOnSetting = NotchPlacement.notch.rawValue
    private var lastOn: NotchPlacement { NotchPlacement(rawValue: lastOnSetting).flatMap { $0 == .off ? nil : $0 } ?? .notch }

    private func turn(_ on: Bool) {
        if on {
            shell.setPlacement(lastOn)
        } else {
            lastOnSetting = shell.setting.rawValue
            shell.setPlacement(.off)
        }
    }

    /// Notch or Pill, for the toolbar's control.
    static func place(setting: NotchPlacement, placement: NotchPlacement, lastOn: NotchPlacement) -> NotchPlacement {
        switch setting {
        case .notch, .pill: setting
        case .auto: placement == .pill ? .pill : .notch
        case .off: lastOn == .pill ? .pill : .notch
        }
    }

    /// What the Liquid Glass choice does, or why it doesn't apply now.
    private var liquidGlassNote: String {
        if shell.reduceTransparency { return "Off while Reduce transparency is on" }
        return "Clear glass that bends what's behind the pill; off, a plain blur, which costs less"
    }

    // MARK: Look (B15)

    private var lookSection: some View {
        Section {
            if !pillMode {
                LabeledContent {
                    HStack(spacing: 10) {
                        NotchStyleChip(style: shell.notchStyle)
                        NativeSegmented(
                            titles: NotchStyle.allCases.map(\.displayName), selected: NotchStyle.allCases.firstIndex(of: shell.notchStyle) ?? 0,
                            label: "Notch style", onSelect: { shell.setNotchStyle(NotchStyle.allCases[$0]) })
                        .fixedSize()
                    }
                } label: {
                    Text("Style")
                    Text(Self.styleNote(shell.notchStyle)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if pillMode {
                // The pill's own look: the same three styles on its capsule (the user's ask, 2026-12-21).
                LabeledContent {
                    HStack(spacing: 10) {
                        PillStyleChip(style: shell.pillStyle)
                        NativeSegmented(
                            titles: NotchStyle.allCases.map(\.displayName), selected: NotchStyle.allCases.firstIndex(of: shell.pillStyle) ?? 0,
                            label: "Pill style", onSelect: { shell.setPillStyle(NotchStyle.allCases[$0]) })
                        .fixedSize()
                    }
                } label: {
                    Text("Style")
                    Text(Self.pillStyleNote(shell.pillStyle)).font(.caption).foregroundStyle(.secondary)
                }
                // Liquid Glass is for the pill only; the notch always draws the plain blur (2026-12-20).
                LabeledContent {
                    HStack(spacing: 10) {
                        LiquidGlassChip(liquid: shell.liquidGlass != .off && !shell.reduceTransparency)
                        NativeSegmented(
                            titles: LiquidGlassMode.allCases.map(\.displayName),
                            selected: LiquidGlassMode.allCases.firstIndex(of: shell.liquidGlass) ?? 0, label: "Liquid Glass",
                            onSelect: { shell.setLiquidGlass(LiquidGlassMode.allCases[$0]) })
                        .fixedSize()
                    }
                    .disabled(shell.reduceTransparency)
                } label: {
                    Text("Liquid Glass")
                    Text(liquidGlassNote).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Look")
        }
    }

    static func styleNote(_ style: NotchStyle) -> String {
        switch style {
        case .black: "Solid black, like the camera housing"
        case .blackToGlass: "Black at the top, fading into a blur"
        case .tinted: "A tinted blur all over, best on screens without a notch"
        }
    }

    static func pillStyleNote(_ style: NotchStyle) -> String {
        switch style {
        case .black: "A solid black pill"
        case .blackToGlass: "Black along the top, fading into glass"
        case .tinted: "Mindora blue through the glass"
        }
    }

    // MARK: Behaviour (B15)

    private var behaviourSection: some View {
        Section {
            // Which tabs the hub has (D7). Meeting shows while recording; the last tab stays on.
            if !pillMode {
                Toggle(isOn: Binding(get: { shell.hubHome }, set: { shell.setHubTabs(home: $0, shelf: shell.hubShelf) })) {
                    Text("Hub: Home")
                    Text("Now playing, today's events, the camera").font(.caption).foregroundStyle(.secondary)
                }
                .disabled(shell.hubHome && !shell.hubShelf)
                Toggle(isOn: Binding(get: { shell.hubShelf }, set: { shell.setHubTabs(home: shell.hubHome, shelf: $0) })) {
                    Text("Hub: Shelf")
                    Text("Files dropped on the notch").font(.caption).foregroundStyle(.secondary)
                }
                .disabled(shell.hubShelf && !shell.hubHome)
            }
            if pillMode {
                ShellScreensPicker(shell: shell, placement: .pill)
            } else {
                Toggle("Live captions under the notch while recording", isOn: Binding(get: { shell.captions }, set: { shell.setCaptions($0) }))
                ShellScreensPicker(shell: shell, placement: .notch)
            }
            LabeledContent("Now") {
                Text("\(NotchSectionView.placementName(shell.placement)): \(shell.reason)")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            if !pillMode, let other = shell.otherNotchApp {
                LabeledContent("Boring Notch") {
                    HStack(spacing: 6) {
                        StatusDot(on: true, color: .orange)
                        Text("Running").foregroundStyle(.secondary)
                    }
                }
                if shell.placement == .notch {
                    Label("\(other) also draws at the notch. Mindora shows above it while it has something to show; choose Pill to keep out of its way.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            LabeledContent("Displays") {
                Text(screens.isEmpty ? "None found" : screens.map { "\($0.name)\($0.hasCameraNotch ? " (camera notch)" : "")" }.joined(separator: ", "))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        } header: {
            Text("Behaviour")
        } footer: {
            Text(pillMode
                ? "Click the pill to open its hub, or press ⌃⌥M."
                : "Hover the notch to open the hub; on a display without one, hover the top centre of the screen. Hovering never takes the keyboard: click the hub or press ⌃⌥M to type in it.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Shelf

    /// What dragging a file out of the shelf does (the user's ask, 2026-12-22): Move by default.
    private var shelfSection: some View {
        Section {
            LabeledContent {
                GlassSegmented(
                    selection: Binding(get: { shell.shelfDragOut }, set: { shell.setShelfDragOut($0) }),
                    options: ShelfDragOut.allCases, accessibilityTitle: "Dragging a file out"
                ) { $0.displayName }
                .fixedSize()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Dragging a file out")
                    Text(NotchSectionView.shelfDragOutNote(shell.shelfDragOut))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!shell.hubShelf)
        } header: {
            Text("Shelf")
        } footer: {
            Text("The shelf keeps a reference to each file, never a copy: removing a file from it leaves the file where it is.")
                .foregroundStyle(.secondary)
        }
    }

    static func shelfDragOutNote(_ choice: ShelfDragOut) -> String {
        switch choice {
        case .move: "Dropped in a Finder folder, the file moves there and leaves the shelf. Apps and browsers get a copy."
        case .copy: "The original stays where it is; wherever you drop it gets a copy."
        }
    }

    static func shortName(_ placement: NotchPlacement) -> String {
        switch placement {
        case .auto: "Automatic"
        case .notch: "Notch"
        case .pill: "Pill"
        case .off: "Off"
        }
    }

    static func placementName(_ placement: NotchPlacement) -> String {
        switch placement {
        case .auto, .notch: "The notch"
        case .pill: "The pill"
        case .off: "Nowhere"
        }
    }

    // MARK: Media player (N3)

    private var mediaSection: some View {
        Section {
            ForEach(NotchFeature.mediaColors) { feature in
                Toggle(isOn: Binding(get: { shell.isOn(feature) }, set: { shell.set(feature, on: $0) })) {
                    Text(feature.title)
                    Text(feature.detail).font(.caption).foregroundStyle(.secondary)
                }
                .disabled(feature == .artVisualizer && !shell.isOn(.visualizer))
            }
        } header: {
            Text("Media player")
        } footer: {
            Text("Colours come from the album art. Grey art, or none, keeps the player white.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Demo

    /// The real hub at the notch for a few seconds, as hovering opens it (B15; moved from the
    /// toolbar and renamed at the user's ask, 2026-12-21).
    private var demoRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("See it at the notch")
                Text(demoNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button("Show Demo") { services.notch?.openHub(seconds: 8, tab: nil) }
                .disabled(services.notch == nil || shell.setting == .off || shell.placement == .pill)
        }
    }

    private var pillDemoRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("See it as the pill")
                Text(pillDemoNote)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            // Not with Live Activities on: they replace the pill, so the demo would show beside the
            // clock instead (review fix).
            Button("Show Demo") { shell.demo(seconds: 8, placement: .pill) }
                .disabled(shell.setting == .off || shell.isOn(.liveActivities))
        }
    }

    private var pillDemoNote: String {
        if shell.setting == .off { return "Turn the pill on first" }
        if shell.isOn(.liveActivities) { return "Live Activities replace the pill; turn them off to see it" }
        return "Shows a sample recording and a playing track in the pill for 8 seconds"
    }

    private var demoNote: String {
        if shell.setting == .off { return "Turn the notch on first" }
        if shell.placement == .pill { return "With the pill, click the pill to open its hub" }
        return "Opens the hub at the notch for 8 seconds"
    }

    // MARK: Features (N1)

    private var featuresSection: some View {
        Section {
            ForEach(NotchFeature.allCases.filter { feature in
                !NotchFeature.mediaColors.contains(feature) && (pillMode ? feature.onlyWithPill : !feature.onlyWithPill)
            }) { feature in
                Toggle(isOn: Binding(get: { shell.isOn(feature) }, set: { shell.set(feature, on: $0) })) {
                    Text(feature.title)
                    Text(problem(feature) ?? feature.detail).font(.caption)
                        .foregroundStyle(problem(feature) == nil ? Color.secondary : Brand.needsApproval)
                }
                .disabled(unavailable(feature))
                if feature == .visualizer, shell.isOn(.visualizer) { followSoundToggle }
            }
        } header: {
            Text(pillMode ? "Menu bar" : "At the notch")
        } footer: {
            Text(pillMode
                ? "The hub that opens from the pill follows the Notch page's settings."
                : "To follow the sound, Mindora listens only to the app that's playing, only while the hub is open, and keeps none of it: each moment becomes four levels for the bars.")
                .foregroundStyle(.secondary)
        }
    }

    /// The visualizer's bars follow the sound (N1 fix), under its switch.
    private var followSoundToggle: some View {
        let allowed = services.permissions.state(.systemAudio) == .granted
        return Toggle(isOn: Binding(get: { shell.visualizerSound }, set: { shell.setVisualizerSound($0) })) {
            Text("Bars follow the sound")
            Text(allowed
                ? "macOS shows its recording indicator while the hub is open with music playing"
                : "Needs system audio recording, which macOS asks for when you first record a call; until then the bars only move")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.leading, 20)
    }

    /// Why a feature can't work here, shown under its switch.
    private func problem(_ feature: NotchFeature) -> String? {
        let features = services.notch?.features
        switch feature {
        case .nowPlayingAnyApp:
            return shell.isOn(feature) && features?.anyAppAvailable == false ? "Not available on this Mac now; Spotify and Music still show" : nil
        case .battery:
            return features?.hasBattery == false ? "This Mac has no battery" : nil
        case .systemHUD:
            return shell.isOn(feature) ? features?.keysProblem : nil
        case .liveActivities:
            if shell.isOn(feature), let problem = features?.liveActivitiesProblem { return problem }
            return shell.isOn(feature) && shell.placement != .pill ? "Shows while live activity uses the pill; it uses the notch now" : nil
        case .visualizer, .gestures, .artVisualizer, .artTint, .artSeekBar, .cameraButton:
            return nil
        }
    }

    private func unavailable(_ feature: NotchFeature) -> Bool {
        feature == .battery && services.notch?.features?.hasBattery == false && !shell.isOn(feature)
    }
}

private struct NotchPreview: View {
    var body: some View {
        NotchSectionView(services: PreviewModels.services()).frame(width: 760, height: 700)
    }
}

#Preview("Notch") { NotchPreview() }
#Preview("Notch, dark") { NotchPreview().preferredColorScheme(.dark) }
#Preview("Notch, large text") { NotchPreview().dynamicTypeSize(.accessibility2) }

/// A drawn notch style to pick (UI4): what it looks like, not just its name.
struct NotchStyleSwatch: View {
    let style: NotchStyle
    let selected: Bool
    let pick: () -> Void

    var body: some View {
        Button(action: pick) {
            VStack(spacing: 6) {
                UnevenRoundedRectangle(bottomLeadingRadius: 14, bottomTrailingRadius: 14)
                    .fill(fill)
                    .frame(width: 96, height: 34)
                    .overlay(alignment: .bottom) {
                        Capsule().fill(.white.opacity(0.8)).frame(width: 38, height: 4).padding(.bottom, 8)
                    }
                    .padding(6)
                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? Brand.blue : Palette.cardBorder, lineWidth: selected ? 2 : 1))
                Text(style.displayName).font(.caption).foregroundStyle(selected ? Palette.selectionText : Palette.text)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Notch style: \(style.displayName)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var fill: AnyShapeStyle { style.previewFill }
}

extension NotchStyle {
    /// How a style looks drawn small, as the notch draws it (the user's report, 2026-12-19: the
    /// swatches showed Tinted as black fading to blue, and Black to glass looked like Black).
    /// Black: solid. Black to glass: black at the top, clear glass by the bottom. Tinted glass: one
    /// even Mindora-blue tint all over.
    var previewFill: AnyShapeStyle {
        switch self {
        case .black: AnyShapeStyle(Color.black)
        case .blackToGlass:
            AnyShapeStyle(LinearGradient(
                stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.3), .init(color: .black.opacity(0.28), location: 1)],
                startPoint: .top, endPoint: .bottom))
        case .tinted: AnyShapeStyle(Brand.blueFill.opacity(0.6))
        }
    }
}

/// The section's live preview (UI4): a menu bar with the notch as your choices draw it, showing a
/// sample recording, with its caption when captions are on.
struct NotchPreviewStrip: View {
    let style: NotchStyle
    let placement: NotchPlacement
    let captions: Bool

    /// The pill sits round the punch-hole camera of an OLED display (the M5 Pro's), as a notch
    /// sits round the notch's camera: the preview draws the hardware it wraps (the user's ask).
    private var punchHole: Bool { placement == .pill }
    /// The hardware notch's size, drawn to scale with the strip.
    private static let notchSize = CGSize(width: 118, height: 18)

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Brand.blue.opacity(0.35), Palette.raised], startPoint: .top, endPoint: .bottom)
            Rectangle().fill(.white.opacity(0.35)).frame(height: 18)
            if placement != .off {
                activity
            } else {
                Text("Live activity is off.").font(.caption).foregroundStyle(.secondary).padding(.top, 34)
            }
            hardware
        }
        .frame(height: 96)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            placement == .off
                ? "Preview: live activity off"
                : "Preview: a recording at the \(punchHole ? "pill, round the camera" : "notch, round the camera"), \(style.displayName)")
    }

    /// The camera: the notch's black cutout with its lens, or an OLED panel's punch hole.
    @ViewBuilder private var hardware: some View {
        if punchHole {
            Circle().fill(.black)
                .frame(width: 9, height: 9)
                .overlay(Circle().fill(Color(white: 0.16)).frame(width: 4, height: 4))
                .padding(.top, 6)
        } else {
            UnevenRoundedRectangle(bottomLeadingRadius: 8, bottomTrailingRadius: 8)
                .fill(.black)
                .frame(width: Self.notchSize.width, height: Self.notchSize.height)
                .overlay(Circle().fill(Color(white: 0.16)).frame(width: 5, height: 5).offset(y: -1))
        }
    }

    /// The live activity, its ears either side of the camera and the caption under it.
    private var activity: some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                Circle().fill(Brand.recording).frame(width: 7, height: 7)
                Text("12:41").font(.caption.monospacedDigit()).foregroundStyle(.white)
                Spacer(minLength: punchHole ? 22 : Self.notchSize.width)
                Text("Teams").font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            .frame(height: punchHole ? 21 : Self.notchSize.height)
            if captions {
                Text("Maya: Shall we lock the launch date before Friday?")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, captions ? 7 : (punchHole ? 0 : 3))
        .frame(width: punchHole ? 250 : 300)
        .background(fill, in: shape)
        .padding(.top, punchHole ? 0.5 : 0)
    }

    private var shape: AnyShape {
        if punchHole {
            captions ? AnyShape(RoundedRectangle(cornerRadius: 14, style: .continuous)) : AnyShape(Capsule())
        } else {
            AnyShape(UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16))
        }
    }

    private var fill: AnyShapeStyle { style.previewFill }
}

/// The Notch section's live preview (B15): the real notch with its hub open, or the real pill, on
/// sample data (a paused song, a sample day, a summary being written), drawn in your style and
/// Liquid Glass choice. It only shows: clicks pass over it, and nothing in it moves at rest.
struct NotchLivePreview: View {
    let shell: ShellModel
    @State private var samples: GallerySamples?
    @State private var state = NotchState()
    /// The pill's opening, replayed when the preview appears and when its look changes (the
    /// user's ask, 2026-12-21: as the notch opens).
    @State private var pillOpen = true
    @State private var replay: Task<Void, Never>?

    private static let scale: CGFloat = 0.78
    private var pill: Bool { shell.placement == .pill }
    private var desk: CGSize { pill ? CGSize(width: 560, height: 200) : Gallery.deskSize }

    var body: some View {
        Group {
            if shell.setting == .off {
                Text("Live activity is off.").foregroundStyle(.secondary).frame(height: 120)
            } else if samples != nil {
                GalleryDesk(size: desk, pill: pill) {
                    if pill {
                        PillView(state: state)
                            .scaleEffect(x: pillOpen ? 1 : 0.3, y: pillOpen ? 1 : 0.6, anchor: .top)
                            .opacity(pillOpen ? 1 : 0)
                            .blur(radius: pillOpen ? 0 : 3)
                    } else {
                        NotchView(state: state)
                    }
                }
                .frame(width: desk.width, height: desk.height)
                .scaleEffect(Self.scale)
                .frame(width: desk.width * Self.scale, height: desk.height * Self.scale)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .allowsHitTesting(false)
            } else {
                ProgressView().controlSize(.small).frame(height: Gallery.deskSize.height * Self.scale)
            }
        }
        .padding(12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview: the \(pill ? "pill" : "notch with its hub open"), on sample data")
        .task {
            guard let loaded = try? await GallerySamples.preview() else { return }
            samples = loaded
            configure(loaded)
            loaded.hub.opened()
        }
        .onDisappear {
            samples?.hub.closed()
            replay?.cancel()
        }
        .onChange(of: shell.notchStyle) { restyle() }
        .onChange(of: shell.pillStyle) {
            restyle()
            replayOpening()
        }
        .onChange(of: shell.liquidGlass) {
            restyle()
            replayOpening()
        }
        .onChange(of: shell.reduceTransparency) { restyle() }
        .onChange(of: shell.captions) { restyle() }
        .onChange(of: shell.placement) { if let samples { configure(samples) } }
    }

    private func configure(_ samples: GallerySamples) {
        let fresh = samples.notch(hub: !pill)
        if pill {
            fresh.pill = true
            // A summary being written: the mark thinks a moment, then stills; no clock ticks.
            fresh.stack.set(Activity(id: "summary.sample", kind: .summarizing, title: "Summarizing Design review", symbol: "sparkles", actions: []))
        } else {
            fresh.expanded = true
        }
        state = fresh
        restyle()
        replayOpening()
    }

    /// The pill grows in from the top, with the notch's morph (a jump with Reduce Motion).
    private func replayOpening() {
        guard pill else { return }
        replay?.cancel()
        pillOpen = false
        replay = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            withAnimation(NotchView.morph) { pillOpen = true }
        }
    }

    private func restyle() {
        state.style = shell.notchStyle
        state.pillStyle = shell.pillStyle
        state.liquidGlass = shell.liquidGlass
        state.reduceTransparency = shell.reduceTransparency
        state.captions = shell.captions
    }
}

/// The style's swatch beside its control (B15): a small notch drawn in it.
struct NotchStyleChip: View {
    let style: NotchStyle

    var body: some View {
        UnevenRoundedRectangle(bottomLeadingRadius: 7, bottomTrailingRadius: 7)
            .fill(style.previewFill)
            .frame(width: 38, height: 14)
            .padding(5)
            .background(
                LinearGradient(colors: [Brand.blue.opacity(0.55), Color(red: 0.74, green: 0.5, blue: 0.47)], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The pill style's swatch: a little pill in that style over the wallpaper gradient.
struct PillStyleChip: View {
    let style: NotchStyle

    var body: some View {
        Capsule()
            .fill(style.previewFill)
            .frame(width: 34, height: 12)
            .padding(6)
            .background(
                LinearGradient(colors: [Brand.blue.opacity(0.55), Color(red: 0.74, green: 0.5, blue: 0.47)], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Liquid Glass's swatch (B15): a little pill over stripes, bending them when glass is on, a plain
/// blur when it's off.
struct LiquidGlassChip: View {
    let liquid: Bool

    var body: some View {
        ZStack {
            HStack(spacing: 3) {
                ForEach(0..<6, id: \.self) { index in
                    Rectangle().fill(index.isMultiple(of: 2) ? Brand.blue : Color.orange).frame(width: 4)
                }
            }
            Group {
                if liquid {
                    Capsule().fill(.clear).glassEffect(.clear, in: .capsule)
                } else {
                    Capsule().fill(.ultraThinMaterial)
                }
            }
            .frame(width: 30, height: 14)
        }
        .frame(width: 48, height: 24)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// Notch › Calendar and Reminders (N3): a checkbox for every calendar, grouped by account, and for
/// every reminder list. Unticked ones don't show in the hub; call detection still reads them all.
struct CalendarChoices: View {
    let calendar: (any CalendarProvider)?
    let shell: ShellModel
    @State private var events: [CalendarInfo] = []
    @State private var lists: [CalendarInfo] = []
    @State private var loaded = false

    var body: some View {
        Section {
            if events.isEmpty {
                Text(loaded ? "No calendars yet. Mindora needs Calendar access: Settings \u{203A} Permissions." : "Loading\u{2026}")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(CalendarFilter.grouped(events), id: \.account) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(group.account).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(group.calendars) { item in row(item) }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text("Calendar")
        } footer: {
            Text("What the hub's calendar shows. Meetings are still noticed and named from every calendar.")
                .foregroundStyle(.secondary)
        }
        Section {
            if lists.isEmpty {
                if loaded, calendar?.remindersAllowed == nil {
                    Button("Show Reminders\u{2026}") {
                        Task {
                            _ = await calendar?.requestReminders()
                            await load()
                        }
                    }
                } else {
                    Text(loaded ? "No reminder lists, or Mindora isn't allowed to read Reminders." : "Loading\u{2026}")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(lists.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }) { item in row(item) }
            }
        } header: {
            Text("Reminders")
        } footer: {
            Text("Which lists' reminders show under the hub's day.").foregroundStyle(.secondary)
        }
        .task { await load() }
    }

    private func row(_ item: CalendarInfo) -> some View {
        Toggle(isOn: Binding(get: { shell.isShown(item) }, set: { shell.setShown(item, $0) })) {
            HStack(spacing: 6) {
                Circle().fill(item.color.flatMap(Color.init(hex:)) ?? .secondary).frame(width: 9, height: 9)
                Text(item.title)
            }
        }
        .toggleStyle(.checkbox)
    }

    private func load() async {
        guard let calendar else {
            loaded = true
            return
        }
        async let events = calendar.calendars(.events)
        async let lists = calendar.calendars(.reminders)
        (self.events, self.lists) = await (events, lists)
        loaded = true
    }
}


import MindoraCore
import SwiftUI

/// Home on ⌘0 (the user's ask, 2026-12-21): every feature at a glance as a card, with its switch, what
/// it's doing in one line and a link to its page; then this Mac's power and the models in memory.
/// Only switches and status: the numbers live in Statistics, each feature's settings on its page.
struct HomeScreen: View {
    let window: MainWindowModel
    let services: MainWindowServices?
    var memory: ModelMemoryActions?
    /// What the switches show and change. They bind straight to it (`$settings.…`), with no
    /// closures of ours: a hand-made Binding here crashed in Swift's main-thread check while the
    /// window laid out again (Replay Introduction, 2026-12-21). Changes are saved in `.onChange`.
    @State private var settings = MindoraConfig()
    /// The settings as last read from `config.json`: what `settings` is compared with to tell your
    /// changes from ones arriving from elsewhere.
    @State private var saved = MindoraConfig()
    /// A switch that couldn't be saved: shown as it really is, and why.
    @State private var failure: String?
    /// Where live activity comes back to after Off (the Notch page's choice, shared).
    @AppStorage("notch.lastOnSetting") private var lastOnSetting = NotchPlacement.notch.rawValue
    private var power: MotionTierModel { MotionTierModel.shared }

    var body: some View {
        SectionPage(.home) {
            EmptyView()
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    features
                    HStack(alignment: .top, spacing: 14) {
                        powerCard
                        memoryCard
                    }
                }
                .padding(24)
                .frame(maxWidth: 980)
                .frame(maxWidth: .infinity)
            }
        }
        .onChange(of: settings) { _, new in save(new) }
        .task {
            guard let config = services?.config else { return }
            for await now in await config.changes() {
                saved = now
                settings = now
            }
        }
    }

    // MARK: Features

    private var features: some View {
        VStack(alignment: .leading, spacing: 10) {
            HomeHeading("Features")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 14)], spacing: 14) {
                HomeFeatureCard(
                    symbol: "phone.fill", tint: .orange, title: "Meeting detection", status: detectionStatus,
                    isOn: $settings.meetings.detection.enabled, open: { window.section = .meetings })
                HomeFeatureCard(
                    symbol: "mic.fill", tint: .blue, title: "Dictation",
                    status: settings.dictation.enabled
                        ? "Your key types what you say, in \(settings.dictation.languageLabel)" : "Off: the dictation key does nothing",
                    isOn: $settings.dictation.enabled, open: { window.section = .dictation })
                HomeFeatureCard(
                    symbol: "character.cursor.ibeam", tint: .purple, title: "Autocomplete",
                    status: settings.autocomplete.enabled ? "Suggests as you type, in every app you haven't turned off" : "Off, except in apps you turned on",
                    isOn: $settings.autocomplete.enabled, open: { window.section = .autocomplete })
                HomeFeatureCard(
                    symbol: "waveform", tint: .teal, title: "Hey Mindora",
                    status: settings.dictation.wakeWord ? "Listening for \u{201C}Hey Mindora\u{201D}" : "Off: ask with your Ask Mindora key",
                    isOn: $settings.dictation.wakeWord, open: { window.section = .dictation })
                if let shell = services?.shell {
                    HomeFeatureCard(
                        symbol: "macbook", tint: .indigo, title: "Notch and pill",
                        status: shell.setting == .off ? "Off: recordings and summaries show nowhere" : "\(NotchSectionView.placementName(shell.placement)): \(shell.reason)",
                        isOn: Binding(get: { shell.setting != .off }, set: { on in turnLiveActivity(on, shell: shell) }), open: { window.section = .notch })
                }
                HomeFeatureCard(
                    symbol: "bubble.left.and.text.bubble.right.fill", tint: .green, title: "Assistant",
                    status: "Answers from your vault · \(window.status.routing.displayName)",
                    isOn: nil, open: { window.section = .assistant })
            }
            if let failure { Text(failure).font(.callout).foregroundStyle(.red) }
        }
    }

    private var detectionStatus: String {
        if window.meetings.recordingSince != nil { return "Recording now" }
        return settings.meetings.detection.enabled ? "Listening for Teams, Zoom, Meet and other calls" : "Off: calls aren't noticed"
    }

    /// Saves what you changed on Home: only the fields that differ from what was last read, so a
    /// change made elsewhere meanwhile isn't overwritten. A failed save puts the switches back.
    private func save(_ new: MindoraConfig) {
        guard let config = services?.config else { return }
        let old = saved
        let detection = new.meetings.detection.enabled, dictation = new.dictation.enabled
        let autocomplete = new.autocomplete.enabled, wake = new.dictation.wakeWord, mode = new.power.mode
        let changed = (
            detection: detection != old.meetings.detection.enabled, dictation: dictation != old.dictation.enabled,
            autocomplete: autocomplete != old.autocomplete.enabled, wake: wake != old.dictation.wakeWord, mode: mode != old.power.mode)
        guard changed.detection || changed.dictation || changed.autocomplete || changed.wake || changed.mode else { return }
        failure = nil
        Task {
            do {
                let now = try await config.update { c in
                    if changed.detection { c.meetings.detection.enabled = detection }
                    if changed.dictation { c.dictation.enabled = dictation }
                    if changed.autocomplete { c.autocomplete.enabled = autocomplete }
                    if changed.wake { c.dictation.wakeWord = wake }
                    if changed.mode { c.power.mode = mode }
                }
                saved = now
            } catch {
                settings = saved
                failure = "Mindora couldn't save that: \(error.localizedDescription)"
            }
        }
    }

    private func turnLiveActivity(_ on: Bool, shell: ShellModel) {
        if on {
            let place = NotchPlacement(rawValue: lastOnSetting).flatMap { $0 == .off ? nil : $0 } ?? .notch
            shell.setPlacement(place)
        } else {
            lastOnSetting = shell.setting.rawValue
            shell.setPlacement(.off)
        }
    }

    // MARK: Power

    private var powerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HomeHeading("Power")
            HomeCard {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: batterySymbol)
                            .font(.system(size: 22, weight: .regular))
                            .foregroundStyle(power.inputs.onBattery ? Palette.text : Color.green)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(power.inputs.batteryPercent.map { "\($0)%" } ?? (power.inputs.onBattery ? "On battery" : "Plugged in"))
                                .font(.title2.weight(.semibold)).monospacedDigit()
                            Text(power.inputs.onBattery ? "On battery" : "Charging or plugged in")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("Power mode", selection: $settings.power.mode) {
                            Text("Automatic").tag(PowerMode.automatic)
                            Text("High").tag(PowerMode.high)
                            Text("Low").tag(PowerMode.low)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Text(modeLine).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Text("Low Power Mode")
                        Spacer()
                        Text(power.inputs.lowPowerMode ? "On" : "Off").foregroundStyle(.secondary)
                            .help("Your Mac's own setting, in System Settings › Battery")
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Mindora now")
                        Text(savingLine).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var modeLine: String {
        switch settings.power.mode {
        case .automatic: "Follows your Mac: Low Power Mode, the battery and its charge"
        case .high: "Full power whatever your Mac's power plan, even on battery"
        case .low: "Always saves power, as in Low Power Mode"
        }
    }

    private var batterySymbol: String {
        guard power.inputs.onBattery else { return "battery.100percent.bolt" }
        switch power.inputs.batteryPercent ?? 100 {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private var savingLine: String {
        switch power.tier {
        case .full: "Full: every animation, nothing held back"
        case .balanced: "Balanced: lighter animations on battery"
        case .efficient: "Saving power: short animations, nothing that loops"
        case .reduced: "Reduce Motion: still frames and fades"
        }
    }

    // MARK: Memory

    private var memoryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HomeHeading("Memory")
            HomeCard {
                if let memory {
                    LoadedModelsPanel(actions: memory, engine: window.status.engine, inline: true) { window.section = .models }
                } else {
                    LabeledContent("Models") { Text(window.status.memoryText).foregroundStyle(.secondary) }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// A heading above a group of Home's cards.
private struct HomeHeading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.headline).foregroundStyle(Palette.secondaryText).padding(.leading, 4)
    }
}

/// Home's card: a raised rounded panel with a hairline, like the Models page's cards.
struct HomeCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.cardBorder))
    }
}

/// One feature on Home, as a card: its symbol in a tinted tile, its switch, its name and what
/// it's doing. A click anywhere but the switch opens its page.
struct HomeFeatureCard: View {
    let symbol: String
    let tint: Color
    let title: String
    let status: String
    /// Nil for a feature with no switch of its own (the Assistant).
    let isOn: Binding<Bool>?
    let open: () -> Void
    @State private var hovering = false

    private var active: Bool { isOn?.wrappedValue ?? true }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(active ? tint : Color.gray.opacity(0.55), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)
                Spacer(minLength: 8)
                if let isOn {
                    Toggle(title, isOn: isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 124, alignment: .topLeading)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(hovering ? tint.opacity(0.5) : Palette.cardBorder))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture(perform: open)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help("Open \(title)")
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Open \(title)", open)
    }
}

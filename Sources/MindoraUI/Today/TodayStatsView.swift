import AppKit
import Charts
import MindoraCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Today › Statistics (B4, BTodayStats, BStatsDetail): the whole app's numbers on one tab. One
/// range drives everything; the headline is an estimate and says so; one tile per feature opens
/// its detail. Counts only, never text, read when the tab opens: nothing polls.
@MainActor
@Observable
final class TodayStatsModel {
    /// What the tab shows: the overview, or one feature in detail.
    enum View: Hashable, CaseIterable, Identifiable {
        case overview
        case feature(StatsFeature)

        static var allCases: [View] { [.overview] + StatsFeature.allCases.map(View.feature) }
        var id: Self { self }
        var title: String {
            switch self {
            case .overview: "Overview"
            case .feature(let feature): feature.title
            }
        }
    }

    var range = StatsRange.fortnight
    var view = View.overview
    var showsTable = false
    private(set) var report: StatisticsReport?
    /// Meetings' to-dos in the range, read from their summaries: (all, done).
    private(set) var todos: (all: Int, done: Int)?
    private(set) var loading = false

    func load(services: MainWindowServices?, window: MainWindowModel, now: Date = .now) async {
        guard let store = services?.store else { return }
        loading = true
        defer { loading = false }
        let range = range
        let start = range.start(now: now)
        let resets = await Self.resets(services?.config)
        // Your own servers set up as cloud count as cloud, not local (B4 review).
        let cloudCustom = Set(
            (await services?.config.config.models.customServers ?? []).filter { $0.kind == .cloud }.map { ProviderID.custom($0.name).rawValue })
        let day = start.map { AutocompleteStatsDelta.day(of: $0) }
        async let autocomplete = (try? await store.autocompleteStats(days: range.days ?? 36_500, now: now)) ?? []
        async let counters = (try? await store.statCounters(from: day)) ?? []
        async let meetings = (try? await store.meetingTallies(since: start)) ?? []
        async let actions = (try? await store.actionTallies(since: start)) ?? []
        async let calls = (try? await store.modelCallTallies(since: start)) ?? []
        let report = StatisticsReport.build(
            range: range, now: now, autocomplete: await autocomplete, counters: await counters, meetings: await meetings,
            actions: await actions, calls: await calls, resets: resets, cloudCustomServers: cloudCustom)
        guard range == self.range else { return }  // A newer range was picked meanwhile.
        self.report = report
        todos = await Self.todos(window: window, since: max(start ?? .distantPast, resets[.meetings] ?? .distantPast))
    }

    static func resets(_ config: ConfigStore?) async -> [StatsFeature: Date] {
        guard let config else { return [:] }
        var resets: [StatsFeature: Date] = [:]
        for (key, date) in await config.config.statisticsResets {
            if let feature = StatsFeature(rawValue: key) { resets[feature] = date }
        }
        return resets
    }

    /// The to-dos in the range's meetings, from their summaries (at most the newest 200 meetings).
    static func todos(window: MainWindowModel, since: Date) async -> (all: Int, done: Int)? {
        let meetings = await window.meetings.recentMeetings(limit: 200).filter { $0.start >= since }
        var all = 0, done = 0
        for meeting in meetings {
            guard let detail = try? await window.meetings.store.meeting(id: meeting.id) else { continue }
            all += detail.actionItems.count
            done += detail.actionItems.filter(\.isDone).count
        }
        return (all, done)
    }

    /// Starts a feature's counts again from now (Reset statistics…).
    func reset(_ feature: StatsFeature, services: MainWindowServices?, window: MainWindowModel) async {
        let now = Date()
        try? await services?.config.update { $0.statisticsResets[feature.rawValue] = now }
        try? await services?.store?.clearStatCounters(prefix: feature.counterPrefix)
        await load(services: services, window: window)
    }

    /// Writes the report as CSV where you choose.
    func exportCSV() {
        guard let report else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Mindora statistics \(report.range.title).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? report.csv().write(to: url, atomically: true, encoding: .utf8)
    }

    /// "5 h 47 min", "12 min".
    static func duration(minutes: Double) -> String {
        let total = Int(minutes.rounded())
        return total >= 60 ? "\(total / 60) h \(total % 60) min" : "\(total) min"
    }

    /// "14.2k", "2,031".
    static func count(_ value: Int) -> String {
        value >= 10_000 ? "\((Double(value) / 1_000).formatted(.number.precision(.fractionLength(1))))k" : value.formatted()
    }

    /// "7–20 Dec" for the range's days.
    static func span(_ report: StatisticsReport) -> String {
        guard let first = report.days.first?.date, let last = report.days.last?.date else { return "" }
        if Calendar.current.isDate(first, inSameDayAs: last) { return last.formatted(.dateTime.day().month(.abbreviated)) }
        return "\(first.formatted(.dateTime.day().month(.abbreviated)))–\(last.formatted(.dateTime.day().month(.abbreviated)))"
    }

    /// An app's name from its bundle ID.
    static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

/// The chart's two series: blue for autocomplete, teal for dictation (validated for colour-blind
/// separation and contrast on both surfaces).
enum StatsColors {
    static let autocomplete = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(srgbRed: 0x4D / 255, green: 0x82 / 255, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0x2F / 255, green: 0x6B / 255, blue: 1, alpha: 1)
    })
    static let dictation = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(srgbRed: 0x22 / 255, green: 0xB3 / 255, blue: 0xA0 / 255, alpha: 1)
            : NSColor(srgbRed: 0x0E / 255, green: 0x9F / 255, blue: 0x8E / 255, alpha: 1)
    })
}

struct TodayStatsView: View {
    @Bindable var model: TodayStatsModel
    let window: MainWindowModel
    let services: MainWindowServices?
    @State private var resetting: StatsFeature?
    @State private var hoveredDay: Date?
    @Environment(\.motionTier) private var motion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                controls
                if let report = model.report {
                    switch model.view {
                    case .overview: overview(report)
                    case .feature(let feature): detail(feature, report)
                    }
                    footer
                } else {
                    Text(services?.store == nil ? "Statistics need the running app." : "Counting…")
                        .windowText(.body).foregroundStyle(Palette.secondaryText)
                        .frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(20)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .task(id: model.range) { await model.load(services: services, window: window) }
        .confirmationDialog(
            "Reset \(resetting?.title ?? "") statistics?", isPresented: Binding(get: { resetting != nil }, set: { if !$0 { resetting = nil } }),
            presenting: resetting
        ) { feature in
            Button("Reset \(feature.title)", role: .destructive) {
                Task { await model.reset(feature, services: services, window: window) }
            }
        } message: { _ in
            Text("Its counts start again from now. Nothing else is deleted: meetings, history and chats stay.")
        }
    }

    // MARK: Controls

    private var controls: some View {
        // Overview and each feature are the toolbar's glass tabs now, as in Autocomplete (the
        // user's ask, 2026-12-21); the time range stays here.
        HStack(spacing: 12) {
            Spacer(minLength: 8)
            Picker("Time range", selection: $model.range) {
                ForEach(StatsRange.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .fixedSize()
            if let report = model.report {
                Text(TodayStatsModel.span(report)).windowText(.meta).foregroundStyle(Palette.secondaryText)
            }
        }
    }

    // MARK: Overview

    @ViewBuilder private func overview(_ report: StatisticsReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Time saved · estimate").font(.system(size: 11, weight: .semibold)).textCase(.uppercase).foregroundStyle(Palette.secondaryText)
                    Text(TodayStatsModel.duration(minutes: report.minutesSaved))
                        .font(.system(size: 30, weight: .semibold)).monospacedDigit().foregroundStyle(Palette.text)
                    Text("From suggestions taken and words dictated, at 40 words a minute of typing")
                        .windowText(.meta).foregroundStyle(Palette.secondaryText)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    legend
                    HStack(spacing: 8) {
                        Button(model.showsTable ? "Show as chart" : "Show as table") { model.showsTable.toggle() }
                        Button("Export CSV") { model.exportCSV() }
                    }
                    .controlSize(.small)
                }
            }
            if model.showsTable { table(report) } else { chart(report) }
        }
        .padding(16)
        .windowCard(cornerRadius: 14)
        tiles(report)
    }

    private var legend: some View {
        HStack(spacing: 12) {
            ForEach([("Autocomplete", StatsColors.autocomplete), ("Dictation", StatsColors.dictation)], id: \.0) { name, color in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
                    Text(name).windowText(.meta).foregroundStyle(Palette.text)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func chart(_ report: StatisticsReport) -> some View {
        Chart {
            ForEach(report.days) { day in
                BarMark(x: .value("Day", day.date, unit: .day), y: .value("Minutes", day.autocompleteMinutes))
                    .foregroundStyle(by: .value("Series", "Autocomplete"))
                    .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 0, bottomTrailingRadius: 0))
                BarMark(x: .value("Day", day.date, unit: .day), y: .value("Minutes", day.dictationMinutes))
                    .foregroundStyle(by: .value("Series", "Dictation"))
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
            }
            if let hoveredDay, let day = report.days.first(where: { Calendar.current.isDate($0.date, inSameDayAs: hoveredDay) }) {
                RuleMark(x: .value("Day", day.date, unit: .day))
                    .foregroundStyle(Palette.secondaryText.opacity(0.35))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(day.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))).font(.caption.weight(.semibold))
                            Text("Autocomplete \(TodayStatsModel.duration(minutes: day.autocompleteMinutes))").font(.caption)
                            Text("Dictation \(TodayStatsModel.duration(minutes: day.dictationMinutes))").font(.caption)
                        }
                        .padding(8)
                        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.cardBorder))
                    }
            }
        }
        .chartForegroundStyleScale(["Autocomplete": StatsColors.autocomplete, "Dictation": StatsColors.dictation])
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine().foregroundStyle(Palette.hairline)
                AxisValueLabel()
            }
        }
        .chartXSelection(value: $hoveredDay)
        .frame(height: 180)
        .accessibilityLabel("Minutes saved per day, autocomplete and dictation stacked")
    }

    private func table(_ report: StatisticsReport) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
            GridRow {
                Text("Day").fontWeight(.semibold)
                Text("Autocomplete").fontWeight(.semibold)
                Text("Dictation").fontWeight(.semibold)
            }
            .windowText(.meta)
            .foregroundStyle(Palette.secondaryText)
            ForEach(report.days.reversed()) { day in
                GridRow {
                    Text(day.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                    Text(TodayStatsModel.duration(minutes: day.autocompleteMinutes)).monospacedDigit()
                    Text(TodayStatsModel.duration(minutes: day.dictationMinutes)).monospacedDigit()
                }
                .windowText(.body)
                .foregroundStyle(Palette.text)
            }
        }
    }

    private func tiles(_ report: StatisticsReport) -> some View {
        let rate = report.acceptRate.map { " · \(Int(($0 * 100).rounded()))% of shown" } ?? ""
        let wpm = report.wordsPerMinute.map { " · \($0) wpm" } ?? ""
        let todos = model.todos.map { " · \($0.all) to-dos" } ?? ""
        let local = report.localShare.map { "\(Int(($0 * 100).rounded()))% local" } ?? "No calls yet"
        let tiles: [(StatsFeature, String, String)] = [
            (.autocomplete, "\(TodayStatsModel.count(report.taken)) taken", rate.isEmpty ? "Nothing shown yet" : String(rate.dropFirst(3))),
            (.dictation, "\(TodayStatsModel.count(report.words)) words", "\(report.sessions) sessions\(wpm)"),
            (.meetings, TodayStatsModel.duration(minutes: report.recorded / 60), "\(report.meetings) meetings\(todos)"),
            (.assistant, "\(report.runs) runs", "\(report.actions) actions · \(report.undone) undone"),
            (.models, local, "cloud: \(report.cloudCalls) calls"),
        ]
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
            ForEach(tiles, id: \.0) { feature, number, detail in
                Button {
                    model.view = .feature(feature)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(feature.title).windowText(.meta).foregroundStyle(Palette.secondaryText)
                        Text(number).font(.system(size: 18, weight: .semibold)).monospacedDigit().foregroundStyle(Palette.text).lineLimit(1)
                        Text(detail).windowText(.meta).foregroundStyle(Palette.secondaryText).lineLimit(2)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
                    .windowCard(cornerRadius: 12)
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .help("\(feature.title) in detail")
            }
        }
    }

    // MARK: Detail

    @ViewBuilder private func detail(_ feature: StatsFeature, _ report: StatisticsReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch feature {
            case .autocomplete:
                caption("Autocomplete · taken by app")
                bars(report.takenByApp.prefix(8).map { (TodayStatsModel.appName($0.name), $0.count) }, empty: "Nothing taken in this range.")
                note("Accept rate \(report.acceptRate.map { "\(Int(($0 * 100).rounded()))%" } ?? "–") · \(report.characters.formatted()) characters typed for you")
            case .dictation:
                caption("Dictation · words by language")
                bars(report.wordsByLanguage.map { ($0.name, $0.count) }, empty: "Words by language count from now on.")
                note("\(report.wordsPerMinute.map { "\($0) words a minute" } ?? "No speech timed yet") · language per dictation is new, counted from this version")
            case .meetings:
                caption("Meetings")
                figures([
                    ("Recorded", TodayStatsModel.duration(minutes: report.recorded / 60), "\(report.meetings) meetings"),
                    ("To-dos", model.todos.map { "\($0.all)" } ?? "–", model.todos.map { "\($0.done) done" } ?? ""),
                    ("Questions asked about meetings", "\(report.questions)", "new: counted from this version"),
                ])
            case .assistant:
                caption("Assistant and agents")
                figures([
                    ("Runs", "\(report.runs)", "\(report.actions) actions"),
                    ("Approvals", "\(report.approvals)", "\(report.alwaysAllow) Always Allow"),
                    ("Undone", "\(report.undone)", ""),
                ])
            case .models:
                caption("Models · how fast, on this Mac")
                speeds(report)
                note("A table, not a chart: milliseconds and seconds don't share an axis. \(report.localCalls) local calls, \(report.cloudCalls) to the cloud.")
            }
        }
        .padding(16)
        .windowCard(cornerRadius: 14)
        .transition(.opacity)
        .animation(motion.fade, value: model.view)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).textCase(.uppercase).foregroundStyle(Palette.secondaryText)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(text).windowText(.meta).foregroundStyle(Palette.secondaryText).fixedSize(horizontal: false, vertical: true)
    }

    /// Single-series bars in the accent, each labelled directly.
    @ViewBuilder private func bars(_ rows: [(String, Int)], empty: String) -> some View {
        if rows.isEmpty {
            Text(empty).windowText(.body).foregroundStyle(Palette.secondaryText)
        } else {
            let most = max(1, rows.map(\.1).max() ?? 1)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows, id: \.0) { name, count in
                    HStack(spacing: 10) {
                        Text(name).windowText(.body).foregroundStyle(Palette.text).frame(width: 120, alignment: .leading).lineLimit(1)
                        GeometryReader { proxy in
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Brand.blue)
                                .frame(width: max(4, proxy.size.width * CGFloat(count) / CGFloat(most)))
                        }
                        .frame(height: 12)
                        Text(TodayStatsModel.count(count)).windowText(.meta).monospacedDigit().foregroundStyle(Palette.text).frame(width: 52, alignment: .trailing)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(name): \(count)")
                }
            }
        }
    }

    private func figures(_ items: [(String, String, String)]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(items, id: \.0) { title, number, detail in
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).windowText(.meta).foregroundStyle(Palette.secondaryText)
                    Text(number).font(.system(size: 20, weight: .semibold)).monospacedDigit().foregroundStyle(Palette.text)
                    if !detail.isEmpty { Text(detail).windowText(.meta).foregroundStyle(Palette.secondaryText) }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    @ViewBuilder private func speeds(_ report: StatisticsReport) -> some View {
        if report.speeds.isEmpty {
            Text("No model calls in this range.").windowText(.body).foregroundStyle(Palette.secondaryText)
        } else {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                GridRow {
                    Text("Job").fontWeight(.semibold)
                    Text("Model").fontWeight(.semibold)
                    Text("Median").fontWeight(.semibold)
                    Text("Where").fontWeight(.semibold)
                }
                .windowText(.meta)
                .foregroundStyle(Palette.secondaryText)
                ForEach(report.speeds) { speed in
                    GridRow {
                        Text(speed.job)
                        Text(speed.model).lineLimit(1)
                        Text(speed.medianMs < 1_000 ? "\(speed.medianMs) ms" : "\((Double(speed.medianMs) / 1_000).formatted(.number.precision(.fractionLength(1)))) s")
                            .monospacedDigit()
                        Text(speed.local ? "Local" : "Cloud")
                    }
                    .windowText(.body)
                    .foregroundStyle(Palette.text)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("Counts only, never text. Kept on this Mac, summed as they happen.")
                .windowText(.meta).foregroundStyle(Palette.secondaryText)
            Spacer()
            // No "…": it read as clipped (the user's report, 2026-12-21).
            Menu("Reset statistics") {
                ForEach(StatsFeature.allCases) { feature in
                    Button(feature.title) { resetting = feature }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

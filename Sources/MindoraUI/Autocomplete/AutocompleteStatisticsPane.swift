import Charts
import MindoraCore
import SwiftUI

/// Statistics (M3.10): suggestions taken, words and characters, charted by day or week over 7, 30
/// or 90 days, with today's numbers, the total, the average per active day, the acceptance rate and
/// an estimate of the time saved. From counts only: what you typed is never stored for this.
struct AutocompleteStatisticsPane: View {
    let settings: AutocompleteSettings
    @State private var rows: [AutocompleteStatsRow] = []
    @State private var loaded = false
    @State private var days = 30
    @State private var grouping = AutocompleteStatistics.Grouping.day
    @State private var measure = AutocompleteStatistics.Measure.completions
    @State private var hovered: Date?

    private var summary: AutocompleteStatistics.Summary {
        AutocompleteStatistics.summarize(rows, days: days, grouping: grouping, measure: measure)
    }

    var body: some View {
        let summary = summary
        Form {
            Section {
                HStack(spacing: 12) {
                    tile("Today", value: "\(summary.today.completions)", detail: "\(summary.today.words) words")
                    tile("Total", value: summary.total.formatted(), detail: measure.title.lowercased())
                    tile("Daily average", value: summary.dailyAverage.formatted(.number.precision(.fractionLength(0...1))),
                         detail: "over \(summary.activeDays) active \(summary.activeDays == 1 ? "day" : "days")")
                    tile("Time saved", value: AutocompleteStatistics.duration(minutes: summary.minutesSaved), detail: "at 40 words a minute")
                    tile("Taken", value: summary.acceptance.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "–",
                         detail: "of suggestions shown")
                }
                .accessibilityElement(children: .contain)
            }

            Section {
                HStack {
                    Picker("Range", selection: $days) {
                        Text("7 days").tag(7)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                    }
                    .fixedSize()
                    Picker("By", selection: $grouping) {
                        ForEach(AutocompleteStatistics.Grouping.allCases) { Text($0.title).tag($0) }
                    }
                    .fixedSize()
                    Picker("Show", selection: $measure) {
                        ForEach(AutocompleteStatistics.Measure.allCases) { Text($0.title).tag($0) }
                    }
                    .fixedSize()
                }
                if loaded, summary.total == 0 {
                    Text("Nothing taken in this range yet. Counts start the day you first accept a suggestion.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    chart(summary)
                }
            } header: {
                Text(measure.title)
            }

            if !summary.topApps.isEmpty {
                Section {
                    ForEach(summary.topApps, id: \.bundleID) { app in
                        LabeledContent(AutocompleteAppSettingsPane.appName(app.bundleID.isEmpty ? "?" : app.bundleID)) {
                            Text("\(app.accepted) taken").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Most used in")
                }
            }

            Section {
            } footer: {
                Text("Only counts are kept for this, never what you typed. Time saved is the characters you took, at an everyday typing speed.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            rows = await settings.stats(90)
            loaded = true
        }
    }

    // MARK: Pieces

    private func tile(_ title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// One measure, one series: thin bars in the brand blue, a recessive grid, the hovered bar's value.
    private func chart(_ summary: AutocompleteStatistics.Summary) -> some View {
        // The hovered date snapped to its bar: the last bar starting at or before it.
        let selected = hovered.flatMap { date in summary.buckets.last { $0.start <= date }?.start }
        return Chart(summary.buckets) { bucket in
            BarMark(
                x: .value("Date", bucket.start, unit: grouping == .day ? .day : .weekOfYear),
                y: .value(measure.title, bucket.value),
                width: .ratio(0.6)
            )
            .foregroundStyle(Brand.blue.opacity(selected == nil || selected == bucket.start ? 1 : 0.45))
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
            .accessibilityLabel(Self.label(bucket.start, grouping: grouping))
            .accessibilityValue("\(bucket.value) \(measure.title.lowercased())")
            if let selected, selected == bucket.start {
                RuleMark(x: .value("Date", bucket.start, unit: grouping == .day ? .day : .weekOfYear))
                    .foregroundStyle(.clear)
                    .annotation(position: .top, overflowResolution: .init(x: .fit, y: .disabled)) {
                        VStack(spacing: 1) {
                            Text("\(bucket.value)").font(.callout.weight(.semibold)).monospacedDigit()
                            Text(Self.label(bucket.start, grouping: grouping)).font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.25))
                AxisValueLabel()
            }
        }
        .chartXSelection(value: $hovered)
        .frame(height: 200)
    }

    static func label(_ date: Date, grouping: AutocompleteStatistics.Grouping) -> String {
        grouping == .day ? date.formatted(.dateTime.month(.abbreviated).day()) : "Week of " + date.formatted(.dateTime.month(.abbreviated).day())
    }
}

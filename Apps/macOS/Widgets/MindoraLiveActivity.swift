import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Mindora's Live Activities extension (N2): the menu bar's compact item and its card.
@main
struct MindoraWidgets: WidgetBundle {
    var body: some Widget {
        MindoraLiveActivity()
    }
}

struct MindoraLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MindoraActivityAttributes.self) { context in
            ActivityCard(state: context.state, stale: context.isStale)
                .padding(16)
        } dynamicIsland: { context in
            let state = context.state
            let stale = context.isStale
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ActivitySymbol(state: state).font(.title3)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ActivityClock(state: state).font(.title3.weight(.semibold))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ActivityCard(state: state, stale: stale, showsHeader: false)
                }
            } compactLeading: {
                ActivitySymbol(state: state)
            } compactTrailing: {
                ActivityClock(state: state)
            } minimal: {
                ActivitySymbol(state: state)
            }
            .widgetURL(URL(string: "mindora://section/meetings"))
        }
    }
}

/// The activity's symbol: red while recording, amber with a warning or an approval.
struct ActivitySymbol: View {
    let state: MindoraActivityAttributes.ContentState

    var body: some View {
        Image(systemName: state.symbol)
            .foregroundStyle(tint)
            .accessibilityLabel(state.title)
    }

    private var tint: Color {
        if state.warning != nil || state.kind == "approval" { return .orange }
        if state.kind == "recording", state.started != nil { return .red }
        return .primary
    }
}

/// The recording's time, drawn by the system; otherwise the badge or the title.
struct ActivityClock: View {
    let state: MindoraActivityAttributes.ContentState

    var body: some View {
        if let started = state.started {
            Text(timerInterval: started...Date.distantFuture, countsDown: false)
                .monospacedDigit()
                .frame(maxWidth: 64)
        } else {
            Text(state.warning ?? state.badge ?? state.title)
                .lineLimit(1)
                .foregroundStyle(state.warning == nil ? Color.primary : Color.orange)
        }
    }
}

/// The card: what's happening, the latest line, and the activity's own buttons.
struct ActivityCard: View {
    let state: MindoraActivityAttributes.ContentState
    /// Not renewed in time: Mindora quit or stopped, so the buttons would do nothing.
    var stale = false
    var showsHeader = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsHeader {
                HStack(spacing: 10) {
                    ActivitySymbol(state: state).font(.title3)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(state.title).font(.headline).lineLimit(1)
                        if let badge = state.badge { Text(badge).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    ActivityClock(state: state).font(.title3.weight(.semibold))
                }
            }
            if let warning = state.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            }
            if let detail = state.detail, detail != state.title {
                Text(detail).font(.callout).lineLimit(2)
            }
            if stale {
                Text("Mindora isn't running. Open it to see what's happening.").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                ForEach(stale ? [] : state.buttons, id: \.id) { button in
                    Button(intent: ActivityButtonIntent(activityID: state.activityID, buttonID: button.id)) {
                        Text(button.title)
                    }
                    .tint(button.isPrimary ? (button.id == "stop" ? .red : .blue) : nil)
                }
                Spacer()
                if state.more > 0 {
                    Text("+\(state.more) more").font(.caption).foregroundStyle(.secondary)
                }
                Link("Open Mindora", destination: URL(string: "mindora://section/meetings")!)
                    .font(.caption)
            }
        }
    }
}

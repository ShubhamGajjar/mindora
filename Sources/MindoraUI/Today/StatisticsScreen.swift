import MindoraCore
import SwiftUI

/// Statistics on ⌘0 (the user's ask, 2026-12-21: it replaced Today): what Mindora saved you across
/// meetings, dictation, autocomplete, the Assistant and models (B4's report), with Export and Reset.
struct StatisticsScreen: View {
    let window: MainWindowModel
    let services: MainWindowServices?
    @State private var stats = TodayStatsModel()

    var body: some View {
        // Overview, Autocomplete, Dictation, Meetings, Assistant, Models: the toolbar's glass tabs, as
        // in Autocomplete (the user's ask, 2026-12-21).
        SectionPage(
            .statistics,
            tabs: AnyView(ToolbarTabs(
                "Statistics views", selection: Binding(get: { stats.view }, set: { stats.view = $0 }), options: TodayStatsModel.View.allCases
            ) { $0.title })
        ) {
            EmptyView()
        } content: {
            TodayStatsView(model: stats, window: window, services: services)
        }
    }
}

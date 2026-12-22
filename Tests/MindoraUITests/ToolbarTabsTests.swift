import MindoraCore
import Testing
@testable import MindoraUI

/// D2: each tabbed section's views, in order, as they read in the header's tabs.
@MainActor
struct ToolbarTabsTests {
    @Test func dictationTabs() {
        #expect(DictationSettingsView.Tab.allCases.map(\.title) == ["Setup", "Dictionary", "History"])
    }

    @Test func agentsTabs() {
        #expect(AgentsSectionView.Tab.allCases.map(\.title) == ["Overview", "Skills", "Schedules", "Activity"])
        #expect(AgentsSectionView.Tab(rawValue: "activity") == .activity, "kept in scene storage by name")
    }

    @Test func contextTabs() {
        #expect(ContextSectionView.Tab.allCases.map(\.title) == ["Apps", "Websites", "Sources", "Knowledge", "Vault"])
    }

    @Test func everyTabHasADistinctTitle() {
        for titles in [
            DictationSettingsView.Tab.allCases.map(\.title), AgentsSectionView.Tab.allCases.map(\.title),
            ContextSectionView.Tab.allCases.map(\.title),
        ] {
            #expect(Set(titles).count == titles.count)
        }
    }

    /// D9: the Notch section's toolbar control offers only Notch and Pill. An old Automatic setting
    /// shows where it resolved to; while off, it shows where live activity comes back to.
    @Test func notchToolbarShowsNotchOrPill() {
        #expect(NotchSectionView.place(setting: .notch, placement: .notch, lastOn: .pill) == .notch)
        #expect(NotchSectionView.place(setting: .pill, placement: .pill, lastOn: .notch) == .pill)
        #expect(NotchSectionView.place(setting: .auto, placement: .notch, lastOn: .pill) == .notch)
        #expect(NotchSectionView.place(setting: .auto, placement: .pill, lastOn: .notch) == .pill, "Boring Notch running")
        #expect(NotchSectionView.place(setting: .off, placement: .off, lastOn: .pill) == .pill)
        #expect(NotchSectionView.place(setting: .off, placement: .off, lastOn: .auto) == .notch)
    }
}

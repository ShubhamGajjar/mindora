import Foundation

/// A link into a section's tab, such as Settings' "Schedules" → Agents › Schedules (D2 review).
/// The link records the tab here before switching section; the section, built fresh on every
/// switch, takes it when it appears. One request per section, used once.
@MainActor
public enum SectionTabRequest {
    private static var pending: [SidebarSection: String] = [:]

    public static func request(_ section: SidebarSection, tab: String) {
        pending[section] = tab
    }

    /// The tab asked for, as the section's own tab type, if it names one.
    static func take<Tab: RawRepresentable>(_ section: SidebarSection, as type: Tab.Type) -> Tab? where Tab.RawValue == String {
        pending.removeValue(forKey: section).flatMap(Tab.init(rawValue:))
    }
}

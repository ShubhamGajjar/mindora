import Testing
@testable import MindoraCore

/// D4: Context › Apps, one row per app over autocomplete's, the call and dictation's rules.
@Suite struct AppRulesTableTests {
    /// The apps "installed" in these tests.
    static let installed: Set<String> = ["com.apple.mail", "com.microsoft.teams2", "com.tinyspeck.slackmacgap"]
    static func isApp(_ id: String) -> Bool { installed.contains(id) }

    @Test func oneRowPerAppFromEverySource() {
        var config = MindoraConfig()
        config.autocomplete.apps["com.apple.mail"] = .init(enabled: true, inline: false)
        config.dictation.styles["com.apple.mail"] = .formal
        config.dictation.styles["mail.google.com"] = .formal  // a website: not an app row
        config.dictation.styles["dev.to"] = .casual  // nor is this
        config.meetings.detection.rules["zoom"] = .never  // Zoom isn't installed, but has a rule
        let rows = AppRulesTable.rows(config, isApp: Self.isApp)
        let mail = rows.first { $0.id == "com.apple.mail" }
        #expect(mail?.suggest == .on && mail?.card == true && mail?.style == .formal && mail?.callApp == nil)
        #expect(!rows.contains { $0.id == "mail.google.com" || $0.id == "dev.to" })
        #expect(rows.first { $0.id == "us.zoom.xos" }?.call == .never)
        #expect(rows.first { $0.id == "com.microsoft.teams2" }?.call == .ask, "installed: listed, missing means ask")
        #expect(!rows.contains { $0.id == "com.hnc.Discord" }, "not installed and no rule: no row")
        #expect(rows.first { $0.id == "call:meet" }?.isCallOnly == true)
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test func callAppsMatchAsCallDetectionDoesAndAppearOnce() {
        var config = MindoraConfig()
        config.autocomplete.apps["desktop.WhatsApp"] = .init(enabled: false)
        config.autocomplete.apps["com.hnc.discord"] = .init(enabled: false)
        config.dictation.styles["com.hnc.Discord"] = .casual
        let rows = AppRulesTable.rows(config, isApp: { _ in true })
        #expect(rows.first { $0.id == "desktop.WhatsApp" }?.callApp == "whatsapp", "the older WhatsApp is still WhatsApp")
        #expect(rows.filter { $0.callApp == "whatsapp" }.count == 1, "the call rule sits on one row")
        #expect(rows.filter { $0.id.lowercased() == "com.hnc.discord" }.count == 1, "case doesn't make two rows")
    }

    @Test func anEditGoesBackWhereItAlwaysLived() {
        var config = MindoraConfig()
        var rows = AppRulesTable.rows(config, isApp: Self.isApp)
        var slack = rows.first { $0.id == "com.tinyspeck.slackmacgap" }!
        slack.suggest = .off
        slack.remember = false
        slack.call = .auto
        slack.style = .casual
        AppRulesTable.apply(slack, to: &config)
        #expect(config.autocomplete.apps["com.tinyspeck.slackmacgap"]?.enabled == false)
        #expect(config.autocomplete.apps["com.tinyspeck.slackmacgap"]?.record == false)
        #expect(config.meetings.detection.rules["slack"] == .auto)
        #expect(config.dictation.styles["com.tinyspeck.slackmacgap"] == .casual)
        rows = AppRulesTable.rows(config, isApp: Self.isApp)
        #expect(rows.first { $0.id == slack.id } == slack)
    }

    /// An app turned off from the overlay (M3.13) shows as Off, and Default or On in the table
    /// turns it back on fully, website rules included.
    @Test func turningAnOverlayOffBackOnClearsItsHoldOverWebsites() {
        var config = MindoraConfig()
        config.autocomplete.apps["com.google.Chrome"] = .init(enabled: false, overSites: true)
        var row = AppRulesTable.rows(config).first { $0.id == "com.google.Chrome" }!
        #expect(row.suggest == .off)
        // Another column changed: still off over websites.
        row.remember = false
        AppRulesTable.apply(row, to: &config)
        #expect(config.autocomplete.apps["com.google.Chrome"]?.overSites == true)
        row.suggest = .on
        AppRulesTable.apply(row, to: &config)
        #expect(config.autocomplete.apps["com.google.Chrome"]?.enabled == true)
        #expect(config.autocomplete.apps["com.google.Chrome"]?.overSites == nil)
    }

    /// Turned back on anywhere (the menu bar, the app's pane), not just the table: a later plain
    /// Off doesn't beat website rules again (review fix).
    @Test func anyTurnOnEndsTheOverlaysHoldOverWebsites() {
        var rule = MindoraConfig.Autocomplete.AppRule(enabled: false, overSites: true)
        rule.enabled = false
        #expect(rule.overSites == true)
        rule.enabled = true
        #expect(rule.overSites == nil)
        rule = .init(enabled: false, overSites: true)
        rule.enabled = nil
        #expect(rule.overSites == nil)
        rule.enabled = false
        #expect(rule.overSites == nil)
    }

    @Test func defaultsLeaveNoTraceAndOtherTweaksSurvive() {
        var config = MindoraConfig()
        config.autocomplete.apps["com.example.editor"] = .init(enabled: false, caret: nil, manualAccessibility: true)
        config.autocomplete.apps["com.example.chromium"] = .init(inline: true)
        var row = AppRulesTable.rows(config).first { $0.id == "com.example.editor" }!
        row.suggest = .default
        AppRulesTable.apply(row, to: &config)
        #expect(config.autocomplete.apps["com.example.editor"]?.manualAccessibility == true, "an adapter tweak isn't the table's to drop")
        #expect(config.autocomplete.apps["com.example.editor"]?.enabled == nil)
        // "inline: true" survives an edit to another column.
        var chromium = AppRulesTable.rows(config).first { $0.id == "com.example.chromium" }!
        chromium.style = .casual
        AppRulesTable.apply(chromium, to: &config)
        #expect(config.autocomplete.apps["com.example.chromium"]?.inline == true)
        // A call rule set back to ask is removed, not written.
        config.meetings.detection.rules["zoom"] = .never
        var zoom = AppRulesTable.rows(config).first { $0.id == "us.zoom.xos" }!
        zoom.call = .ask
        AppRulesTable.apply(zoom, to: &config)
        #expect(config.meetings.detection.rules["zoom"] == nil)
        #expect(config.autocomplete.apps["us.zoom.xos"] == nil)
    }

    @Test func passwordManagersAndBanksStayOff() {
        var config = MindoraConfig()
        config.autocomplete.apps["com.1password.1password"] = .init(enabled: false)
        config.autocomplete.apps["com.example.mybank"] = .init(enabled: false)
        let rows = AppRulesTable.rows(config)
        for id in ["com.1password.1password", "com.example.mybank"] {
            var row = rows.first { $0.id == id }!
            #expect(row.locked)
            row.suggest = .on
            AppRulesTable.apply(row, to: &config)
            #expect(config.autocomplete.apps[id]?.enabled != true, "\(id) refuses On")
        }
        #expect(rows.first { $0.id == "com.apple.mail" }?.locked != true)
    }

    @Test func resetReturnsAnAppToMindorasDefaults() {
        var config = MindoraConfig()
        config.autocomplete.apps["com.hnc.Discord"] = .init(enabled: false)
        config.dictation.styles["com.hnc.Discord"] = .verbatim
        config.meetings.detection.rules["discord"] = .never
        config.meetings.detection.rules["meet"] = .auto
        AppRulesTable.reset("com.hnc.Discord", in: &config)
        AppRulesTable.reset("call:meet", in: &config)
        #expect(config.autocomplete.apps["com.hnc.Discord"] == nil && config.dictation.styles["com.hnc.Discord"] == nil)
        #expect(config.meetings.detection.rules.isEmpty)
    }
}

/// D5: the autocomplete model leaves memory sooner while power is short.
@Suite struct AutocompleteIdleUnloadTests {
    @Test func twoMinutesWhenSavingPower() {
        #expect(AutocompleteController.idleUnloadSeconds(savingPower: true) == 120)
        #expect(AutocompleteController.idleUnloadSeconds(savingPower: false) == 900)
    }
}

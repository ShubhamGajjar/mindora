import Foundation
import MindoraCore
import Testing

@Suite("Appearance setting")
struct AppearanceConfigTests {
    @Test func defaultsToSystemAndRoundTrips() throws {
        #expect(MindoraConfig().shell.appearance == .system)
        var config = MindoraConfig()
        config.shell.appearance = .dark
        let decoded = try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded.shell.appearance == .dark)
    }

    @Test func anOlderOrHandEditedConfigStillLoads() throws {
        let old = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"notch":"pill"}"#.utf8))
        #expect(old.appearance == .system && old.notch == .pill)
        let typo = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"appearance":"purple"}"#.utf8))
        #expect(typo.appearance == .system)
    }
}

@Suite struct ShellScreensTests {
    let screens = ["Built-in Retina Display", "Y27h-30"]

    @Test func allShowsOnEveryScreen() {
        #expect(ShellScreens.all.pick(screens: screens, active: 1) == [0, 1])
    }

    @Test func activeFollowsTheScreenYoureOn() {
        #expect(ShellScreens.active.pick(screens: screens, active: 1) == [1])
        #expect(ShellScreens.active.pick(screens: screens, active: nil) == [0])
    }

    @Test func aNamedDisplayThatsGoneFallsBackToTheActiveOne() {
        #expect(ShellScreens.named("Y27h-30").pick(screens: screens, active: 0) == [1])
        #expect(ShellScreens.named("Studio Display").pick(screens: screens, active: 1) == [1])
        #expect(ShellScreens.all.pick(screens: [], active: nil).isEmpty)
    }

    @Test func savesAsPlainWordsAndDefaultsToAll() throws {
        var config = MindoraConfig()
        #expect(config.shell.notchScreens == .all && config.shell.pillScreens == .all)
        config.shell.notchScreens = .named("Y27h-30")
        config.shell.pillScreens = .active
        let data = try JSONEncoder().encode(config.shell)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains(#""notchScreens":"Y27h-30""#) && json.contains(#""pillScreens":"active""#))
        let decoded = try JSONDecoder().decode(MindoraConfig.Shell.self, from: data)
        #expect(decoded.notchScreens == .named("Y27h-30") && decoded.pillScreens == .active)
        let old = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"notch":"auto","pillScreens":7}"#.utf8))
        #expect(old.notchScreens == .all && old.pillScreens == .all)
    }
}

@Suite struct ReduceTransparencyConfigTests {
    @Test func offByDefaultAndSaved() throws {
        var config = MindoraConfig()
        #expect(!config.shell.reduceTransparency)
        config.shell.reduceTransparency = true
        let decoded = try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded.shell.reduceTransparency)
        let old = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"reduceTransparency":"yes"}"#.utf8))
        #expect(!old.reduceTransparency)
    }
}

@Suite struct NotchStyleConfigTests {
    @Test func blackToGlassByDefaultAndSaved() throws {
        var config = MindoraConfig()
        #expect(config.shell.notchStyle == .blackToGlass)
        config.shell.notchStyle = .tinted
        #expect(try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config)).shell.notchStyle == .tinted)
        #expect(try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"notchStyle":"rainbow"}"#.utf8)).notchStyle == .blackToGlass)
    }

    /// Liquid Glass (2026-12-20): on, except in Low Power Mode, unless chosen otherwise; an older
    /// config without the key gets the same.
    @Test func liquidGlassIsOffInLowPowerModeByDefault() throws {
        var config = MindoraConfig()
        #expect(config.shell.liquidGlass == .exceptLowPower)
        #expect(try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"notchStyle":"tinted"}"#.utf8)).liquidGlass == .exceptLowPower)
        #expect(try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"liquidGlass":"shiny"}"#.utf8)).liquidGlass == .exceptLowPower)
        config.shell.liquidGlass = .off
        #expect(try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config)).shell.liquidGlass == .off)
        #expect(LiquidGlassMode.exceptLowPower.isOn(lowPowerMode: false))
        #expect(!LiquidGlassMode.exceptLowPower.isOn(lowPowerMode: true))
        #expect(LiquidGlassMode.on.isOn(lowPowerMode: true))
        #expect(!LiquidGlassMode.off.isOn(lowPowerMode: false))
    }
}

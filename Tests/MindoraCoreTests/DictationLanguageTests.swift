import Foundation
import Testing
@testable import MindoraCore

/// One Language menu named as people say it: Hinglish, Gujlish, Mixed (the user's ask, 2026-12-19).
@Suite struct DictationLanguageTests {
    typealias Choice = MindoraConfig.Dictation.LanguageChoice

    @Test func eachChoiceSetsTheLanguageAndScriptTogether() {
        var settings = MindoraConfig.Dictation()
        settings.languageChoice = .gujlish
        #expect(settings.language == "gu" && settings.script == .roman)
        #expect(settings.languageLabel == "Gujlish")
        settings.languageChoice = .gujarati
        #expect(settings.language == "gu" && settings.script == .native)
        settings.languageChoice = .mixed
        #expect(settings.language == "auto" && settings.script == .roman)
        #expect(settings.languageLabel == "Mixed")
        settings.languageChoice = .hinglish
        #expect(settings.language == "hi" && settings.script == .roman)
    }

    @Test func englishKeepsHowHindiAndGujaratiAreWritten() {
        var settings = MindoraConfig.Dictation()
        settings.languageChoice = .hindi
        settings.languageChoice = .english
        #expect(settings.language == "en" && settings.script == .native)
        #expect(settings.languageChoice == .english)
    }

    @Test func everyStoredSettingReadsAsOneChoiceAndBack() {
        for choice in Choice.allCases {
            var settings = MindoraConfig.Dictation()
            settings.languageChoice = choice
            #expect(settings.languageChoice == choice)
        }
        // Older settings files: any language besides these is automatic, by its script.
        #expect(Choice(language: "auto", script: .native) == .automatic)
        #expect(Choice(language: "ta", script: .roman) == .mixed)
        #expect(Set(Choice.allCases.map(\.title)).count == Choice.allCases.count)
    }

    /// A new install starts on Mixed (2026-12-20): every way a default is made (review fix: the
    /// explicit initializer still said English).
    @Test func aNewInstallStartsOnMixed() throws {
        #expect(MindoraConfig().dictation.language == "auto")
        #expect(MindoraConfig.Dictation().languageChoice == .mixed)
        let decoded = try JSONDecoder().decode(MindoraConfig.Dictation.self, from: Data("{}".utf8))
        #expect(decoded.language == "auto")
        // A chosen English stays English.
        let english = try JSONDecoder().decode(MindoraConfig.Dictation.self, from: Data(#"{"language":"en"}"#.utf8))
        #expect(english.language == "en")
    }
}

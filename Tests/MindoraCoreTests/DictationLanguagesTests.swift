import Foundation
import Testing

@testable import MindoraCore

/// B6: the languages you speak, and the ways to dictate in them.
struct DictationLanguagesTests {
    @Test func oneLanguageMeansNothingToChoose() {
        #expect(DictationLanguages.options(for: ["en"]).isEmpty)
    }

    @Test func choicesFollowYourLanguages() {
        let options = DictationLanguages.options(for: ["en", "hi", "gu"])
        #expect(options.map(\.id) == ["auto", "en", "hi", "gu", "hi+en", "gu+en"])
        #expect(options.map(\.title) == ["Automatic", "English", "Hindi", "Gujarati", "Hinglish", "Gujlish"])
        #expect(options.first?.script == .roman, "Automatic with Indian languages starts in Roman letters")
        #expect(options.first { $0.id == "hi" }?.script == .native)
        #expect(options.first { $0.id == "hi+en" }?.script == .roman && options.first { $0.id == "hi+en" }?.recognizer == "hi")
        let spanish = DictationLanguages.options(for: ["en", "es"])
        #expect(spanish.map(\.title) == ["Automatic", "English", "Spanish", "Spanglish"])
        #expect(spanish.allSatisfy { $0.script == nil }, "Latin letters: no script choice")
        #expect(spanish.first { $0.id == "es" }?.recognizer == "auto", "other languages are detected")
    }

    @Test func mixesAreNamedTheWayPeopleSayThem() {
        #expect(DictationLanguages.mixName("hi") == "Hinglish")
        #expect(DictationLanguages.mixName("gu") == "Gujlish")
        #expect(DictationLanguages.mixName("tl") == "Taglish")
        #expect(DictationLanguages.mixName("mr") == "Marathi + English")
    }

    @Test func yourLanguagesStartFromTheMac() {
        #expect(DictationLanguages.fromMac(["en-GB", "hi-IN", "xx", "gu"]) == ["en", "hi", "gu"])
        #expect(DictationLanguages.fromMac(["fr-FR"]) == ["en", "fr"], "English always first")
    }

    @Test func theCurrentChoiceReadsBackFromTheSettings() {
        let spoken = ["en", "hi", "gu"]
        #expect(DictationLanguages.current(spoken: spoken, language: "hi", chosen: "hi")?.title == "Hindi")
        #expect(DictationLanguages.current(spoken: spoken, language: "hi", chosen: nil)?.title == "Hinglish")
        #expect(DictationLanguages.current(spoken: spoken, language: "auto", chosen: "gu")?.title == "Automatic", "a stale choice doesn't win")
        #expect(DictationLanguages.offersScript(spoken) && !DictationLanguages.offersScript(["en", "es"]))
    }

    @Test func earlierSettingsImplyTheLanguagesYouSpeak() throws {
        let mixed = try JSONDecoder().decode(MindoraConfig.Dictation.self, from: Data(#"{"language": "auto"}"#.utf8))
        #expect(mixed.spokenLanguages.prefix(1) == ["en"])
        #expect(mixed.spokenLanguages.contains("hi") && mixed.spokenLanguages.contains("gu"), "Mixed meant Hindi and Gujarati too")
        let saved = try JSONDecoder().decode(MindoraConfig.Dictation.self, from: Data(#"{"spokenLanguages": ["gu", "xx", "en", "gu"]}"#.utf8))
        #expect(saved.spokenLanguages == ["en", "gu"], "English first, unknown and repeated codes dropped")
        #expect(saved.defaultStyle == .neutral)
    }

    @Test func theStyleFallsBackToYourDefault() {
        let notes = InsertionTarget(bundleID: "com.apple.notes")
        #expect(DictationStyles.style(for: notes) == .neutral)
        #expect(DictationStyles.style(for: notes, fallback: .formal) == .formal)
        let slack = InsertionTarget(bundleID: "com.tinyspeck.slackmacgap")
        #expect(DictationStyles.style(for: slack, fallback: .formal) == .casual, "an app's own style still wins")
    }
}

/// B7: Autocomplete's battery choices and Labs.
struct AutocompleteBatteryChoicesTests {
    @Test func lowPowerModeKeepsSuggestionsOnASmallerModelByDefault() throws {
        let battery = MindoraConfig.Autocomplete.Battery()
        #expect(battery.lowPower == .smallerModel && battery.lowBatteryCounts && !battery.longerPause)
        let old = try JSONDecoder().decode(MindoraConfig.Autocomplete.Battery.self, from: Data(#"{"onDemandOnly": true}"#.utf8))
        #expect(old.onDemandOnly && old.lowPower == .smallerModel, "an older config keeps its choice and gets the new defaults")
        let chosen = try JSONDecoder().decode(
            MindoraConfig.Autocomplete.Battery.self, from: Data(#"{"lowPower": "pause", "longerPause": true, "lowBatteryCounts": false}"#.utf8))
        #expect(chosen.lowPower == .pause && chosen.longerPause && !chosen.lowBatteryCounts)
        let round = try JSONDecoder().decode(MindoraConfig.Autocomplete.Battery.self, from: JSONEncoder().encode(chosen))
        #expect(round == chosen)
    }

    @Test func screenTextStaysOnUntilTurnedOff() throws {
        #expect(MindoraConfig.Autocomplete.Labs().screenText)
        let off = try JSONDecoder().decode(MindoraConfig.Autocomplete.Labs.self, from: Data(#"{"screenText": false}"#.utf8))
        #expect(!off.screenText)
    }
}

/// B6 review fixes.
struct DictationLanguagesReviewTests {
    @Test func romanLettersOnlyWhereTheRomanizerWorks() {
        let tamil = DictationLanguages.options(for: ["en", "ta"])
        #expect(tamil.allSatisfy { $0.script == nil }, "Tamil stays in its own script: nothing to choose")
        #expect(!DictationLanguages.offersScript(["en", "ta"]))
        #expect(DictationLanguages.options(for: ["en", "mr"]).first { $0.id == "mr+en" }?.script == .roman, "Marathi is Devanagari")
    }

    @Test func theLabelSaysTheWayYouChose() {
        var dictation = MindoraConfig.Dictation(language: "auto")
        dictation.spokenLanguages = ["en", "es"]
        dictation.dictateIn = "es"
        #expect(dictation.languageLabel == "Spanish")
        #expect(LanguageGuess.label(for: "hola, nos vemos mañana", configured: dictation.languageLabel) == "Spanish")
        dictation.dictateIn = nil
        dictation.script = .roman
        #expect(dictation.languageLabel == "Mixed", "without a choice, the old names")
    }

    @Test func soFarReadsClausesAndCommonNegations() {
        #expect(LiveOutcome.scan(["We can't go ahead with that."]) == LiveOutcome.Counts(decisions: 0, todos: 0))
        #expect(LiveOutcome.scan(["No problem, I'll send it tonight."]).todos == 1)
        #expect(LiveOutcome.scan(["Haan na, I'll share the deck."]).todos == 1)
    }
}

/// B7 review fixes for dictation's languages.
struct DictationLanguagesB7ReviewTests {
    @Test func aScriptChangeChangesTheName() {
        let spoken = ["en", "hi", "gu"]
        #expect(DictationLanguages.current(spoken: spoken, language: "hi", chosen: "hi+en", script: .native)?.title == "Hindi")
        #expect(DictationLanguages.current(spoken: spoken, language: "hi", chosen: "hi", script: .roman)?.title == "Hinglish")
        #expect(DictationLanguages.current(spoken: spoken, language: "auto", chosen: "auto", script: .native)?.title == "Automatic")
    }

    @Test func automaticOverOtherLanguagesDoesntCallThemEnglish() {
        #expect(LanguageGuess.label(for: "hola, nos vemos mañana", configured: "Automatic", spoken: ["en", "es"]) == "Automatic")
        #expect(LanguageGuess.label(for: "Thanks for the deck", configured: "Automatic", spoken: ["en", "hi"]) == "English")
        #expect(LanguageGuess.label(for: "kal ki meeting ko move karte hain", configured: "Automatic", spoken: ["en", "es", "hi"]) == "Hinglish")
    }

    @Test func onlyMixedImpliesHindiAndGujarati() throws {
        let mac = DictationLanguages.fromMac()
        let automatic = try JSONDecoder().decode(MindoraConfig.Dictation.self, from: Data(#"{"language": "auto", "script": "native"}"#.utf8))
        #expect(automatic.spokenLanguages == mac)
        let mixed = try JSONDecoder().decode(MindoraConfig.Dictation.self, from: Data(#"{"language": "auto", "script": "roman"}"#.utf8))
        #expect(mixed.spokenLanguages.contains("hi") && mixed.spokenLanguages.contains("gu"))
    }
}

/// New installs: Mixed, with the languages it hears listed.
struct DictationNewInstallTests {
    @Test func aNewInstallListsWhatMixedHears() {
        #expect(DictationLanguages.newInstall(["en-US"]) == ["en", "hi", "gu"])
        let fresh = MindoraConfig.Dictation()
        #expect(fresh.language == "auto" && fresh.spokenLanguages.contains("hi") && fresh.spokenLanguages.contains("gu"))
        #expect(DictationLanguages.current(spoken: fresh.spokenLanguages, language: fresh.language, chosen: nil, script: fresh.script)?.id == "auto")
    }
}

/// B9 review: a saved English-only list beside Mixed.
struct DictationSavedListTests {
    @Test func englishAloneBesideMixedGetsWhatMixedHears() throws {
        let saved = try JSONDecoder().decode(
            MindoraConfig.Dictation.self, from: Data(#"{"spokenLanguages": ["en"], "language": "auto", "script": "roman"}"#.utf8))
        #expect(saved.spokenLanguages == ["en", "hi", "gu"])
        let english = try JSONDecoder().decode(MindoraConfig.Dictation.self, from: Data(#"{"spokenLanguages": ["en"], "language": "en"}"#.utf8))
        #expect(english.spokenLanguages == ["en"])
    }
}

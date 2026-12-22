import Foundation
import Synchronization
import Testing

@testable import MindoraCore

// MQ5: personal profiles. Your style per kind of app, two of your own examples, rules from your
// edits and your Hinglish spellings, learned from sealed text and applied only once turned on.
// Made-up text only.

func pair(_ id: Int64, _ category: AppCategory, heard: String, typed: String? = nil, kept: String, language: String? = nil) -> DictationPair {
    DictationPair(dictationID: id, created: Date(), category: category, language: language, heard: heard, typed: typed ?? kept, kept: kept)
}

@Suite struct StyleTraitsTests {
    @Test func traitsBecomeRulesOnlyWithEnoughDictations() {
        let chat = ["ok see you soon", "haan kal pakka 👍", "running late", "kya scene hai yaar", "sounds good", "will ping you"]
        let traits = StyleTraits.measure(chat)
        #expect(traits.samples == 6 && traits.lowercaseStarts == 1 && traits.noFinalPeriod == 1)
        #expect(traits.rules.contains("Starts lowercase.") && traits.rules.contains("No final period.") && traits.rules.contains("Short sentences."))
        #expect(traits.rules.count <= 4)
        #expect(StyleTraits.measure(Array(chat.prefix(3))).rules.isEmpty)
        let email = Array(
            repeating: "Thank you for the detailed update on the vendor contracts and the revised timeline for the migration work that we discussed with the team.",
            count: 5)
        #expect(StyleTraits.measure(email).rules == ["Long, complete sentences."])
    }

    @Test func examplesAreTheMostSimilarInTheSameKindOfApp() {
        let index = DictationExamples(pairs: [
            pair(1, .chat, heard: "can you send the deck before the call", kept: "can u send the deck before the call"),
            pair(2, .chat, heard: "running late for the standup", kept: "running late for standup 🙏"),
            pair(3, .email, heard: "can you send the deck before the call", kept: "Could you send the deck before the call?"),
            pair(4, .chat, heard: "lunch tomorrow", typed: "Lunch tomorrow.", kept: "a completely different and much much longer message about other things"),
        ])
        let found = index.examples(for: "please send the deck today", category: .chat)
        #expect(found.first == StyleExample(heard: "can you send the deck before the call", kept: "can u send the deck before the call"))
        #expect(!found.contains { $0.kept.hasPrefix("Could") })
        // A pair rewritten past style (much longer than typed) isn't an example.
        #expect(index.examples(for: "lunch tomorrow", category: .chat).isEmpty)
        #expect(index.examples(for: "nothing shared here", category: .chat).isEmpty)
        let long = DictationExamples(pairs: [pair(5, .notes, heard: String(repeating: "word ", count: 100), kept: String(repeating: "word ", count: 100))])
        #expect(long.examples(for: "word", category: .notes).first?.kept.count == DictationExamples.exampleLimit)
    }

    @Test func theSameChangeThreeTimesBecomesAProposal() {
        let edits = (1...3).map { pair(Int64($0), .chat, heard: "okay see you", typed: "Okay, see you.", kept: "ok, see you") }
        let proposals = EditRules.proposals(edits)
        #expect(proposals.contains { $0.id == "chat:okay→ok" && $0.rule == "Write \u{201C}ok\u{201D}, not \u{201C}okay\u{201D}." && $0.seen == 3 })
        #expect(proposals.contains { $0.id == "chat:lowercase" } && proposals.contains { $0.id == "chat:period" })
        #expect(EditRules.proposals(Array(edits.prefix(2))).isEmpty)
        #expect(!EditRules.proposals(edits, dismissed: ["chat:okay→ok"]).contains { $0.id == "chat:okay→ok" })
        #expect(!EditRules.proposals(edits, existing: [.chat: ["Starts lowercase."]]).contains { $0.id == "chat:lowercase" })
        let signed = (1...3).map { pair(Int64($0), .email, heard: "", typed: "See the attached plan.\nThanks", kept: "See the attached plan.") }
        #expect(EditRules.proposals(signed).contains { $0.id == "email:signoff" && $0.rule == "No sign-off." })
    }
}

@Suite struct PersonalSpellingsTests {
    @Test func aClearFavouriteWinsAndEnglishIsLeftAlone() {
        let texts = [
            "nahi yaar kal meeting hai", "abhi nahi ho payega bhai", "main nahi aa raha kal", "nahi chahiye mujhe abhi", "theek hai nahin karte",
            // English text never teaches spellings.
            "meat and mat and meet",
        ]
        let spellings = PersonalSpellings(texts: texts)
        #expect(spellings.preferred["nahin"] == "nahi")
        #expect(spellings.respell("Nahin yaar, nahin.") == ("Nahi yaar, nahi.", 2))
        #expect(spellings.preferred["meat"] == nil && spellings.preferred["mat"] == nil)
        // No clear favourite (60%): nothing swapped.
        let split = PersonalSpellings(texts: ["kya hai yaar", "kya hua bhai", "kia hai bhai", "kya scene hai", "kia hua yaar"])
        #expect(split.preferred.isEmpty)
    }
}

@Suite struct PersonalProfilesTests {
    func storeWithPairs(_ pairs: [(AppCategory, String, String)]) async throws -> Store {
        let store = try Store.inMemory()
        store.useDictationCrypto(FakeHistoryCrypto())
        for (index, item) in pairs.enumerated() {
            let saved = try await store.saveDictation(StoredDictation(bundleID: "com.tinyspeck.slackmacgap", text: item.2))
            try await store.saveDictationEdit(
                dictationID: saved.id!, category: item.0, language: "English", heard: item.1, typed: item.2, kept: item.2, words: 3, changed: 0,
                at: Date().addingTimeInterval(Double(index)))
        }
        return store
    }

    @Test func styleAppliesOnlyWithTheCardOn() async throws {
        let store = try await storeWithPairs([
            (.chat, "can you send the deck", "can u send the deck"), (.chat, "ok see you at five", "ok see u at 5"),
            (.chat, "running late", "running late"), (.chat, "lunch at one", "lunch at 1"), (.chat, "call me later", "call me later"),
        ])
        let settings = Mutex(MindoraConfig.Quality())
        let stats = StatBatcher(store: store)
        let profiles = PersonalProfiles(store: store, settings: { settings.withLock { $0 } }, stats: stats)
        await profiles.refresh()
        let context = DictationContext(kind: .dictate, target: InsertionTarget(bundleID: "com.tinyspeck.slackmacgap"))
        #expect(await profiles.personalization(for: context, heard: "please send the deck") == nil)
        settings.withLock { $0.styleCards["chat"] = .init(enabled: true) }
        let personal = try #require(await profiles.personalization(for: context, heard: "please send the deck"))
        // No rules written yet: the measured ones.
        #expect(personal.rules.contains("Starts lowercase.") && personal.rules.contains("No final period."))
        #expect(personal.examples.first == StyleExample(heard: "can you send the deck", kept: "can u send the deck"))
        // Your own rules win; examples can be turned off; other apps and command mode get nothing.
        settings.withLock { $0.styleCards["chat"] = .init(enabled: true, rules: ["Hinglish is fine."], examples: false) }
        #expect(await profiles.personalization(for: context, heard: "x") == DictationPersonalization(rules: ["Hinglish is fine."], examples: []))
        let mail = DictationContext(kind: .dictate, target: InsertionTarget(bundleID: "com.apple.mail"))
        #expect(await profiles.personalization(for: mail, heard: "x") == nil)
        #expect(await profiles.personalization(for: DictationContext(kind: .command, target: context.target), heard: "x") == nil)
        #expect(await profiles.allTraits()[.chat]?.samples == 5)
        // The romanizer's counts.
        await profiles.tidied(romanizing: true, fellBack: true)
        await profiles.tidied(romanizing: false, fellBack: false)
        await stats.flush()
        let counters = Dictionary(try await store.statCounters(from: nil).map { ($0.name, $0.count) }, uniquingKeysWith: +)
        #expect(counters[StatName.dictationRomanized] == 1 && counters[StatName.dictationRomanizeFallback] == 1)
    }

    @Test func cleanupCarriesTheCardAndRomanizedWordsTakeYourSpelling() async throws {
        let profile = FakePersonal(
            personal: DictationPersonalization(rules: ["Starts lowercase."], examples: [StyleExample(heard: "kal milte hai", kept: "kal milte hain")]))
        let asked = Mutex<[ChatRequest]>([])
        let processor = LocalDictationProcessor(
            complete: { request in
                asked.withLock { $0.append(request) }
                return ChatReply(text: "nahin yaar, kal milte hain", provider: .ollama, model: "m")
            },
            settings: { MindoraConfig.Dictation() }, personal: profile)
        let context = DictationContext(kind: .dictate, target: InsertionTarget(bundleID: "net.whatsapp.WhatsApp"), language: "hi", script: .roman)
        let result = await processor.tidy("नहीं यार कल मिलते हैं", context: context)
        #expect(result.text == "nahi yaar, kal milte hain")
        let system = try #require(asked.withLock { $0.first }?.messages.first?.content)
        #expect(system.contains("Their own style in this kind of app, from what they kept: Starts lowercase."))
        #expect(system.contains("- Heard \"kal milte hai\", they kept \"kal milte hain\""))
        #expect(profile.reports.withLock { $0 } == [true])
        // An answer that copies the examples' format is refused.
        #expect(throws: DictationReply.Unusable.self) {
            try DictationReply.accept(
                ChatReply(text: "They kept \"kal milte hain\"", provider: .ollama, model: "m"), input: "kal milte hain", romanizing: false)
        }
    }
}

/// A profile that returns what it's given and remembers what it was told.
final class FakePersonal: DictationPersonalizing {
    let personal: DictationPersonalization?
    let reports = Mutex<[Bool]>([])
    init(personal: DictationPersonalization?) { self.personal = personal }
    func personalization(for context: DictationContext, heard: String) async -> DictationPersonalization? { personal }
    func respell(_ text: String) async -> (text: String, changed: Int) {
        (text.replacingOccurrences(of: "nahin", with: "nahi"), text.contains("nahin") ? 1 : 0)
    }
    func tidied(romanizing: Bool, fellBack: Bool) async { reports.withLock { $0.append(romanizing) } }
}

@Suite struct CategoryWordChoiceTests {
    @Test func aKindOfAppsOwnWordsWeighMoreOnceTheyreEnough() async throws {
        let store = try Store.inMemory()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        // A field's text is kept to 2,000 characters: several chats, then.
        let chat = String(repeating: "see you there tonight bro ", count: 76)
        for field in 1...6 {
            await history.record(chat + "\(field)", bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", field: "chat-\(field)", accepted: false)
        }
        let work = String(repeating: "see you there at the review ", count: 30)
        await history.record(work, bundleID: "com.apple.mail", appName: "Mail", field: "f2", accepted: false)
        let counts = await history.countsByCategory
        #expect(WordChoice.holdsEnough(try #require(counts[.chat])))
        #expect(!WordChoice.holdsEnough(try #require(counts[.email])))
        let global = await history.bias(before: "see you there ", strength: 1)
        let inChat = await history.bias(before: "see you there ", strength: 1, category: .chat)
        let inMail = await history.bias(before: "see you there ", strength: 1, category: .email)
        #expect(inMail == global)  // Too few words in Mail: the global nudges.
        #expect(inChat != global)
        #expect(inChat.first?.text == " tonight")
        // Rebuilt from the sealed rows, the same.
        await history.rebuildCounts()
        #expect(await history.bias(before: "see you there ", strength: 1, category: .chat) == inChat)
    }

    @Test func blendingWeighsTheLocalNudgesAndDropsNothingStrange() {
        let local = [CompletionBias(after: nil, text: " tonight", logit: 1.5)]
        let global = [CompletionBias(after: nil, text: " at", logit: 1.5), CompletionBias(after: nil, text: " tonight", logit: 0.5)]
        let blended = WordChoice.blend(global: global, local: local)
        #expect(blended.map(\.text) == [" tonight", " at"])
        #expect(abs(blended[0].logit - (1.5 * 0.7 + 0.5 * 0.3)) < 0.0001 && abs(blended[1].logit - 0.45) < 0.0001)
    }
}

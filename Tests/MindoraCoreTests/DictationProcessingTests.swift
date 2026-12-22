import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A local model for dictation: answers with a script, records each request, can be slow or fail.
final class DictationModelScript: Sendable {
    private let requests = Mutex<[ChatRequest]>([])
    private let answer: @Sendable (ChatRequest) throws -> String
    private let delay: Duration?
    private let stopReason: String?

    init(delay: Duration? = nil, stopReason: String? = "stop", answer: @escaping @Sendable (ChatRequest) throws -> String) {
        self.answer = answer
        self.delay = delay
        self.stopReason = stopReason
    }

    /// Always the same answer.
    convenience init(_ text: String, stopReason: String? = "stop") {
        self.init(stopReason: stopReason) { _ in text }
    }

    var seen: [ChatRequest] { requests.withLock { $0 } }
    var system: String { seen.last?.messages.first?.content ?? "" }
    var user: String { seen.last?.messages.last?.content ?? "" }

    var complete: LocalDictationProcessor.Complete {
        { request in
            self.requests.withLock { $0.append(request) }
            if let delay = self.delay { try await Task.sleep(for: delay) }
            let text = try self.answer(request)
            return ChatReply(
                text: text, provider: request.model?.provider ?? .ollama, model: request.model?.model ?? "gemma4:26b",
                stopReason: self.stopReason)
        }
    }
}

/// A clock the tests move by hand.
final class DictationTestClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 = $0.advanced(by: duration) } }
}

private func ollama(_ models: [String], reachable: Bool = true) -> ProviderStatus {
    ProviderStatus(id: .ollama, name: "Ollama", kind: .local, allowed: true, reachable: reachable, models: models, error: nil)
}

/// The models on the Mac this was built on.
private let installed = ollama([
    "llama3.2:3b", "gemma4:e2b-mlx", "gemma4:12b-mlx", "qwen3.6:35b-a3b-coding-nvfp4", "nomic-embed-text:latest", "gemma4:26b",
])

private func processor(
    _ model: DictationModelScript, settings: MindoraConfig.Dictation = MindoraConfig.Dictation(), servers: [ProviderStatus]? = [installed],
    budget: Duration = .seconds(5)
) -> LocalDictationProcessor {
    let chooser = servers.map { list in FastModelChooser { list } }
    return LocalDictationProcessor(complete: model.complete, settings: { settings }, fastModel: chooser, budget: budget)
}

private func context(
    _ bundleID: String? = nil, app: String? = nil, title: String? = nil, url: String? = nil, before: String? = nil,
    selection: String? = nil, clipboard: String? = nil, kind: DictationKind = .dictate, language: String = "en",
    script: MindoraConfig.TranscriptScript = .roman
) -> DictationContext {
    let target = InsertionTarget(
        bundleID: bundleID, appName: app, textBeforeCaret: before, hasSelection: selection != nil, selectedText: selection,
        windowTitle: title, url: url)
    return DictationContext(kind: kind, target: target, language: language, script: script, clipboard: clipboard)
}

private func settings(cleanup: Bool = true, styles: [String: DictationStyle] = [:], dictionary: [DictionaryEntry] = []) -> MindoraConfig.Dictation {
    var settings = MindoraConfig.Dictation()
    settings.cleanup = cleanup
    settings.styles = styles
    settings.dictionary = dictionary
    return settings
}

// MARK: - Cheap fixes

@Suite struct DictationCleanupTests {
    @Test(arguments: [
        ("Um, I think we should go.", "I think we should go."),
        ("So, um, I think we should go.", "So, I think we should go."),
        ("I was, um, thinking we could meet.", "I was thinking we could meet."),
        ("Um, so, uh, I think, you know, we should go.", "So, I think we should go."),
        ("I mean, you know, it's fine.", "I mean, it's fine."),
        ("I think uh we should go", "I think we should go"),
        ("We should go, uh.", "We should go."),
        ("Yes. Um. Okay.", "Yes. Okay."),
        ("Um, we should ship it.", "We should ship it."),
        ("Send the uh... report today", "Send the report today"),
        ("Hmm, not sure about that.", "Not sure about that."),
        ("I mean, uh", "I mean"),
        ("um", ""),
        ("It was, you know, pretty bad.", "It was pretty bad."),
        ("You know, I like it.", "I like it."),
        ("It's hard, you know?", "It's hard."),
        ("We went to the store, you know, the big one.", "We went to the store, the big one."),
    ])
    func removesFillers(_ input: String, _ expected: String) {
        #expect(DictationCleanup.cheapFixes(input) == expected)
    }

    @Test(arguments: [
        "Do you know where it is?", "You know what I mean.", "If you know, call me.", "I like, like, this one.",
        "Take him to the ER now.", "Uh-huh, sounds good.", "As you know, the budget is tight.",
    ])
    func keepsWhatIsMeant(_ input: String) {
        #expect(DictationCleanup.cheapFixes(input) == input)
    }

    @Test(arguments: [
        ("Send the the report", "Send the report"),
        ("The the plan is ready", "The plan is ready"),
        ("I, I think so", "I think so"),
        ("we we we should go", "we should go"),
        ("I know that that is true", "I know that that is true"),
        ("very very good", "very very good"),
        ("jaldi jaldi karo", "jaldi jaldi karo"),
        ("bye bye", "bye bye"),
        ("send report report", "send report report"),
    ])
    func collapsesStumbles(_ input: String, _ expected: String) {
        #expect(DictationCleanup.cheapFixes(input) == expected)
    }

    @Test(arguments: [
        ("Hi John new line how are you", "Hi John\nhow are you"),
        ("Thanks. New line. Bye.", "Thanks.\nBye."),
        ("Dear team, new paragraph, the launch is Friday.", "Dear team,\n\nthe launch is Friday."),
        ("first item new line second item new line", "first item\nsecond item\n"),
        ("new line new line done", "\n\ndone"),
        ("Hello newline world", "Hello\nworld"),
        ("Add a new line here", "Add a new line here"),
        ("Remove the new line character", "Remove the new line character"),
        ("Each new line of code needs a test", "Each new line of code needs a test"),
    ])
    func obeysSpokenCommands(_ input: String, _ expected: String) {
        #expect(DictationCleanup.cheapFixes(input) == expected)
    }

    @Test func keepsEverythingElse() {
        for text in ["Let's meet at 3:30 with Priya, okay?", "मैं कल ऑफिस जाऊंगा।", "Costs $4.50 (plus tax) — fine", "Nice :)"] {
            #expect(DictationCleanup.cheapFixes(text) == text)
        }
        #expect(DictationCleanup.cheapFixes("  Okay , great  ") == "Okay, great")
    }
}

// MARK: - Styles

@Suite struct DictationStyleTests {
    @Test(arguments: [
        ("com.tinyspeck.slackmacgap", DictationStyle.casual), ("net.whatsapp.WhatsApp", .casual), ("com.apple.MobileSMS", .casual),
        ("com.hnc.Discord", .casual), ("ru.keepcoder.Telegram", .casual), ("com.microsoft.teams2", .casual),
        ("com.apple.mail", .formal), ("com.microsoft.Outlook", .formal), ("com.readdle.SparkDesktop", .formal),
        ("com.superhuman.electron", .formal),
        ("com.apple.Terminal", .verbatim), ("com.googlecode.iterm2", .verbatim), ("com.mitchellh.ghostty", .verbatim),
        ("dev.warp.Warp-Stable", .verbatim), ("net.kovidgoyal.kitty", .verbatim), ("com.github.wez.wezterm", .verbatim),
        ("org.alacritty", .verbatim), ("com.apple.dt.Xcode", .verbatim), ("com.microsoft.VSCode", .verbatim),
        ("com.todesktop.230313mzl4w4u92", .verbatim), ("dev.zed.Zed", .verbatim), ("com.jetbrains.pycharm", .verbatim),
        ("com.apple.Notes", .neutral), ("md.obsidian", .neutral),
    ])
    func appsHaveDefaults(_ bundleID: String, _ style: DictationStyle) {
        #expect(DictationStyles.style(for: InsertionTarget(bundleID: bundleID)) == style)
    }

    @Test(arguments: [
        ("https://mail.google.com/mail/u/0/#inbox", DictationStyle.formal), ("https://outlook.office.com/mail/", .formal),
        ("https://outlook.live.com/mail/0/", .formal), ("https://web.whatsapp.com/", .casual),
        ("https://app.slack.com/client/T1/C2", .casual), ("https://discord.com/channels/1/2", .casual),
        ("https://ptb.discord.com/channels/1", .casual), ("https://web.telegram.org/k/", .casual),
        ("https://github.com/owner/repo/pull/1", .neutral), ("https://colab.research.google.com/drive/1", .neutral),
        ("https://www.example.com/form", .neutral),
    ])
    func websitesCountByHost(_ url: String, _ style: DictationStyle) {
        #expect(DictationStyles.style(for: InsertionTarget(bundleID: "com.google.Chrome", url: url)) == style)
    }

    @Test func yoursWin() {
        let gmail = InsertionTarget(bundleID: "com.google.Chrome", url: "https://mail.google.com/mail/u/0")
        let whatsapp = InsertionTarget(bundleID: "com.google.Chrome", url: "https://web.whatsapp.com/")
        #expect(DictationStyles.style(for: InsertionTarget(bundleID: "com.apple.mail"), overrides: ["com.apple.mail": .casual]) == .casual)
        #expect(DictationStyles.style(for: InsertionTarget(bundleID: "com.apple.Notes"), overrides: ["com.apple.notes": .formal]) == .formal)
        #expect(DictationStyles.style(for: gmail, overrides: ["mail.google.com": .neutral]) == .neutral)
        #expect(DictationStyles.style(for: gmail, overrides: ["https://mail.google.com/": .casual]) == .casual)
        // A parent domain of yours covers its subdomains; the most specific entry wins.
        #expect(DictationStyles.style(for: gmail, overrides: ["google.com": .casual]) == .casual)
        #expect(DictationStyles.style(for: gmail, overrides: ["google.com": .casual, "mail.google.com": .formal]) == .formal)
        // Your style for the browser beats the built-in one for the site.
        #expect(DictationStyles.style(for: whatsapp, overrides: ["com.google.Chrome": .formal]) == .formal)
        // A family of apps.
        #expect(DictationStyles.style(for: InsertionTarget(bundleID: "com.jetbrains.pycharm"), overrides: ["com.jetbrains": .neutral]) == .neutral)
        // An app's own web view isn't a website: Slack stays casual on a GitHub link.
        #expect(DictationStyles.style(for: InsertionTarget(bundleID: "com.tinyspeck.slackmacgap", url: "https://github.com/x")) == .casual)
        #expect(DictationStyles.style(for: InsertionTarget()) == .neutral)
    }

    @Test func readsHosts() {
        #expect(DictationStyles.host(of: "https://www.mail.google.com/mail/u/0") == "mail.google.com")
        #expect(DictationStyles.host(of: "mail.google.com") == "mail.google.com")
        #expect(DictationStyles.host(of: "about:blank") == nil)
        #expect(DictationStyles.host(of: "") == nil)
        #expect(DictationStyles.host(of: nil) == nil)
    }
}

// MARK: - The fast model

@Suite struct FastModelTests {
    @Test func picksTheSmallestChatModel() {
        #expect(FastModelChooser.pick(from: [installed]) == ModelChoice(provider: .ollama, model: "gemma4:e2b-mlx"))
        // Nothing small: the router decides.
        #expect(FastModelChooser.pick(from: [ollama(["nomic-embed-text", "gemma4:26b", "qwen3:30b-a3b", "qwen2.5-coder:1.5b"])]) == nil)
        // 1B-class models only when there's nothing between 1.5 and 4B.
        #expect(FastModelChooser.pick(from: [ollama(["llama3.2:1b", "llama3.2:3b"])])?.model == "llama3.2:3b")
        #expect(FastModelChooser.pick(from: [ollama(["gemma3:1b", "gemma4:12b"])])?.model == "gemma3:1b")
        // Too small, base models, safety classifiers and thinking-only models aren't picked.
        #expect(FastModelChooser.pick(from: [ollama(["qwen3.5:0.8b", "lfm3-1.7b-base", "llama-guard3:1b", "qwen3-4b-thinking-2507"])]) == nil)
        // Names without a size.
        #expect(FastModelChooser.pick(from: [ollama(["phi4-mini", "gemma4:26b"])])?.model == "phi4-mini")
        #expect(FastModelChooser.pick(from: [ollama(["mistral-small:latest", "minicpm-v:latest"])]) == nil)
        // On a tie, the MLX build.
        #expect(FastModelChooser.pick(from: [ollama(["gemma4:e2b", "gemma4:e2b-mlx"])])?.model == "gemma4:e2b-mlx")
    }

    @Test func usesOnlyReachableLocalServers() {
        let lmStudio = ProviderStatus(id: .lmStudio, name: "LM Studio", kind: .local, allowed: true, reachable: true, models: ["google/gemma-4-e2b"], error: nil)
        let down = ProviderStatus(id: .lmStudio, name: "LM Studio", kind: .local, allowed: true, reachable: false, models: ["qwen3.5-2b"], error: "refused")
        let cloud = ProviderStatus(id: .openAI, name: "OpenAI", kind: .cloud, allowed: true, reachable: true, models: ["gpt-4o-mini"], error: nil)
        #expect(FastModelChooser.pick(from: [lmStudio, ollama(["gemma4:e2b"])]) == ModelChoice(provider: .lmStudio, model: "google/gemma-4-e2b"))
        #expect(FastModelChooser.pick(from: [down, cloud, ollama(["llama3.2:3b"])]) == ModelChoice(provider: .ollama, model: "llama3.2:3b"))
        #expect(FastModelChooser.pick(from: [cloud]) == nil)
    }

    @Test(arguments: [
        ("gemma4:e2b-mlx", 2.0), ("llama3.2:3b", 3), ("qwen3:30b-a3b", 30), ("gemma-3-270m", 0.27), ("mixtral:8x7b", 56),
        ("Llama-3.2-1B-Instruct-4bit", 1), ("qwen3.5-0.8b", 0.8), ("google/gemma-4-e4b", 4), ("gemma4:26b", 26),
    ])
    func readsSizesFromNames(_ name: String, _ billions: Double) {
        #expect(FastModelChooser.parameters(in: name) == billions)
    }

    @Test func sizeUnknownWithoutOne() {
        #expect(FastModelChooser.parameters(in: "phi4-mini") == nil)
        #expect(FastModelChooser.parameters(in: "qwen3.6:latest") == nil)
    }

    @Test func keepsThePickForAMinute() async {
        let clock = DictationTestClock()
        let asked = Mutex(0)
        let servers = Mutex([installed])
        let chooser = FastModelChooser(now: { clock.now }) {
            asked.withLock { $0 += 1 }
            return servers.withLock { $0 }
        }
        #expect(await chooser.choice()?.model == "gemma4:e2b-mlx")
        clock.advance(.seconds(30))
        #expect(await chooser.choice()?.model == "gemma4:e2b-mlx")
        #expect(asked.withLock { $0 } == 1)
        clock.advance(.seconds(31))
        servers.withLock { $0 = [ollama(["llama3.2:3b"])] }
        #expect(await chooser.choice()?.model == "llama3.2:3b")
        #expect(asked.withLock { $0 } == 2)
        await chooser.forget()
        _ = await chooser.choice()
        #expect(asked.withLock { $0 } == 3)
        // No pick is kept only briefly, so a server started meanwhile is noticed.
        servers.withLock { $0 = [] }
        clock.advance(.seconds(61))
        #expect(await chooser.choice() == nil)
        servers.withLock { $0 = [installed] }
        clock.advance(.seconds(11))
        #expect(await chooser.choice()?.model == "gemma4:e2b-mlx")
    }
}

// MARK: - Processing

@Suite struct DictationProcessorTests {
    @Test func asksTheFastModelPrivatelyWithoutThinking() async throws {
        let model = DictationModelScript("I think we should ship it on Friday.")
        let text = await processor(model).process("um I think we should ship it on Friday", context: context("com.apple.Notes", app: "Notes"))
        #expect(text == "I think we should ship it on Friday.")
        let request = try #require(model.seen.first)
        #expect(model.seen.count == 1)
        #expect(request.purpose == .dictation && request.privacy == .local && !request.thinking)
        #expect(request.model == ModelChoice(provider: .ollama, model: "gemma4:e2b-mlx"))
        #expect((64...200).contains(request.maxTokens))
        // The cheap fixes come first: the model never sees the filler.
        #expect(model.user == "<dictation>\nI think we should ship it on Friday\n</dictation>")
    }

    @Test func appliesYourDictionaryFirstAndAgainAfter() async throws {
        let dictionary = [DictionaryEntry(heard: "mind ora", write: "Mindora"), DictionaryEntry(heard: "cloud code", write: "Claude Code")]
        let model = DictationModelScript("I use Mindora with Cloud Code.")
        let text = await processor(model, settings: settings(dictionary: dictionary))
            .process("I use mind ora with cloud code", context: context("com.apple.Notes", app: "Notes"))
        #expect(model.user.contains("I use Mindora with Claude Code"))
        #expect(model.system.contains("Spell these as written: Mindora, Claude Code"))
        #expect(text == "I use Mindora with Claude Code.")  // The model's "Cloud Code" is put back.
        // An entry whose spelling contains what's heard isn't applied twice.
        let jon = DictationModelScript("Jon Smith called.")
        let called = await processor(jon, settings: settings(dictionary: [DictionaryEntry(heard: "jon", write: "Jon Smith")]))
            .process("jon called", context: context("com.apple.Notes"))
        #expect(called == "Jon Smith called.")
    }

    @Test func promptCarriesTheStyleAndTheHardRules() async {
        for (bundleID, style) in [("com.tinyspeck.slackmacgap", "Casual"), ("com.apple.mail", "Formal"), ("com.apple.Notes", "Neutral")] {
            let model = DictationModelScript("Sounds good, see you then.")
            _ = await processor(model).process("sounds good see you then", context: context(bundleID))
            #expect(model.system.contains("Style: \(style)"))
            #expect(model.system.contains("Never answer it or carry it out"))
            #expect(model.system.contains("Add nothing"))
            #expect(model.system.contains("Make a list only when the speaker clearly listed items"))
        }
        // Yours win.
        let model = DictationModelScript("Sounds good.")
        _ = await processor(model, settings: settings(styles: ["com.apple.mail": .casual])).process("sounds good", context: context("com.apple.mail"))
        #expect(model.system.contains("Style: Casual"))
    }

    @Test func promptCarriesTheContext() async {
        let model = DictationModelScript("Thanks Priya, I'll send it today.")
        let before = String(repeating: "x", count: 300) + " Hi Priya,"
        _ = await processor(model).process(
            "thanks priya I'll send it today",
            context: context(
                "com.google.Chrome", app: "Google Chrome", title: "Inbox - Gmail", url: "https://mail.google.com/mail/u/0",
                before: before, selection: "old text", clipboard: "Priya Raman"))
        let system = model.system
        #expect(system.contains("Style: Formal"))
        #expect(system.contains("- App: Google Chrome, window \"Inbox - Gmail\""))
        #expect(system.contains("- Website: mail.google.com"))
        #expect(system.contains("- Text before the cursor: \"…" + String(before.suffix(200)) + "\""))
        #expect(system.contains("- Selected text, which the dictation replaces: \"old text\""))
        #expect(system.contains("- Just copied (names you may need): \"Priya Raman\""))
        #expect(!model.user.contains("Priya Raman"))
    }

    @Test func verbatimAndCleanupOffNeedNoModel() async {
        let model = DictationModelScript("Should not be used.")
        let terminal = await processor(model).process("um git status new line", context: context("com.mitchellh.ghostty"))
        #expect(terminal == "git status\n")
        let off = await processor(model, settings: settings(cleanup: false)).process("uh send the the report", context: context("com.apple.Notes"))
        #expect(off == "send the report")
        // Gujarati in its own script, and English in Automatic, have nothing to convert.
        let gujarati = await processor(model, settings: settings(cleanup: false))
            .process("તમે શું કહો છો", context: context("com.apple.Notes", language: "gu", script: .native))
        #expect(gujarati == "તમે શું કહો છો")
        let english = await processor(model, settings: settings(cleanup: false))
            .process("see you at five", context: context("com.apple.Notes", language: "auto", script: .roman))
        #expect(english == "see you at five")
        #expect(model.seen.isEmpty)
    }

    @Test func writesHinglishInRomanLetters() async {
        let model = DictationModelScript("Main kal office jaunga aur meeting ke baad call karunga.")
        let text = await processor(model).process(
            "मैं कल ऑफिस जाऊंगा और मीटिंग के बाद कॉल करूंगा", context: context("net.whatsapp.WhatsApp", language: "hi", script: .roman))
        #expect(text == "Main kal office jaunga aur meeting ke baad call karunga.")
        #expect(model.system.contains("Hinglish"))
        #expect(model.system.contains("Write English words in normal English spelling"))
        #expect(model.system.contains("becomes \"Haan, main kal aaunga, lekin meeting ke baad.\""))  // Punctuated while converted.
        #expect(model.system.contains("Style: Casual"))
        // Verbatim apps get the script only, in the same request.
        let terminal = DictationModelScript("haan, kal milte hain")
        let converted = await processor(terminal).process("हाँ, कल मिलते हैं", context: context("com.apple.Terminal", language: "hi"))
        #expect(converted == "haan, kal milte hain")
        #expect(terminal.system.contains("Change nothing but the script"))
        #expect(terminal.system.contains("becomes \"haan, main kal aaunga lekin meeting ke baad\""))
        #expect(!terminal.system.contains("Style:"))
        // Diacritics are chat spelling's: none.
        let accents = DictationModelScript("Bodh na updesho par ādhārit che")
        #expect(await processor(accents).process("બોધના ઉપદેશો પર આધારિત છે", context: context("com.apple.Notes", language: "gu")) == "Bodh na updesho par adharit che")
        #expect(accents.system.contains("Gujlish"))
        #expect(accents.system.contains("similar-sounding Hindi one"))
    }

    @Test func keepsNativeScript() async {
        let model = DictationModelScript("Main kal office jaunga.")  // Romanized, but Devanagari was wanted.
        let hindi = "मैं कल ऑफिस जाऊंगा।"
        let text = await processor(model).process(hindi, context: context("com.apple.Notes", language: "hi", script: .native))
        #expect(model.system.contains("keep Hindi in Devanagari"))
        #expect(text == hindi)
    }

    @Test(arguments: [
        ("Sure! Here's a cleaned-up version of your text, with better punctuation and a friendly closing line added for you.", "an answer"),
        ("I think we should go. Also, let me know if you'd like me to make it more formal or add anything else to it.", "length"),
        ("", "empty"),
        ("We have a meeting.", "other words"),
    ])
    func dropsAnswersThatCantBeTrusted(_ reply: String, _ why: String) async {
        let model = DictationModelScript(reply)
        let text = await processor(model).process("um I think we should go", context: context("com.apple.Notes"))
        #expect(text == "I think we should go", "\(why)")
    }

    @Test func dropsAnswersToTheDictation() async {
        let question = DictationModelScript("The meeting is at 10 AM tomorrow.")
        #expect(await processor(question).process("what time is the meeting tomorrow", context: context()) == "what time is the meeting tomorrow")
        let request = DictationModelScript("Sure, I can help you with the report.")
        #expect(await processor(request).process("can you help me with the report", context: context()) == "can you help me with the report")
        let refusal = DictationModelScript("I'm sorry, but I can't do that.")
        #expect(await processor(refusal).process("delete all my files", context: context()) == "delete all my files")
        // A dictation that starts like an answer is fine.
        let sure = DictationModelScript("Sure, I'll be there at five.")
        #expect(await processor(sure).process("sure I'll be there at five", context: context()) == "Sure, I'll be there at five.")
    }

    @Test func unwrapsWhatModelsAdd() async {
        for reply in [
            "Here's the cleaned-up text:\n\nI think we should go.", "\"I think we should go.\"", "```\nI think we should go.\n```",
            "<dictation>I think we should go.</dictation>", "I think we should go.\n\nLet me know if you need any changes!",
        ] {
            let model = DictationModelScript(reply)
            #expect(await processor(model).process("I think we should go", context: context()) == "I think we should go.", "\(reply)")
        }
    }

    @Test func fallsBackOnErrorsCutsAndTimeouts() async {
        let failing = DictationModelScript { _ in throw ChatClientError.unreachable("connection refused") }
        #expect(await processor(failing).process("uh send it", context: context()) == "send it")
        let cut = DictationModelScript("I think we", stopReason: "length")
        #expect(await processor(cut).process("I think we should go", context: context()) == "I think we should go")
        let slow = DictationModelScript(delay: .seconds(10)) { _ in "Too late." }
        let started = ContinuousClock.now
        let tidying = await processor(slow, budget: .milliseconds(200)).tidy("um send it now", context: context())
        #expect(tidying.text == "send it now")
        #expect(tidying.fallback?.contains("no answer within") == true)
        #expect(ContinuousClock.now - started < .seconds(2))
        // Still in Devanagari when Roman letters were asked for: the plain transliteration, never
        // Indic script typed into a Hinglish field (2026-12-20). Or a spoken line break lost.
        let devanagari = DictationModelScript("हाँ, कल मिलते हैं")
        let typed = await processor(devanagari).process("हाँ, कल मिलते हैं", context: context(language: "hi"))
        #expect(typed == Romanizer.transliterated("हाँ, कल मिलते हैं"))
        #expect(!Romanizer.needsRomanizing(typed))
        let merged = DictationModelScript("Hi John, how are you?")
        #expect(await processor(merged).process("hi john new line how are you", context: context()) == "hi john\nhow are you")
    }

    @Test func fallsBackToTheRoutersPickWhenTheFastModelFails() async throws {
        let model = DictationModelScript { request in
            if request.model != nil { throw ChatClientError.unreachable("model not found") }
            return "Send it now."
        }
        let tidying = await processor(model).tidy("send it now", context: context())
        #expect(tidying.text == "Send it now.")
        #expect(tidying.model == "ollama/gemma4:26b")
        #expect(model.seen.map(\.model) == [ModelChoice(provider: .ollama, model: "gemma4:e2b-mlx"), nil])
        // Without a fast model, requests leave the choice to the router.
        let plain = DictationModelScript("Send it now.")
        _ = await processor(plain, servers: [ollama(["gemma4:26b"])]).process("send it now", context: context())
        #expect(plain.seen.first?.model == nil)
    }

    @Test func keepsLineBreaksAndFormatsLists() async {
        let edges = DictationModelScript("Thanks for the update.")
        #expect(await processor(edges).process("new line thanks for the update new line", context: context()) == "\nThanks for the update.\n")
        let list = DictationModelScript("My shopping list:\n1. Milk\n2. Eggs\n3. Bread")
        #expect(
            await processor(list).process("my shopping list is one milk two eggs three bread", context: context())
                == "My shopping list:\n1. Milk\n2. Eggs\n3. Bread")
    }

    @Test func warmsUpTheFastModel() async {
        let model = DictationModelScript("Hi")
        await processor(model).warmUp()
        #expect(model.seen.first?.model == ModelChoice(provider: .ollama, model: "gemma4:e2b-mlx"))
        #expect(model.seen.first?.maxTokens == 1)
        // The tidying prompt's fixed part, so it's in the server's prompt cache too.
        let rules = DictationModelScript("I think so.")
        _ = await processor(rules).process("I think so", context: context("com.tinyspeck.slackmacgap"))
        let fixedPart = rules.system.components(separatedBy: "Style: ")[0]
        #expect(fixedPart.count > 300)
        #expect(model.system.hasPrefix(fixedPart))
    }
}

// MARK: - Command mode

@Suite struct DictationCommandTests {
    @Test func rewritesTheSelection() async throws {
        let model = DictationModelScript("Here's a polite version:\n\nCould you please send me the file?")
        let text = try await processor(model).command(
            "um make this polite", selection: "hey send me the file now\n", context: context("com.apple.mail", app: "Mail", kind: .command))
        #expect(text == "Could you please send me the file?\n")  // The selection's line break stays.
        #expect(model.system.contains("Rewrite the selected text following the instruction"))
        #expect(model.system.contains("Formal"))
        #expect(model.system.contains("- App: Mail"))
        #expect(model.user == "Instruction: make this polite\n\n<selection>\nhey send me the file now\n</selection>")
        let request = try #require(model.seen.first)
        #expect(request.purpose == .dictation && request.privacy == .local && !request.thinking)
        #expect(request.model == ModelChoice(provider: .ollama, model: "gemma4:e2b-mlx"))
    }

    @Test func draftsAtTheCaret() async throws {
        let model = DictationModelScript("Thank you so much, Priya!\nIt really helped.")
        let text = try await processor(model).command(
            "write a two-line thank-you to Priya", selection: nil, context: context("com.tinyspeck.slackmacgap", kind: .command))
        #expect(text == "Thank you so much, Priya!\nIt really helped.")
        #expect(model.system.contains("Write that text"))
        #expect(model.system.contains("Casual"))
        #expect(model.user == "Instruction: write a two-line thank-you to Priya")
        // Terminals and editors want plain text or code.
        let code = DictationModelScript("```bash\nls -la\n```")
        #expect(try await processor(code).command("list all files", selection: nil, context: context("com.apple.Terminal", kind: .command)) == "ls -la")
        #expect(code.system.contains("no code fences"))
    }

    @Test func followsTheScript() async throws {
        let model = DictationModelScript("Kya tum file bhej sakte ho?")
        _ = try await processor(model).command(
            "translate to Hindi", selection: "Can you send the file?", context: context(kind: .command, language: "hi", script: .roman))
        #expect(model.system.contains("Hinglish"))
        #expect(!model.system.contains("Don't translate"))  // It would fight "translate to Hindi".
        let english = DictationModelScript("Short.")
        _ = try await processor(english).command("shorter", selection: "A long text", context: context(kind: .command))
        #expect(!english.system.contains("Script"))
    }

    @Test func asksTheRoutersPickWhenTheFastModelDoesNothing() async throws {
        let model = DictationModelScript { request in
            request.model != nil ? "Can you send me the report by tomorrow evening?" : "Kya tum mujhe report kal shaam tak bhej sakte ho?"
        }
        let text = try await processor(model).command(
            "translate to Hindi", selection: "Can you send me the report by tomorrow evening?",
            context: context(kind: .command, language: "hi"))
        #expect(text == "Kya tum mujhe report kal shaam tak bhej sakte ho?")
        #expect(model.seen.map(\.model) == [ModelChoice(provider: .ollama, model: "gemma4:e2b-mlx"), nil])
        // When both hand it back, there was nothing to change.
        let same = DictationModelScript("Thanks for the update.")
        #expect(try await processor(same).command("fix the typos", selection: "Thanks for the update.", context: context(kind: .command)) == "Thanks for the update.")
        #expect(same.seen.count == 2)
        // A draft that only repeats the instruction isn't one.
        let echo = DictationModelScript("Write a thank-you to Priya.")
        await #expect(throws: ModelError.self) {
            _ = try await processor(echo).command("write a thank-you to Priya", selection: nil, context: context(kind: .command))
        }
    }

    @Test func throwsWhenNoModelAnswers() async {
        let down = DictationModelScript { _ in throw ModelError.noModelAvailable("no local model answered") }
        await #expect(throws: ModelError.self) {
            _ = try await processor(down).command("make this shorter", selection: "Some text", context: context(kind: .command))
        }
        let empty = DictationModelScript("```\n```")
        await #expect(throws: ModelError.self) {
            _ = try await processor(empty).command("make this shorter", selection: "Some text", context: context(kind: .command))
        }
        let refusal = DictationModelScript("I'm sorry, but I can't help with that.")
        await #expect(throws: ModelError.self) {
            _ = try await processor(refusal).command("make this shorter", selection: "Some text", context: context(kind: .command))
        }
    }
}

// MARK: - Routing

@Suite struct DictationRoutingTests {
    @Test func dictationUsesLocalModelsWhenThePinIsInTheCloud() async throws {
        let local = FakeProvider(.ollama, kind: .local, models: ["gemma4:26b"])
        let cloud = FakeProvider(.anthropic, kind: .cloud, models: ["claude-opus-5-5"])
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-dictation-\(UUID().uuidString)/config.json")
        let config = try ConfigStore(url: url) {
            MindoraConfig(models: .init(routing: .manual, pinned: ModelChoice(provider: .anthropic, model: "claude-opus-5-5")))
        }
        let router = ModelRouter(config: config) { _ in [local, cloud] }
        let reply = try await router.complete(ChatRequest(messages: [.user("hi")], purpose: .dictation, privacy: .local, thinking: false))
        #expect(reply.provider == .ollama)
        #expect(cloud.log.isEmpty)
    }
}

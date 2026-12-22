import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A local model for the romanizer: answers from a table, records each request, can be down.
final class FakeRomanizingModel: Sendable {
    private let answers: [String: String]
    private let up: Mutex<Bool>
    private let requests = Mutex<[ChatRequest]>([])

    init(_ answers: [String: String], up: Bool = true) {
        self.answers = answers
        self.up = Mutex(up)
    }

    func start() { up.withLock { $0 = true } }
    var seen: [ChatRequest] { requests.withLock { $0 } }

    var romanizer: Romanizer {
        Romanizer { request in
            self.requests.withLock { $0.append(request) }
            guard self.up.withLock({ $0 }) else { throw ChatClientError.unreachable("no chat model on LM Studio or Ollama") }
            let line = request.messages.last?.content ?? ""
            return ChatReply(text: self.answers[line] ?? "", provider: .ollama, model: "gemma4:26b", usage: TokenUsage())
        }
    }
}

@Suite struct RomanizerTests {
    let hindi = "हाँ, मैं देख सकता हूं क्या डेडलाइन अभी भी शुक्रवार है"
    let hinglish = "Haan, main dekh sakta hoon kya deadline abhi bhi Shukravar hai"

    @Test func findsDevanagariAndGujaratiOnly() {
        #expect(Romanizer.needsRomanizing(hindi))
        #expect(Romanizer.needsRomanizing("તમે શું કહો છો?"))
        #expect(!Romanizer.needsRomanizing("Okay, let's finalize the budget"))
        #expect(!Romanizer.needsRomanizing(""))
    }

    @Test func asksALocalModelWithoutReasoning() async throws {
        let model = FakeRomanizingModel([hindi: hinglish])
        #expect(try await model.romanizer.romanize(hindi) == hinglish)
        let request = try #require(model.seen.first)
        #expect(request.privacy == .local && request.purpose == .transcript && !request.thinking)
        #expect(!(request.messages.first?.content.contains("Gujarati speech") ?? true))
        _ = try? await model.romanizer.romanize(hindi, language: "gu")
        #expect(model.seen.last?.messages.first?.content.contains("Gujarati speech") == true)
    }

    @Test func leavesLatinLinesAlone() async throws {
        let model = FakeRomanizingModel([:])
        #expect(try await model.romanizer.romanize("Okay so let's go") == "Okay so let's go")
        #expect(model.seen.isEmpty)  // No model call.
    }

    @Test func cleansUpTheAnswer() throws {
        #expect(try Romanizer.check("\"Haan, main dekh sakta hoon\"", against: "हाँ, मैं देख सकता हूं") == "Haan, main dekh sakta hoon")
        #expect(try Romanizer.check("Haan, main\ndekh sakta hoon", against: "हाँ, मैं देख सकता हूं") == "Haan, main dekh sakta hoon")
        #expect(try Romanizer.check("Bodh na updesho par ādhārit che", against: "बोधना उपदेशों पर आधारित छह") == "Bodh na updesho par adharit che")
    }

    @Test func acceptsOneWordReplies() throws {
        // One grapheme each (है) but two code points: the length check counts code points.
        #expect(try Romanizer.check("hai", against: "है") == "hai")
        #expect(try Romanizer.check("Haan", against: "हाँ") == "Haan")
        #expect(try Romanizer.check("che", against: "છે") == "che")
        #expect(try Romanizer.check("shu", against: "શું") == "shu")
    }

    @Test func rejectsAnswersThatCantBeTrusted() {
        let line = "हाँ, मैं देख सकता हूं क्या डेडलाइन अभी भी शुक्रवार है"
        #expect(throws: Romanizer.Unusable.self) { try Romanizer.check("   ", against: line) }
        #expect(throws: Romanizer.Unusable.self) { try Romanizer.check("Haan मैं dekh", against: line) }
        #expect(throws: Romanizer.Unusable.self) { try Romanizer.check("Yes", against: line) }  // Translated, not romanized.
        #expect(throws: Romanizer.Unusable.self) {
            try Romanizer.check(String(repeating: "Here is the romanized line you asked for. ", count: 6), against: line)
        }
    }

    @Test func gaveUpAfterTheTimeoutKeepsTheLine() async {
        let slow = Romanizer { _ in
            try await Task.sleep(for: .seconds(5))
            return ChatReply(text: "late", provider: .ollama, model: "m", usage: TokenUsage())
        }
        let started = ContinuousClock.now
        let line = TranscriptSegment(speaker: .them, start: 1, end: 2, text: "नमस्ते")
        let polished = await slow.polish(language: "hi", timeout: 0.1)(line)
        #expect(polished == line)
        #expect(ContinuousClock.now - started < .seconds(2))
    }
}

@Suite struct IndicScriptTests {
    @Test func convertsDevanagariToGujaratiLetterForLetter() {
        #expect(IndicScript.gujarati(fromDevanagari: "नमस्ते") == "નમસ્તે")
        #expect(IndicScript.gujarati(fromDevanagari: "तमे शुं कहो छो?") == "તમે શું કહો છો?")
        #expect(IndicScript.gujarati(fromDevanagari: "२०२६ में।") == "૨૦૨૬ મેં।")  // Digits convert; the danda is shared.
        #expect(IndicScript.gujarati(fromDevanagari: "ज़रूर फ़ोन") == "જરૂર ફોન")  // Gujarati drops the nukta letters.
        #expect(IndicScript.gujarati(fromDevanagari: "Super G, ok") == "Super G, ok")
    }
}

@Suite struct ScriptSettingsTests {
    @Test func romanIsTheDefaultForHindiAndGujarati() throws {
        let gujarati = try JSONDecoder().decode(MindoraConfig.Meetings.self, from: Data(#"{"language": "gu"}"#.utf8))
        #expect(gujarati.language == "gu" && gujarati.script == .roman && gujarati.romanizes)
        let native = try JSONDecoder().decode(MindoraConfig.Meetings.self, from: Data(#"{"language": "hi", "script": "native"}"#.utf8))
        #expect(!native.romanizes)
        #expect(!MindoraConfig.Meetings().romanizes)  // English needs nothing.
    }
}

@Suite struct RomanizedMeetingTests {
    let hindi = "क्या डेडलाइन अभी भी शुक्रवार है"
    let hinglish = "kya deadline abhi bhi Shukravar hai"

    /// Speaks one Hindi line per chunk on the Them track.
    struct HindiTranscriber: SpeechTranscriber {
        let text: String
        func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
            AsyncStream { continuation in
                Task {
                    for await chunk in chunks {
                        let start = chunk.hostTime - origin
                        continuation.yield(TranscriptSegment(speaker: speaker, start: start, end: start + 1, text: text))
                    }
                    continuation.finish()
                }
            }
        }
    }

    func makeService(vault: URL, model: FakeRomanizingModel, live: Bool) async throws -> MeetingService {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in
            $0.vault.path = path
            $0.meetings.language = "hi"
        }
        let jobs = JobQueue(store: store, events: events)
        let romanizer = model.romanizer
        let text = hindi
        return MeetingService(
            store: store, config: config, events: events, jobs: jobs,
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { config, _, folder, store, events in
                MeetingRecorder(
                    app: config.meetings.app, meetingsFolder: folder,
                    me: ScriptedSource([]),
                    them: ScriptedSource([AudioChunk(samples: Array(repeating: 0, count: 16_000), hostTime: 100)]),
                    transcriber: { HindiTranscriber(text: text) }, clock: { 100 }, store: store, events: events,
                    polish: live ? romanizer.polish(language: "hi", timeout: 1) : nil)
            },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("none") },
            romanizer: romanizer)
    }

    @Test func linesAreRomanizedAsTheyCome() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await makeService(vault: vault, model: FakeRomanizingModel([hindi: hinglish]), live: true)
        await service.registerJobs()
        let (id, _) = try await service.start()
        let stopped = try #require(try await service.stop())
        #expect(try await service.store.segments(of: id).map(\.text) == [hinglish])
        #expect(try String(contentsOfFile: try #require(stopped.notePath), encoding: .utf8).contains(hinglish))
        #expect(!(try await service.store.jobs(state: .queued).map(\.kind)).contains(MeetingService.romanizeJob))
    }

    @Test func withoutAModelTheJobRomanizesLater() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let model = FakeRomanizingModel([hindi: hinglish], up: false)
        let service = try await makeService(vault: vault, model: model, live: true)
        await service.registerJobs()
        let (id, _) = try await service.start()
        let stopped = try #require(try await service.stop())
        #expect(try await service.store.segments(of: id).map(\.text) == [hindi])  // Kept as heard.
        #expect(try await service.store.jobs(state: .queued).map(\.kind).contains(MeetingService.romanizeJob))

        await #expect(throws: ChatClientError.self) { try await service.runRomanize(meetingID: id) }  // Retried later.
        model.start()
        try await service.runRomanize(meetingID: id)
        #expect(try await service.store.segments(of: id).map(\.text) == [hinglish])
        #expect(try String(contentsOfFile: try #require(stopped.notePath), encoding: .utf8).contains(hinglish))
        #expect(try await service.store.search("Shukravar").count == 1)  // The search index followed.
    }

    @Test func anUnusableAnswerKeepsTheLine() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let service = try await makeService(vault: vault, model: FakeRomanizingModel([hindi: "Yes"]), live: false)
        let (id, _) = try await service.start()
        _ = try await service.stop()
        try await service.runRomanize(meetingID: id)  // Doesn't throw: retrying won't help.
        #expect(try await service.store.segments(of: id).map(\.text) == [hindi])
    }
}

@Suite struct RomanizeJobTests {
    let first = "क्या डेडलाइन अभी भी शुक्रवार है"
    let second = "हाँ, मैं देख सकता हूं"

    func service(vault: URL, romanizer: Romanizer) async throws -> (MeetingService, String) {
        let store = try Store.inMemory()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in
            $0.vault.path = path
            $0.meetings.language = "hi"
        }
        let service = MeetingService(
            store: store, config: config, events: EventBus(), jobs: JobQueue(store: store, events: EventBus()),
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { _, _, _, _, _ in fatalError("not recording") }, summarizer: { _, _, _ in throw ChatClientError.unreachable("none") },
            romanizer: romanizer)
        let folder = vault.appending(path: ".mindora-test/meetings/mtg_R")
        try await store.save(StoredMeeting(id: "mtg_R", app: "teams", start: Date(timeIntervalSince1970: 1_800_000_000), folder: folder.path))
        try await store.append(TranscriptSegment(speaker: .them, start: 1, end: 3, text: first), to: "mtg_R")
        try await store.append(TranscriptSegment(speaker: .me, start: 5, end: 7, text: second), to: "mtg_R")
        return (service, "mtg_R")
    }

    @Test func aLineTheModelCantHandleDoesntHoldUpTheRest() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let first = first
        let romanizer = Romanizer { request in
            if request.messages.last?.content == first { throw ChatClientError.badResponse("Ollama returned no text") }
            return ChatReply(text: "Haan, main dekh sakta hoon", provider: .ollama, model: "m", usage: TokenUsage())
        }
        let (service, id) = try await service(vault: vault, romanizer: romanizer)
        try await service.runRomanize(meetingID: id)  // Doesn't throw: a retry would fail the same way.
        #expect(try await service.store.segments(of: id).map(\.text) == [first, "Haan, main dekh sakta hoon"])
    }

    @Test func theNoteGetsWhatWasConvertedBeforeTheServerWentAway() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let second = second
        let romanizer = Romanizer { request in
            if request.messages.last?.content == second { throw ChatClientError.unreachable("connection refused") }
            return ChatReply(text: "kya deadline abhi bhi Shukravar hai", provider: .ollama, model: "m", usage: TokenUsage())
        }
        let (service, id) = try await service(vault: vault, romanizer: romanizer)
        await #expect(throws: ChatClientError.self) { try await service.runRomanize(meetingID: id) }
        let path = try #require(try await service.store.meeting(id: id)?.notePath)
        #expect(try String(contentsOfFile: path, encoding: .utf8).contains("kya deadline abhi bhi Shukravar hai"))
    }

    @Test func echoesAreJudgedOnTheLineAsHeard() async throws {
        let store = try Store.inMemory()
        try await store.save(StoredMeeting(id: "mtg_E", app: "teams", start: Date(), folder: "/tmp/mtg_E"))
        let them = try await store.append(TranscriptSegment(speaker: .them, start: 1, end: 4, text: first), to: "mtg_E")
        try await store.append(TranscriptSegment(speaker: .me, start: 1.05, end: 4, text: first), to: "mtg_E")  // Its echo.
        try await store.updateText(ofSegment: try #require(them.id), to: "kya deadline abhi bhi Shukravar hai")  // Only Them converted.
        try await store.markEchoes(of: "mtg_E")
        #expect(try await store.segments(of: "mtg_E").map(\.speaker) == [.them])
    }
}

@Suite struct PolishedRecordingTests {
    @Test func aLineIsStoredAsHeardThenPolished() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "mindora-polish-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = try Store.inMemory()
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base,
            me: ScriptedSource([]),
            them: ScriptedSource([AudioChunk(samples: Array(repeating: 0, count: 16_000), hostTime: 100)]),
            transcriber: { RomanizedMeetingTests.HindiTranscriber(text: "नमस्ते") }, clock: { 100 }, store: store,
            polish: { segment in
                try? await Task.sleep(for: .milliseconds(200))
                var segment = segment
                segment.text = "Namaste"
                return segment
            })
        _ = try await recorder.start()
        let record = await recorder.stop()  // Waits for the polish.
        #expect(record.transcript.map(\.text) == ["Namaste"])
        let row = try #require(try await store.storedSegments(of: recorder.id).first)
        #expect(row.text == "Namaste" && row.raw == "नमस्ते")
        let log = try String(contentsOf: record.folder.appending(path: "transcript.jsonl"), encoding: .utf8)
        #expect(log.contains("नमस्ते"))  // The safety copy has the line as heard, written at once.
    }
}

@Suite struct TranscriptRoutingTests {
    @Test func transcriptCleanUpUsesLocalModelsWhenTheCloudIsPinned() async throws {
        let local = FakeProvider(.ollama, kind: .local, models: ["gemma4:26b"])
        let cloud = FakeProvider(.anthropic, kind: .cloud, models: ["claude-opus-5-5"])
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-router-\(UUID().uuidString)/config.json")
        let config = try ConfigStore(url: url) {
            MindoraConfig(models: .init(routing: .manual, pinned: ModelChoice(provider: .anthropic, model: "claude-opus-5-5")))
        }
        let router = ModelRouter(config: config, store: nil) { _ in [local, cloud] }
        let request = ChatRequest(messages: [.user("नमस्ते")], purpose: .transcript, privacy: .local, thinking: false)
        #expect(try await router.complete(request).provider == .ollama)
        #expect(cloud.log.isEmpty)
    }
}

/// The last resort when the model can't romanize a dictation in time: never Indic script typed.
@Suite struct TransliterationFallbackTests {
    @Test func hindiAndGujaratiComeOutInChatSpelling() {
        #expect(Romanizer.transliterated("कल की मीटिंग को Thursday पर शिफ्ट कर दो।") == "kal ki miting ko Thursday par shipht kar do.")
        #expect(Romanizer.transliterated("मैं शाम को call करूँगा") == "main sham ko call karunga")
        #expect(Romanizer.transliterated("काले मीटिंग छे") == "kale miting chhe")
        #expect(Romanizer.transliterated("કાલે મીટિંગ છે") == "kale miting chhe")
        #expect(Romanizer.transliterated("Hello world, 3 pm") == "Hello world, 3 pm")
        #expect(!Romanizer.needsRomanizing(Romanizer.transliterated("चलो, अच्छा है")))
    }
}

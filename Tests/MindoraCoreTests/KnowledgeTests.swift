import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// M4.3: chunking, the index's tables, incremental scans, hybrid search with citations, documents,
// the knowledge tools, and local-only embeddings.

/// A deterministic embedder: words hashed into 64 buckets, so texts sharing words are near.
final class FakeEmbedder: Sendable {
    let calls = Mutex(0)
    let fails = Mutex(false)
    let model = Mutex("fake/words")

    var embed: KnowledgeIndex.Embed {
        { [self] texts, _ in
            if fails.withLock({ $0 }) { throw ModelError.noModelAvailable("no local embedding model") }
            calls.withLock { $0 += 1 }
            return (model.withLock { $0 }, texts.map(Self.vector))
        }
    }

    static func vector(_ text: String) -> [Float] {
        var vector = [Float](repeating: 0, count: 64)
        for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) where word.count > 2 {
            var hash: UInt64 = 5381
            for byte in word.utf8 { hash = hash &* 33 &+ UInt64(byte) }
            vector[Int(hash % 64)] += 1
        }
        return vector
    }
}

@Suite struct KnowledgeChunkerTests {
    @Test func notesAreCutAtHeadingsWithoutFrontMatterOrMarkers() {
        let note = """
            ---
            type: meeting
            secret: front matter
            ---
            # Budget review

            Intro line.

            ## Decisions
            %% mindora:begin summary abc %%
            The infra budget is approved.
            %% mindora:end summary %%

            ```
            # not a heading
            ```

            ### Q1
            Hire two people.
            """
        let chunks = KnowledgeChunker.note(note)
        #expect(chunks.map(\.cite) == ["Budget review", "Budget review › Decisions", "Budget review › Decisions › Q1"])
        #expect(!chunks.contains { $0.text.contains("front matter") || $0.text.contains("mindora:") })
        #expect(chunks[1].text.contains("The infra budget is approved.") && chunks[1].text.contains("# not a heading"))
    }

    @Test func longTextIsCutIntoPiecesUnderTheTarget() {
        let sentence = "The quarterly plan covers hiring, infrastructure and the launch. "
        let chunks = KnowledgeChunker.note("# Plan\n\n" + String(repeating: sentence, count: 80))
        #expect(chunks.count >= 4)
        #expect(chunks.allSatisfy { $0.text.count <= KnowledgeChunker.target + 100 })
    }

    @Test func transcriptsAreWindowsCitedByTime() {
        let lines = (0..<10).map { TranscriptSegment(speaker: .them, start: Double($0) * 30, end: Double($0) * 30 + 5, text: "Line \($0)", name: "Priya") }
        let chunks = KnowledgeChunker.transcript(lines)
        #expect(chunks.first?.cite == "at 0:00")
        #expect(chunks.first?.text.hasPrefix("[0:00] Priya: Line 0") == true)
        #expect(chunks.count == 3)
        #expect(KnowledgeChunker.clock(3_725) == "1:02:05")
    }

    @Test func documentsAreCitedByPage() {
        let chunks = KnowledgeChunker.document(["First page text.", "Second page text."], unit: "slide")
        #expect(chunks.map(\.cite) == ["slide 1", "slide 2"])
        #expect(KnowledgeChunker.document(["Only page."]).first?.cite == "")
    }
}

/// A vault and a store with two meetings (MCPFixture), and an index over them.
struct KnowledgeFixture {
    let mcp: MCPFixture
    let embedder = FakeEmbedder()
    let switches = Switches()

    final class Switches: Sendable {
        let busy = Mutex(false)
        let whole = Mutex(false)
    }
    var store: Store { mcp.service.store }
    var vault: Vault { Vault(root: mcp.vault) }

    init() async throws {
        mcp = try await MCPFixture()
        try write("Mindora/Projects/Launch plan.md", "# Launch plan\n\n## Timeline\nWe decided the launch moves to March because of the infra budget.\n")
        try write("Mindora/People/Alex Chen.md", "# Alex Chen\n\nAlex runs hiring for the platform team.\n")
        try write("Personal/Diary.md", "# Diary\n\nPrivate thoughts about the launch.\n")
        try write(".obsidian/workspace.json", "{}")
    }

    func write(_ path: String, _ text: String) throws {
        let url = mcp.vault.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func index() -> KnowledgeIndex {
        let vault = vault
        let switches = switches
        return KnowledgeIndex(
            store: store, embed: embedder.embed, settings: { (vault, switches.whole.withLock { $0 }, true) },
            pages: { _ in (["Changed page."], "page") }, busy: { switches.busy.withLock { $0 } })
    }

    func cleanUp() { mcp.cleanUp() }
}

@Suite struct KnowledgeIndexTests {
    @Test func aScanIndexesTheAgentsScopeAndMeetings() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        await index.scan()
        let status = await index.status()
        // Mindora's folder only (its notes plus the meeting notes MCPFixture made), never Personal/.
        let notes = try await fixture.store.knowledgeSources(kind: .note).map(\.location)
        #expect(notes.contains("Mindora/Projects/Launch plan.md"))
        #expect(!notes.contains { $0.hasPrefix("Personal/") || $0.contains(".obsidian") })
        #expect(status.counts.meetings == 2)
        #expect(status.model == "fake/words")
        #expect(status.counts.embedded == status.counts.chunks && status.counts.chunks > 0)
        // The whole vault when the agent may read it.
        fixture.switches.whole.withLock { $0 = true }
        await index.scan()
        #expect(try await fixture.store.knowledgeSources(kind: .note).contains { $0.location == "Personal/Diary.md" })
    }

    @Test func scansAreIncremental() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        await index.scan()
        let calls = fixture.embedder.calls.withLock { $0 }
        await index.scan()
        // Nothing changed: nothing embedded again (one call asks which model is current).
        #expect(fixture.embedder.calls.withLock { $0 } == calls + 1)
        try await Task.sleep(for: .seconds(1.1))
        try fixture.write("Mindora/Projects/Launch plan.md", "# Launch plan\n\nThe launch is now in April.\n")
        try FileManager.default.removeItem(at: fixture.mcp.vault.appending(path: "Mindora/People/Alex Chen.md"))
        await index.scan()
        let hits = try await index.search("launch April")
        #expect(hits.first?.text.contains("April") == true)
        #expect(try await fixture.store.knowledgeSource(id: "note:Mindora/People/Alex Chen.md") == nil)
    }

    @Test func searchFusesWordsAndMeaningWithCitations() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        await index.scan()
        let hits = try await index.search("why did the launch move?")
        let top = try #require(hits.first)
        #expect(top.source.location == "Mindora/Projects/Launch plan.md")
        #expect(top.citation() == "Launch plan › Launch plan › Timeline (Mindora/Projects/Launch plan.md)")
        let meetings = try await index.search("infra budget approved", kinds: [.meeting])
        let meeting = try #require(meetings.first)
        #expect(meeting.source.kind == .meeting && meeting.cite.hasPrefix("at "))
        #expect(meeting.citation(timeZone: TimeZone(identifier: "UTC")!).hasPrefix("Budget review, 2026-12-"))
    }

    @Test func withoutAnEmbeddingModelSearchUsesWords() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        fixture.embedder.fails.withLock { $0 = true }
        let index = fixture.index()
        await index.scan()
        let status = await index.status()
        #expect(status.model == nil && status.problem?.contains("embedding") == true)
        #expect(status.counts.chunks > 0 && status.counts.embedded == 0)
        #expect(try await index.search("hiring platform team").first?.source.title == "Alex Chen")
    }

    @Test func embeddingWaitsWhileBusy() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        fixture.switches.busy.withLock { $0 = true }
        let index = fixture.index()
        await index.scan()
        #expect(await index.status().counts.embedded == 0)
        fixture.switches.busy.withLock { $0 = false }
        await index.scan()
        let counts = await index.status().counts
        #expect(counts.embedded == counts.chunks)
    }

    @Test func documentsAreIndexedByPageAndRemoved() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        let file = fixture.mcp.vault.appending(path: "Contract.pdf")
        try Data("pdf".utf8).write(to: file)
        let id = try await index.addDocument(file, title: "Contract", collection: "Legal", notePath: nil, pages: ["Payment terms are net 30.", "Termination needs 60 days notice."], unit: "page")
        let hit = try #require(try await index.search("termination notice").first)
        #expect(hit.citation() == "Contract, page 2")
        // A scan keeps it while the file is there, and drops it once it's gone.
        await index.scan()
        #expect(try await fixture.store.knowledgeSource(id: id) != nil)
        try FileManager.default.removeItem(at: file)
        await index.scan()
        #expect(try await fixture.store.knowledgeSource(id: id) == nil)
    }
}

@Suite struct KnowledgeToolTests {
    func tools(_ fixture: KnowledgeFixture, index: KnowledgeIndex, allowCloud: Bool = false, home: URL? = nil) -> [AgentTool] {
        let vault = fixture.vault
        let paths = AgentPaths(home: home ?? fixture.mcp.vault.deletingLastPathComponent(), blocked: [fixture.mcp.vault])
        return KnowledgeTools(
            index: index, convert: FakeConverter(), writer: VaultWriter(), settings: { (vault, allowCloud) }, paths: { paths },
            timeZone: TimeZone(identifier: "UTC")!
        ).tools()
    }

    func run(_ tools: [AgentTool], _ name: String, _ arguments: [String: JSONValue]) async throws -> ToolResult {
        try await tools.first { $0.name == name }!.handler(.object(arguments), ToolContext(runID: "r", broker: ApprovalBroker()))
    }

    @Test func searchNumbersResultsWithCitationsAndKeepsMeetingsLocal() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        await index.scan()
        let tools = tools(fixture, index: index)
        let result = try await run(tools, "knowledge_search", ["query": .string("infra budget"), "kinds": .array([.string("meetings")])])
        #expect(result.text.hasPrefix("[1] Budget review, 2026-12-"))
        #expect(result.text.hasSuffix("Cite these as [1], [2]… with their names."))
        #expect(result.untrusted && result.localOnly)
        let cloud = try await run(self.tools(fixture, index: index, allowCloud: true), "knowledge_search", ["query": .string("infra budget")])
        #expect(!cloud.localOnly)
        #expect(tools.first { $0.name == "documents_add" }?.risk == .write)
    }

    @Test func addingADocumentWritesItsNoteAndUndoTakesItBack() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        // Documents come from your home folder; the vault itself is refused.
        let home = FileManager.default.temporaryDirectory.appending(path: "mindora-docs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appending(path: "Downloads"), withIntermediateDirectories: true)
        try Data("pdf".utf8).write(to: home.appending(path: "Downloads/Budget.pdf"))
        let tools = tools(fixture, index: index, home: home)
        let result = try await run(tools, "documents_add", ["paths": list("~/Downloads/Budget.pdf"), "collection": .string("Finance"), "summary": .string("The budget, approved.")])
        #expect(result.text.contains("2 pages, note Mindora/Documents/Finance/Budget.md"))
        let note = try String(contentsOf: fixture.mcp.vault.appending(path: "Mindora/Documents/Finance/Budget.md"), encoding: .utf8)
        #expect(note.contains("type: document") && note.contains("pages: 2") && note.contains("The budget, approved.") && note.contains("[Open Budget.pdf](file://"))
        #expect(try await index.search("hiring plan").first?.citation() == "Budget, page 2")
        try await result.undo?()
        #expect(!FileManager.default.fileExists(atPath: fixture.mcp.vault.appending(path: "Mindora/Documents/Finance/Budget.md").path))
        #expect(try await index.search("hiring plan").contains { $0.source.kind == .document } == false)
        await #expect(throws: (any Error).self) { try await run(tools, "documents_add", ["paths": list("~/Downloads")]) }
    }
}

// MARK: - Embeddings in the router

final class FakeEmbeddingProvider: EmbeddingProvider {
    let id: ProviderID
    let name: String
    let kind: ProviderKind
    let list: [String]
    let seen = Mutex<[(model: String, texts: [String])]>([])

    init(_ id: ProviderID, kind: ProviderKind, models: [String]) {
        self.id = id
        name = id.rawValue
        self.kind = kind
        list = models
    }

    func models() async throws -> [String] { list }
    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply { ChatReply(text: "", provider: id, model: model) }
    func embed(_ texts: [String], model: String) async throws -> [[Float]] {
        seen.withLock { $0.append((model, texts)) }
        return texts.map { _ in [1, 0] }
    }
}

@Suite struct EmbeddingRoutingTests {
    @Test func theBestLocalModelWithItsPrefixNeverTheCloud() async throws {
        let cloud = FakeEmbeddingProvider(.openAI, kind: .cloud, models: ["text-embedding-3-large"])
        let local = FakeEmbeddingProvider(.ollama, kind: .local, models: ["gemma4:26b", "nomic-embed-text:latest"])
        let config = ConfigStore.memoryOnly(MindoraConfig(models: .init(routing: .auto)), url: FileManager.default.temporaryDirectory.appending(path: "mindora-embed-\(UUID().uuidString).json"))
        let router = ModelRouter(config: config) { _ in [cloud, local] }
        let result = try await router.embed(["What was decided?"], as: .query)
        #expect(result.model == "ollama/nomic-embed-text:latest")
        #expect(local.seen.withLock { $0.first?.texts } == ["search_query: What was decided?"])
        #expect(cloud.seen.withLock { $0.isEmpty })
        // No local embedding model: an error, never the cloud.
        let none = ModelRouter(config: config) { _ in [cloud, FakeEmbeddingProvider(.ollama, kind: .local, models: ["gemma4:26b"])] }
        await #expect(throws: ModelError.self) { try await none.embed(["x"], as: .document) }
    }

    @Test func picksAndPrefixes() {
        #expect(EmbeddingModels.pick(["llama3.2:3b", "nomic-embed-text:latest", "embeddinggemma:300m"]) == "embeddinggemma:300m")
        #expect(EmbeddingModels.pick(["my-embedder"]) == "my-embedder")
        #expect(EmbeddingModels.pick(["gemma4:26b"]) == nil)
        #expect(EmbeddingModels.prefix(for: "nomic-embed-text", .document) == "search_document: ")
        #expect(EmbeddingModels.prefix(for: "embeddinggemma:300m", .query).hasPrefix("task: search result"))
        #expect(EmbeddingModels.normalized([3, 4]) == [0.6, 0.8])
    }
}

@Suite struct KnowledgeAPITests {
    @Test func searchIsOffUntilAllowedButStatusIsNot() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        await index.scan()
        let api = JSONRPCRouter()
        let config = ConfigStore.memoryOnly(url: fixture.mcp.vault.appending(path: ".mindora-test/k.json"))
        await api.installKnowledgeAPI(index: index, config: config)
        func send(_ method: String, _ params: [String: JSONValue]) async throws -> [String: JSONValue] {
            let line = try JSONEncoder().encode(JSONValue.object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string(method), "params": .object(params)]))
            guard let reply = await api.handle(line: line), case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: reply) else { return [:] }
            return object
        }
        #expect(try await send("knowledge.search", ["query": .string("launch")])["error"]?["code"]?.numberValue == -32_001)
        #expect(try await send("knowledge.status", [:])["result"]?["counts"]?["meetings"]?.numberValue == 2)
        try await config.update { $0.agent.allowFromScripts = true }
        let found = try await send("knowledge.search", ["query": .string("launch March")])
        guard case .array(let hits)? = found["result"] else { Issue.record("no results"); return }
        #expect(hits.first?["citation"]?.stringValue?.hasPrefix("Launch plan") == true)
    }
}

// MARK: - Review fixes (M4.3)

/// Extracts pages, then deletes the file: indexing it fails after its note was written.
final class VanishingConverter: AgentConverting, @unchecked Sendable {
    let base = FakeConverter()
    func imagesToPDF(_ images: [URL], output: URL) async throws {}
    func mergePDFs(_ pdfs: [URL], output: URL) async throws {}
    func splitPDF(_ pdf: URL, ranges: [ClosedRange<Int>], outputs: [URL]) async throws {}
    func pageCount(of pdf: URL) async throws -> Int { 1 }
    func compressPDF(_ pdf: URL, output: URL) async throws {}
    func convertImage(_ image: URL, format: String, maxPixels: Int?, output: URL) async throws {}
    func recognizeText(in image: URL) async throws -> String { "" }
    func extractText(from file: URL) async throws -> String { "" }
    func markdownToPDF(_ markdown: String, output: URL) async throws {}
    func transcode(_ media: URL, format: String, output: URL) async throws {}
    func extractPages(from file: URL) async throws -> (pages: [String], unit: String) {
        try FileManager.default.removeItem(at: file)
        return (["Some text."], "page")
    }
}

@Suite struct KnowledgeReviewFixTests {
    @Test func searchAnswersOnlyFromTheScopeAllowedNow() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        fixture.switches.whole.withLock { $0 = true }
        let index = fixture.index()
        await index.scan()
        #expect(try await index.search("private thoughts launch").contains { $0.source.location == "Personal/Diary.md" })
        fixture.switches.whole.withLock { $0 = false }
        #expect(try await index.search("private thoughts launch").contains { $0.source.location == "Personal/Diary.md" } == false)
    }

    @Test func aMissingVaultFolderKeepsTheIndex() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        await fixture.index().scan()
        let before = try await fixture.store.knowledgeSources(kind: .note).count
        let away = Vault(root: fixture.mcp.vault.appending(path: "not-mounted"))
        let index = KnowledgeIndex(store: fixture.store, embed: fixture.embedder.embed, settings: { (away, false, true) })
        await index.scan()
        #expect(try await fixture.store.knowledgeSources(kind: .note).count == before)
        #expect(before > 0)
    }

    @Test func renamingAMeetingReachesTheIndex() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        await index.scan()
        try await fixture.store.updateMeeting(id: fixture.mcp.budgetID) { $0.title = "Infra budget sign-off" }
        await index.scan()
        let hit = try #require(try await index.search("infra budget approved", kinds: [.meeting]).first)
        #expect(hit.source.title == "Infra budget sign-off")
    }

    @Test func aRefusedPassageDoesntHoldUpTheRest() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Mindora/Poison.md", "# Poison\n\nPOISON passage the server refuses.\n")
        let calls = Mutex(0)
        let embed: KnowledgeIndex.Embed = { texts, _ in
            calls.withLock { $0 += 1 }
            if texts.contains(where: { $0.contains("POISON") }) { throw ChatClientError.http(status: 400, body: "too long") }
            return ("fake/words", texts.map(FakeEmbedder.vector))
        }
        let vault = fixture.vault
        let index = KnowledgeIndex(store: fixture.store, embed: embed, settings: { (vault, false, true) })
        await index.scan()
        let status = await index.status()
        #expect(status.counts.embedded == status.counts.chunks - 1)
        #expect(status.problem?.contains("couldn't be embedded") == true)
        // The refused one isn't asked again on the next scan.
        let before = calls.withLock { $0 }
        await index.scan()
        #expect(calls.withLock { $0 } == before + 1)
    }

    @Test func aDocumentIsAddedOnceAndAFailureLeavesNoNote() async throws {
        let fixture = try await KnowledgeFixture()
        defer { fixture.cleanUp() }
        let index = fixture.index()
        let home = FileManager.default.temporaryDirectory.appending(path: "mindora-docs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appending(path: "Downloads"), withIntermediateDirectories: true)
        try Data("pdf".utf8).write(to: home.appending(path: "Downloads/Plan.pdf"))
        let tests = KnowledgeToolTests()
        let tools = tests.tools(fixture, index: index, home: home)
        _ = try await tests.run(tools, "documents_add", ["paths": list("~/Downloads/Plan.pdf")])
        await #expect(throws: (any Error).self) { try await tests.run(tools, "documents_add", ["paths": list("~/Downloads/Plan.pdf")]) }
        #expect(!FileManager.default.fileExists(atPath: fixture.mcp.vault.appending(path: "Mindora/Documents/Inbox/Plan 2.md").path))

        try Data("pdf".utf8).write(to: home.appending(path: "Downloads/Gone.pdf"))
        let vault = fixture.vault
        let paths = AgentPaths(home: home, blocked: [fixture.mcp.vault])
        let vanishing = KnowledgeTools(index: index, convert: VanishingConverter(), writer: VaultWriter(), settings: { (vault, false) }, paths: { paths }).tools()
        await #expect(throws: (any Error).self) { try await tests.run(vanishing, "documents_add", ["paths": list("~/Downloads/Gone.pdf")]) }
        #expect(!FileManager.default.fileExists(atPath: fixture.mcp.vault.appending(path: "Mindora/Documents/Inbox/Gone.md").path))
    }
}

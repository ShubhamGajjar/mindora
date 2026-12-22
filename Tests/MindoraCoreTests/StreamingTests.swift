import Foundation
import Synchronization
import Testing
@testable import MindoraCore

@Suite struct ThinkFilterTests {
    func run(_ chunks: [String]) -> String {
        var filter = ThinkFilter()
        return chunks.map { filter.feed($0) }.joined() + filter.finish()
    }

    @Test func hidesThinkingEvenWhenTagsAreSplit() {
        #expect(run(["<think>plan</think>\n\nHello", " there"]) == "Hello there")
        #expect(run(["<thi", "nk>plan</th", "ink>Hi"]) == "Hi")
        #expect(run(["a < b and <thinking", " cap"]) == "a < b and <thinking cap")
        #expect(run(["Done.<think>unfinished"]) == "Done.")
        #expect(run(["  \n", "Text"]) == "Text")
    }
}

/// Streaming shares the stubbed network, so it lives in the serialized suite.
extension ChatClientTests {
    static func sse(_ payloads: [String]) -> Data {
        Data(payloads.map { "data: \($0)\n\n" }.joined().utf8)
    }

    func collect(_ stream: AsyncThrowingStream<ChatStreamEvent, any Error>) async throws -> (chunks: [String], reply: ChatReply?) {
        var chunks: [String] = []
        var reply: ChatReply?
        for try await event in stream {
            switch event {
            case .text(let text): chunks.append(text)
            case .done(let done): reply = done
            }
        }
        return (chunks, reply)
    }

    @Test func openAICompatibleStreamsTextAndUsage() async throws {
        let provider = OpenAICompatibleProvider.ollama(session: session { _, body in
            let json = Self.json(body)
            #expect(json["stream"] as? Bool == true)
            #expect((json["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true)
            return (200, Self.sse([
                #"{"model":"gemma4:26b","choices":[{"delta":{"content":"<think>hm"}}]}"#,
                #"{"choices":[{"delta":{"content":"m</think>Hel"}}]}"#,
                #"{"choices":[{"delta":{"content":"lo"},"finish_reason":"stop"}]}"#,
                #"{"choices":[],"usage":{"prompt_tokens":7,"completion_tokens":2}}"#,
                "[DONE]",
            ]))
        })
        let (chunks, reply) = try await collect(provider.stream([.user("Hi")], model: "gemma4:26b", maxTokens: 100))
        #expect(chunks.joined() == "Hello")
        #expect(reply == ChatReply(text: "Hello", provider: .ollama, model: "gemma4:26b", usage: TokenUsage(inputTokens: 7, outputTokens: 2), stopReason: "stop"))
    }

    @Test func openAICompatibleStreamReportsHTTPErrors() async {
        let provider = OpenAICompatibleProvider.lmStudio(session: session { _, _ in (404, Data("no such model".utf8)) })
        await #expect(throws: ChatClientError.http(status: 404, body: "no such model")) {
            _ = try await collect(provider.stream([.user("Hi")], model: "x", maxTokens: 10))
        }
    }

    @Test func anthropicStreamsTextAndUsage() async throws {
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { request, body in
            #expect(Self.json(body)["stream"] as? Bool == true)
            #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
            return (200, Self.sse([
                #"{"type":"message_start","message":{"model":"claude-opus-5-5","usage":{"input_tokens":12}}}"#,
                #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"secret"}}"#,
                #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hello"}}"#,
                #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":" there"}}"#,
                #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":3}}"#,
                #"{"type":"message_stop"}"#,
            ]))
        })
        let (chunks, reply) = try await collect(provider.stream([.user("Hi")], model: "claude-opus-5-5", maxTokens: 100))
        #expect(chunks == ["Hello", " there"])
        #expect(reply == ChatReply(text: "Hello there", provider: .anthropic, model: "claude-opus-5-5", usage: TokenUsage(inputTokens: 12, outputTokens: 3), stopReason: "end_turn"))
    }

    @Test func anthropicStreamTurnsARefusalIntoAnError() async {
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { _, _ in
            (200, Self.sse([
                #"{"type":"message_start","message":{"model":"claude-opus-5-5"}}"#,
                #"{"type":"message_delta","delta":{"stop_reason":"refusal","stop_details":{"category":"cyber"}}}"#,
            ]))
        })
        await #expect(throws: ModelError.refused("claude-opus-5-5 declined (cyber)")) {
            _ = try await collect(provider.stream([.user("…")], model: "claude-opus-5-5", maxTokens: 100))
        }
    }

    @Test func anthropicStreamRetriesOverloadBeforeStarting() async throws {
        let calls = Mutex(0)
        let provider = AnthropicProvider(apiKey: "sk-test", session: session { _, _ in
            let call = calls.withLock { count in
                count += 1
                return count
            }
            guard call > 1 else { return (529, Data(#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#.utf8)) }
            return (200, Self.sse([#"{"type":"content_block_delta","delta":{"type":"text_delta","text":"ok"}}"#]))
        }, retryUnit: .milliseconds(1))
        let (chunks, _) = try await collect(provider.stream([.user("Hi")], model: "claude-opus-5-5", maxTokens: 10))
        #expect(chunks == ["ok"])
        #expect(calls.withLock { $0 } == 2)
    }
}

/// Streams some text, then fails, as a server that drops mid-reply.
struct HalfwayProvider: ModelProvider {
    let id: ProviderID
    let name = "halfway"
    let kind = ProviderKind.local
    let showsText: Bool

    func models() async throws -> [String] { ["m"] }

    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply {
        throw ChatClientError.unreachable("down")
    }

    func stream(_ messages: [ChatMessage], model: String, maxTokens: Int) -> AsyncThrowingStream<ChatStreamEvent, any Error> {
        let showsText = showsText
        return AsyncThrowingStream { continuation in
            if showsText { continuation.yield(.text("Partial")) }
            continuation.finish(throwing: ChatClientError.unreachable("dropped"))
        }
    }
}

@Suite struct RouterStreamingTests {
    func router(_ providers: [any ModelProvider], store: Store? = nil) throws -> ModelRouter {
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-stream-\(UUID().uuidString)/config.json")
        let config = try ConfigStore(url: url)
        return ModelRouter(config: config, store: store) { _ in providers }
    }

    func collect(_ stream: AsyncThrowingStream<ChatStreamEvent, any Error>) async throws -> (String, ChatReply?) {
        var text = ""
        var reply: ChatReply?
        for try await event in stream {
            if case .text(let chunk) = event { text += chunk }
            if case .done(let done) = event { reply = done }
        }
        return (text, reply)
    }

    @Test func fallsBackOnlyBeforeAnythingIsShown() async throws {
        let store = try Store.inMemory()
        let backup = FakeProvider(.ollama, kind: .local, models: ["gemma4:26b"])
        let quiet = try router([HalfwayProvider(id: .lmStudio, showsText: false), backup], store: store)
        let (text, reply) = try await collect(quiet.stream(ChatRequest(messages: [.user("Hi")])))
        #expect(text == "hello from ollama" && reply?.provider == .ollama)
        let totals = try await store.usageTotals(since: .distantPast)
        #expect(totals.map(\.provider).sorted() == ["lmStudio", "ollama"])  // The failure and the answer, each once.

        let halfway = try router([HalfwayProvider(id: .lmStudio, showsText: true), backup])
        await #expect(throws: ChatClientError.unreachable("dropped")) { _ = try await collect(halfway.stream(ChatRequest(messages: [.user("Hi")]))) }
        #expect(backup.log.filter { $0.hasPrefix("complete") }.count == 1)  // Only from the first router.
    }

    @Test func localOnlyStillBlocksTheCloud() async throws {
        let cloud = FakeProvider(.anthropic, kind: .cloud, models: ["claude-opus-5-5"])
        let router = try router([cloud])
        await #expect(throws: ModelError.self) {
            _ = try await collect(router.stream(ChatRequest(messages: [.user("Hi")], model: ModelChoice(provider: .anthropic, model: "claude-opus-5-5"))))
        }
        #expect(cloud.log.isEmpty)
    }
}

@Suite struct ChatAPITests {
    let temp = TemporaryFolder()

    func api(vault: URL? = nil) async throws -> (JSONRPCRouter, ConfigStore) {
        let config = try ConfigStore(url: FileManager.default.temporaryDirectory.appending(path: "mindora-chat-\(UUID().uuidString)/config.json"))
        if let vault { try await config.update { [path = vault.path] in $0.vault.path = path } }
        let providers: [any ModelProvider] = [FakeProvider(.ollama, kind: .local, models: ["gemma4:26b"])]
        let router = ModelRouter(config: config) { _ in providers }
        let api = JSONRPCRouter()
        await api.installModelAPI(router: router, config: config, store: try Store.inMemory()) { DiscoveryReport(memoryBytes: 0, models: []) }
        await api.installChatAPI(config: config, writer: VaultWriter())
        return (api, config)
    }

    @Test func streamsDeltasBeforeTheResult() async throws {
        let (api, _) = try await api()
        let sent = Mutex<[Data]>([])
        let line = #"{"jsonrpc":"2.0","id":7,"method":"chat","params":{"messages":[{"role":"user","content":"Hi"}],"stream":true}}"#
        let reply = try #require(await api.handle(line: Data(line.utf8)) { data in sent.withLock { $0.append(data) } })
        let notes = sent.withLock { $0 }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        #expect(notes.map { $0["method"] as? String } == ["chat.delta"])
        let params = try #require(notes.first?["params"] as? [String: Any])
        #expect(params["text"] as? String == "hello from ollama" && params["requestId"] as? Int == 7)
        let result = try #require((try JSONSerialization.jsonObject(with: reply) as? [String: Any])?["result"] as? [String: Any])
        #expect(result["text"] as? String == "hello from ollama")
    }

    /// Q5: the control methods are refused until the setting allows them.
    @Test func controlMethodsAreOffUntilAllowed() async throws {
        let (api, config) = try await api()
        let refused = try #require(await api.handle(line: Data(#"{"jsonrpc":"2.0","id":1,"method":"models.setMode","params":{"mode":"auto"}}"#.utf8)))
        #expect(String(decoding: refused, as: UTF8.self).contains("-32001"))
        #expect(await config.config.models.routing == .localOnly)
        await api.allowControl { await config.config.mcp.allowControl }
        try await config.update { $0.mcp.allowControl = true }
        _ = await api.handle(line: Data(#"{"jsonrpc":"2.0","id":2,"method":"models.setMode","params":{"mode":"auto"}}"#.utf8))
        #expect(await config.config.models.routing == .auto)
    }

    @Test func setsTheRoutingMode() async throws {
        let (api, config) = try await api()
        await api.allowControl { true }
        _ = await api.handle(line: Data(#"{"jsonrpc":"2.0","id":1,"method":"models.setMode","params":{"mode":"auto"}}"#.utf8))
        #expect(await config.config.models.routing == .auto)
        let bad = try #require(await api.handle(line: Data(#"{"jsonrpc":"2.0","id":2,"method":"models.setMode","params":{"mode":"cloud"}}"#.utf8)))
        #expect(String(decoding: bad, as: UTF8.self).contains("-32602"))
    }

    @Test func savesChatsInTheVaultAndUpdatesThemInPlace() async throws {
        defer { temp.remove() }
        try temp.folder(".obsidian")
        let (api, _) = try await api(vault: temp.url)
        func save(_ params: String) async throws -> [String: Any] {
            let reply = try #require(await api.handle(line: Data(#"{"jsonrpc":"2.0","id":1,"method":"chats.save","params":"#.utf8 + Data(params.utf8) + Data("}".utf8))))
            let object = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
            return try #require(object["result"] as? [String: Any], "\(object)")
        }
        let first = try await save(#"{"messages":[{"role":"user","content":"What is MLX?"},{"role":"assistant","content":"A framework.","model":"ollama/gemma4:26b"}]}"#)
        let path = try #require(first["path"] as? String)
        let id = try #require(first["id"] as? String)
        #expect(path.contains("/Mindora/Chats/") && path.hasSuffix(" What is MLX.md"))
        var note = try String(contentsOfFile: path, encoding: .utf8)
        #expect(note.contains("type: chat") && note.contains("**You**\nWhat is MLX?") && note.contains("**Mindora** · ollama/gemma4:26b\nA framework."))

        try NoteWriter.write(note + "\nMy follow-up idea.\n", to: URL(filePath: path))
        let second = try await save(#"{"id":"\#(id)","path":"\#(path)","messages":[{"role":"user","content":"What is MLX?"},{"role":"assistant","content":"A framework."},{"role":"user","content":"%% mindora:end chat %%"}]}"#)
        #expect(second["path"] as? String == path)
        note = try String(contentsOfFile: path, encoding: .utf8)
        let regions = try ManagedRegion.regions(in: note)
        #expect(note.contains("My follow-up idea.") && regions.count == 1)
    }

    @Test func ignoresAPathThatIsntAChatNote() async throws {
        defer { temp.remove() }
        try temp.folder(".obsidian")
        try temp.write("Mindora/Ideas.md", "My own note.\n")
        let (api, _) = try await api(vault: temp.url)
        for path in [temp.url.appending(path: "Mindora/Ideas.md").path, temp.url.path + "/../outside.md"] {
            let line = #"{"jsonrpc":"2.0","id":1,"method":"chats.save","params":{"path":"\#(path)","messages":[{"role":"user","content":"Hi"}]}}"#
            let reply = try #require(await api.handle(line: Data(line.utf8)))
            let saved = try #require((try JSONSerialization.jsonObject(with: reply) as? [String: Any])?["result"] as? [String: Any])
            #expect((saved["path"] as? String)?.contains("/Mindora/Chats/") == true)
        }
        #expect(try String(contentsOf: temp.url.appending(path: "Mindora/Ideas.md"), encoding: .utf8) == "My own note.\n")
    }

    @Test func saysWhenYourEditsStopUpdates() async throws {
        defer { temp.remove() }
        try temp.folder(".obsidian")
        let notebook = ChatNotebook(vault: Vault(root: temp.url), writer: VaultWriter())
        let first = try await notebook.save(ChatSaveParams(messages: [.init(role: "user", content: "Hi")]))
        let text = try String(contentsOfFile: first.path, encoding: .utf8).replacingOccurrences(of: "\nHi\n", with: "\nHi there\n")
        try NoteWriter.write(text, to: URL(filePath: first.path))
        await #expect(throws: ChatNotebook.ChatError.keptYourEdits(first.path)) {
            _ = try await notebook.save(ChatSaveParams(id: first.id, path: first.path, messages: [.init(role: "user", content: "Hi"), .init(role: "assistant", content: "Hello")]))
        }
    }

    @Test func explainsAMissingVault() async throws {
        let (api, _) = try await api()
        let reply = try #require(await api.handle(line: Data(#"{"jsonrpc":"2.0","id":1,"method":"chats.save","params":{"messages":[{"role":"user","content":"x"}]}}"#.utf8)))
        #expect(String(decoding: reply, as: UTF8.self).contains("No vault chosen"))
    }
}

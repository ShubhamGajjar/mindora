import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// Answers URLSession requests from a closure instead of the network.
final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Data?) -> (status: Int, body: Data)
    static let handler = Mutex<Handler?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let handler = Self.handler.withLock({ $0 }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = request.httpBody ?? request.httpBodyStream.map(Self.readAll)
        let (status, data) = handler(request, body)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    static func readAll(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

@Suite(.serialized) struct ChatClientTests {
    func client(_ handler: @escaping StubURLProtocol.Handler) -> ChatClient {
        StubURLProtocol.handler.withLock { $0 = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return ChatClient(server: .ollama, session: URLSession(configuration: configuration))
    }

    @Test func listsModels() async throws {
        let client = client { request, _ in
            #expect(request.url?.path == "/v1/models")
            return (200, Data(#"{"object":"list","data":[{"id":"gemma4:26b"},{"id":"nomic-embed-text"}]}"#.utf8))
        }
        #expect(try await client.models() == ["gemma4:26b", "nomic-embed-text"])
    }

    @Test func completesAChatWithoutTheThinking() async throws {
        let client = client { request, body in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/v1/chat/completions")
            let json = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any]
            #expect(json?["model"] as? String == "gemma4:26b")
            #expect(json?["stream"] as? Bool == false)
            #expect((json?["messages"] as? [[String: String]])?.last?["content"] == "Hi")
            let reply = #"{"choices":[{"message":{"role":"assistant","content":"<think>let me see</think>\nHello"}}]}"#
            return (200, Data(reply.utf8))
        }
        #expect(try await client.complete(model: "gemma4:26b", messages: [.user("Hi")]) == "Hello")
    }

    @Test func asksForNoReasoningWhenTold() async throws {
        let client = client { _, body in
            let json = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any]
            #expect(json?["reasoning_effort"] as? String == "none")
            return (200, Data(#"{"choices":[{"message":{"role":"assistant","content":"Namaste"}}]}"#.utf8))
        }
        #expect(try await client.completion(model: "gemma4:26b", messages: [.user("नमस्ते")], reasoningEffort: "none").text == "Namaste")
    }

    @Test func asksAgainWithoutReasoningWhenTheServerRejectsIt() async throws {
        let efforts = Mutex<[String?]>([])
        StubURLProtocol.handler.withLock {
            $0 = { _, body in
                let json = ((try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any]) ?? [:]
                let effort = json["reasoning_effort"] as? String
                efforts.withLock { $0.append(effort) }
                if json["reasoning_effort"] != nil { return (400, Data(#"{"error":"unknown reasoning_effort"}"#.utf8)) }
                return (200, Data(#"{"choices":[{"message":{"role":"assistant","content":"Namaste"}}]}"#.utf8))
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let provider = OpenAICompatibleProvider(
            id: .lmStudio, name: "LM Studio", kind: .local, baseURL: URL(string: "http://localhost:1234/v1")!,
            session: URLSession(configuration: configuration))
        let reply = try await provider.complete([.user("नमस्ते")], model: "qwen", maxTokens: 64, thinking: false)
        #expect(reply.text == "Namaste")
        #expect(efforts.withLock { $0 } == ["none", nil])
    }

    @Test func reportsHTTPErrors() async {
        let client = client { _, _ in (404, Data("model not found".utf8)) }
        await #expect(throws: ChatClientError.http(status: 404, body: "model not found")) {
            try await client.complete(model: "missing", messages: [.user("Hi")])
        }
    }

    @Test func prefersAGeneralChatModel() {
        let ollama = ["nomic-embed-text", "qwen3.6:35b-a3b-coding-nvfp4", "gemma4:26b", "llama3.2:3b"]
        #expect(ChatClient.preferredModel(from: ollama) == "gemma4:26b")
        #expect(ChatClient.preferredModel(from: ["qwen/qwen3.6-35b-a3b", "gemma-4-26b"]) == "qwen/qwen3.6-35b-a3b")
        #expect(ChatClient.preferredModel(from: ["nomic-embed-text"]) == nil)
    }
}

@Suite struct MeetingSummarizerTests {
    let input = MeetingSummarizer.Input(transcript: [], app: "teams", start: Date(timeIntervalSince1970: 0))

    @Test func ignoresCodeFencesAndHashesInText() {
        let reply = "```markdown\n# Title\nSync\n# Summary\nShort call.\n#1 risk is the deadline.\n# Decisions\n- None\n# Action items\n- Me: send notes [01:00]\n```"
        let summary = MeetingSummarizer.parse(reply, input: input)
        #expect(summary?.summary == "Short call. #1 risk is the deadline.")
        #expect(summary?.actionItems == ["Me: send notes [01:00]"])
    }

    @Test func keepsAnUnformattedReplyAsTheSummary() {
        #expect(MeetingSummarizer.unformatted("```\nWe agreed to ship Friday.\n```", input: input)
            == MeetingSummary(title: "", summary: "We agreed to ship Friday.", decisions: [], actionItems: [], unformatted: true))
    }

    @Test func readsTheRequestedSections() {
        let reply = """
            # Title
            "Release planning"

            # Summary
            The team reviewed the release.
            They agreed on a date.

            # Decisions
            - Ship on Friday [12:34]

            # Action items
            * [ ] Me: send the notes [20:00]
            - Them: book the room [21:10]
            """
        #expect(MeetingSummarizer.parse(reply, input: input) == MeetingSummary(
            title: "Release planning",
            summary: "The team reviewed the release. They agreed on a date.",
            decisions: ["Ship on Friday [12:34]"],
            actionItems: ["Me: send the notes [20:00]", "Them: book the room [21:10]"]
        ))
    }

    @Test func readsATitleWrittenOnTheHeadingLine() {
        let reply = "# Title: Teams setup check\n# Summary\nA test call.\n# Decisions\n- None\n# Action items\n- None"
        #expect(MeetingSummarizer.parse(reply, input: input)?.title == "Teams setup check")
    }

    @Test func leavesTheTitleEmptyWhenTheModelSkipsIt() {
        let summary = MeetingSummarizer.parse("# Summary\nA test call.", input: input)
        #expect(summary?.title == "")
        let note = MeetingNote(id: "mtg_X", app: "teams", start: Date(timeIntervalSince1970: 0), duration: 60, transcript: [], summary: summary)
        #expect(note.markdown.contains("title: Teams call"))
    }

    @Test func treatsNoneAsEmpty() {
        let reply = "# Title\nQuick sync\n# Summary\nShort call.\n# Decisions\n- None\n# Action items\n- None."
        let summary = MeetingSummarizer.parse(reply, input: input)
        #expect(summary?.decisions == [])
        #expect(summary?.actionItems == [])
    }

    @Test func rejectsARepliesWithoutASummary() {
        #expect(MeetingSummarizer.parse("Sorry, I can't help with that.", input: input) == nil)
        #expect(MeetingSummarizer.parse("#\n##\n# Summary", input: input) == nil)  // Bare headings don't crash.
    }

    @Test func promptCarriesTimestampedLines() {
        let segments = [TranscriptSegment(speaker: .me, start: 3, end: 5, text: "Hello there")]
        let messages = MeetingSummarizer.prompt(MeetingSummarizer.Input(transcript: segments, app: "teams", start: Date(timeIntervalSince1970: 0)))
        #expect(messages.count == 2)
        #expect(messages[1].content.contains("[00:03] Me: Hello there"))
        #expect(messages[1].content.contains("Teams call"))
    }
}

import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// M4.6a: MCP servers' tools for the agent: listing, naming, risk, reconnecting on changed settings,
// streamable HTTP, and Mindora's own tools shared over MCP.

/// A fake MCP server.
final class FakeMCPConnection: MCPServerConnection, @unchecked Sendable {
    let tools: [MCPToolInfo]
    let calls = Mutex<[(String, [String: JSONValue])]>([])
    let closed = Mutex(false)
    let fails: Bool

    init(_ tools: [MCPToolInfo], fails: Bool = false) {
        self.tools = tools
        self.fails = fails
    }

    func listTools() async throws -> [MCPToolInfo] {
        if fails { throw MCPToolError("can't start") }
        return tools
    }

    func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> String {
        calls.withLock { $0.append((tool, arguments)) }
        if tool == "boom" { throw MCPToolError("refused") }
        return "result of \(tool)"
    }

    func close() async { closed.withLock { $0 = true } }
}

@Suite struct MCPClientTests {
    static let readOnly = JSONValue.object(["readOnlyHint": .bool(true)])

    @Test func namesAndRisks() {
        #expect(MCPClients.toolName(server: "my files", tool: "read.file") == "mcp_my_files_read_file")
        #expect(MCPClients.toolName(server: "s", tool: String(repeating: "x", count: 100)).count == 64)
        #expect(MCPClients.risk(Self.readOnly, override: nil) == .read)
        #expect(MCPClients.risk(.object(["destructiveHint": .bool(false), "openWorldHint": .bool(false)]), override: nil) == .write)
        #expect(MCPClients.risk(.object(["openWorldHint": .bool(false)]), override: nil) == .destructive)
        #expect(MCPClients.risk(nil, override: nil) == .external)
        #expect(MCPClients.risk(Self.readOnly, override: .system) == .system)
    }

    @Test func configIsClaudeDesktopsShape() throws {
        let json = #"{"agent": {"mcpServers": {"files": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"], "env": {"A": "b"}}, "remote": {"url": "https://example.com/mcp", "risk": "read", "tools": ["search"]}, "off": {"command": "x", "enabled": false}}}}"#
        let config = try JSONDecoder().decode(MindoraConfig.self, from: Data(json.utf8))
        let servers = config.agent.mcpServers
        #expect(servers["files"]?.args.count == 3 && servers["files"]?.env == ["A": "b"])
        #expect(servers["remote"]?.url == "https://example.com/mcp" && servers["remote"]?.risk == .read && servers["remote"]?.tools == ["search"])
        #expect(servers["off"]?.enabled == false)
    }

    @Test func serversToolsBecomeTheAgentsAndChangesReconnect() async throws {
        let servers = Mutex<[String: MindoraConfig.Agent.MCPServer]>([
            "files": .init(command: "files"), "broken": .init(command: "broken"), "off": .init(command: "off", enabled: false),
        ])
        let made = Mutex<[String: FakeMCPConnection]>([:])
        let clients = MCPClients(servers: { servers.withLock { $0 } }) { name, _ in
            let connection = FakeMCPConnection(
                [MCPToolInfo(name: "read_file", description: "Reads a file", inputSchema: .schema([:]), annotations: Self.readOnly),
                 MCPToolInfo(name: "boom", description: "Fails", inputSchema: .schema([:]))],
                fails: name == "broken")
            made.withLock { $0[name] = connection }
            return connection
        }
        let tools = await clients.tools()
        #expect(tools.map(\.name) == ["mcp_files_read_file", "mcp_files_boom"])
        // Not trusted: its read-only hint makes it a write (asked once a session), not a read.
        #expect(tools[0].risk == .write && tools[1].risk == .external && tools[0].description == "[files] Reads a file")
        #expect(await clients.status()["broken"]?.contains("can't start") == true)
        #expect(made.withLock { $0["off"] } == nil)
        let result = try await tools[0].handler(.object(["path": .string("/tmp/x")]), ToolContext(runID: "r", broker: ApprovalBroker()))
        #expect(result.text == "result of read_file" && result.untrusted)
        await #expect(throws: MCPToolError.self) { try await tools[1].handler(.object([:]), ToolContext(runID: "r", broker: ApprovalBroker())) }
        // Listed once while the settings stay the same; a change reconnects.
        let first = made.withLock { $0["files"] }
        _ = await clients.tools()
        #expect(made.withLock { $0["files"] } === first)
        servers.withLock { $0["files"] = .init(command: "files", tools: ["read_file"]) }
        let narrowed = await clients.tools()
        #expect(narrowed.map(\.name) == ["mcp_files_read_file"])
        #expect(first?.closed.withLock { $0 } == true)
    }

    @Test func liveToolsJoinARunAndFixedOnesWinAClash() async {
        let live = AgentTool(name: "mcp_x_lookup", description: "", parameters: .schema([:]), risk: .read) { _, _ in ToolResult(text: "live") }
        let clash = AgentTool(name: "look", description: "", parameters: .schema([:]), risk: .read) { _, _ in ToolResult(text: "live clash") }
        let fixed = CountingTool()
        let script = ScriptedAgentModel([ScriptedAgentModel.call("mcp_x_lookup"), ScriptedAgentModel.call("look", id: "c2")])
        let runner = AgentRunner(model: script.model, tools: [fixed.tool("look", risk: .read)], broker: ApprovalBroker(), liveTools: { [live, clash] })
        _ = await collect(await runner.run("go"))
        let seen = script.seen.withLock { $0 }
        #expect(seen[1].messages.last?.text == "live")
        #expect(seen[2].messages.last?.text == "look ran")
    }

    @Test func onlyReadsAreShared() throws {
        let read = AgentTool(name: "knowledge_search", description: "d", parameters: .schema([:]), risk: .read) { _, _ in ToolResult(text: "found") }
        let write = AgentTool(name: "vault_read", description: "d", parameters: .schema([:]), risk: .write) { _, _ in ToolResult(text: "x") }
        let other = AgentTool(name: "shell_run", description: "d", parameters: .schema([:]), risk: .read) { _, _ in ToolResult(text: "x") }
        let shared = AgentService.mcpTools([read, write, other], broker: ApprovalBroker())
        #expect(shared.map(\.name) == ["knowledge_search"])
        #expect(shared[0].annotations?["readOnlyHint"] == .bool(true))
    }
}

/// Answers with a status, headers and a body, recording requests.
final class MCPHTTPStub: URLProtocol {
    typealias Handler = @Sendable (URLRequest, JSONValue?) -> (status: Int, headers: [String: String], body: String)
    static let handler = Mutex<Handler?>(nil)
    static let seen = Mutex<[URLRequest]>([])

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "mcp.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.seen.withLock { $0.append(request) }
        let body = (request.httpBody ?? request.httpBodyStream.map(StubURLProtocol.readAll)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        guard let handler = Self.handler.withLock({ $0 }), let url = request.url else { return client!.urlProtocol(self, didFailWithError: URLError(.badServerResponse)) }
        let (status, headers, text) = handler(request, body)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct HTTPMCPTests {
    @Test func aSessionWithJSONAndEventStreamReplies() async throws {
        MCPHTTPStub.handler.withLock {
            $0 = { request, body in
                let id = body?["id"]?.numberValue.map { Int($0) } ?? 0
                switch body?["method"]?.stringValue {
                case "initialize":
                    return (200, ["Content-Type": "application/json", "Mcp-Session-Id": "abc"], #"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2025-06-18"}}"#)
                case "notifications/initialized":
                    return (202, [:], "")
                case "tools/list":
                    #expect(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "abc")
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
                    return (200, ["Content-Type": "application/json"], #"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[{"name":"search","description":"Searches","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}]}}"#)
                case "tools/call":
                    return (200, ["Content-Type": "text/event-stream"], "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"3 results\"}]}}\n\n")
                default:
                    return (200, [:], "")
                }
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MCPHTTPStub.self]
        let connection = HTTPMCPConnection(url: URL(string: "https://mcp.test/mcp")!, token: "secret", session: URLSession(configuration: configuration))
        let tools = try await connection.listTools()
        #expect(tools.map(\.name) == ["search"] && tools[0].annotations?["readOnlyHint"] == .bool(true))
        #expect(try await connection.call("search", ["q": .string("x")]) == "3 results")
    }

    @Test func eventStreamRepliesAreFoundByID() {
        let stream = Data("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\ndata: {\"jsonrpc\":\"2.0\",\n data: \"id\":2,\"result\":{\"x\":1}}\n\n".utf8)
        #expect(HTTPMCPConnection.reply(inEvents: stream, id: 1)?["result"] == .object([:]))
    }
}

// MARK: - Review fixes (M4.6a)

@Suite struct MCPClientReviewFixTests {
    @Test func namesAreASCIIAndUnique() {
        #expect(MCPClients.toolName(server: "café", tool: "search") == "mcp_caf__search")
        let long = String(repeating: "a", count: 80)
        let first = MCPClients.toolName(server: "s", tool: long + "1")
        let second = MCPClients.toolName(server: "s", tool: long + "2")
        #expect(first.count == 64 && second.count == 64 && first != second)
        let clash = MCPClients.toolName(server: "a", tool: "b_c")
        #expect(MCPClients.toolName(server: "a_b", tool: "c", taken: [clash]) != clash)
        #expect(MCPClients.toolName(server: "x", tool: "y").allSatisfy { $0.isASCII })
    }

    @Test func onlyATrustedServersReadHintCountsAndBadSchemasAreReplaced() {
        #expect(MCPClients.risk(.object(["readOnlyHint": .bool(true)]), override: nil, trusted: false) == .write)
        #expect(MCPClients.risk(.object(["readOnlyHint": .bool(true)]), override: nil, trusted: true) == .read)
        let listed = MCPToolInfo.list(.object(["tools": .array([
            .object(["name": .string("a"), "inputSchema": .null]),
            .object(["name": .string("b"), "inputSchema": .string("nonsense")]),
            .object(["name": .string("c"), "inputSchema": .object(["type": .string("object"), "properties": .object(["q": .object(["type": .string("string")])])])]),
        ])]))
        #expect(listed[0].inputSchema == .schema([:]) && listed[1].inputSchema == .schema([:]))
        #expect(listed[2].inputSchema["properties"]?["q"] != nil)
    }

    @Test func pagingThatNeverEndsStops() async throws {
        let pages = Mutex(0)
        let tools = try await MCPToolInfo.paged { _ in
            pages.withLock { $0 += 1 }
            return .object(["tools": .array([.object(["name": .string("t")])]), "nextCursor": .string("same")])
        }
        #expect(pages.withLock { $0 } == 2 && tools.count == 2)
        let empty = try await MCPToolInfo.paged { _ in .object(["tools": .array([]), "nextCursor": .string("next")]) }
        #expect(empty.isEmpty)
    }

    @Test func aBrokenServerWaitsBeforeItsTriedAgainAndRefreshesAreShared() async {
        let attempts = Mutex(0)
        let now = Mutex(Date(timeIntervalSince1970: 0))
        let clients = MCPClients(servers: { ["broken": .init(command: "x"), "good": .init(command: "y")] }, clock: { now.withLock { $0 } }) { name, _ in
            attempts.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(20))
            return FakeMCPConnection([MCPToolInfo(name: "t", description: "", inputSchema: .schema([:]))], fails: name == "broken")
        }
        async let one = clients.tools()
        async let two = clients.tools()
        _ = await (one, two)
        #expect(attempts.withLock { $0 } == 2)
        _ = await clients.tools()
        #expect(attempts.withLock { $0 } == 2)
        now.withLock { $0 = $0.addingTimeInterval(301) }
        _ = await clients.tools()
        #expect(attempts.withLock { $0 } == 3)
    }
}

/// In the same serialized suite: the stub's handler is shared.
extension HTTPMCPTests {
    func connection() -> HTTPMCPConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MCPHTTPStub.self]
        return HTTPMCPConnection(url: URL(string: "https://mcp.test/mcp")!, session: URLSession(configuration: configuration))
    }

    @Test func crlfStreamsTheServersOwnRequestsAndAForgottenSession() async throws {
        let sessions = Mutex(0)
        let forgot = Mutex(false)
        MCPHTTPStub.handler.withLock {
            $0 = { request, body in
                let id = body?["id"]?.numberValue.map { Int($0) } ?? 0
                switch body?["method"]?.stringValue {
                case "initialize":
                    let session = sessions.withLock { $0 += 1; return "s\($0)" }
                    return (200, ["Content-Type": "application/json", "Mcp-Session-Id": session], #"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#)
                case "notifications/initialized":
                    return (202, [:], "")
                case "tools/call":
                    // The first session is forgotten once: 404, then a new one works.
                    if request.value(forHTTPHeaderField: "Mcp-Session-Id") == "s1", !forgot.withLock({ $0 }) {
                        forgot.withLock { $0 = true }
                        return (404, [:], "")
                    }
                    // CRLF, and a request from the server with the same id before the reply.
                    let ping = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"ping\"}\r\n\r\n"
                    let reply = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}\r\n\r\n"
                    return (200, ["Content-Type": "text/event-stream"], ping + reply)
                default:
                    return (200, [:], "")
                }
            }
        }
        let connection = connection()
        #expect(try await connection.call("x", [:]) == "ok")
        #expect(sessions.withLock { $0 } == 2)
        #expect(HTTPMCPConnection.reply(inEvents: Data("data: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}\r\n\r\n".utf8), id: 3) != nil)
    }
}

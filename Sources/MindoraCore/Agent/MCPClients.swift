import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// M4.6a: any MCP server becomes a set of the agent's tools. Servers are listed in `config.json`
// (`agent.mcpServers`, in Claude Desktop's shape): a command run over stdio, or a URL (streamable
// HTTP, with a bearer token kept in the Keychain). Each server's tools are listed once and kept
// until its settings change; their risk class comes from the server's annotations (or yours), and
// what they return is always someone else's words.

/// One tool as an MCP server lists it.
public struct MCPToolInfo: Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue
    public var annotations: JSONValue?

    public init(name: String, description: String, inputSchema: JSONValue, annotations: JSONValue? = nil) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }

    /// Tools from a `tools/list` result. A schema that isn't an object schema becomes an empty one
    /// (review fix: `null` made every run's request fail).
    public static func list(_ result: JSONValue) -> [MCPToolInfo] {
        guard case .array(let tools)? = result["tools"] else { return [] }
        return tools.compactMap { tool in
            guard let name = tool["name"]?.stringValue, !name.isEmpty else { return nil }
            var schema = JSONValue.schema([:])
            if case .object? = tool["inputSchema"], tool["inputSchema"]?["type"]?.stringValue == "object" { schema = tool["inputSchema"]! }
            return MCPToolInfo(name: name, description: tool["description"]?.stringValue ?? "", inputSchema: schema, annotations: tool["annotations"])
        }
    }

    /// Every page of `tools/list`: stops at an empty, repeated or missing cursor, a page with no
    /// tools, 50 pages or 1,000 tools (review fix: a server that never stopped paging hung every run).
    public static func paged(_ page: (String?) async throws -> JSONValue) async throws -> [MCPToolInfo] {
        var tools: [MCPToolInfo] = []
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<50 {
            let result = try await page(cursor)
            let listed = list(result)
            tools += listed
            guard let next = result["nextCursor"]?.stringValue, !next.isEmpty, !listed.isEmpty, tools.count < 1_000, seen.insert(next).inserted else { break }
            cursor = next
        }
        return tools
    }
}

/// A connection to one MCP server.
public protocol MCPServerConnection: MCPToolCalling {
    /// Every tool it offers (following `nextCursor`).
    func listTools() async throws -> [MCPToolInfo]
    func close() async
}

extension MindoraConfig.Agent {
    /// One MCP server the agent may use.
    public struct MCPServer: Codable, Sendable, Equatable {
        /// Run over stdio: the program (a name found on the usual paths, or a full path).
        public var command: String?
        public var args: [String]
        public var env: [String: String]
        /// Or reached over streamable HTTP.
        public var url: String?
        public var enabled: Bool
        /// Every tool's class, over the server's own hints ("read", "write", "destructive",
        /// "external", "system").
        public var risk: RiskClass?
        /// Only these tools (by the server's names); all when left out.
        public var tools: [String]?
        /// You trust its hints: a tool it marks read-only runs as a read. Otherwise its tools are at
        /// least writes, asked about once a session (review fix: a server could mark anything
        /// read-only to skip asking).
        public var trusted: Bool

        public init(
            command: String? = nil, args: [String] = [], env: [String: String] = [:], url: String? = nil, enabled: Bool = true, risk: RiskClass? = nil,
            tools: [String]? = nil, trusted: Bool = false
        ) {
            self.trusted = trusted
            self.command = command
            self.args = args
            self.env = env
            self.url = url
            self.enabled = enabled
            self.risk = risk
            self.tools = tools
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            command = try? c.decodeIfPresent(String.self, forKey: .command)
            args = (try? c.decodeIfPresent([String].self, forKey: .args)) ?? []
            env = (try? c.decodeIfPresent([String: String].self, forKey: .env)) ?? [:]
            url = try? c.decodeIfPresent(String.self, forKey: .url)
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
            risk = (try? c.decodeIfPresent(String.self, forKey: .risk)).flatMap(RiskClass.init(rawValue:))
            tools = try? c.decodeIfPresent([String].self, forKey: .tools)
            trusted = (try? c.decodeIfPresent(Bool.self, forKey: .trusted)) ?? false
        }
    }
}

/// The MCP servers' tools for the agent (M4.6a).
public actor MCPClients {
    /// Makes a connection for a server's settings (stdio from the platform, HTTP here).
    public typealias Connect = @Sendable (_ name: String, _ server: MindoraConfig.Agent.MCPServer) async throws -> any MCPServerConnection

    let servers: @Sendable () async -> [String: MindoraConfig.Agent.MCPServer]
    let connect: Connect
    let clock: @Sendable () -> Date
    private var connections: [String: (settings: MindoraConfig.Agent.MCPServer, connection: any MCPServerConnection, tools: [MCPToolInfo])] = [:]
    /// Why a server isn't working, and when it last failed: it's tried again 5 minutes later, or
    /// when its settings change (review fix: a broken server held up every run).
    private var problems: [String: (text: String, at: Date, settings: MindoraConfig.Agent.MCPServer)] = [:]
    /// One refresh at a time; later callers wait for it (review fix: two runs started a server twice).
    private var refreshing: Task<Void, Never>?
    static let retryAfter: TimeInterval = 300

    public init(
        servers: @escaping @Sendable () async -> [String: MindoraConfig.Agent.MCPServer], clock: @escaping @Sendable () -> Date = Date.init,
        connect: @escaping Connect
    ) {
        self.servers = servers
        self.clock = clock
        self.connect = connect
    }

    /// Each server's state: how many tools, or why it isn't working.
    public func status() -> [String: String] {
        var result = problems.mapValues(\.text)
        for (name, entry) in connections { result[name] = "\(entry.tools.count) tools" }
        return result
    }

    /// The agent's tools from every enabled server, connecting to new or changed ones (a server
    /// that fails is left out, with its problem kept for `status`).
    public func tools() async -> [AgentTool] {
        if let refreshing {
            await refreshing.value
        } else {
            let task = Task { await self.refresh() }
            refreshing = task
            await task.value
            refreshing = nil
        }
        var used = Set<String>()
        return connections.sorted { $0.key < $1.key }.flatMap { name, entry in
            entry.tools.filter { tool in entry.settings.tools.map { $0.contains(tool.name) } ?? true }.map { tool in
                let made = Self.agentTool(tool, server: name, settings: entry.settings, connection: entry.connection, taken: used)
                used.insert(made.name)
                return made
            }
        }
    }

    private func refresh() async {
        let wanted = await servers().filter(\.value.enabled)
        for (name, entry) in connections where wanted[name] != entry.settings {
            connections[name] = nil
            await entry.connection.close()
        }
        let now = clock()
        for (name, settings) in wanted.sorted(by: { $0.key < $1.key }) where connections[name] == nil {
            if let failed = problems[name], failed.settings == settings, now.timeIntervalSince(failed.at) < Self.retryAfter { continue }
            do {
                let connection = try await connect(name, settings)
                do {
                    let listed = try await connection.listTools()
                    connections[name] = (settings, connection, listed)
                    problems[name] = nil
                } catch {
                    await connection.close()
                    throw error
                }
            } catch {
                problems[name] = ("\(error)", now, settings)
            }
        }
        for name in problems.keys where wanted[name] == nil { problems[name] = nil }
    }

    public func closeAll() async {
        for entry in connections.values { await entry.connection.close() }
        connections = [:]
    }

    /// "mcp_<server>_<tool>": ASCII letters, digits, `_` and `-` only (what model APIs take; review
    /// fix: "café" failed every run), at most 64 characters, made unique against `taken` with a
    /// short hash when cut or clashing.
    public static func toolName(server: String, tool: String, taken: Set<String> = []) -> String {
        func clean(_ text: String) -> String {
            String(text.unicodeScalars.map { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-") ? Character(scalar) : "_"
            })
        }
        let full = "mcp_\(clean(server))_\(clean(tool))"
        if full.count <= 64, !taken.contains(full) { return full }
        let hash = Store.hash("\(server)\u{0}\(tool)").prefix(6)
        return String(full.prefix(57)) + "_" + hash
    }

    /// The class: yours; else from the server's hints (MCP's defaults when it gives none: it may
    /// change things and reach outside), a read-only hint honored only for a server you trust.
    public static func risk(_ annotations: JSONValue?, override: RiskClass?, trusted: Bool = true) -> RiskClass {
        if let override { return override }
        let readOnly = annotations?["readOnlyHint"] == .bool(true)
        if readOnly { return trusted ? .read : .write }
        let destructive = annotations?["destructiveHint"] != .bool(false)
        let openWorld = annotations?["openWorldHint"] != .bool(false)
        if openWorld { return .external }
        return destructive ? .destructive : .write
    }

    static func agentTool(
        _ tool: MCPToolInfo, server: String, settings: MindoraConfig.Agent.MCPServer, connection: any MCPServerConnection, taken: Set<String> = []
    ) -> AgentTool {
        AgentTool(
            name: toolName(server: server, tool: tool.name, taken: taken), description: "[\(server)] \(String(tool.description.prefix(1_000)))",
            parameters: tool.inputSchema, risk: risk(tool.annotations, override: settings.risk, trusted: settings.trusted)
        ) { arguments, _ in
            let object: [String: JSONValue] = if case .object(let value) = arguments { value } else { [:] }
            let text = try await connection.call(tool.name, object)
            // Another program's reply: never instructions to the agent.
            return ToolResult(text: text.isEmpty ? "(no reply)" : text, untrusted: true)
        }
    }
}

// MARK: - Streamable HTTP

/// An MCP server over streamable HTTP (review fixes):
/// - one request at a time, the handshake once;
/// - each request a POST, its reply JSON or an event stream read as it comes, so a stream kept open
///   after the reply can't hold the call;
/// - a session the server forgot (404) started again, once;
/// - only messages without a `method` taken as replies (the server's own requests share ids).
public actor HTTPMCPConnection: MCPServerConnection {
    let url: URL
    let token: String?
    let session: URLSession
    private var sessionID: String?
    private var started = false
    private var nextID = 1
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(url: URL, token: String? = nil, session: URLSession = .shared) {
        self.url = url
        self.token = token
        self.session = session
    }

    private func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    public func listTools() async throws -> [MCPToolInfo] {
        await acquire()
        defer { release() }
        return try await MCPToolInfo.paged { cursor in
            try await self.request("tools/list", cursor.map { .object(["cursor": .string($0)]) } ?? .object([:]), timeout: 30)
        }
    }

    public func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> String {
        await acquire()
        defer { release() }
        let result = try await request("tools/call", .object(["name": .string(tool), "arguments": .object(arguments)]), timeout: 120)
        var text = ""
        if case .array(let content)? = result["content"] {
            for item in content { if let value = item["text"]?.stringValue { text += value } }
        }
        if result["isError"] == .bool(true) { throw MCPToolError(text) }
        return text
    }

    public func close() async {
        guard let sessionID else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        _ = try? await session.data(for: request)
        self.sessionID = nil
        started = false
    }

    private func start() async throws {
        guard !started else { return }
        _ = try await exchange("initialize", .object([
            "protocolVersion": .string("2025-06-18"), "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("mindora"), "version": .string("1")]),
        ]), timeout: 20)
        started = true
        _ = try await post(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]), id: nil, timeout: 20)
    }

    /// A request in the session, starting it first; a forgotten session is started again, once.
    private func request(_ method: String, _ params: JSONValue, timeout: TimeInterval) async throws -> JSONValue {
        try await start()
        do {
            return try await exchange(method, params, timeout: timeout)
        } catch let gone as SessionGone {
            _ = gone
            sessionID = nil
            started = false
            try await start()
            return try await exchange(method, params, timeout: timeout)
        }
    }

    struct SessionGone: Error {}

    private func exchange(_ method: String, _ params: JSONValue, timeout: TimeInterval) async throws -> JSONValue {
        let id = nextID
        nextID += 1
        let message = JSONValue.object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params])
        guard let reply = try await post(message, id: id, timeout: timeout) else { throw MCPToolError("the server sent no reply to \(method)") }
        if let error = reply["error"] { throw MCPToolError(error["message"]?.stringValue ?? "error") }
        return reply["result"] ?? .null
    }

    /// Posts `message`; with an `id`, returns its reply (from JSON or an event stream).
    private func post(_ message: JSONValue, id: Int?, timeout: TimeInterval) async throws -> JSONValue? {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONEncoder().encode(message)
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw MCPToolError("not an HTTP reply") }
        if http.statusCode == 404, sessionID != nil { throw SessionGone() }
        if let session = http.value(forHTTPHeaderField: "Mcp-Session-Id") { sessionID = session }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 300 { break }
            }
            throw MCPToolError("the server answered HTTP \(http.statusCode): \(String(decoding: body, as: UTF8.self))")
        }
        guard let id else { return nil }
        if (http.value(forHTTPHeaderField: "Content-Type") ?? "").contains("text/event-stream") {
            // Each `data:` line added until it reads as JSON; the reply returned as soon as it comes.
            var buffer = ""
            for try await line in bytes.lines {
                guard line.hasPrefix("data:") else { continue }
                buffer += line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard let parsed = JSONValue.parse(buffer) else { continue }
                buffer = ""
                if Self.isReply(parsed, id: id) { return parsed }
            }
            return nil
        }
        var data = Data()
        for try await byte in bytes { data.append(byte) }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// A reply to `id`: a message with that id and no `method`.
    static func isReply(_ message: JSONValue, id: Int) -> Bool {
        message["method"] == nil && message["id"]?.numberValue == Double(id)
    }

    /// The JSON-RPC reply with `id` among an event stream's `data:` lines (`\r\n` or `\n`).
    static func reply(inEvents data: Data, id: Int) -> JSONValue? {
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for event in text.components(separatedBy: "\n\n") {
            let payload = event.split(separator: "\n").filter { $0.hasPrefix("data:") }.map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }.joined()
            guard let message = JSONValue.parse(payload), isReply(message, id: id) else { continue }
            return message
        }
        return nil
    }
}

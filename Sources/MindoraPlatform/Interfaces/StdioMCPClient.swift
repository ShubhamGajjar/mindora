import AppKit
import Foundation
import MindoraCore
import Synchronization

/// An MCP client over stdio (M1.7): starts another app's MCP binary (Yogurt's `yogurt-mcp`),
/// says hello, then calls its tools one at a time. The process stops with `close()` or when
/// this is released.
public actor StdioMCPClient: MCPServerConnection {
    /// A closed connection is `MCPConnectionClosed`, which the importer stops on.
    public enum Failure: Error, CustomStringConvertible {
        case notInstalled(String)
        case protocolError(String)

        public var description: String {
            switch self {
            case .notInstalled(let path): "\(path) isn't there; is the app installed?"
            case .protocolError(let detail): "The MCP server answered something unexpected: \(detail)"
            }
        }
    }

    private let executable: URL
    private let arguments: [String]
    private let environment: [String: String]?
    /// Errors in the same pipe as replies (Yogurt's explanations come either way); an agent's
    /// servers keep them apart, so a log line can't land inside a reply (review fix).
    private let mergeErrors: Bool
    private var process: Process?
    /// One request at a time (review fix: two runs reading the same stream at once trapped).
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var input: FileHandle?
    private var lines: AsyncThrowingStream<Data, any Error>.AsyncIterator?
    private var nextID = 1
    /// The last line that wasn't JSON-RPC, such as "Yogurt is closed…", to explain a closed connection.
    private var lastText: String?

    public init(executable: URL, arguments: [String] = [], environment: [String: String]? = nil, mergeErrors: Bool = true) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.mergeErrors = mergeErrors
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

    /// An agent's MCP server (M4.6a): `command` found on the usual paths (a Dock-launched app has
    /// none of your shell's), with `env` over a PATH that includes Homebrew's.
    public static func server(command: String, args: [String], env: [String: String]) throws -> StdioMCPClient {
        let paths = (env["PATH"].map { $0.split(separator: ":").map(String.init) } ?? []) + searchPaths
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let executable = resolve(command, paths: paths) else {
            throw Failure.notInstalled(command.contains("/") && !command.hasPrefix("/") ? "\(command) (give a full path)" : command)
        }
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in env { environment[key] = value }
        // Its own folder first, so `npx` finds the `node` beside it (nvm, Volta…).
        environment["PATH"] = ([executable.deletingLastPathComponent().path] + paths).joined(separator: ":")
        return StdioMCPClient(executable: executable, arguments: args, environment: environment, mergeErrors: false)
    }

    /// Where programs usually are, version managers' included (review fix: nvm's `npx` wasn't found).
    public static var searchPaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var paths = [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "\(home)/.local/bin", "\(home)/.bun/bin", "\(home)/.cargo/bin", "\(home)/.deno/bin",
            "\(home)/.volta/bin", "\(home)/.asdf/shims", "\(home)/.local/share/fnm/aliases/default/bin", "\(home)/.local/share/mise/shims",
        ]
        // nvm: its newest Node.
        let nvm = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            let newest = versions.filter { $0.hasPrefix("v") }.sorted { $0.compare($1, options: .numeric) == .orderedAscending }.last
            if let newest { paths.append("\(nvm)/\(newest)/bin") }
        }
        return paths
    }

    /// A full path as is; a name looked for on `paths`; nil otherwise (a relative path too).
    public static func resolve(_ command: String, paths: [String] = searchPaths) -> URL? {
        if command.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: command) ? URL(filePath: command) : nil }
        guard !command.contains("/") else { return nil }
        return paths.lazy.filter { !$0.isEmpty }.map { URL(filePath: $0).appending(path: command) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func listTools() async throws -> [MCPToolInfo] {
        await acquire()
        defer { release() }
        try await startIfNeeded()
        return try await MCPToolInfo.paged { cursor in
            try await self.request("tools/list", cursor.map { .object(["cursor": .string($0)]) } ?? .object([:]), timeout: .seconds(30))
        }
    }

    deinit {
        process?.terminate()
    }

    public func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> String {
        await acquire()
        defer { release() }
        try await startIfNeeded()
        let result = try await request("tools/call", .object(["name": .string(tool), "arguments": .object(arguments)]))
        guard case .object(let object) = result else { throw Failure.protocolError("tools/call result isn't an object") }
        var text = ""
        if case .array(let content)? = object["content"] {
            for item in content {
                if case .object(let part) = item, case .string(let value)? = part["text"] { text += value }
            }
        }
        if case .bool(true)? = object["isError"] { throw MCPToolError(text) }
        return text
    }

    public func close() {
        try? input?.close()
        process?.terminate()
        process = nil
        input = nil
        lines = nil
    }

    private func startIfNeeded() async throws {
        guard process == nil else { return }
        BrokenPipes.ignored
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.notInstalled(executable.path) }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        if mergeErrors {
            process.standardError = stdout  // Its explanations ("Yogurt is closed…") come either way.
        } else {
            // Kept apart, and read only to explain a closed connection.
            let errors = Pipe()
            process.standardError = errors
            errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                let text = String(decoding: data.suffix(2_000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { Task { await self?.note(text) } }
            }
        }
        try process.run()
        self.process = process
        lastText = nil  // A new process explains itself afresh.
        input = stdin.fileHandleForWriting
        let handle = stdout.fileHandleForReading
        lines = AsyncThrowingStream<Data, any Error> { continuation in
            let task = Task {
                do {
                    // Split on newline bytes only: `lines` also breaks at U+2028 and friends, which
                    // JSON may carry unescaped inside a string.
                    var line = Data()
                    for try await byte in handle.bytes {
                        if byte == 0x0A {
                            continuation.yield(line)
                            line = Data()
                        } else {
                            line.append(byte)
                        }
                    }
                    if !line.isEmpty { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }.makeAsyncIterator()
        // A failed handshake leaves no half-started server behind (review fix).
        do {
            _ = try await request("initialize", .object([
                "protocolVersion": .string("2025-06-18"),
                "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("mindora"), "version": .string("1")]),
            ]), timeout: .seconds(20))
            try send(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
        } catch {
            close()
            throw error
        }
    }

    private func note(_ text: String) { lastText = text }

    /// A ping gets an empty result; anything else Mindora doesn't offer gets an error.
    private func answer(_ id: JSONValue, method: String) throws {
        if method == "ping" {
            try send(.object(["jsonrpc": .string("2.0"), "id": id, "result": .object([:])]))
        } else {
            try send(.object([
                "jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32_601), "message": .string("Mindora doesn't offer \(method)")]),
            ]))
        }
    }

    private func send(_ message: JSONValue) throws {
        guard let input else { throw MCPConnectionClosed() }
        var data = try JSONEncoder().encode(message)
        data.append(0x0A)
        do {
            // SIGPIPE is ignored app-wide, so a server that exited gives EPIPE here, not a crash (Q2).
            try input.write(contentsOf: data)
        } catch {
            close()
            throw MCPConnectionClosed(lastText ?? "The MCP server closed the connection.")
        }
    }

    /// Sends a request and waits for the reply with its id, skipping notifications.
    private func request(_ method: String, _ params: JSONValue, timeout: Duration = .seconds(120)) async throws -> JSONValue {
        // A server that never answers is stopped, which ends the wait below with `closed`.
        let watchdog = Task { [weak self] in
            try await Task.sleep(for: timeout)
            await self?.close()
        }
        defer { watchdog.cancel() }
        let id = nextID
        nextID += 1
        try send(.object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params]))
        while true {
            guard var iterator = lines else { throw MCPConnectionClosed() }
            let line = try await iterator.next(isolation: self)
            lines = iterator
            guard let line else {
                // The server exited: forget it, so the next call starts it again instead of writing
                // into a closed pipe (Q2).
                let reason = lastText
                close()
                throw MCPConnectionClosed(reason ?? "The MCP server closed the connection.")
            }
            guard case .object(let message)? = try? JSONDecoder().decode(JSONValue.self, from: line) else {
                let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { lastText = text }
                continue
            }
            // The server asking something of Mindora (ping, roots…): answered, never taken for the
            // reply, whose id it may share (review fix).
            if message["method"] != nil {
                if let serverID = message["id"] { try? answer(serverID, method: message["method"]?.stringValue ?? "") }
                continue
            }
            guard case .number(let replyID)? = message["id"], Int(replyID) == id else { continue }
            if case .object(let error)? = message["error"] {
                let text: String = if case .string(let value)? = error["message"] { value } else { "error" }
                throw MCPToolError(text)
            }
            return message["result"] ?? .null
        }
    }
}

extension StdioMCPClient {
    /// Opens an app in the background unless it's running, then waits a moment for it to start:
    /// some MCP binaries (Yogurt's) only relay to a running app. Asks Launch Services directly, off
    /// the caller's actor (Q4: it ran `osascript` and `open` and waited for them on the main actor).
    @concurrent public static func openApp(bundleID: String, wait: Duration = .seconds(6)) async {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else { return }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        guard (try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)) != nil else { return }
        try? await Task.sleep(for: wait)
    }
}

import Foundation
import MindoraCore

/// Runs ACP agents over stdio (M4.6b): one process per prompt. Mindora is the client: it answers
/// the agent's permission requests and file reads and writes through `ACPHandlers`, and refuses the
/// rest (no terminals).
public struct MacACPLauncher: ACPAgentLaunching {
    public init() {}

    public func isInstalled(_ agent: MindoraConfig.Agent.ACPAgent) -> Bool {
        let paths = (agent.env["PATH"].map { $0.split(separator: ":").map(String.init) } ?? []) + StdioMCPClient.searchPaths
        return StdioMCPClient.resolve(agent.command, paths: paths) != nil
    }

    public func prompt(
        _ text: String, agent: MindoraConfig.Agent.ACPAgent, cwd: URL, handlers: ACPHandlers
    ) async throws -> (text: String, stopReason: String) {
        let session = try ACPSession(agent: agent, cwd: cwd, handlers: handlers)
        defer { Task { await session.close() } }
        return try await session.run(text)
    }
}

/// One agent process and its JSON-RPC conversation.
actor ACPSession {
    enum Failure: Error, CustomStringConvertible {
        case notInstalled(String)
        case closed(String)
        case refused(String)

        var description: String {
            switch self {
            case .notInstalled(let command): "\(command) isn't installed"
            case .closed(let why): "the agent stopped: \(why)"
            case .refused(let message): "the agent said: \(message)"
            }
        }
    }

    private let process = Process()
    private let input: FileHandle
    private let output: FileHandle
    private let handlers: ACPHandlers
    private let cwd: URL
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var answer = ""
    private var lastError = ""
    private var reader: Task<Void, Never>?
    private var sessionID: String?
    /// The agent exited: later requests fail at once (review fix: they waited for their timeout).
    private var isClosed = false
    /// Writes to the agent, off the actor, so a full pipe can't stop the reader (review fix: a
    /// large file reply and the agent's updates waited on each other).
    private let writer = DispatchQueue(label: "dev.mindora.acp-writer")

    init(agent: MindoraConfig.Agent.ACPAgent, cwd: URL, handlers: ACPHandlers) throws {
        BrokenPipes.ignored
        let paths = (agent.env["PATH"].map { $0.split(separator: ":").map(String.init) } ?? []) + StdioMCPClient.searchPaths
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let executable = StdioMCPClient.resolve(agent.command, paths: paths) else { throw Failure.notInstalled(agent.command) }
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in agent.env { environment[key] = value }
        environment["PATH"] = ([executable.deletingLastPathComponent().path] + paths).joined(separator: ":")
        process.executableURL = executable
        process.arguments = agent.args
        process.environment = environment
        process.currentDirectoryURL = cwd
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        input = stdin.fileHandleForWriting
        self.handlers = handlers
        self.cwd = cwd
        output = stdout.fileHandleForReading
        try process.run()
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return handle.readabilityHandler = nil }
            let text = String(decoding: data.suffix(1_000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { Task { await self?.noteError(text) } }
        }
    }

    /// Reads the agent's lines until it exits.
    private func startReading() {
        guard reader == nil else { return }
        let lines = output
        reader = Task { [weak self] in
            var line = Data()
            do {
                for try await byte in lines.bytes {
                    if byte == 0x0A {
                        await self?.received(line)
                        line = Data()
                    } else {
                        line.append(byte)
                    }
                }
            } catch {}
            await self?.ended()
        }
    }

    private func noteError(_ text: String) { lastError = text }

    func close() {
        reader?.cancel()
        try? input.close()
        if process.isRunning { process.terminate() }
        ended()
    }

    /// Initialize, a new session in `cwd`, then the prompt; Stop sends `session/cancel` and waits a
    /// moment for the agent to finish its turn.
    func run(_ text: String) async throws -> (text: String, stopReason: String) {
        startReading()
        let hello = try await request("initialize", .object([
            "protocolVersion": .number(1),
            "clientCapabilities": .object(["fs": .object(["readTextFile": .bool(true), "writeTextFile": .bool(true)]), "terminal": .bool(false)]),
            "clientInfo": .object(["name": .string("mindora"), "title": .string("Mindora"), "version": .string("1")]),
        ]), timeout: 60)
        if let version = hello["protocolVersion"]?.numberValue, version != 1 { throw Failure.refused("protocol version \(Int(version)), not 1") }
        let session = try await request("session/new", .object(["cwd": .string(cwd.path), "mcpServers": .array([])]), timeout: 60)
        guard let id = session["sessionId"]?.stringValue else { throw Failure.refused("no session id") }
        sessionID = id
        let prompt = JSONValue.object(["sessionId": .string(id), "prompt": .array([.object(["type": .string("text"), "text": .string(text)])])])
        let result = try await withTaskCancellationHandler {
            try await request("session/prompt", prompt, timeout: 3_600)
        } onCancel: {
            Task { await self.cancel() }
        }
        return (answer, result["stopReason"]?.stringValue ?? "end_turn")
    }

    private func cancel() {
        guard let sessionID else { return }
        send(.object(["jsonrpc": .string("2.0"), "method": .string("session/cancel"), "params": .object(["sessionId": .string(sessionID)])]))
        // A turn that doesn't end soon after is ended for it.
        Task {
            try? await Task.sleep(for: .seconds(5))
            self.close()
        }
    }

    private func request(_ method: String, _ params: JSONValue, timeout: TimeInterval) async throws -> JSONValue {
        if isClosed { throw Failure.closed(lastError.isEmpty ? "it exited" : lastError) }
        let id = nextID
        nextID += 1
        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            self.fail(id, Failure.closed("no answer to \(method) within \(Int(timeout)) s"))
        }
        defer { watchdog.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            send(.object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params]))
        }
    }

    private func fail(_ id: Int, _ error: any Error) {
        waiting.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func send(_ message: JSONValue) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard var data = try? encoder.encode(message), !isClosed else { return }
        data.append(0x0A)
        let input = input
        writer.async { [weak self] in
            do {
                try input.write(contentsOf: data)
            } catch {
                Task { await self?.ended() }
            }
        }
    }

    private func ended() {
        isClosed = true
        let why = lastError.isEmpty ? "it exited" : lastError
        for (_, continuation) in waiting { continuation.resume(throwing: Failure.closed(why)) }
        waiting = [:]
    }

    /// One line from the agent: a response, a notification, or a request to answer.
    private func received(_ line: Data) {
        guard case .object(let message)? = try? JSONDecoder().decode(JSONValue.self, from: line) else { return }
        let method = message["method"]?.stringValue
        if method == nil, let id = message["id"]?.numberValue.map({ Int($0) }), let continuation = waiting.removeValue(forKey: id) {
            if let error = message["error"] {
                continuation.resume(throwing: Failure.refused(error["message"]?.stringValue ?? "error"))
            } else {
                continuation.resume(returning: message["result"] ?? .null)
            }
            return
        }
        guard let method else { return }
        let params = message["params"] ?? .object([:])
        if method == "session/update", let update = params["update"] {
            if update["sessionUpdate"]?.stringValue == "agent_message_chunk", let text = update["content"]?["text"]?.stringValue { answer += text }
            let handlers = handlers
            Task { await handlers.update(update) }
            return
        }
        guard let id = message["id"] else { return }  // Another notification: nothing to answer.
        let handlers = handlers
        Task {
            let reply: JSONValue
            do {
                reply = .object(["jsonrpc": .string("2.0"), "id": id, "result": try await Self.answer(method, params, handlers: handlers)])
            } catch let unsupported as Unsupported {
                reply = .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32_601), "message": .string(unsupported.message)])])
            } catch {
                reply = .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32_603), "message": .string("\(error)")])])
            }
            self.send(reply)
        }
    }

    struct Unsupported: Error { var message: String }

    /// What Mindora answers the agent: permissions through your approvals, files through the task's
    /// folder; nothing else (no terminals).
    static func answer(_ method: String, _ params: JSONValue, handlers: ACPHandlers) async throws -> JSONValue {
        switch method {
        case "session/request_permission":
            let options = ACPPermissionOption.list(params["options"])
            guard let chosen = await handlers.permission(params["toolCall"] ?? .object([:]), options) else {
                return .object(["outcome": .object(["outcome": .string("cancelled")])])
            }
            return .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(chosen)])])
        case "fs/read_text_file":
            let content = try await handlers.readFile(
                params["path"]?.stringValue ?? "", params["line"]?.clampedInt(0...10_000_000), params["limit"]?.clampedInt(0...10_000_000))
            return .object(["content": .string(content)])
        case "fs/write_text_file":
            try await handlers.writeFile(params["path"]?.stringValue ?? "", params["content"]?.stringValue ?? "")
            return .object([:])
        default:
            throw Unsupported(message: "Mindora doesn't offer \(method)")
        }
    }
}

import Foundation

/// Any JSON value, for JSON-RPC params and results whose shape the router doesn't know.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let value = try? c.decode(Bool.self) { self = .bool(value) }
        else if let value = try? c.decode(Double.self) { self = .number(value) }
        else if let value = try? c.decode(String.self) { self = .string(value) }
        else if let value = try? c.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let value): try c.encode(value)
        case .number(let value): try c.encode(value)
        case .string(let value): try c.encode(value)
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        }
    }
}

/// A JSON-RPC error, as returned to the client.
public struct JSONRPCError: Error, Codable, Sendable, Equatable {
    public var code: Int
    public var message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }

    public static let parseError = JSONRPCError(code: -32_700, message: "Parse error")
    public static let invalidRequest = JSONRPCError(code: -32_600, message: "Invalid request")
    public static func methodNotFound(_ name: String) -> JSONRPCError { JSONRPCError(code: -32_601, message: "Method not found: \(name)") }
    public static func invalidParams(_ detail: String) -> JSONRPCError { JSONRPCError(code: -32_602, message: "Invalid params: \(detail)") }
    public static func internalError(_ detail: String) -> JSONRPCError { JSONRPCError(code: -32_603, message: detail) }
    public static func notAllowed(_ name: String) -> JSONRPCError {
        JSONRPCError(code: -32_001, message: "\(name) is turned off. Turn on Settings → Permissions → AI apps → Allow control from scripts to use it.")
    }
}

/// JSON-RPC 2.0 over newline-delimited JSON: one request per line in, one
/// response per line out (PLAN.md D7, the local socket the terminal UI uses).
public actor JSONRPCRouter {
    public typealias Method = @Sendable (JSONValue?) async throws -> JSONValue
    /// Sends a notification to the client before the result, such as a chunk of a streamed reply.
    /// The router adds `requestId` to its params, so the client can match it to its request.
    public typealias Notify = @Sendable (_ method: String, _ params: [String: JSONValue]) async -> Void
    public typealias StreamingMethod = @Sendable (JSONValue?, Notify) async throws -> JSONValue

    private var methods: [String: StreamingMethod] = [:]
    /// Requests Mindora sent to a peer (M4.6b: ACP's permission requests), waiting for its answer.
    private var pending: [String: CheckedContinuation<JSONValue, any Error>] = [:]

    /// The other side of a connection, for a method that talks back (M4.6b): notifications sent as
    /// they are, and requests whose answers come back as response lines.
    public struct Peer: Sendable {
        public let notify: @Sendable (_ method: String, _ params: JSONValue) async -> Void
        public let request: @Sendable (_ method: String, _ params: JSONValue) async throws -> JSONValue
    }

    /// Registers a method given the connection's `Peer`.
    public func registerPeer<Params: Decodable & Sendable, Result: Encodable & Sendable>(
        _ name: String, params: Params.Type, _ method: @escaping @Sendable (Params, Peer) async throws -> Result
    ) {
        methods[name] = { raw, notify in
            let params: Params
            do {
                params = try JSONDecoder().decode(Params.self, from: JSONEncoder().encode(raw ?? .object([:])))
            } catch {
                throw JSONRPCError.invalidParams(String(describing: error))
            }
            guard let peer = PeerSlot.current else { throw JSONRPCError.internalError("no connection to talk back on") }
            _ = notify
            return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(try await method(params, peer)))
        }
    }

    /// Sends a request on `send` and waits for its response line.
    func ask(_ method: String, _ params: JSONValue, send: @escaping @Sendable (Data) async -> Void) async throws -> JSONValue {
        let id = "mindora-\(UUID().uuidString)"
        let message = JSONValue.object(["jsonrpc": .string("2.0"), "id": .string(id), "method": .string(method), "params": params])
        guard let data = try? Self.encoder.encode(message) else { throw JSONRPCError.internalError("encoding failed") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                Task { await send(data) }
            }
        } onCancel: {
            Task {
                await self.fail(id, CancellationError())
                // The peer can close its dialog: the answer isn't wanted any more.
                let cancel = JSONValue.object(["jsonrpc": .string("2.0"), "method": .string("$/cancel_request"), "params": .object(["requestId": .string(id)])])
                if let data = try? Self.encoder.encode(cancel) { await send(data) }
            }
        }
    }

    private func fail(_ id: String, _ error: any Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    /// A response line to one of Mindora's requests: delivered to whoever waits for it.
    private func deliver(_ message: [String: JSONValue]) -> Bool {
        guard message["method"] == nil, case .string(let id)? = message["id"], let waiting = pending.removeValue(forKey: id) else { return false }
        if case .object(let error)? = message["error"] {
            waiting.resume(throwing: JSONRPCError(code: Int(error["code"]?.numberValue ?? -32_603), message: error["message"]?.stringValue ?? "error"))
        } else {
            waiting.resume(returning: message["result"] ?? .null)
        }
        return true
    }
    /// Says whether the control methods may run now; none may without one (Q5).
    private var controlAllowed: (@Sendable () async -> Bool)?

    /// Methods that act with Mindora's permissions or change what it may do (Q5, R4 1.3): typing
    /// into another app, test key taps and watching, reading a call's window, changing the routing
    /// mode, deleting slides. Any process running as you can reach the socket, so these are off
    /// unless the Developer setting allows them.
    public static let controlMethods: Set<String> = [
        "dictation.insert", "autocomplete.tabtest", "autocomplete.watch", "calls.reading", "models.setMode", "slides.delete",
        // Review fix: drawing text over another app, reading other apps' fields, showing the notch,
        // and changing speakers (which MCP allows only with changes on).
        "autocomplete.overlay", "autocomplete.probe", "shell.demo", "shell.hub", "speakers.rename", "speakers.merge",
        // MQ review fix: runs the local model and writes a draft and a Review.md line into the vault.
        "meetings.draftTemplate",
    ]

    public init() {}

    /// Lets the control methods run while `allowed` says yes.
    public func allowControl(when allowed: @escaping @Sendable () async -> Bool) {
        controlAllowed = allowed
    }

    public func register(_ name: String, _ method: @escaping Method) {
        methods[name] = { params, _ in try await method(params) }
    }

    /// Registers a method that may send notifications before its result.
    public func registerStreaming<Params: Decodable & Sendable, Result: Encodable & Sendable>(
        _ name: String, params: Params.Type, _ method: @escaping @Sendable (Params, Notify) async throws -> Result
    ) {
        methods[name] = { raw, notify in
            let params: Params
            do {
                params = try JSONDecoder().decode(Params.self, from: JSONEncoder().encode(raw ?? .object([:])))
            } catch {
                throw JSONRPCError.invalidParams(String(describing: error))
            }
            return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(try await method(params, notify)))
        }
    }

    /// Registers a method with typed params and result.
    public func register<Params: Decodable & Sendable, Result: Encodable & Sendable>(
        _ name: String, params: Params.Type, _ method: @escaping @Sendable (Params) async throws -> Result
    ) {
        methods[name] = { raw, _ in
            let params: Params
            do {
                params = try JSONDecoder().decode(Params.self, from: JSONEncoder().encode(raw ?? .object([:])))
            } catch {
                throw JSONRPCError.invalidParams(String(describing: error))
            }
            return try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(try await method(params)))
        }
    }

    /// Registers a method that takes no params.
    public func register<Result: Encodable & Sendable>(_ name: String, _ method: @escaping @Sendable () async throws -> Result) {
        register(name, params: NoParams.self) { _ in try await method() }
    }

    /// Answers one request line. Notifications (no `id`) get no answer. `send` carries
    /// any notifications a streaming method sends before its result.
    public func handle(line: Data, send: @escaping @Sendable (Data) async -> Void = { _ in }) async -> Data? {
        // A response to Mindora's own request: no reply of its own.
        if case .object(let message)? = try? JSONDecoder().decode(JSONValue.self, from: line), message["method"] == nil, message["id"] != nil,
            message["result"] != nil || message["error"] != nil
        {
            _ = deliver(message)
            return nil
        }
        guard let request = try? JSONDecoder().decode(Request.self, from: line) else {
            let isJSON = (try? JSONDecoder().decode(JSONValue.self, from: line)) != nil
            return Self.encode(Response(id: .null, result: nil, error: isJSON ? .invalidRequest : .parseError))
        }
        guard request.jsonrpc == "2.0" else {
            return Self.encode(Response(id: request.id ?? .null, result: nil, error: .invalidRequest))
        }
        let outcome: Result<JSONValue, JSONRPCError>
        if Self.controlMethods.contains(request.method), !(await controlAllowed?() ?? false) {
            outcome = .failure(.notAllowed(request.method))
        } else if let method = methods[request.method] {
            let id = request.id ?? .null
            let notify: Notify = { name, params in
                var params = params
                params["requestId"] = id
                let message = JSONValue.object(["jsonrpc": .string("2.0"), "method": .string(name), "params": .object(params)])
                if let data = try? Self.encoder.encode(message) { await send(data) }
            }
            let peer = Peer(
                notify: { name, params in
                    let message = JSONValue.object(["jsonrpc": .string("2.0"), "method": .string(name), "params": params])
                    if let data = try? Self.encoder.encode(message) { await send(data) }
                },
                request: { [weak self] name, params in
                    guard let self else { throw JSONRPCError.internalError("closing") }
                    return try await self.ask(name, params, send: send)
                })
            do {
                outcome = .success(try await PeerSlot.$current.withValue(peer) { try await method(request.params, notify) })
            } catch let error as JSONRPCError {
                outcome = .failure(error)
            } catch {
                outcome = .failure(.internalError(String(describing: error)))
            }
        } else {
            outcome = .failure(.methodNotFound(request.method))
        }
        guard let id = request.id else { return nil }
        switch outcome {
        case .success(let result): return Self.encode(Response(id: id, result: result, error: nil))
        case .failure(let error): return Self.encode(Response(id: id, result: nil, error: error))
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static func encode(_ response: Response) -> Data {
        (try? encoder.encode(response)) ?? Data(#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"encoding failed"}}"#.utf8)
    }

    private struct Request: Decodable {
        var jsonrpc: String
        var id: JSONValue?
        var method: String
        var params: JSONValue?
    }

    private struct Response: Encodable {
        var jsonrpc = "2.0"
        var id: JSONValue
        var result: JSONValue?
        var error: JSONRPCError?

        init(id: JSONValue, result: JSONValue?, error: JSONRPCError?) {
            self.id = id
            self.result = result
            self.error = error
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(jsonrpc, forKey: .jsonrpc)
            try c.encode(id, forKey: .id)
            if let error {
                try c.encode(error, forKey: .error)
            } else {
                try c.encode(result ?? .null, forKey: .result)
            }
        }

        enum CodingKeys: String, CodingKey { case jsonrpc, id, result, error }
    }

    public struct NoParams: Decodable, Sendable {}
}

/// The connection's peer, for the method handling its request.
enum PeerSlot {
    @TaskLocal static var current: JSONRPCRouter.Peer?
}

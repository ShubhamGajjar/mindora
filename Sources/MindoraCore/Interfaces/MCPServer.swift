import Foundation

/// A refusal: the tool ran but won't do what was asked, with a sentence saying why. MCP clients
/// get it as a tool result with `isError`, which the model reads, not as a protocol error.
public struct MCPToolError: Error, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// One MCP tool: what `tools/list` shows and what `tools/call` runs.
public struct MCPTool: Sendable {
    public typealias Handler = @Sendable (_ arguments: [String: JSONValue]) async throws -> String

    public var name: String
    public var description: String
    /// The JSON Schema of its arguments.
    public var inputSchema: JSONValue
    public var annotations: JSONValue?
    public var handler: Handler

    public init(name: String, description: String, inputSchema: JSONValue, annotations: JSONValue? = nil, handler: @escaping Handler) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
        self.handler = handler
    }

    var listing: JSONValue {
        var object: [String: JSONValue] = ["name": .string(name), "description": .string(description), "inputSchema": inputSchema]
        if let annotations { object["annotations"] = annotations }
        return .object(object)
    }
}

/// The MCP server side of the local socket (M1.7): `initialize`, `ping`, `tools/list` and
/// `tools/call`, answered on the same JSON-RPC connection as everything else. `mindora mcp`
/// relays an MCP client's stdio to it.
public enum MCPServer {
    /// Newest first; a client asking for another gets the newest.
    public static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    struct InitializeParams: Codable, Sendable {
        var protocolVersion: String?
    }

    struct CallParams: Codable, Sendable {
        var name: String
        var arguments: [String: JSONValue]?
    }

    /// Registers the MCP methods with `tools`, read each time so the list can depend on settings.
    public static func install(
        on router: JSONRPCRouter, version: String, instructions: String, tools: @escaping @Sendable () async -> [MCPTool]
    ) async {
        await router.register("initialize", params: InitializeParams.self) { params in
            let asked = params.protocolVersion ?? ""
            return JSONValue.object([
                "protocolVersion": .string(versions.contains(asked) ? asked : versions[0]),
                "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                "serverInfo": .object(["name": .string("mindora"), "title": .string("Mindora"), "version": .string(version)]),
                "instructions": .string(instructions),
            ])
        }
        await router.register("notifications/initialized") { _ in .null }
        await router.register("notifications/cancelled") { _ in .null }
        await router.register("ping") { JSONValue.object([:]) }
        await router.register("tools/list") {
            JSONValue.object(["tools": .array(await tools().map(\.listing))])
        }
        await router.register("tools/call", params: CallParams.self) { params in
            guard let tool = await tools().first(where: { $0.name == params.name }) else {
                throw JSONRPCError.invalidParams("Unknown tool: \(params.name)")
            }
            return await call(tool, arguments: params.arguments ?? [:])
        }
    }

    /// Runs a tool: its text, or a refusal or failure as an error result the model can read.
    public static func call(_ tool: MCPTool, arguments: [String: JSONValue]) async -> JSONValue {
        do {
            return result(try await tool.handler(arguments), isError: false)
        } catch let refusal as MCPToolError {
            return result(refusal.message, isError: true)
        } catch {
            return result("\(tool.name) failed: \(error)", isError: true)
        }
    }

    static func result(_ text: String, isError: Bool) -> JSONValue {
        .object(["content": .array([.object(["type": .string("text"), "text": .string(text)])]), "isError": .bool(isError)])
    }
}

// MARK: Reading arguments

extension Dictionary where Key == String, Value == JSONValue {
    /// A trimmed string argument; nil when missing or blank. Refuses a non-string or one over `max`.
    func string(_ key: String, max: Int = 10_000, required: Bool = false) throws -> String? {
        switch self[key] {
        case nil, .null?:
            if required { throw MCPToolError("\(key) is required.") }
            return nil
        case .string(let value)?:
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty {
                if required { throw MCPToolError("\(key) is required.") }
                return nil
            }
            guard value.count <= max else { throw MCPToolError("\(key) must be at most \(max) characters.") }
            return value
        default:
            throw MCPToolError("\(key) must be text.")
        }
    }

    /// A finite number argument, at most ±1e12 (so converting it to Int can't trap).
    func number(_ key: String) throws -> Double? {
        var number: Double?
        switch self[key] {
        case nil, .null?: return nil
        case .number(let value)?: number = value
        case .string(let text)?: number = Double(text.trimmingCharacters(in: .whitespaces))
        default: break
        }
        guard let number, number.isFinite, abs(number) <= 1e12 else { throw MCPToolError("\(key) must be a number.") }
        return number
    }

    func bool(_ key: String) -> Bool {
        if case .bool(let value)? = self[key] { return value }
        return false
    }

    func list(_ key: String, max: Int) throws -> [JSONValue]? {
        switch self[key] {
        case nil, .null?: return nil
        case .array(let items)?:
            guard items.count <= max else { throw MCPToolError("\(key) can have at most \(max) items.") }
            return items
        default: throw MCPToolError("\(key) must be a list.")
        }
    }
}

extension JSONValue {
    /// A schema property: `{"type": type, "description": …}`.
    static func property(_ type: String, _ description: String? = nil, extra: [String: JSONValue] = [:]) -> JSONValue {
        var object: [String: JSONValue] = ["type": .string(type)]
        if let description { object["description"] = .string(description) }
        return .object(object.merging(extra) { $1 })
    }

    /// An object schema with `properties` and `required`.
    static func schema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var object: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
        if !required.isEmpty { object["required"] = .array(required.map(JSONValue.string)) }
        return .object(object)
    }
}

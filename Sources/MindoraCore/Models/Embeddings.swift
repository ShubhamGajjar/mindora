import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// M4.3: embeddings for the knowledge index, from local servers only (what's embedded is your notes,
// meetings and documents).

/// A backend that turns text into vectors.
public protocol EmbeddingProvider: ModelProvider {
    func embed(_ texts: [String], model: String) async throws -> [[Float]]
}

/// What a text is embedded as: some models want documents and questions marked differently.
public enum EmbeddingUse: Sendable {
    case document
    case query
}

public enum EmbeddingModels {
    /// Local embedding models, best first, by the start of their name.
    public static let preferred = ["embeddinggemma", "qwen3-embedding", "nomic-embed-text", "mxbai-embed-large", "bge-m3", "snowflake-arctic-embed", "all-minilm"]

    /// The best embedding model in a server's list.
    public static func pick(_ available: [String]) -> String? {
        for family in preferred {
            if let model = available.first(where: { $0.lowercased().hasPrefix(family) }) { return model }
        }
        return available.first { $0.lowercased().contains("embed") }
    }

    /// The marker some models want before the text.
    public static func prefix(for model: String, _ use: EmbeddingUse) -> String {
        let name = model.lowercased()
        if name.contains("nomic-embed") { return use == .query ? "search_query: " : "search_document: " }
        if name.contains("embeddinggemma") { return use == .query ? "task: search result | query: " : "title: none | text: " }
        if name.contains("qwen3-embedding"), use == .query { return "Instruct: Given a question, find the passages that answer it\nQuery: " }
        if name.contains("mxbai-embed"), use == .query { return "Represent this sentence for searching relevant passages: " }
        return ""
    }

    /// `vector` scaled to length 1, for cosine similarity by dot product.
    public static func normalized(_ vector: [Float]) -> [Float] {
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? vector.map { $0 / length } : vector
    }
}

extension ChatClient {
    /// `/embeddings`: one vector per input, in order.
    func embeddings(model: String, inputs: [String]) async throws -> [[Float]] {
        var request = URLRequest(url: server.baseURL.appending(path: "embeddings"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: JSONValue] = ["model": .string(model), "input": .array(inputs.map(JSONValue.string))]
        keepLoadedIfAsked(&body, model: model)
        request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        let data = try await send(request)
        guard let reply = try? JSONDecoder().decode(JSONValue.self, from: data), case .array(let items)? = reply["data"] else {
            throw ChatClientError.badResponse("no embeddings in \(data.count) bytes")
        }
        // Put back in input order by their index.
        let ordered = items.enumerated().sorted { ($0.element["index"]?.numberValue ?? Double($0.offset)) < ($1.element["index"]?.numberValue ?? Double($1.offset)) }
        return try ordered.map { _, item in
            guard case .array(let numbers)? = item["embedding"] else { throw ChatClientError.badResponse("an embedding without numbers") }
            return numbers.map { Float($0.numberValue ?? 0) }
        }
    }
}

extension OpenAICompatibleProvider: EmbeddingProvider {
    public func embed(_ texts: [String], model: String) async throws -> [[Float]] {
        try await client.embeddings(model: model, inputs: texts)
    }
}

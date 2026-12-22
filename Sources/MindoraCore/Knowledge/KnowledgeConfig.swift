import Foundation

extension MindoraConfig {
    /// The knowledge index (M4.3): the `knowledge` section of `config.json`.
    ///
    /// ```json
    /// "knowledge": { "enabled": true, "embeddingModel": null }
    /// ```
    public struct Knowledge: Codable, Sendable, Equatable {
        /// Keep the index of your notes, meetings and documents up to date.
        public var enabled = true
        /// The local embedding model ("ollama/nomic-embed-text:latest"); nil picks the best one a local
        /// server has (`EmbeddingModels.preferred`).
        public var embeddingModel: ModelChoice?

        public init(enabled: Bool = true, embeddingModel: ModelChoice? = nil) {
            self.enabled = enabled
            self.embeddingModel = embeddingModel
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
            embeddingModel = try? c.decodeIfPresent(ModelChoice.self, forKey: .embeddingModel)
        }
    }
}

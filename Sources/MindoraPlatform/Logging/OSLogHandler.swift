import Logging
import os

/// Routes swift-log messages from every layer into the unified log, under the
/// subsystem `dev.mindora` with the logger's label as the category. Read them with
/// `log show --info --predicate 'subsystem == "dev.mindora"'`.
public struct OSLogHandler: LogHandler {
    public var logLevel: Logging.Logger.Level = .info
    public var metadata: Logging.Logger.Metadata = [:]
    private let logger: os.Logger

    public init(label: String) {
        logger = os.Logger(subsystem: "dev.mindora", category: label)
    }

    /// Sends all swift-log output to the unified log. Call once, at launch.
    public static func bootstrap() {
        LoggingSystem.bootstrap { label in OSLogHandler(label: label) }
    }

    public subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    /// The message is public, so logs can be read; metadata and errors are private (Q5): they carry
    /// what came from outside (a model's reply, another app's MCP output, a meeting's title), and
    /// macOS keeps the system log on disk. Put anything of yours in metadata, never in the message.
    public func log(event: LogEvent) {
        let text = event.message.description
        var details: [String] = []
        let merged = metadata.merging(event.metadata ?? [:]) { _, new in new }
        if !merged.isEmpty {
            details += merged.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        }
        if let error = event.error {
            details.append("error=\(String(describing: error))")
        }
        if details.isEmpty {
            logger.log(level: Self.osLevel(event.level), "\(text, privacy: .public)")
        } else {
            logger.log(level: Self.osLevel(event.level), "\(text, privacy: .public) \(details.joined(separator: " "), privacy: .private)")
        }
    }

    static func osLevel(_ level: Logging.Logger.Level) -> OSLogType {
        switch level {
        case .trace, .debug: .debug
        case .info: .info
        case .notice, .warning: .default
        case .error: .error
        case .critical: .fault
        }
    }
}

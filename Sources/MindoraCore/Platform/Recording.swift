import Foundation

/// The menu's own recording controls, for the meeting tools (M1.7): going through them keeps
/// the notch, the menu and the permission prompts in step. Given by the app.
public struct RecordingControl: Sendable {
    /// Starts recording now; returns the new meeting's id.
    public var start: @Sendable () async throws -> String
    public var setPaused: @Sendable (Bool) async throws -> Void
    public var stop: @Sendable () async throws -> Void

    public init(
        start: @escaping @Sendable () async throws -> String, setPaused: @escaping @Sendable (Bool) async throws -> Void,
        stop: @escaping @Sendable () async throws -> Void
    ) {
        self.start = start
        self.setPaused = setPaused
        self.stop = stop
    }
}

import Foundation

/// Reads the call app's window (M1.4): who's in the call and who's speaking. macOS reads the
/// accessibility tree; other platforms can implement it their own way.
public protocol CallAppReader: Sendable {
    /// One reading, or nil when no call window is found right now.
    func read() async -> CallReading?
    /// Undoes anything reading turned on in the call app, when the meeting ends.
    func finish() async
}

import CoreGraphics
import Foundation
import MindoraCore
import Synchronization

/// Autocomplete's keystroke triggers (M3.2): a listen-only `CGEventTap`, so it can never hold up or
/// swallow a key, reporting only each key-down's kind (typing, delete, arrows…), clicks and
/// scrolls. Which key was pressed isn't kept. Mindora's own typed keys are ignored.
public final class KeystrokeTap: KeystrokeMonitoring {
    private struct Running {
        var tap: EventTapThread
        var continuation: AsyncStream<KeystrokePulse>.Continuation
    }

    private let running = Mutex<Running?>(nil)

    public init() {}

    deinit { stop() }

    static let mask = EventTapThread.mask([.keyDown, .leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .scrollWheel])

    public func start() throws -> AsyncStream<KeystrokePulse> {
        stop()
        let (stream, continuation) = AsyncStream.makeStream(of: KeystrokePulse.self, bufferingPolicy: .bufferingNewest(64))
        // Where the left button went down, to tell a drag from a click when it comes up.
        let pressedAt = Mutex<CGPoint?>(nil)
        // Ended by macOS (Accessibility or Input Monitoring changed): the stream ends, so the
        // watcher starts a new tap.
        let thread = try EventTapThread.start(
            name: "dev.mindora.autocomplete.keys", mask: Self.mask, listenOnly: true, onEnd: { continuation.finish() }
        ) { type, event in
            if event.getIntegerValueField(.eventSourceUserData) == SyntheticKeys.marker { return false }
            let time = ProcessInfo.processInfo.systemUptime
            switch type {
            case .keyDown:
                let kind = KeystrokePulse.kind(
                    keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)), flags: event.flags.rawValue)
                var characters: String?
                if kind == .text {
                    var length = 0
                    var units = [UniChar](repeating: 0, count: 8)
                    event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
                    if length > 0 { characters = String(utf16CodeUnits: units, count: min(length, units.count)) }
                }
                continuation.yield(KeystrokePulse(kind, time: time, characters: characters))
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                // On Mindora's own overlay (the card's keys, its mark, the selection toolbar): not a
                // click in the app, so the suggestion it's about stays. Its mouse-up isn't a drag's end.
                if OverlayZones.contains(event.location) {
                    if type == .leftMouseDown { pressedAt.withLock { $0 = nil } }
                    return false
                }
                if type == .leftMouseDown { pressedAt.withLock { $0 = event.location } }
                continuation.yield(KeystrokePulse(.click, time: time))
            case .leftMouseUp:
                // The end of a drag: a reading follows, so a selection made with the mouse is seen
                // (M3.12's toolbar). Only after a drag, so a plain click isn't counted twice.
                let up = event.location
                if let down = pressedAt.withLock({ $0 }), abs(up.x - down.x) > 3 || abs(up.y - down.y) > 3 {
                    continuation.yield(KeystrokePulse(.click, time: time))
                }
            case .scrollWheel:
                continuation.yield(KeystrokePulse(.scroll, time: time))
            default:
                break
            }
            return false
        }
        running.withLock { $0 = Running(tap: thread, continuation: continuation) }
        continuation.onTermination = { [weak thread] _ in thread?.stop() }
        return stream
    }

    /// Removes the tap and ends its stream.
    public func stop() {
        let stopped = running.withLock { running -> Running? in
            defer { running = nil }
            return running
        }
        stopped?.tap.stop()
        stopped?.continuation.finish()
    }
}

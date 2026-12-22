import MindoraCore
import CoreGraphics
import Foundation

/// A piece of text to type as one key event, or a line break.
enum KeystrokeChunk: Sendable, Equatable {
    /// At most `KeystrokeChunker.maxUnits` UTF-16 units, cut only between characters.
    case text(String)
    case newline
}

/// Cuts text into key-event-sized pieces (M2.1).
enum KeystrokeChunker {
    /// Many apps read only the first 20 UTF-16 units of a key event's Unicode string.
    static let maxUnits = 20

    /// Never splits a character (a grapheme: an emoji with its skin tone, a Devanagari conjunct), so
    /// never a surrogate pair either, except a single character longer than a chunk, which is split
    /// between its scalars. Line breaks (\n, \r\n, \r, U+2028…) become `.newline`.
    static func chunks(_ text: String, maxUnits: Int = maxUnits) -> [KeystrokeChunk] {
        var chunks: [KeystrokeChunk] = []
        var current = ""
        var units = 0
        func flush() {
            if !current.isEmpty { chunks.append(.text(current)) }
            current = ""
            units = 0
        }
        for character in text {
            if character.isNewline {
                flush()
                chunks.append(.newline)
                continue
            }
            let size = character.utf16.count
            if size > maxUnits {
                flush()
                for scalar in character.unicodeScalars {
                    if units + scalar.utf16.count > maxUnits { flush() }
                    current.unicodeScalars.append(scalar)
                    units += scalar.utf16.count
                }
                flush()
                continue
            }
            if units + size > maxUnits { flush() }
            current.append(character)
            units += size
        }
        flush()
        return chunks
    }
}

/// Mindora's own key events carry this in `eventSourceUserData`, so its hotkey tap lets them by.
enum SyntheticKeys {
    static let marker: Int64 = SyntheticKeyMarker.value  // "MIND"
}

/// Presses keys for `TextInserter`: a protocol so tests never type into a real app.
protocol KeySending: Sendable {
    /// macOS lets Mindora post key events (part of Accessibility).
    var canPost: Bool { get }
    /// ⌘V.
    func pressPaste()
    /// Types `chunks` in order, pausing `pause` between them.
    func type(_ chunks: [KeystrokeChunk], pause: Duration) async
}

/// Posts real key events into the HID event stream, marked as Mindora's.
struct HIDKeySender: KeySending {
    static let vKey: CGKeyCode = 9
    static let returnKey: CGKeyCode = 36

    var canPost: Bool { CGPreflightPostEventAccess() }

    func pressPaste() {
        press(Self.vKey, flags: .maskCommand)
    }

    func type(_ chunks: [KeystrokeChunk], pause: Duration) async {
        for (index, chunk) in chunks.enumerated() {
            if index > 0 { await uninterruptibleSleep(pause) }
            switch chunk {
            case .text(let text):
                press(0, flags: [], text: text)
            case .newline:
                // ⇧Return: a new line in chat apps (Return would send) and in editors alike.
                press(Self.returnKey, flags: .maskShift)
            }
        }
    }

    static let deleteKey: CGKeyCode = 51

    /// Backspace `times` times (M3.3b's spelling fix), with a short pause every few so slower
    /// apps keep up.
    func pressBackspace(times: Int, pause: Duration) async {
        for index in 0..<max(times, 0) {
            if index > 0, index % 8 == 0 { await uninterruptibleSleep(pause) }
            press(Self.deleteKey, flags: [])
        }
    }

    /// Key down and up, with exactly `flags` (not the modifiers you may still be holding).
    private func press(_ key: CGKeyCode, flags: CGEventFlags, text: String? = nil) {
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = SyntheticKeys.marker
        let units = text.map { Array($0.utf16) } ?? []
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticKeys.marker)
            if !units.isEmpty { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
            event.post(tap: .cghidEventTap)
        }
    }
}

/// Sleeps for `duration` even when the calling task is cancelled: an app must get its time to read
/// the clipboard or catch up with keys before anything moves on.
func uninterruptibleSleep(_ duration: Duration) async {
    guard duration > .zero else { return }
    await Task { try? await Task.sleep(for: duration) }.value
}

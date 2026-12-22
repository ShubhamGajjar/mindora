import ApplicationServices
import Foundation
import MindoraCore

/// The conversation above a short text box (R5b): what a chat's earlier messages say, so a
/// suggestion can answer them. Only ever called after the deny check, for a field that isn't
/// secure, and never kept: the controller holds the last one in memory for its field.
enum ConversationReader {
    /// The most time one reading may spend on it.
    static let budget = 0.06
    /// The most elements a window walk looks at.
    static let elementLimit = 1_500

    /// The text above `element`: walked back through the page by paragraphs where the field answers
    /// text markers (web pages, Electron and other Chromium apps, WebKit), else the window's text
    /// elements above the field. Nil when there's none.
    static func read(above element: AXUIElement, field: ScreenRect?, window: AXUIElement?) -> String? {
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        if let byMarkers = byMarkers(element, deadline: deadline) { return byMarkers }
        guard let field, let window else { return nil }
        return byWindow(window, field: field, focused: element, deadline: deadline)
    }

    // MARK: Text markers

    /// Paragraphs before the field's first marker. Chrome's and WebKit's markers run through the
    /// whole page, so walking back from the field's start goes on into the messages above it.
    static func byMarkers(_ element: AXUIElement, deadline: Double) -> String? {
        guard let range = RichTextReader.markerRange(RichTextReader.parameterized(element, "AXTextMarkerRangeForUIElement", element)) else {
            return nil
        }
        let start = AXTextMarkerRangeCopyStartMarker(range)
        let walk = RichText.Walk<AXTextMarker>(
            previousStart: { RichTextReader.marker(RichTextReader.parameterized(element, "AXPreviousParagraphStartTextMarkerForTextMarker", $0)) },
            text: { RichTextReader.text(element, from: $0, to: $1) },
            expired: { ProcessInfo.processInfo.systemUptime > deadline })
        let walked = walk.units(before: start, budget: ConversationContext.limit + 400, limit: 120)
        let lines = walked.units.flatMap { $0.split(whereSeparator: \.isNewline).map(String.init) }
        return ConversationContext.cleaned(lines.map { $0.replacingOccurrences(of: String(RichText.object), with: " ") })
    }

    // MARK: Window walk

    /// Text elements wholly above the field and overlapping it sideways (a chat's message list),
    /// top to bottom. A bounded breadth-first walk; web areas are left to the marker path, and a
    /// secure field is never read.
    static func byWindow(_ window: AXUIElement, field: ScreenRect, focused: AXUIElement, deadline: Double) -> String? {
        let textRoles: Set<String> = [kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole]
        var found: [(y: Double, x: Double, text: String)] = []
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var looked = 0
        while !queue.isEmpty, looked < elementLimit, ProcessInfo.processInfo.systemUptime < deadline {
            let (node, depth) = queue.removeFirst()
            looked += 1
            let values = AccessibilityFocus.attributes(
                node, [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute])
            let role = values[0] as? String
            if role == FieldState.secureRole || values[1] as? String == FieldState.secureRole || role == "AXWebArea" { continue }
            let frame = AccessibilityContextReader.frame(position: values[4], size: values[5])
            // Below the field: nothing in it is above.
            if let frame, frame.y > field.y + field.height { continue }
            if let role, textRoles.contains(role), !CFEqual(node, focused), let frame, Self.isAbove(frame, field: field) {
                let text = (values[2] as? String) ?? (values[3] as? String) ?? ""
                if !text.isEmpty { found.append((frame.y, frame.x, text)) }
            }
            if depth < 30, let children = values[6] as? [AXUIElement] { queue += children.map { ($0, depth + 1) } }
        }
        let ordered = found.sorted { $0.y == $1.y ? $0.x < $1.x : $0.y < $1.y }
        return ConversationContext.cleaned(ordered.flatMap { $0.text.split(whereSeparator: \.isNewline).map(String.init) })
    }

    /// Wholly above the field's top and overlapping its width (with a little slack for bubbles
    /// aligned to the other side), and line-sized rather than a whole pane.
    static func isAbove(_ frame: ScreenRect, field: ScreenRect) -> Bool {
        let slack = 80.0
        return frame.y + frame.height <= field.y + 2 && frame.height > 0 && frame.height < 600
            && frame.x + frame.width > field.x - slack && frame.x < field.x + field.width + slack
    }
}

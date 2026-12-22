import AppKit
import ApplicationServices
import Foundation
import MindoraCore

/// Sending messages for the agent (M4.2b), always after you approved the exact text:
/// - WhatsApp Desktop: the chat opened by its link, its header checked by Accessibility, Send
///   pressed, and the compose box checked empty;
/// - Messages through AppleScript (the handle and text passed as arguments, never pasted into the
///   script);
/// - Mail as a `mailto:` draft in your mail app, never sent.
public struct MacMessaging: AgentMessaging {
    public init() {}

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    static let whatsAppID = "net.whatsapp.WhatsApp"

    // MARK: WhatsApp

    public func sendWhatsApp(phone: String, text: String, expected: [String]) async throws -> String {
        guard await MainActor.run(body: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.whatsAppID) }) != nil else {
            throw Failure("WhatsApp Desktop isn't installed")
        }
        var link = URLComponents()
        link.scheme = "whatsapp"
        link.host = "send"
        link.queryItems = [URLQueryItem(name: "phone", value: phone), URLQueryItem(name: "text", value: text)]
        // `+` would arrive as a space (review fix).
        link.percentEncodedQuery = link.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = link.url, await MainActor.run(body: { NSWorkspace.shared.open(url) }) else { throw Failure("WhatsApp's chat link couldn't be opened") }

        // The chat opens with the text in its box: found by its text, up to 10 seconds.
        var compose: AXUIElement?
        var pid: pid_t = 0
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(250))
            guard let app = await MainActor.run(body: { NSRunningApplication.runningApplications(withBundleIdentifier: Self.whatsAppID).first }) else { continue }
            pid = app.processIdentifier
            guard let window = AccessibilityFocus.focusedWindow(pid: pid, element: nil) else { continue }
            if let field = Self.find(in: window, limit: 4_000, where: { element, role in
                guard role == kAXTextAreaRole || role == kAXTextFieldRole else { return false }
                return (AccessibilityFocus.attribute(element, kAXValueAttribute) as? String)?.contains(text.prefix(60)) == true
            }) {
                compose = field
                break
            }
        }
        guard let compose else { throw Failure("WhatsApp didn't open the chat with the message in it, so nothing was sent") }

        // The chat's header must show the whole name or the whole number. Only the top band of the
        // conversation counts, never a text field (the message itself) or the messages below
        // (review fix: the name inside the message being sent passed the check).
        let pane = Self.ancestor(of: compose, levels: 6)
        let header = Self.headerTexts(in: pane, limit: 3_000)
        guard let matched = expected.first(where: { wanted in header.contains { Self.shows($0, wanted) } }) else {
            Self.clear(compose)
            throw Failure("the chat WhatsApp opened doesn't show \(expected.first ?? phone) at its top, so nothing was sent and the box was cleared")
        }

        // Send: its button when there is one, Return in the box otherwise.
        if let send = Self.find(in: pane, limit: 3_000, where: { element, role in
            guard role == kAXButtonRole else { return false }
            let labels = AccessibilityFocus.attributes(element, [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute]).compactMap { $0 as? String }
            return labels.contains { $0.localizedCaseInsensitiveContains("send") }
        }) {
            AXUIElementPerformAction(send, kAXPressAction as CFString)
        } else {
            AXUIElementSetAttributeValue(compose, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Self.pressReturn(pid: pid)
        }
        // Gone from the box means sent.
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(250))
            let value = AccessibilityFocus.attribute(compose, kAXValueAttribute) as? String ?? ""
            if !value.contains(text.prefix(60)) { return "Sent on WhatsApp (the chat showed \"\(matched)\")." }
        }
        throw Failure("WhatsApp may not have sent it: the message is still in the box")
    }

    /// The first element under `root` (breadth first, at most `limit`) that `test` picks.
    static func find(in root: AXUIElement, limit: Int, where test: (AXUIElement, String?) -> Bool) -> AXUIElement? {
        var queue = [root]
        var seen = 0
        while !queue.isEmpty, seen < limit {
            let node = queue.removeFirst()
            seen += 1
            let values = AccessibilityFocus.attributes(node, [kAXRoleAttribute, kAXChildrenAttribute])
            if test(node, values[0] as? String) { return node }
            queue += (values[1] as? [AXUIElement]) ?? []
        }
        return nil
    }

    /// Labels in the top band (90 points) of `root`: the chat's header. Text fields are left out.
    static func headerTexts(in root: AXUIElement, limit: Int) -> [String] {
        guard let top = frame(of: root)?.minY else { return [] }
        var found: [String] = []
        _ = find(in: root, limit: limit) { element, role in
            guard role != kAXTextAreaRole, role != kAXTextFieldRole, let box = frame(of: element), box.midY <= top + 90 else { return false }
            let values = AccessibilityFocus.attributes(element, [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute])
            found += values.compactMap { $0 as? String }.filter { !$0.isEmpty && $0.count < 200 }
            return false
        }
        return found
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        let values = AccessibilityFocus.attributes(element, [kAXPositionAttribute, kAXSizeAttribute])
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = values[0], let extent = values[1], CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
            AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// `label` shows `wanted`: all of a number's digits, or a name as whole words.
    static func shows(_ label: String, _ wanted: String) -> Bool {
        if wanted.allSatisfy(\.isNumber) {
            return label.filter(\.isNumber).contains(wanted)
        }
        let words = label.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let name = wanted.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard !name.isEmpty, words.count >= name.count else { return false }
        return (0...(words.count - name.count)).contains { Array(words[$0..<($0 + name.count)]) == name }
    }

    static func ancestor(of element: AXUIElement, levels: Int) -> AXUIElement {
        var current = element
        for _ in 0..<levels {
            guard let parent = AccessibilityFocus.element(AccessibilityFocus.attribute(current, kAXParentAttribute)),
                (AccessibilityFocus.attribute(parent, kAXRoleAttribute) as? String) != kAXWindowRole
            else { break }
            current = parent
        }
        return current
    }

    static func clear(_ field: AXUIElement) {
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
    }

    static func pressReturn(pid: pid_t) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: down)?.postToPid(pid)
        }
    }

    // MARK: Messages

    static let messagesScript = """
        on run argv
            set theHandle to item 1 of argv
            set theText to item 2 of argv
            tell application "Messages"
                try
                    set theService to first account whose service type = iMessage
                    send theText to participant theHandle of theService
                on error
                    set theService to first account whose service type = SMS
                    send theText to participant theHandle of theService
                end try
            end tell
        end run
        """

    public func sendMessage(to handle: String, text: String) async throws {
        _ = try await ProcessRunner.output("/usr/bin/osascript", ["-e", Self.messagesScript, handle, text], timeout: 30)
    }

    // MARK: Mail

    /// A `mailto:` link with everything in it.
    static func mailto(to: [String], cc: [String], subject: String, body: String) -> URL? {
        var link = URLComponents()
        link.scheme = "mailto"
        link.path = to.joined(separator: ",")
        var items: [URLQueryItem] = []
        if !cc.isEmpty { items.append(URLQueryItem(name: "cc", value: cc.joined(separator: ","))) }
        items.append(URLQueryItem(name: "subject", value: subject))
        items.append(URLQueryItem(name: "body", value: body))
        link.queryItems = items
        // `+` means a space to some mail apps; encoded so it stays a plus.
        link.percentEncodedQuery = link.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return link.url
    }

    public func draftEmail(to: [String], cc: [String], subject: String, body: String) async throws {
        guard let url = Self.mailto(to: to, cc: cc, subject: subject, body: body) else { throw Failure("the email couldn't be put together") }
        guard await MainActor.run(body: { NSWorkspace.shared.open(url) }) else { throw Failure("no mail app opened the email") }
    }
}

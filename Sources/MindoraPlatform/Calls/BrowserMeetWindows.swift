import AppKit
import ApplicationServices
import Foundation
import MindoraCore

/// Finds browser windows showing a Google Meet call (M1.5), by the address of the page each window
/// shows, read with Accessibility. Chromium browsers (Arc, Dia, Chrome…) often title their windows
/// with the app's name, not the tab's, so the title alone can't tell.
public final class BrowserMeetWindows: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.mindora.browser-windows")
    // Touched only on `queue`: browsers asked to build their page trees, to undo at the end.
    private var enhanced: [pid_t] = []

    public init() {}

    /// Windows whose visible page is on meet.google.com: the window's frame and the page's (screen
    /// points, top-left origin, as ScreenCaptureKit gives them). Only the page is captured, never
    /// the browser's sidebar, tabs or address bar.
    public func frames() async -> [CallWindowHint] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.findFrames()) }
        }
    }

    /// Turns off what reading turned on in the browsers (it can slow their window animations).
    public func finish() async {
        await withCheckedContinuation { continuation in
            queue.async {
                for pid in self.enhanced {
                    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
                }
                self.enhanced = []
                continuation.resume()
            }
        }
    }

    private func findFrames() -> [CallWindowHint] {
        guard AXIsProcessTrusted() else { return [] }
        var found: [CallWindowHint] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let bundle = app.bundleIdentifier, CallApp.from(bundleID: bundle) == .browser else { continue }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.3)
            // Chromium builds the page's tree only for an assistive app that asks. AXManualAccessibility
            // first, which changes nothing else; AXEnhancedUserInterface (it slows window animations and
            // confuses window managers) only for a browser that doesn't take it (Q4).
            let manual = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
            if !manual, !enhanced.contains(app.processIdentifier),
                AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success
            {
                enhanced.append(app.processIdentifier)
            }
            for window in (attribute(element, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
                AXUIElementSetAttributeValue(window, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                guard let page = meetPage(in: window), let frame = frame(of: window) else { continue }
                found.append(CallWindowHint(window: frame, content: self.frame(of: page)))
            }
        }
        return found
    }

    /// The page in the window that's on meet.google.com (only the visible tab's page is in the tree).
    private func meetPage(in window: AXUIElement) -> AXUIElement? {
        var queue = [window], left = 600
        let deadline = Date().addingTimeInterval(1)
        while !queue.isEmpty, left > 0, Date() < deadline {
            let element = queue.removeFirst()
            left -= 1
            if (attribute(element, kAXRoleAttribute) as? String) == "AXWebArea" {
                if let url = attribute(element, "AXURL") as? URL, Self.isMeet(url) { return element }
                if let document = attribute(element, kAXDocumentAttribute) as? String, let url = URL(string: document), Self.isMeet(url) {
                    return element
                }
                continue  // A page's own content can't hold another page's address.
            }
            queue += (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return nil
    }

    static func isMeet(_ url: URL) -> Bool {
        url.host?.lowercased() == "meet.google.com" && url.path.count > 1  // A call, not Meet's start page.
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        let window = element
        guard let position = attribute(window, kAXPositionAttribute), let size = attribute(window, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: point, size: extent)
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}

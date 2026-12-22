import AppKit
import ApplicationServices
import Foundation
import MindoraCore
import os

// Copies Microsoft Teams' call windows out of the accessibility tree, read-only, for speaker names (M1.4).
//
// Adapted from Yogurt (MIT, Copyright (c) Frigade Inc., github.com/FrigadeHQ/yogurt,
// app/native/yogurt-mac/main.swift): asking Teams to build its page's tree, finding the call window by
// its call controls, and copying the tree within a budget. See THIRD_PARTY_NOTICES.md.

/// Reads the new Teams' call window. Needs Accessibility (Settings → Permissions).
public final class TeamsCallReader: CallAppReader, @unchecked Sendable {
    public static let bundleIDs = ["com.microsoft.teams2", "com.microsoft.teams"]

    /// Accessibility calls block, sometimes for their timeout: they run here, one at a time.
    private let queue = DispatchQueue(label: "dev.mindora.teams-reader")
    // Touched only on `queue`.
    private var asked = Set<pid_t>()
    private var enhanced: [pid_t] = []
    private let log = Logger(subsystem: "dev.mindora", category: "speakers")

    /// Teams' elements time out after 0.3 s (not ~6 s): an app that stops answering, as Teams can
    /// while a call closes, mustn't hold up a reading or Stop. Set on each element this reader
    /// makes; the app sets the same default for everything at launch (Q4: setting the system-wide
    /// one here changed every Accessibility call in Mindora from the first reading on).
    public init() {}

    /// Names you may appear under in the call: your account's full name and short name.
    public static var myNames: [String] { [NSFullUserName(), NSUserName()].filter { !$0.isEmpty } }

    public func read() async -> CallReading? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readNow()) }
        }
    }

    public func finish() async {
        await withCheckedContinuation { continuation in
            queue.async {
                // AXEnhancedUserInterface can slow the app's window animations: turned back off.
                for pid in self.enhanced {
                    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
                }
                self.enhanced = []
                self.asked = []
                continuation.resume()
            }
        }
    }

    /// The titles of Teams' windows that hold a call, to capture the right one for slides.
    public func callWindowTitles() async -> [String] {
        await withCheckedContinuation { continuation in
            queue.async {
                guard AXIsProcessTrusted(),
                    let app = Self.bundleIDs.lazy.compactMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }).first
                else { return continuation.resume(returning: []) }
                let element = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(element, 0.3)
                self.askForTree(element, pid: app.processIdentifier)
                let deadline = Date().addingTimeInterval(2)
                let windows = ((self.attribute(element, kAXWindowsAttribute) as? [AXUIElement]) ?? []).prefix(8)
                continuation.resume(returning: windows.filter { self.hasCallControl($0, deadline: deadline) }.compactMap {
                    self.text(self.attribute($0, kAXTitleAttribute))
                })
            }
        }
    }

    /// The windows as copied, for fixtures and debugging.
    public func snapshot() async -> [CallWindowTree] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.callTrees()) }
        }
    }

    private func readNow() -> CallReading? {
        guard AXIsProcessTrusted() else { return nil }
        let trees = callTrees()
        guard !trees.isEmpty else { return nil }
        return TeamsReader.read(trees, myNames: Self.myNames)
    }

    private func callTrees() -> [CallWindowTree] {
        guard let app = Self.bundleIDs.lazy.compactMap({ NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }).first else {
            return []
        }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.3)
        askForTree(element, pid: app.processIdentifier)
        let windows = (attribute(element, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        // Each window is asked for its page too: the app-wide ask alone can leave Teams with no Leave button.
        for window in windows.prefix(8) {
            AXUIElementSetAttributeValue(window, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        // One deadline for the whole reading, finding the call window included: a partial reading beats a late one.
        let deadline = Date().addingTimeInterval(2)
        // Teams keeps chat and calendar in windows shaped like the call's: only one with a call control is the call.
        let calls = windows.prefix(8).filter { hasCallControl($0, deadline: deadline) }
        var budget = 4_000
        return calls.prefix(4).map { window in
            CallWindowTree(
                title: text(attribute(window, kAXTitleAttribute)),
                tree: copy(window, depth: 0, maxDepth: 40, budget: &budget, deadline: deadline))
        }
    }

    /// Chromium builds a page's tree only when an assistive app asks, the way screen readers do.
    private func askForTree(_ app: AXUIElement, pid: pid_t) {
        guard !asked.contains(pid) else { return }
        let manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let enhancedResult = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        if enhancedResult == .success { enhanced.append(pid) }
        // A busy app (Teams joining a call) can time out: it's asked again next time.
        if !(manual == .cannotComplete && enhancedResult == .cannotComplete) { asked.insert(pid) }
    }

    private static let callControls: Set<String> = ["leave", "leave call", "hang up", "end call", "mute mic", "unmute mic", "close participants pane"]

    private func isCallControl(_ element: AXUIElement) -> Bool {
        if text(attribute(element, "AXDOMIdentifier")) == "hangup-button" { return true }
        for key in [kAXDescriptionAttribute, kAXTitleAttribute] as [String] {
            guard let label = text(attribute(element, key)) else { continue }
            // A label can carry its shortcut: "Leave (⌘⇧H)".
            let plain = label.replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces).lowercased()
            if Self.callControls.contains(plain) { return true }
        }
        return false
    }

    /// Chromium's own search of a page for its buttons, in one call.
    private func searchButtons(_ element: AXUIElement) -> (AXError, [AXUIElement]) {
        let predicate: [String: Any] = [
            "AXSearchKey": "AXButtonSearchKey", "AXResultsLimit": 500, "AXDirection": "AXDirectionNext",
            "AXImmediateDescendantsOnly": false, "AXVisibleOnly": false,
        ]
        var found: AnyObject?
        let error = AXUIElementCopyParameterizedAttributeValue(element, "AXUIElementsForSearchPredicate" as CFString, predicate as CFTypeRef, &found)
        return (error, (found as? [AXUIElement]) ?? [])
    }

    /// A call window has a Leave or Mute button thousands of elements in: Chromium's search finds
    /// it in one call; a bounded walk that searches the first pages it meets is the fallback.
    private func hasCallControl(_ window: AXUIElement, deadline: Date) -> Bool {
        guard Date() < deadline else { return false }
        let (error, buttons) = searchButtons(window)
        if error == .success, buttons.contains(where: isCallControl) { return true }
        var left = 1_500, queue = [window], pages = 0
        while !queue.isEmpty && left > 0 && Date() < deadline {
            let element = queue.removeFirst()
            left -= 1
            let role = text(attribute(element, kAXRoleAttribute)) ?? ""
            if ["AXButton", "AXMenuItem", "AXCheckBox"].contains(role) && isCallControl(element) { return true }
            if role == "AXWebArea" && error != .success && pages < 2 {
                pages += 1
                if searchButtons(element).1.contains(where: isCallControl) { return true }
            }
            queue += (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return false
    }

    private static let keys = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute, kAXIdentifierAttribute,
        "AXDOMClassList", kAXChildrenAttribute, "AXDOMIdentifier",
    ] as [String]

    /// One element and what's under it, within a depth, an element budget and a deadline (a slow
    /// app can take its timeout per question; a partial reading beats none).
    private func copy(_ element: AXUIElement, depth: Int, maxDepth: Int, budget: inout Int, deadline: Date) -> CallTreeNode {
        budget -= 1
        if Date() > deadline { budget = 0 }
        var raw: CFArray?
        AXUIElementCopyMultipleAttributeValues(element, Self.keys as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        let values = (raw as? [AnyObject]) ?? []
        func value(_ index: Int) -> AnyObject? {
            guard index < values.count else { return nil }
            let found = values[index]
            if CFGetTypeID(found) == AXValueGetTypeID(), AXValueGetType(found as! AXValue) == .axError { return nil }
            return found
        }
        let role = text(value(0)) ?? ""
        var node = CallTreeNode(r: role, s: text(value(1)), d: text(value(2)), t: text(value(3)))
        // What someone types is never copied.
        if role != "AXTextField" && role != "AXTextArea" { node.v = text(value(4)) }
        node.i = text(value(5)) ?? text(value(8))
        if let classes = value(6) as? [String], !classes.isEmpty { node.c = Array(classes.prefix(20)) }
        guard depth < maxDepth, let children = value(7) as? [AXUIElement], !children.isEmpty else { return node }
        var copied: [CallTreeNode] = []
        for child in children {
            if budget <= 0 { break }
            copied.append(copy(child, depth: depth + 1, maxDepth: maxDepth, budget: &budget, deadline: deadline))
        }
        node.k = copied
        return node
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func text(_ value: AnyObject?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string.count > 300 ? String(string.prefix(300)) : string
    }
}

import CoreGraphics
import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

// Autocomplete's platform helpers (S2, M3.2) that need no permission: reading a font out of an
// attributed string's attributes, naming mail header fields, telling a caret rectangle from junk,
// and listing processes. Nothing here reads another app or arms a key tap.

@Suite struct AutocompletePlatformTests {
    @Test func readsTheFontAccessibilityGives() {
        let font = AccessibilityContextReader.parseFont(["AXFontName": "Helvetica-Bold", "AXFontFamily": "Helvetica", "AXFontSize": NSNumber(value: 13)])
        #expect(font == FieldFont(name: "Helvetica-Bold", family: "Helvetica", size: 13))
        #expect(AccessibilityContextReader.parseFont(["AXVisibleName": "Helvetica"]) == nil)
        #expect(AccessibilityContextReader.parseFont("not a dictionary") == nil)
        #expect(AccessibilityContextReader.parseFont(nil) == nil)
    }

    @Test func namesMailHeaderFieldsByTheirLabels() {
        #expect(AccessibilityContextReader.headerKind(label: "To:") == .recipient)
        #expect(AccessibilityContextReader.headerKind(label: "To recipients") == .recipient)
        #expect(AccessibilityContextReader.headerKind(label: "Cc:") == .cc)
        #expect(AccessibilityContextReader.headerKind(label: "Subject") == .subject)
        #expect(AccessibilityContextReader.headerKind(label: "Add a subject") == .subject)
        #expect(AccessibilityContextReader.headerKind(label: "Message Body") == nil)
        #expect(AccessibilityContextReader.headerKind(label: "Today") == nil)
    }

    @Test func tellsACaretFromJunk() {
        #expect(AccessibilityContextReader.usable(ScreenRect(x: 10, y: 20, width: 0, height: 16)))
        #expect(!AccessibilityContextReader.usable(ScreenRect(x: 0, y: 0, width: 0, height: 0)))
        #expect(!AccessibilityContextReader.usable(ScreenRect(x: 10, y: 20, width: 5, height: 0)))
        #expect(!AccessibilityContextReader.usable(ScreenRect(x: 10, y: 20, width: 5, height: 900)))
    }

    @Test func listsRunningProcessNames() {
        let names = RunningApps.processNames()
        #expect(!names.isEmpty)
        #expect(names.contains("launchd") || names.contains { $0.hasPrefix("swiftpm") || $0.hasPrefix("xctest") })
    }

    @Test func keyTapMasksCoverTheirEvents() {
        let mask = EventTapThread.mask([.keyDown, .keyUp])
        #expect(mask == (1 << 10 | 1 << 11))
        #expect(KeystrokeTap.mask & (1 << CGEventMask(CGEventType.keyDown.rawValue)) != 0)
        #expect(KeystrokeTap.mask & (1 << CGEventMask(CGEventType.keyUp.rawValue)) == 0)
    }
}

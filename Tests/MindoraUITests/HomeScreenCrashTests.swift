import AppKit
import MindoraCore
import SwiftUI
import Testing

@testable import MindoraUI

/// Replay Introduction crashed Mindora (2026-12-21): laying Home out again read a switch's value
/// inside a failed main-thread check. Home must lay out, and its switches read, without that.
@MainActor
@Suite struct HomeScreenCrashTests {
    @Test func homeLaysOutAgainAndAgain() {
        let window = MainWindowModel(store: PreviewModels.store())
        let host = NSHostingView(rootView: HomeScreen(window: window, services: nil).frame(width: 1000, height: 700))
        let frame = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        frame.contentView = host
        for size in [NSSize(width: 1000, height: 700), NSSize(width: 700, height: 500), NSSize(width: 1200, height: 800)] {
            frame.setContentSize(size)
            host.needsUpdateConstraints = true
            host.updateConstraintsForSubtreeIfNeeded()
            host.layoutSubtreeIfNeeded()
            _ = host.fittingSize
        }
        #expect(host.fittingSize.width >= 0)
    }
}

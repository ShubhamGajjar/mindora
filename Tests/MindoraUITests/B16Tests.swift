import AppKit
import Foundation
import MindoraCore
import MindoraObjC
import Testing

@testable import MindoraUI

/// B16: the menu bar, Welcome and alerts.
@MainActor
@Suite struct B16Tests {
    @Test func alertIconsAreDrawn() {
        let problem = MarkIcon.nsImage(.error)
        let idle = MarkIcon.nsImage(.idle)
        #expect(problem.size.width > 0 && problem.size.height > 0)
        #expect(problem !== idle)
        // Drawn once per state and appearance.
        #expect(MarkIcon.nsImage(.error) === problem)
    }

    @Test func theProblemMarkIsAmberAndStill() {
        let look = MarkLook(state: .error, time: 0, level: 0, reduceMotion: true)
        #expect(look.amber == 1)
        #expect(look.shake == 0)
    }

    @Test func thePauseItemHasNoTimeWhenNotPaused() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-b16-\(UUID().uuidString)")
        let config = try ConfigStore(url: folder.appending(path: "config.json"))
        let model = MenuBarModel(config: config, autocomplete: nil)
        let menu = MenuBarMenu(
            window: MainWindowModel(store: PreviewModels.store()), menu: model,
            engine: EngineStatusModel(client: EngineClient(transport: UnavailableEngineTransport(reason: "test"))))
        #expect(menu.pauseTitle == "Pause Autocomplete Everywhere")
        #expect(model.pauseEnds == nil)
    }
}

/// Replay Introduction crashed Mindora (2026-12-21): AVFAudio raised an Objective-C exception in
/// the intro's sound, which Swift can't catch. The catcher returns it instead.
@Suite struct ObjCExceptionTests {
    @Test func anExceptionIsCaughtNotRaised() {
        let caught = MindoraCatchException { NSException(name: .internalInconsistencyException, reason: "test", userInfo: nil).raise() }
        #expect(caught?.reason == "test")
        #expect(MindoraCatchException {} == nil)
    }
}

/// The notch opens on the Shelf only for a real drag of files (2026-12-21: moving a window past
/// the top of the screen opened it).
@Suite struct NotchDragTests {
    @Test func movingAWindowIsNotAFileDrag() {
        // The button is held, but the drag pasteboard didn't change.
        #expect(!NotchController.isFileDrag(buttonHeld: true, pasteboardChanged: false, hasFiles: true))
        // Text being dragged changes it, without files.
        #expect(!NotchController.isFileDrag(buttonHeld: true, pasteboardChanged: true, hasFiles: false))
        #expect(NotchController.isFileDrag(buttonHeld: true, pasteboardChanged: true, hasFiles: true))
        #expect(!NotchController.isFileDrag(buttonHeld: false, pasteboardChanged: true, hasFiles: true))
    }

    @Test func anOpenHubStaysOpenWhileSomethingIsDraggedOutOfIt() {
        // A file dragged out of the shelf: pressed in the hub, still held, the drag pasteboard changed.
        #expect(NotchController.keepsOpenForDrag(buttonHeld: true, pasteboardChanged: true, startedInHub: true))
        // Let go: it closes as usual.
        #expect(!NotchController.keepsOpenForDrag(buttonHeld: false, pasteboardChanged: true, startedInHub: true))
        // Holding the button without a drag (moving a window) doesn't keep it open.
        #expect(!NotchController.keepsOpenForDrag(buttonHeld: true, pasteboardChanged: false, startedInHub: true))
        // A drag from Finder that only passes over the notch doesn't either.
        #expect(!NotchController.keepsOpenForDrag(buttonHeld: true, pasteboardChanged: true, startedInHub: false))
    }
}

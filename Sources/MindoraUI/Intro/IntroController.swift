import AppKit
import MindoraCore
import Observation
import SwiftUI
import Synchronization

/// Plays the first-launch intro (REL1) over every screen: black windows above everything, the
/// story on the main screen (the one with the notch), its sound, Skip (the button, Esc, Space or
/// Return), and at the end the black draining into the notch before `onFinish`.
@MainActor
public final class IntroController {
    public static let shared = IntroController()

    /// Set once the intro has played on this Mac, so first launch plays it only once.
    public static let playedKey = "introPlayed"

    /// Whether the intro should play now: a fresh install that hasn't seen it.
    public static func shouldPlay(firstRun: Bool, defaults: UserDefaults = .standard) -> Bool {
        firstRun && !defaults.bool(forKey: playedKey)
    }

    public private(set) var isPlaying = false
    private var windows: [IntroWindow] = []
    private let clock = IntroClock()
    private var sound: IntroSound?
    private var ticker: Task<Void, Never>?
    private var onFinish: (() -> Void)?
    private var handoffSounded = false

    private init() {}

    /// Plays the intro, then calls `onFinish`. `sound` false plays it silently (a replay while
    /// recording, so the meeting never hears it).
    public func play(sound wantsSound: Bool = true, onFinish: @escaping () -> Void = {}) {
        guard !isPlaying else { return }
        isPlaying = true
        self.onFinish = onFinish
        handoffSounded = false
        // From the start, even after a Skip last time (review fix: the jump stayed on the clock).
        clock.start = .distantFuture
        clock.offset = 0
        UserDefaults.standard.set(true, forKey: Self.playedKey)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        Task { @MainActor in
            // The sound is a fifth of a second's work: rendered off the main thread, with a limit, so
            // a slow Mac starts the pictures without it rather than waiting.
            if wantsSound {
                let rendered = await Self.renderSound(within: .seconds(1.5))
                sound = rendered.flatMap(IntroSound.init)
            }
            show(reduceMotion: reduceMotion)
            sound?.start()
            clock.start = .now
            tick()
        }
    }

    /// Jumps to the handoff, which still plays so the story ends at the notch.
    func skip() {
        guard isPlaying else { return }
        let now = clock.time(at: .now)
        guard now < IntroTimeline.handoffStart else { return }
        clock.offset += IntroTimeline.handoffStart - now
        soundHandoff(skipped: true)
    }

    /// The rendered sound, or nil once `limit` passes, whichever is first: the render isn't waited
    /// for past the limit (review fix: a task group waited for it anyway).
    private nonisolated static func renderSound(within limit: Duration) async -> IntroSound.Rendered? {
        await withCheckedContinuation { (continuation: CheckedContinuation<IntroSound.Rendered?, Never>) in
            let answered = Mutex(false)
            let answer: @Sendable (IntroSound.Rendered?) -> Void = { rendered in
                let first = answered.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: rendered) }
            }
            Task.detached(priority: .userInitiated) { answer(IntroSound.render()) }
            Task.detached {
                try? await Task.sleep(for: limit)
                answer(nil)
            }
        }
    }

    // MARK: Windows

    private func show(reduceMotion: Bool) {
        let screens = NSScreen.screens
        // The story plays on the screen with the camera notch, else the one with the menu bar.
        let main = screens.first { $0.safeAreaInsets.top > 0 } ?? screens.first
        for screen in screens {
            let window = IntroWindow(screen: screen, controller: self)
            let isMain = screen == main
            let notch = Self.notchRect(on: screen)
            window.contentView = NSHostingView(rootView: IntroStage(clock: clock, size: screen.frame.size, notch: notch, isMain: isMain, reduceMotion: reduceMotion) { [weak self] in
                self?.skip()
            })
            window.orderFrontRegardless()
            if isMain { window.makeKey() }
            windows.append(window)
        }
        // Takes the keyboard for Esc and Space, and hides the pointer until it moves.
        NSApplication.shared.activate()
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    /// The notch in the window's coordinates (top left origin): the camera housing, or where the
    /// drawn notch sits on a screen without one.
    static func notchRect(on screen: NSScreen) -> CGRect {
        let frame = ShellRect(x: screen.frame.minX, y: screen.frame.minY, width: screen.frame.width, height: screen.frame.height)
        let menuBar = max(screen.frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
        let (rect, _) = ShellGeometry.notch(
            screen: frame, leftAreaWidth: screen.auxiliaryTopLeftArea.map { Double($0.width) },
            rightAreaWidth: screen.auxiliaryTopRightArea.map { Double($0.width) }, topInset: screen.safeAreaInsets.top, menuBarHeight: menuBar)
        return CGRect(x: rect.x - frame.x, y: frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Watches the clock (a few times a second; the view itself redraws at the display's rate) for
    /// the handoff's sound and the end.
    private func tick() {
        ticker?.cancel()
        ticker = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let now = self.clock.time(at: .now)
                if now >= IntroTimeline.handoffStart { self.soundHandoff(skipped: false) }
                if now >= IntroTimeline.duration {
                    self.end()
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func soundHandoff(skipped: Bool) {
        guard !handoffSounded else { return }
        handoffSounded = true
        sound?.playHandoff(skipped: skipped)
    }

    private func end() {
        ticker?.cancel()
        ticker = nil
        for window in windows {
            window.orderOut(nil)
            window.contentView = nil
        }
        windows = []
        sound?.finish()
        sound = nil
        isPlaying = false
        let finish = onFinish
        onFinish = nil
        finish?()
    }
}

/// When the intro started, and how far Skip moved it on.
@MainActor @Observable
final class IntroClock {
    var start = Date.distantFuture
    var offset: Double = 0

    func time(at date: Date) -> Double {
        max(0, date.timeIntervalSince(start)) + offset
    }
}

/// The intro's view on one screen, redrawn at the display's rate while it plays.
private struct IntroStage: View {
    let clock: IntroClock
    let size: CGSize
    let notch: CGRect
    let isMain: Bool
    let reduceMotion: Bool
    let skip: () -> Void

    var body: some View {
        TimelineView(.animation) { context in
            IntroView(time: clock.time(at: context.date), size: size, notch: notch, isMain: isMain, reduceMotion: reduceMotion, skip: skip)
        }
    }
}

/// A borderless window over a whole screen, above the menu bar and the Dock, that takes the
/// keyboard for Skip.
final class IntroWindow: NSWindow {
    private weak var controller: IntroController?

    init(screen: NSScreen, controller: IntroController) {
        self.controller = controller
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // Yours only, like every Mindora overlay: a replay during a shared call isn't seen (review fix).
        sharingType = .none
    }

    override var canBecomeKey: Bool { true }

    /// Esc, Space or Return skips.
    override func keyDown(with event: NSEvent) {
        if [53, 49, 36, 76].contains(event.keyCode) {
            controller?.skip()
        } else {
            super.keyDown(with: event)
        }
    }
}

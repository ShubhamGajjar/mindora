import Foundation
import Testing

import MindoraCore
@testable import MindoraPlatform

/// The visualizer's tap (N1 fix, 2026-12-20): which processes play an app's sound. Only the
/// matching runs here; the tap itself needs system audio recording, which tests don't have.
struct PlaybackLevelTapTests {
    @Test func theAppAndItsHelpersPlayItsSound() {
        #expect(PlaybackLevelTap.plays("com.spotify.client", bundleID: "com.spotify.client"))
        #expect(PlaybackLevelTap.plays("com.spotify.client", bundleID: "com.spotify.client.helper"))
        #expect(PlaybackLevelTap.plays("com.google.Chrome", bundleID: "com.google.Chrome.helper.renderer"))
        // Bundle IDs aren't case-sensitive: Arc's helpers are lower case.
        #expect(PlaybackLevelTap.plays("company.thebrowser.Browser", bundleID: "company.thebrowser.browser.helper"))
    }

    @Test func otherAppsDont() {
        #expect(!PlaybackLevelTap.plays("com.spotify.client", bundleID: "com.spotify.clientx"))
        #expect(!PlaybackLevelTap.plays("com.spotify.client", bundleID: "com.microsoft.teams2"))
        #expect(!PlaybackLevelTap.plays("com.spotify.client", bundleID: nil))
        #expect(!PlaybackLevelTap.plays("", bundleID: "com.spotify.client"))
    }

    /// WebKit's GPU process belongs to every app with a web view, under one bundle ID, so Safari's
    /// sound can't be told from Mail's (review): it isn't tapped.
    @Test func webKitsSharedProcessIsNeverTapped() {
        #expect(!PlaybackLevelTap.plays("com.apple.Safari", bundleID: "com.apple.WebKit.GPU"))
        #expect(!PlaybackLevelTap.plays("com.google.Chrome", bundleID: "com.apple.WebKit.GPU"))
        // Nor Safari's own process, which plays nothing: a tap there would hear only silence.
        #expect(!PlaybackLevelTap.plays("com.apple.Safari", bundleID: "com.apple.Safari"))
        #expect(!PlaybackLevelTap.plays("com.apple.SafariTechnologyPreview", bundleID: "com.apple.SafariTechnologyPreview"))
    }

    @Test func outputLatencyIsSensible() {
        let latency = PlaybackLevelTap.outputLatency()
        #expect(latency >= 0 && latency < 1)
    }
}

/// The note that system audio recording worked counts only for the code signature it was made
/// under, as macOS's grant does (review, N1 fix): the notch hub must never tap on a stale note.
struct SystemAudioNoteTests {
    @Test func theNoteCountsOnlyForItsSignature() {
        let mine = #"identifier "dev.shubhamgajjar.Mindora" and certificate leaf = H"aa""#
        #expect(PermissionCenter.systemAudioState(saved: mine, signature: mine) == (.granted, false))
        #expect(PermissionCenter.systemAudioState(saved: "identifier other", signature: mine) == (.unknown, false))
        #expect(PermissionCenter.systemAudioState(saved: nil, signature: mine) == (.unknown, false))
    }

    @Test func anOldNoteIsKeptAndRewritten() {
        #expect(PermissionCenter.systemAudioState(saved: true, signature: "x") == (.granted, true))
        #expect(PermissionCenter.systemAudioState(saved: false, signature: "x") == (.unknown, false))
    }

    @Test func thisBuildHasASignature() {
        #expect(!PermissionCenter.signature.isEmpty)
    }

    /// macOS's own answer is reachable without asking (what it says depends on the test runner).
    @Test func macOSCanBeAskedWithoutAPrompt() {
        #expect(PermissionCenter.systemAudioPreflight() != nil)
    }
}

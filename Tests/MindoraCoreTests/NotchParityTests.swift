import Foundation
import Testing
@testable import MindoraCore

/// N1: the MediaRemote adapter's stream, swipes on the notch, and the notch features' settings.
struct MediaRemoteStateTests {
    private func line(_ json: String) -> Data { Data(json.utf8) }

    @Test func aFullPayloadThenADiffMerge() {
        var state = MediaRemoteState()
        let changed1 = state.apply(line: line(#"{"type":"data","diff":false,"payload":{"bundleIdentifier":"com.google.Chrome.helper","parentApplicationBundleIdentifier":"company.thebrowser.dia","title":"Song","artist":"Band","playing":true,"durationMicros":200000000,"elapsedTimeMicros":10000000,"timestampEpochMicros":1000000000000000,"playbackRate":1}}"#))
        #expect(changed1)
        let first = state.nowPlaying(at: Date(timeIntervalSince1970: 1_000_000_000 + 5))
        #expect(first?.title == "Song")
        #expect(first?.app == "company.thebrowser.dia", "a browser tab is named after its browser")
        #expect(first?.position == 15, "10 s at the timestamp, 5 s since, at rate 1")
        #expect(first?.duration == 200)
        #expect(first?.isPlaying == true)
        // A diff changes one key and removes another.
        let changed2 = state.apply(line: line(#"{"type":"data","diff":true,"payload":{"playing":false,"artist":null}}"#))
        #expect(changed2)
        let paused = state.nowPlaying(at: Date(timeIntervalSince1970: 1_000_000_000 + 50))
        #expect(paused?.isPlaying == false)
        #expect(paused?.artist == nil)
        #expect(paused?.position == 10, "paused: the position stays where it was")
        #expect(paused?.title == "Song")
    }

    @Test func anEmptyFullPayloadMeansNothingPlays() {
        var state = MediaRemoteState()
        state.apply(line: line(#"{"type":"data","diff":false,"payload":{"bundleIdentifier":"a","title":"T","playing":true}}"#))
        #expect(state.nowPlaying() != nil)
        state.apply(line: line(#"{"type":"data","diff":false,"payload":{}}"#))
        #expect(state.nowPlaying() == nil)
    }

    @Test func otherLinesAreIgnored() {
        var state = MediaRemoteState()
        let changed3 = state.apply(line: line("not json"))
        #expect(!changed3)
        let changed4 = state.apply(line: line(#"{"type":"error","payload":{}}"#))
        #expect(!changed4)
        let changed5 = state.apply(line: line(#"{"type":"data","diff":true,"payload":{}}"#))
        #expect(!changed5, "an empty diff changes nothing")
    }

    @Test func thePositionNeverPassesTheEnd() {
        var state = MediaRemoteState()
        state.apply(line: line(#"{"type":"data","diff":false,"payload":{"bundleIdentifier":"a","title":"T","playing":true,"durationMicros":60000000,"elapsedTimeMicros":55000000,"timestampEpochMicros":0}}"#))
        #expect(state.nowPlaying(at: Date(timeIntervalSince1970: 100))?.position == 60)
    }

    @Test func anEndlessStreamHasNoDuration() {
        var state = MediaRemoteState()
        state.apply(line: line(#"{"type":"data","diff":false,"payload":{"bundleIdentifier":"a","title":"Live","playing":true,"durationMicros":0}}"#))
        #expect(state.nowPlaying()?.duration == nil)
        #expect(state.nowPlaying()?.progress == nil)
    }

    @Test func commandIDs() {
        #expect(MediaRemoteState.commandID(.playPause) == 2)
        #expect(MediaRemoteState.commandID(.next) == 4)
        #expect(MediaRemoteState.commandID(.previous) == 5)
    }

    @Test func aPlayerTitleWinsOverTheBundleID() {
        var track = NowPlaying(app: "company.thebrowser.dia", title: "T", isPlaying: true)
        #expect(track.appName == "company.thebrowser.dia")
        track.appTitle = "Dia"
        #expect(track.appName == "Dia")
    }
}

struct NotchSwipeTests {
    @Test func naturalScrollingFollowsTheFingers() {
        var swipe = NotchSwipe()
        #expect(swipe.add(deltaX: 0, deltaY: 20, inverted: true, began: true) == nil)
        #expect(swipe.add(deltaX: 2, deltaY: 20, inverted: true, began: false) == .down)
        #expect(swipe.add(deltaX: 0, deltaY: 40, inverted: true, began: false) == nil, "once per gesture")
    }

    @Test func withoutNaturalScrollingTheDeltasAreReversed() {
        var swipe = NotchSwipe()
        #expect(swipe.add(deltaX: 0, deltaY: 50, inverted: false, began: true) == .up)
    }

    @Test func sideways() {
        var swipe = NotchSwipe()
        #expect(swipe.add(deltaX: -45, deltaY: 3, inverted: true, began: true) == .left)
        #expect(swipe.add(deltaX: 45, deltaY: 0, inverted: true, began: true) == .right, "a new gesture starts afresh")
    }

    @Test func aDiagonalWaitsForALeadingAxis() {
        var swipe = NotchSwipe()
        #expect(swipe.add(deltaX: 40, deltaY: 40, inverted: true, began: true) == nil)
        #expect(swipe.add(deltaX: 0, deltaY: 40, inverted: true, began: false) == .down)
    }
}

struct NotchFeatureSettingsTests {
    @Test func defaults() throws {
        let shell = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data("{}".utf8))
        #expect(shell.nowPlayingAnyApp)
        #expect(shell.visualizer)
        #expect(!shell.battery, "off by default (the user's ask)")
        #expect(!shell.systemHUD)
        #expect(!shell.gestures)
    }

    @Test func aBadValueFallsBackToTheDefault() throws {
        let shell = try JSONDecoder().decode(MindoraConfig.Shell.self, from: Data(#"{"battery": "yes", "gestures": true}"#.utf8))
        #expect(!shell.battery)
        #expect(shell.gestures)
    }

    @Test func eachFeatureReadsAndWritesItsKey() {
        var shell = MindoraConfig.Shell()
        for feature in NotchFeature.allCases {
            let before = feature.isOn(in: shell)
            feature.set(!before, in: &shell)
            #expect(feature.isOn(in: shell) == !before)
            for other in NotchFeature.allCases where other != feature {
                #expect(other.isOn(in: shell) == other.isOn(in: MindoraConfig.Shell()), "only its own key changes")
            }
            feature.set(before, in: &shell)
        }
        #expect(shell == MindoraConfig.Shell())
    }
}

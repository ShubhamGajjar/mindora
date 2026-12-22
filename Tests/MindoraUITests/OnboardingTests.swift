import Foundation
import MindoraCore
import Testing

@testable import MindoraUI

// UI7: first run asks only for what the chosen features need, and never shows on an install
// that already has meetings.

@MainActor
@Suite struct OnboardingTests {
    @Test func onlyThePermissionsTheFeaturesNeed() {
        let all = OnboardingView.permissions(meetings: true, dictation: true, autocomplete: true).map(\.kind)
        #expect(all == [.microphone, .accessibility, .inputMonitoring])
        let meetingsOnly = OnboardingView.permissions(meetings: true, dictation: false, autocomplete: false)
        #expect(meetingsOnly.map(\.kind) == [.microphone, .accessibility])
        #expect(meetingsOnly.first?.why == "Meetings hear you")
        #expect(OnboardingView.permissions(meetings: false, dictation: false, autocomplete: false).isEmpty)
        #expect(OnboardingView.permissions(meetings: false, dictation: false, autocomplete: true).map(\.kind) == [.accessibility, .inputMonitoring])
    }

    @Test func anInstallWithMeetingsSkipsFirstRun() throws {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: OnboardingView.doneKey)
        defer { if let saved { defaults.set(saved, forKey: OnboardingView.doneKey) } else { defaults.removeObject(forKey: OnboardingView.doneKey) } }
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-onboarding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defaults.removeObject(forKey: OnboardingView.doneKey)
        #expect(OnboardingView.isFirstRun(meetingsFolder: folder))
        try FileManager.default.createDirectory(at: folder.appending(path: "mtg_1"), withIntermediateDirectories: true)
        #expect(!OnboardingView.isFirstRun(meetingsFolder: folder))
        #expect(defaults.bool(forKey: OnboardingView.doneKey))  // Remembered.
        // Set up before (a settings file), even with nothing recorded: no first run (review fix).
        defaults.removeObject(forKey: OnboardingView.doneKey)
        try FileManager.default.removeItem(at: folder.appending(path: "mtg_1"))
        #expect(!OnboardingView.isFirstRun(meetingsFolder: folder, setUpBefore: true))
    }
}

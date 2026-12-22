import Foundation
import MindoraCore
import Testing

@testable import MindoraUI

/// U1: Settings › General › Updates.
@MainActor
@Suite struct UpdatesModelTests {
    final class FakeUpdater: UpdaterControl {
        var isConfigured = true
        var automaticallyChecks = true
        var automaticallyInstalls = true
        var canCheck = true
        var lastChecked: Date?
        var waitingUpdate: String?
        var onChange: (@MainActor () -> Void)?
        var checks = 0
        func checkForUpdates() { checks += 1 }
    }

    private func defaults() -> UserDefaults {
        let name = "mindora-updates-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func betaStartsOnForABetaBuildAndOffForStable() {
        let beta = MindoraVersion(major: 1, minor: 5, patch: 0, channel: .beta, prerelease: 1)
        #expect(UpdatesModel(control: FakeUpdater(), installed: beta, defaults: defaults()).includeBeta)
        let stable = MindoraVersion(major: 1, minor: 6, patch: 0)
        #expect(!UpdatesModel(control: FakeUpdater(), installed: stable, defaults: defaults()).includeBeta)
    }

    @Test func yourChoiceIsKeptAndReadByTheUpdater() {
        let store = defaults()
        let model = UpdatesModel(control: FakeUpdater(), installed: MindoraVersion(major: 1, minor: 5, patch: 0, channel: .beta, prerelease: 1), defaults: store)
        model.setIncludeBeta(false)
        #expect(UpdatesModel.includeBeta(defaults: store, installed: .beta) == false)
        #expect(model.betaFootnote.contains("next one newer than this beta"))
    }

    @Test func switchesReachTheUpdater() {
        let fake = FakeUpdater()
        let model = UpdatesModel(control: fake, installed: nil, defaults: defaults())
        model.setAutomaticallyInstalls(false)
        #expect(!fake.automaticallyInstalls)
        model.checkForUpdates()
        #expect(fake.checks == 1)
    }

    @Test func notSetUpSaysSoAndNeverChecks() {
        let fake = FakeUpdater()
        fake.isConfigured = false
        let model = UpdatesModel(control: fake, installed: nil, defaults: defaults())
        #expect(model.statusLine == "Updates aren't set up in this build.")
        #expect(!model.canCheck)
        model.checkForUpdates()
        #expect(fake.checks == 0)
    }

    @Test func theDefaultIsKeptForLaterUpdates() {
        let store = defaults()
        _ = UpdatesModel(control: FakeUpdater(), installed: MindoraVersion(major: 1, minor: 5, patch: 0, channel: .beta, prerelease: 1), defaults: store)
        // Updated to a stable build: the tester never turned betas off, so they stay on.
        #expect(UpdatesModel.includeBeta(defaults: store, installed: .stable))
    }

    @Test func theUpdaterTellsTheModelWhenItChanges() {
        let fake = FakeUpdater()
        let model = UpdatesModel(control: fake, installed: nil, defaults: defaults())
        fake.canCheck = false
        fake.waitingUpdate = "1.6.0"
        fake.onChange?()
        #expect(!model.canCheck)
        #expect(model.statusLine == "Mindora 1.6.0 is ready to install.")
    }
}

/// Settings › Acknowledgments: every component built into the app, with a licence and a link.
@MainActor
@Suite struct AcknowledgmentsTests {
    @Test func everyComponentHasALicenceAndALink() {
        #expect(Acknowledgment.all.count >= 8)
        for item in Acknowledgment.all {
            #expect(!item.licence.isEmpty)
            #expect(URL(string: item.url)?.scheme == "https")
        }
        #expect(Set(Acknowledgment.all.map(\.name)).count == Acknowledgment.all.count)
    }

    @Test func mindorasOwnNoticeSaysGPLAndNoWarranty() {
        #expect(MindoraLicence.notice.contains("version 3 or later"))
        #expect(MindoraLicence.notice.contains("no warranty"))
    }
}

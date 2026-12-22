import Testing

@testable import MindoraCore

/// U1: which updates a build takes.
@Suite struct UpdateChannelsTests {
    @Test func stableTakesOnlyStableUnlessBetaIsOn() {
        #expect(UpdateChannels.allowed(installed: .stable, includeBeta: false).isEmpty)
        #expect(UpdateChannels.allowed(installed: .stable, includeBeta: true) == ["beta"])
        #expect(!UpdateChannels.includesBetaByDefault(installed: .stable))
    }

    @Test func betaWithBetaOffWaitsForStable() {
        #expect(UpdateChannels.allowed(installed: .beta, includeBeta: false).isEmpty)
        #expect(UpdateChannels.allowed(installed: .beta, includeBeta: true) == ["beta"])
        #expect(UpdateChannels.includesBetaByDefault(installed: .beta))
        #expect(UpdateChannels.includesBetaByDefault(installed: .rc))
    }

    @Test func alphaAlsoTakesAlphas() {
        #expect(UpdateChannels.allowed(installed: .alpha, includeBeta: true) == ["alpha", "beta"])
    }

    @Test func releasesArePublishedOnTheirChannel() {
        #expect(UpdateChannels.feedChannel(for: MindoraVersion(major: 1, minor: 6, patch: 0)) == nil)
        #expect(UpdateChannels.feedChannel(for: MindoraVersion(major: 1, minor: 6, patch: 0, channel: .rc, prerelease: 1)) == "beta")
        #expect(UpdateChannels.feedChannel(for: MindoraVersion(major: 1, minor: 6, patch: 0, channel: .alpha, prerelease: 2)) == "alpha")
    }
}

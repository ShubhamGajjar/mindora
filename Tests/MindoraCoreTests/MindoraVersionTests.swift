import Foundation
import MindoraCore
import Testing

/// The version and channel rules (docs/RELEASES.md).
struct MindoraVersionTests {
    @Test func theBundlesPartsMakeOneVersion() throws {
        let beta = try #require(MindoraVersion.bundle([
            "CFBundleShortVersionString": "1.5.0", "MindoraChannel": "beta", "MindoraPrerelease": "1", "CFBundleVersion": "3",
        ]))
        #expect(beta.semver == "1.5.0-beta.1")
        #expect(beta.displayName == "1.5.0 Beta 1")
        #expect(beta.displayNameWithBuild == "1.5.0 Beta 1 (3)")
        #expect(beta.diskImageName == "Mindora-1.5.0-beta.1.dmg")
        // No channel key (an older build): stable, no pre-release number.
        let stable = try #require(MindoraVersion.bundle(["CFBundleShortVersionString": "2.0", "CFBundleVersion": "2"]))
        #expect(stable.semver == "2.0.0")
        #expect(stable.displayName == "2.0.0")
        #expect(stable.prerelease == nil)
        #expect(MindoraVersion.bundle([:]) == nil)
        #expect(MindoraVersion(marketing: "1.x", channel: nil, prerelease: nil, build: nil) == nil)
        #expect(MindoraVersion(marketing: "1.5.0", channel: "rc", prerelease: "2", build: nil)?.displayName == "1.5.0 Release Candidate 2")
    }

    @Test func semverStringsReadBack() throws {
        for text in ["1.5.0", "1.5.0-alpha.3", "1.5.0-beta.1", "1.5.0-rc.2", "10.0.12"] {
            #expect(MindoraVersion(text)?.semver == text)
        }
        #expect(MindoraVersion("1.5.0-beta")?.semver == "1.5.0-beta.1")
        #expect(MindoraVersion("1.5.0-gamma.1") == nil)
        #expect(MindoraVersion("1.5.0-stable.1") == nil)
        #expect(MindoraVersion("") == nil)
    }

    @Test func precedenceFollowsSemVer() throws {
        let ordered = ["1.4.9", "1.5.0-alpha.1", "1.5.0-alpha.2", "1.5.0-beta.1", "1.5.0-beta.2", "1.5.0-rc.1", "1.5.0", "1.5.1", "1.6.0-beta.1", "2.0.0"]
            .compactMap(MindoraVersion.init)
        #expect(ordered.count == 10)
        #expect(ordered == ordered.sorted())
        for (earlier, later) in zip(ordered, ordered.dropFirst()) { #expect(earlier < later) }
        // The build number doesn't change which is newer.
        #expect(MindoraVersion(major: 1, minor: 5, patch: 0, channel: .beta, prerelease: 1, build: 3)
            == MindoraVersion(major: 1, minor: 5, patch: 0, channel: .beta, prerelease: 1, build: 9))
    }

    @Test func aChannelGetsItsOwnAndMoreFinishedUpdates() throws {
        let beta = try #require(MindoraVersion("1.5.0-beta.1"))
        let stable = try #require(MindoraVersion("1.5.0"))
        #expect(beta.accepts(update: try #require(MindoraVersion("1.5.0-beta.2"))))
        #expect(beta.accepts(update: try #require(MindoraVersion("1.5.0-rc.1"))))
        #expect(beta.accepts(update: stable))
        #expect(!beta.accepts(update: try #require(MindoraVersion("1.6.0-alpha.1"))))
        #expect(!stable.accepts(update: try #require(MindoraVersion("1.5.1-beta.1"))))
        #expect(stable.accepts(update: try #require(MindoraVersion("1.5.1"))))
        #expect(!stable.accepts(update: try #require(MindoraVersion("1.4.0"))))
    }
}

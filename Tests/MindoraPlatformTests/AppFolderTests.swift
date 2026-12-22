import Foundation
import Testing
@testable import MindoraPlatform

/// A1 review: the agent opens apps only from an Applications folder, as opening one doesn't ask.
@Suite struct AppFolderTests {
    @Test func onlyAppsInApplicationFolders() {
        #expect(MacSystemServices.inApplicationFolder(URL(filePath: "/Applications/Spotify.app")))
        #expect(MacSystemServices.inApplicationFolder(URL(filePath: "/System/Applications/Notes.app")))
        #expect(MacSystemServices.inApplicationFolder(URL(filePath: NSHomeDirectory() + "/Applications/Mindora.app")))
        #expect(!MacSystemServices.inApplicationFolder(URL(filePath: NSHomeDirectory() + "/Downloads/Helper.app")))
        #expect(!MacSystemServices.inApplicationFolder(URL(filePath: "/Volumes/Installer/Helper.app")))
        #expect(!MacSystemServices.inApplicationFolder(URL(filePath: "/Applications/../tmp/Evil.app")), "no climbing out")
        #expect(!MacSystemServices.inApplicationFolder(URL(filePath: "/ApplicationsFake/Evil.app")))
        // Safari is a link into the system's cryptex; it counts by where it's installed.
        #expect(MacSystemServices.inApplicationFolder(URL(filePath: "/Applications/Safari.app")))
    }
}

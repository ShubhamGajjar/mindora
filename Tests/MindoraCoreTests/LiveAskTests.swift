import Foundation
import Testing
@testable import MindoraCore

@Suite("Asking during a recording")
struct LiveAskTests {
    @Test func aLiveMeetingIsReadFromItsLatestLines() async throws {
        let store = try Store.inMemory()
        let start = Date(timeIntervalSince1970: 1_797_400_000)
        try await store.save(StoredMeeting(id: "live", app: "teams", title: "Standup", start: start, status: .recording, folder: "/tmp/live"))
        // 20 minutes of talk, one line a minute; the newest is about the launch.
        for minute in 0..<20 {
            let text = minute == 19 ? "We ship the launch on Friday." : "Status update number \(minute)."
            _ = try await store.append(TranscriptSegment(speaker: .them, start: Double(minute * 60), end: Double(minute * 60 + 5), text: text), to: "live")
        }
        let sources = try await MeetingAsk.sources(for: "What was just said?", store: store, in: ["live"])
        let text = sources.map(\.text).joined(separator: "\n")
        #expect(text.contains("We ship the launch on Friday."), "the newest line is read")
        #expect(!text.contains("Status update number 0."), "not the first three minutes")
    }
}

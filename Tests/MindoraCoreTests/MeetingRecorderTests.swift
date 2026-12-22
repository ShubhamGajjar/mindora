import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// Plays back a fixed list of chunks, then ends.
final class ScriptedSource: AudioSource, @unchecked Sendable {
    let chunks: [AudioChunk]
    private let stopped = Mutex(false)

    init(_ chunks: [AudioChunk]) {
        self.chunks = chunks
    }

    var wasStopped: Bool { stopped.withLock { $0 } }

    func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        AsyncStream { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }
    }

    func stop() {
        stopped.withLock { $0 = true }
    }

    private let pauses = Mutex<[Bool]>([])
    var pauseCalls: [Bool] { pauses.withLock { $0 } }

    func setPaused(_ paused: Bool) {
        pauses.withLock { $0.append(paused) }
    }
}

/// "Transcribes" each chunk as the text stored in its first sample's lookup table.
struct ScriptedTranscriber: SpeechTranscriber {
    let words: [Float: String]

    func transcribe(_ chunks: AsyncStream<AudioChunk>, speaker: Speaker, origin: Double) -> AsyncStream<TranscriptSegment> {
        AsyncStream { continuation in
            Task {
                for await chunk in chunks {
                    let start = chunk.hostTime - origin
                    let text = words[chunk.samples.first ?? 0] ?? "?"
                    continuation.yield(TranscriptSegment(speaker: speaker, start: start, end: start + chunk.duration, text: text))
                }
                continuation.finish()
            }
        }
    }
}

@Suite struct MeetingRecorderTests {
    let words: [Float: String] = [
        1: "Can everyone see my screen?",
        2: "Yes, I can see it.",
    ]

    func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "mindora-meetings-\(UUID().uuidString)")
    }

    @Test func recordsBothTracksAndDropsTheEcho() async throws {
        let base = folder()
        defer { try? FileManager.default.removeItem(at: base) }
        // Them asks a question at 100 s; the mic hears it too (echo), then I answer.
        let them = ScriptedSource([AudioChunk(samples: [1] + Array(repeating: 0, count: 31_999), hostTime: 100)])
        let me = ScriptedSource([
            AudioChunk(samples: [1] + Array(repeating: 0, count: 31_999), hostTime: 100.05),
            AudioChunk(samples: [2] + Array(repeating: 0, count: 15_999), hostTime: 103),
        ])
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base, me: me, them: them,
            transcriber: { ScriptedTranscriber(words: words) },
            clock: { 100 }
        )
        _ = try await recorder.start()
        let record = await recorder.stop()

        #expect(me.wasStopped && them.wasStopped)
        #expect(record.transcript.map(\.speaker) == [.them, .me])
        #expect(record.transcript.map(\.text) == ["Can everyone see my screen?", "Yes, I can see it."])
        #expect(try MeetingRecord.load(from: record.folder) == record)
        let log = try String(contentsOf: record.folder.appending(path: "transcript.jsonl"), encoding: .utf8)
        #expect(log.split(separator: "\n").count == 3)  // Every raw line is logged, echo included.
    }

    @Test func aStartThatFailsLeavesNoMeetingBehind() async throws {
        final class Failing: AudioSource, @unchecked Sendable {
            func start(recording: URL?) throws -> AsyncStream<AudioChunk> { throw CocoaError(.featureUnsupported) }
            func stop() {}
        }
        let store = try Store.inMemory()
        let me = ScriptedSource([])
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-fail-\(UUID().uuidString)")
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: folder, me: me, them: Failing(), transcriber: { ScriptedTranscriber(words: [:]) },
            clock: { 0 }, store: store)
        await #expect(throws: CocoaError.self) { _ = try await recorder.start() }
        #expect(try await store.meetings(status: .recording).isEmpty)  // Nothing for recovery to find.
        #expect(me.wasStopped)
    }

    @Test func pausesBothTracks() async throws {
        let me = ScriptedSource([])
        let them = ScriptedSource([])
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-pause-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: folder, me: me, them: them, transcriber: { ScriptedTranscriber(words: [:]) }, clock: { 0 })
        _ = try await recorder.start()
        await recorder.setPaused(true)
        await recorder.setPaused(false)
        #expect(me.pauseCalls == [true, false] && them.pauseCalls == [true, false])
        _ = await recorder.stop()
    }

    @Test func holdsMeLinesUntilTheirEchoTwinCanArrive() async throws {
        let base = folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: base,
            me: ScriptedSource([AudioChunk(samples: [2] + Array(repeating: 0, count: 15_999), hostTime: 10)]),
            them: ScriptedSource([]),
            transcriber: { ScriptedTranscriber(words: words) },
            clock: { 0 }
        )
        _ = try await recorder.start()
        _ = await recorder.stop()
        // The Me line ends at 11 s: hidden at 12 s, shown from 14 s.
        #expect(await recorder.liveTranscript(now: 12).isEmpty)
        #expect(await recorder.liveTranscript(now: 14).count == 1)
    }
}

@Suite struct MeetingNotebookTests {
    func note(summary: MeetingSummary? = nil, id: String = "mtg_TEST") -> MeetingNote {
        MeetingNote(
            id: id, app: "teams", start: Date(timeIntervalSince1970: 1_800_000_000), duration: 600,
            transcript: [TranscriptSegment(speaker: .them, start: 1, end: 2, text: "Hello")],
            summary: summary, timeZone: TimeZone(identifier: "UTC")!
        )
    }

    func makeVault() throws -> URL {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault.appending(path: ".obsidian"), withIntermediateDirectories: true)
        return vault
    }

    /// PLAN.md §15's exit test for M0.4: regeneration never alters your text.
    @Test func regenerationNeverAltersYourText() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notebook = MeetingNotebook(vault: Vault(root: vault), writer: VaultWriter())
        let first = try await notebook.save(note())
        #expect(first.url.path.hasSuffix("Mindora/Meetings/2027/01/2027-01-15 0800 Teams call.md"))
        #expect(first.keptEdits.isEmpty)

        // You type in My notes, add a property, and fix a name in the transcript.
        let edited = first.text
            .replacingOccurrences(of: "## My notes\n", with: "## My notes\n- ask about the budget\n")
            .replacingOccurrences(of: "status: transcribed\n", with: "status: transcribed\nproject: \"[[Budget]]\"\n")
            .replacingOccurrences(of: "Them · 00:01: Hello", with: "Priya · 00:01: Hello")
        try NoteWriter.write(edited, to: first.url)

        let summary = MeetingSummary(title: "Budget sync", summary: "Short call.", decisions: [], actionItems: [])
        let second = try await notebook.save(note(summary: summary))
        #expect(second.keptEdits == ["transcript"])
        #expect(second.text.contains("- ask about the budget"))
        #expect(second.text.contains("project: \"[[Budget]]\""))
        #expect(second.text.contains("Priya · 00:01: Hello"))  // Your edit inside the region is kept.
        #expect(second.text.contains("Short call."))
        #expect(second.text.contains("status: summarized"))
        #expect(second.text.contains("title: Budget sync"))  // Still the placeholder, so the summary's title goes in.

        // Everything outside the regions is exactly as you left it, apart from status and title.
        func outside(_ text: String) throws -> String {
            var rest = ""
            var cursor = text.startIndex
            for region in try ManagedRegion.regions(in: text) {
                rest += text[cursor..<region.range.lowerBound]
                cursor = region.range.upperBound
            }
            rest += text[cursor...]
            return rest.replacingOccurrences(of: "status: summarized", with: "status: transcribed")
                .replacingOccurrences(of: "title: Budget sync", with: "title: Teams call")
        }
        #expect(try outside(second.text) == outside(edited))
    }

    @Test func aTitleYouChangedStays() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notebook = MeetingNotebook(vault: Vault(root: vault), writer: VaultWriter())
        let first = try await notebook.save(note())
        try NoteWriter.write(first.text.replacingOccurrences(of: "title: Teams call", with: "title: Budget with Priya"), to: first.url)
        let summary = MeetingSummary(title: "Budget sync", summary: "Short call.", decisions: [], actionItems: [])
        let second = try await notebook.save(note(summary: summary))
        #expect(second.text.contains("title: Budget with Priya"))
        #expect(second.text.contains("Short call."))
    }

    @Test func aNoteWithDamagedMarkersIsNotTouched() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notebook = MeetingNotebook(vault: Vault(root: vault), writer: VaultWriter())
        let first = try await notebook.save(note())
        let damaged = first.text.replacingOccurrences(of: ManagedRegion.end("summary") + "\n", with: "")
        try NoteWriter.write(damaged, to: first.url)
        let summary = MeetingSummary(title: "Budget sync", summary: "Short call.", decisions: [], actionItems: [])
        await #expect(throws: ManagedRegion.Problem.self) { _ = try await notebook.save(note(summary: summary)) }
        #expect(try String(contentsOf: first.url, encoding: .utf8) == damaged)
    }

    @Test func anUntouchedNoteGetsTheNewRegions() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notebook = MeetingNotebook(vault: Vault(root: vault), writer: VaultWriter())
        _ = try await notebook.save(note())
        let summary = MeetingSummary(title: "Budget sync", summary: "Short call.", decisions: [], actionItems: [])
        let second = try await notebook.save(note(summary: summary))
        #expect(second.text == note(summary: summary).markdown)
    }

    @Test func meetingsInTheSameMinuteGetTheirOwnNotes() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notebook = MeetingNotebook(vault: Vault(root: vault), writer: VaultWriter())
        let first = try await notebook.save(note(id: "mtg_A"))
        let second = try await notebook.save(note(id: "mtg_B"))
        #expect(second.url.lastPathComponent == "2027-01-15 0800 Teams call 2.md")
        #expect(try String(contentsOf: first.url, encoding: .utf8).contains("id: mtg_A"))
        // Each meeting keeps finding its own note.
        let summary = MeetingSummary(title: "B", summary: "Second call.", decisions: [], actionItems: [])
        let third = try await notebook.save(note(summary: summary, id: "mtg_B"))
        #expect(third.url.resolvingSymlinksInPath().path == second.url.resolvingSymlinksInPath().path)
        #expect(!(try String(contentsOf: first.url, encoding: .utf8)).contains("Second call."))
    }

    @Test func findsANoteYouMovedOrRenamed() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notebook = MeetingNotebook(vault: Vault(root: vault), writer: VaultWriter())
        let first = try await notebook.save(note())
        let moved = vault.appending(path: "Mindora/Meetings/Budget with Priya.md")
        try FileManager.default.moveItem(at: first.url, to: moved)
        let summary = MeetingSummary(title: "Budget sync", summary: "Short call.", decisions: [], actionItems: [])
        let second = try await notebook.save(note(summary: summary), knownPath: first.url.path)  // The old path is gone.
        #expect(second.url.standardizedFileURL == moved.standardizedFileURL)
        #expect(second.text.contains("Short call."))
        #expect(!FileManager.default.fileExists(atPath: first.url.path))  // No second copy.
    }

    @Test func refusesAVaultFolderThatIsGone() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-gone-\(UUID().uuidString)")
        let notebook = MeetingNotebook(vault: Vault(root: vault), writer: VaultWriter())
        await #expect(throws: MeetingNotebook.NotebookError.vaultMissing(vault.path)) { _ = try await notebook.save(note()) }
        #expect(!FileManager.default.fileExists(atPath: vault.path))  // Not re-created.
    }

    @Test func aTranscriptYouDeletedStaysDeleted() async throws {
        let vault = try makeVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notebook = MeetingNotebook(vault: Vault(root: vault), writer: VaultWriter())
        let first = try await notebook.save(note())
        let transcript = try #require(try ManagedRegion.regions(in: first.text).first { $0.name == "transcript" })
        var trimmed = first.text
        trimmed.removeSubrange(transcript.range)
        try NoteWriter.write(trimmed, to: first.url)
        let summary = MeetingSummary(title: "Budget sync", summary: "Short call.", decisions: [], actionItems: [])
        let second = try await notebook.save(note(summary: summary))
        #expect(second.text.contains("Short call."))
        #expect(!second.text.contains("## Transcript"))
    }
}

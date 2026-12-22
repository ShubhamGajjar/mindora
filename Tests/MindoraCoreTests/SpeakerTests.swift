import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// Embeddings pointing in clearly different directions, for voices that aren't alike.
func voiceVector(_ axis: Int, noise: Float = 0) -> [Float] {
    var vector = [Float](repeating: noise, count: 8)
    vector[axis] = 1
    return vector
}

@Suite struct SpeakerNamingTests {
    // Them speaks at 0–4 (S1), 5–9 (S2), 10–14 (S1); Me answers in between.
    let lines = [
        TranscriptSegment(speaker: .them, start: 0, end: 4, text: "Let's start with the budget."),
        TranscriptSegment(speaker: .me, start: 4, end: 5, text: "Sure."),
        TranscriptSegment(speaker: .them, start: 5, end: 9, text: "Hiring first."),
        TranscriptSegment(speaker: .them, start: 10, end: 14, text: "Sixty forty then."),
    ]
    let diarization = Diarization(
        turns: [VoiceTurn(label: "S1", start: 0, end: 4.2), VoiceTurn(label: "S2", start: 4.8, end: 9.5), VoiceTurn(label: "S1", start: 9.8, end: 14)],
        embeddings: ["S1": voiceVector(0), "S2": voiceVector(1)])

    @Test func linesJoinTheVoiceTheyOverlapMost() {
        let result = SpeakerNaming.identify(lines: lines, diarization: diarization)
        #expect(result.labels == [0: "S1", 2: "S2", 3: "S1"])
        #expect(result.name(ofLine: 1) == nil)  // Me lines aren't named here.
        #expect(result.name(ofLine: 0) == "Speaker 1" && result.name(ofLine: 2) == "Speaker 2")
    }

    @Test func speakingMarksNameAVoice() {
        let marks = [SpeakingMark(name: "Priya Sharma", start: 0, end: 4), SpeakingMark(name: "Rahul Mehta", start: 5, end: 9.5),
                     SpeakingMark(name: "Priya Sharma", start: 10, end: 13)]
        let result = SpeakerNaming.identify(lines: lines, diarization: diarization, marks: marks)
        #expect(result.voices["S1"]?.name == "Priya Sharma" && result.voices["S1"]?.source == .app)
        #expect(result.voices["S2"]?.name == "Rahul Mehta")
        #expect(result.placeholders.isEmpty)
    }

    @Test func aLineItsOwnMarksCoverTakesThatName() {
        // Diarization put the last line with S1, but the call app shows Rahul speaking then.
        let marks = [SpeakingMark(name: "Priya Sharma", start: 0, end: 4), SpeakingMark(name: "Rahul Mehta", start: 5, end: 9),
                     SpeakingMark(name: "Rahul Mehta", start: 10, end: 13)]
        let result = SpeakerNaming.identify(lines: lines, diarization: diarization, marks: marks)
        #expect(result.name(ofLine: 3) == "Rahul Mehta")
        #expect(result.name(ofLine: 0) == "Priya Sharma")
    }

    @Test func aStuckMarkIsIgnored() {
        // Priya's tile is lit all call long; only Rahul's marks mean anything.
        let marks = [SpeakingMark(name: "Priya Sharma", start: 0, end: 14), SpeakingMark(name: "Rahul Mehta", start: 5, end: 9)]
        let result = SpeakerNaming.identify(lines: lines, diarization: diarization, marks: marks)
        #expect(result.voices["S2"]?.name == "Rahul Mehta")
        #expect(result.voices["S1"] == nil && result.name(ofLine: 0) == "Speaker 1")
    }

    @Test func aVoiceprintMatchNamesAVoice() {
        let known = [KnownVoice(personID: 7, name: "Priya Sharma", embedding: voiceVector(0, noise: 0.1)),
                     KnownVoice(personID: 8, name: "Anil Kumar", embedding: voiceVector(5))]
        let result = SpeakerNaming.identify(lines: lines, diarization: diarization, known: known)
        #expect(result.voices["S1"] == VoiceName(label: "S1", name: "Priya Sharma", source: .voice, personID: 7, confidence: result.voices["S1"]!.confidence))
        #expect(result.voices["S2"] == nil)  // Nobody close enough.
        #expect(result.name(ofLine: 2) == "Speaker 1")  // The only unnamed voice.
    }

    @Test func twoCloseVoiceprintsMatchNeither() {
        let close = [Float](arrayLiteral: 1, 0.2, 0, 0, 0, 0, 0, 0)
        let known = [KnownVoice(personID: 1, name: "A", embedding: voiceVector(0)), KnownVoice(personID: 2, name: "B", embedding: close)]
        #expect(SpeakerNaming.bestVoice(voiceVector(0, noise: 0.05), known) == nil)
        #expect(SpeakerNaming.bestVoice(voiceVector(0), [known[0]])?.0.name == "A")
    }

    @Test func aOneToOneNamesEveryVoiceAfterTheOtherAttendee() {
        let result = SpeakerNaming.identify(lines: lines, diarization: diarization, attendees: ["Priya Sharma"])
        #expect(result.voices["S1"]?.name == "Priya Sharma" && result.voices["S2"]?.name == "Priya Sharma")
        #expect(result.voices["S1"]?.source == .calendar)
        let group = SpeakerNaming.identify(lines: lines, diarization: diarization, attendees: ["Priya Sharma", "Rahul Mehta"])
        #expect(group.voices.isEmpty)
    }

    @Test func onlySureNamesTeachVoiceprints() {
        #expect(NameSource.you.teaches && NameSource.app.teaches && NameSource.calendar.teaches)
        #expect(!NameSource.voice.teaches)
    }

    @Test func speakerCountHints() {
        #expect(SpeakerCount.hint(othersSeen: 0, markedOnRoster: 0) == SpeakerCount())
        #expect(SpeakerCount.hint(othersSeen: 4, markedOnRoster: 0) == SpeakerCount(min: nil, max: 4))
        #expect(SpeakerCount.hint(othersSeen: 3, markedOnRoster: 3) == SpeakerCount(min: 3, max: 3))
    }

    @Test func aStuckMarkOnTheOnlyNameIsIgnoredTooExceptInAOneToOne() {
        let marks = [SpeakingMark(name: "Priya Sharma", start: 0, end: 14)]
        #expect(SpeakerNaming.identify(lines: lines, diarization: diarization, marks: marks).voices.isEmpty)
        let oneToOne = SpeakerNaming.identify(lines: lines, diarization: diarization, marks: marks, attendees: ["Priya Sharma"])
        #expect(oneToOne.voices["S1"]?.source == .app)
    }

    @Test func removingASampleUndoesAddingIt() {
        let first = Voiceprint.adding(voiceVector(0), to: nil, count: 0)
        let both = Voiceprint.adding(voiceVector(1), to: first, count: 1)
        let back = Voiceprint.removing(voiceVector(1), from: both, count: 2)!
        #expect(SpeakerNaming.cosine(back, first) > 0.99)
        #expect(Voiceprint.removing(voiceVector(0), from: first, count: 1) == nil)
    }
}

@Suite struct VoiceprintTests {
    @Test func averagesNormalizedSamples() {
        let first = Voiceprint.adding([2, 0], to: nil, count: 0)
        #expect(first == [1, 0])
        let second = Voiceprint.adding([0, 3], to: first, count: 1)
        #expect(abs(second[0] - second[1]) < 0.0001)  // Halfway between: each sample weighs the same.
    }

    @Test func roundTripsThroughData() {
        let vector: [Float] = [0.25, -1, 3.5]
        #expect(Voiceprint.vector(Voiceprint.data(vector)) == vector)
    }
}

@Suite struct PeopleStoreTests {
    @Test func peopleVoiceprintsAndSpeakers() async throws {
        let store = try Store.inMemory()
        let priya = try await store.person(named: "Priya Sharma", email: "priya@example.com")
        #expect(try await store.person(named: "priya sharma").id == priya.id)  // Any case.
        try await store.teachVoiceprint(personID: priya.id!, sample: voiceVector(0))
        try await store.teachVoiceprint(personID: priya.id!, sample: voiceVector(1))
        let print = try #require(try await store.voiceprints().first)
        #expect(print.name == "Priya Sharma" && abs(print.embedding[0] - print.embedding[1]) < 0.0001)

        try await store.save(StoredMeeting(id: "mtg_S", app: "teams", start: Date(), folder: "/tmp/mtg_S"))
        let a = try await store.append(TranscriptSegment(speaker: .them, start: 0, end: 2, text: "One"), to: "mtg_S")
        let b = try await store.append(TranscriptSegment(speaker: .them, start: 3, end: 5, text: "Two"), to: "mtg_S")
        try await store.saveSpeakers(
            of: "mtg_S",
            voices: [MeetingSpeaker(meetingId: "mtg_S", label: "S1", name: "Speaker 1"), MeetingSpeaker(meetingId: "mtg_S", label: "S2", name: "Speaker 2")],
            lines: [a.id!: ("S1", "Speaker 1"), b.id!: ("S2", "Speaker 2")])
        try await store.renameSpeaker("S1", of: "mtg_S", to: priya)
        #expect(try await store.segments(of: "mtg_S").map(\.displayName) == ["Priya Sharma", "Speaker 2"])
        try await store.mergeSpeaker("S2", into: "S1", of: "mtg_S")
        #expect(try await store.segments(of: "mtg_S").map(\.displayName) == ["Priya Sharma", "Priya Sharma"])
        #expect(try await store.speakers(of: "mtg_S").map(\.label) == ["S1"])
    }
}

final class CallCounter: Sendable {
    private let count = Mutex(0)
    func add() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

@Suite struct SpeakerJobTests {
    /// Them: Priya 100–103 s, then Rahul 104–107 s, as two voices.
    func makeService(vault: URL) async throws -> (MeetingService, CallCounter) {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let jobs = JobQueue(store: store, events: events)
        let calls = CallCounter()
        let service = MeetingService(
            store: store, config: config, events: events, jobs: jobs,
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { config, _, folder, store, events in
                MeetingRecorder(
                    app: config.meetings.app, meetingsFolder: folder,
                    me: ScriptedSource([]),
                    them: ScriptedSource([
                        AudioChunk(samples: [1] + Array(repeating: 0, count: 47_999), hostTime: 100),
                        AudioChunk(samples: [2] + Array(repeating: 0, count: 47_999), hostTime: 104),
                    ]),
                    transcriber: { ScriptedTranscriber(words: [1: "Can everyone see my screen?", 2: "Yes, I can see it."]) },
                    clock: { 100 }, store: store, events: events)
            },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("none") },
            diarize: { _, _ in
                calls.add()
                return Diarization(
                    turns: [VoiceTurn(label: "S1", start: 0, end: 3), VoiceTurn(label: "S2", start: 4, end: 7)],
                    embeddings: ["S1": voiceVector(0), "S2": voiceVector(1)])
            })
        await service.registerJobs()
        return (service, calls)
    }

    @Test func stopQueuesSpeakersBeforeTheSummary() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let (service, _) = try await makeService(vault: vault)
        _ = try await service.start()
        _ = try await service.stop()
        let kinds = try await service.store.jobs(state: .queued).map(\.kind)
        #expect(kinds.first == MeetingService.identifySpeakersJob)
        #expect(kinds.contains(MeetingService.summarizeJob))
    }

    @Test func namesVoicesFromTheirMarksAndLinksThem() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let marks = [SpeakingMark(name: "Priya Sharma", start: 0, end: 3), SpeakingMark(name: "Rahul Mehta", start: 4, end: 7)]
        let (service, _) = try await makeService(vault: vault)
        let (id, _) = try await service.start()
        _ = try await service.stop()
        // As the call app adapter will write them while recording.
        let folder = URL(fileURLWithPath: try #require(try await service.store.meeting(id: id)).folder)
        try SpeakingRecord(marks: marks, participants: ["Me Myself", "Priya Sharma", "Rahul Mehta"], me: "Me Myself").save(in: folder)
        try await service.runIdentifySpeakers(meetingID: id)

        let lines = try await service.store.segments(of: id).filter { $0.speaker == .them }
        #expect(lines.map(\.displayName) == ["Priya Sharma", "Rahul Mehta"])
        let note = try String(contentsOfFile: try #require(try await service.store.meeting(id: id)?.notePath), encoding: .utf8)
        #expect(note.contains("Speakers: [[Priya Sharma]], [[Rahul Mehta]]"))
        #expect(note.contains("Priya Sharma · 00:00: Can everyone see my screen?"))
        let peopleNote = vault.appending(path: "Mindora/People/Priya Sharma.md")
        #expect(FileManager.default.fileExists(atPath: peopleNote.path))
        #expect(try await service.store.voiceprints().count == 2)  // Sure names teach voiceprints.
    }

    @Test func unnamedVoicesThenARenameTeachesTheVoiceprint() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let (service, calls) = try await makeService(vault: vault)
        let (id, _) = try await service.start()
        _ = try await service.stop()
        try await service.runIdentifySpeakers(meetingID: id)
        #expect(try await service.store.segments(of: id).filter { $0.speaker == .them }.map(\.displayName) == ["Speaker 1", "Speaker 2"])
        let path = try #require(try await service.store.meeting(id: id)?.notePath)
        #expect(!(try String(contentsOfFile: path, encoding: .utf8)).contains("Speakers:"))  // Placeholders aren't people.
        #expect(try await service.store.voiceprints().isEmpty)

        try await service.renameSpeaker("S2", of: id, to: "Rahul Mehta")
        #expect(try await service.store.segments(of: id).filter { $0.speaker == .them }.map(\.displayName) == ["Speaker 1", "Rahul Mehta"])
        #expect(try String(contentsOfFile: path, encoding: .utf8).contains("Speakers: [[Rahul Mehta]]"))
        #expect(try await service.store.voiceprints().map(\.name) == ["Rahul Mehta"])

        // A second rename moves the sample: no near-duplicate voiceprints left behind.
        try await service.renameSpeaker("S2", of: id, to: "Rahul M")
        #expect(try await service.store.voiceprints().map(\.name) == ["Rahul M"])

        // Running the job again doesn't undo your name.
        try await service.runIdentifySpeakers(meetingID: id)
        #expect(calls.value == 1)
        #expect(try await service.store.segments(of: id).filter { $0.speaker == .them }.last?.displayName == "Rahul M")
    }

    @Test func theNextMeetingRecognizesTheVoice() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let (service, _) = try await makeService(vault: vault)
        let (first, _) = try await service.start()
        _ = try await service.stop()
        try await service.runIdentifySpeakers(meetingID: first)
        try await service.renameSpeaker("S1", of: first, to: "Priya Sharma")

        let (second, _) = try await service.start()
        _ = try await service.stop()
        try await service.runIdentifySpeakers(meetingID: second)
        let voices = try await service.store.speakers(of: second)
        #expect(voices.first { $0.label == "S1" }?.name == "Priya Sharma")
        #expect(voices.first { $0.label == "S1" }?.source == .voice)
        #expect(voices.first { $0.label == "S2" }?.name == "Speaker 1")
    }

    @Test func voiceTurnsAreShiftedByWhenTheThemTrackStarted() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let (service, _) = try await makeService(vault: vault)
        let (id, _) = try await service.start()
        _ = try await service.stop()
        let folder = URL(fileURLWithPath: try #require(try await service.store.meeting(id: id)).folder)
        #expect(TrackStarts.load(from: folder)?.them == 0)  // Noted from the first Them chunk.
        // Pretend the tap started 3.5 s late: S1's turn (0–3 s in the file) is then 3.5–6.5 s, over the second line.
        try TrackStarts(them: 3.5).save(in: folder)
        try await service.runIdentifySpeakers(meetingID: id)
        let lines = try await service.store.segments(of: id).filter { $0.speaker == .them }
        #expect(lines.map(\.displayName) == ["Them", "Speaker 1"])  // No voice covers the first line any more.
    }

    @Test func aPeopleNoteIsNeverOverwritten() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let notes = PeopleNotes(vault: Vault(root: vault), writer: VaultWriter())
        let person = StoredPerson(id: 3, name: "Priya Sharma")
        let url = try await notes.ensure(person)
        try "My own notes about Priya".write(to: url, atomically: true, encoding: .utf8)
        _ = try await notes.ensure(person)
        #expect(try String(contentsOf: url, encoding: .utf8) == "My own notes about Priya")
        #expect(PeopleNotes.link(to: "R&D: Ops") == "[[R&D Ops|R&D: Ops]]")
        // Moved and renamed by you: found by its id, not created again.
        let moved = vault.appending(path: "Contacts/Priya.md")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: moved)
        try "---\nid: per_3\n---\nMine".write(to: moved, atomically: true, encoding: .utf8)
        #expect(try await notes.ensure(person).standardizedFileURL == moved.standardizedFileURL)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}

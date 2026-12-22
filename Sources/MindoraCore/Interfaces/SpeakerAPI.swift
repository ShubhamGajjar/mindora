import Foundation

/// One voice of a meeting, as the local API shows it.
public struct SpeakerInfo: Codable, Sendable, Equatable {
    public var label: String
    public var name: String
    /// Unnamed voices show as "Speaker N".
    public var named: Bool
    public var source: NameSource?
    public var confidence: Double
    public var lines: Int
}

public struct SpeakersReport: Codable, Sendable, Equatable {
    public var meetingID: String
    public var speakers: [SpeakerInfo]
}

public struct PersonInfo: Codable, Sendable, Equatable {
    public var id: Int64
    public var name: String
    public var email: String?
    public var notePath: String?
    public var hasVoiceprint: Bool
}

public struct SlideInfo: Codable, Sendable, Equatable {
    public var number: Int
    public var start: Double
    public var end: Double?
    public var title: String?
    public var repeats: Int?
}

public struct SlidesReport: Codable, Sendable, Equatable {
    public var meetingID: String
    public var slides: [SlideInfo]
}

public struct SlidesDeleted: Codable, Sendable, Equatable {
    public var meetingID: String
    public var deleted: Int
}

struct SpeakersParams: Codable, Sendable {
    /// The newest meeting when left out.
    var meetingID: String?
    var label: String?
    var name: String?
    var from: String?
    var into: String?
}

extension JSONRPCRouter {
    /// Registers `speakers.list`, `speakers.rename`, `speakers.merge` and `people.list` (M1.4).
    public func installSpeakerAPI(meetings: MeetingService) {
        let store = meetings.store
        @Sendable func meetingID(_ params: SpeakersParams) async throws -> String {
            if let id = params.meetingID { return id }
            guard let latest = try await meetings.latestMeeting() else {
                throw JSONRPCError.invalidParams("No meetings yet.")
            }
            return latest.id
        }
        @Sendable func report(_ id: String) async throws -> SpeakersReport {
            // Counted by voice, not by name (Q2): two voices given one name each counted both's lines.
            var counts: [String: Int] = [:]
            for row in try await store.storedSegments(of: id) where row.speaker == .them {
                if let label = row.speakerLabel { counts[label, default: 0] += 1 }
            }
            let speakers = try await store.speakers(of: id).map { voice in
                SpeakerInfo(
                    label: voice.label, name: voice.name, named: voice.personId != nil, source: voice.source,
                    confidence: voice.confidence, lines: counts[voice.label] ?? 0)
            }
            return SpeakersReport(meetingID: id, speakers: speakers)
        }
        register("speakers.list", params: SpeakersParams.self) { params in
            try await report(try await meetingID(params))
        }
        register("speakers.rename", params: SpeakersParams.self) { params in
            guard let label = params.label, let name = params.name, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw JSONRPCError.invalidParams("speakers.rename needs \"label\" (from speakers.list) and \"name\".")
            }
            let id = try await meetingID(params)
            try await meetings.renameSpeaker(label, of: id, to: name)
            return try await report(id)
        }
        register("speakers.merge", params: SpeakersParams.self) { params in
            guard let from = params.from, let into = params.into else {
                throw JSONRPCError.invalidParams("speakers.merge needs \"from\" and \"into\" labels (from speakers.list).")
            }
            let id = try await meetingID(params)
            // An unknown voice is an error, not a merge that did nothing (Q2).
            guard try await store.speakers(of: id).contains(where: { $0.label == from }) else {
                throw JSONRPCError.invalidParams("There's no voice \"\(from)\" in that meeting (see speakers.list).")
            }
            try await meetings.mergeSpeaker(from, into: into, of: id)
            return try await report(id)
        }
        register("slides.list", params: SpeakersParams.self) { params in
            let id = try await meetingID(params)
            return SlidesReport(meetingID: id, slides: try await meetings.slides(of: id).map {
                SlideInfo(number: $0.number, start: $0.start, end: $0.end, title: $0.title, repeats: $0.repeats)
            })
        }
        register("slides.delete", params: SpeakersParams.self) { params in
            guard let id = params.meetingID else {
                throw JSONRPCError.invalidParams("slides.delete needs \"meetingID\": it deletes that meeting's slides for good.")
            }
            return SlidesDeleted(meetingID: id, deleted: try await meetings.deleteSlides(of: id))
        }
        register("people.list") {
            let voiced = Set(try await store.voiceprints().map(\.personID))
            return try await store.people().compactMap { person -> PersonInfo? in
                guard let id = person.id else { return nil }
                return PersonInfo(id: id, name: person.name, email: person.email, notePath: person.notePath, hasVoiceprint: voiced.contains(id))
            }
        }
    }
}

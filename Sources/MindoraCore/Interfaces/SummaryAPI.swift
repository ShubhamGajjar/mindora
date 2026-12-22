import Foundation

public struct SummaryQueued: Codable, Sendable, Equatable {
    public var meetingID: String
    public var template: String?
    public var instruction: String?
}

public struct TemplateInfo: Codable, Sendable, Equatable {
    public var name: String
    public var match: [String]
    public var sections: [String]
    public var source: MeetingTemplate.Source
    public var path: String?
}

public struct MemoryInfo: Codable, Sendable, Equatable {
    public var meetingID: String
    public var text: String
    public var status: StoredMemory.Status
    public var created: Date
}

struct SummaryParams: Codable, Sendable {
    /// The newest meeting when left out (for `meetings.summarize`); every meeting for `memories.list`.
    var meetingID: String?
    var template: String?
    var instruction: String?
}

extension JSONRPCRouter {
    /// Registers `meetings.summarize`, `meetings.templates` and `memories.list` (M1.6).
    public func installSummaryAPI(meetings: MeetingService) {
        register("meetings.summarize", params: SummaryParams.self) { params in
            let id: String
            if let given = params.meetingID {
                guard try await meetings.store.meeting(id: given) != nil else { throw JSONRPCError.invalidParams("No meeting \(given).") }
                id = given
            } else {
                guard let latest = try await meetings.latestMeeting() else { throw JSONRPCError.invalidParams("No meetings yet.") }
                id = latest.id
            }
            if let template = params.template, !template.trimmingCharacters(in: .whitespaces).isEmpty {
                let known = await meetings.templates()
                guard known.contains(where: { $0.key == MeetingTemplate.key(template) }) else {
                    throw JSONRPCError.invalidParams(
                        "No template \"\(template)\". Templates: \(known.map(\.name).joined(separator: ", ")).")
                }
            }
            try await meetings.summarizeAgain(meetingID: id, template: params.template, instruction: params.instruction)
            return SummaryQueued(meetingID: id, template: params.template, instruction: params.instruction)
        }
        register("meetings.templates") {
            await meetings.templates().map {
                TemplateInfo(name: $0.name, match: $0.match, sections: $0.sections.map(\.title), source: $0.source, path: $0.path)
            }
        }
        register("memories.list", params: SummaryParams.self) { params in
            try await meetings.memories(of: params.meetingID).map {
                MemoryInfo(meetingID: $0.meetingId, text: $0.text, status: $0.status, created: $0.created)
            }
        }
    }
}

import Foundation

/// A `mindora://meeting/<id>?t=<seconds>` link, as notes and MCP replies write them (Q6): it opens
/// the meeting, at that moment when there's a time.
public struct MeetingLink: Sendable, Equatable {
    public var meetingID: String
    public var time: TimeInterval?

    public init(meetingID: String, time: TimeInterval? = nil) {
        self.meetingID = meetingID
        self.time = time
    }

    public init?(_ url: URL) {
        guard url.scheme?.lowercased() == "mindora", url.host?.lowercased() == "meeting" else { return nil }
        let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Meeting ids are letters, digits, "_" and "-": anything else isn't one of ours.
        guard !id.isEmpty, id.count <= 64, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return nil
        }
        meetingID = id
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "t" }?.value
        time = value.flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}

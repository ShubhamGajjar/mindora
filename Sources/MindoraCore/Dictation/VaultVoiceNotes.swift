import Foundation
import Synchronization

/// Saves voice notes into the vault's Inbox (M2.3): `2026-12-17 1432 Voice note.md`, with front
/// matter, the text, and the recording (converted to AAC under `Inbox/_assets/`) embedded.
public struct VaultVoiceNotes: VoiceNoteSaving {
    /// Names being saved now, so a second note can't pick one before the first is written.
    private static let reserved = Mutex<Set<String>>([])

    private static func reserve(_ path: String) -> Bool { reserved.withLock { $0.insert(path).inserted } }
    private static func release(_ path: String) { _ = reserved.withLock { $0.remove(path) } }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noVault

        public var description: String {
            switch self {
            case .noVault: "no vault is set, or its folder isn't there"
            }
        }
    }

    /// Converts a recording to AAC (`from` .caf, `to` .m4a); given by the platform.
    public typealias Converting = @Sendable (_ from: URL, _ to: URL) async throws -> Void

    private let config: ConfigStore
    private let writer: VaultWriter
    private let convert: Converting
    private let timeZone: TimeZone

    public init(config: ConfigStore, writer: VaultWriter, convert: @escaping Converting, timeZone: TimeZone = .current) {
        self.config = config
        self.writer = writer
        self.convert = convert
        self.timeZone = timeZone
    }

    public func save(text: String, recording: URL?, at date: Date) async throws -> (note: URL, place: String) {
        guard let vault = Vault(await config.config.vault), vault.problems().isEmpty else { throw Failure.noVault }
        let inbox = vault.mainFolderURL.appending(path: "Inbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let parts = Calendar.dateParts(of: date, in: timeZone)
        // A free name: "… Voice note.md", then "… Voice note 2.md". Held until the note is written
        // (Q2): two notes in the same minute picked the same name while the first converted its audio.
        func taken(_ base: String) -> Bool {
            FileManager.default.fileExists(atPath: inbox.appending(path: base + ".md").path) || !Self.reserve(inbox.appending(path: base).path)
        }
        var base = "\(parts.day) \(parts.time) Voice note"
        var number = 2
        while taken(base) {
            base = "\(parts.day) \(parts.time) Voice note \(number)"
            number += 1
        }
        let reservation = inbox.appending(path: base).path
        defer { Self.release(reservation) }
        var embed: String?
        if let recording, FileManager.default.fileExists(atPath: recording.path) {
            let assets = inbox.appending(path: "_assets", directoryHint: .isDirectory)
            let audio = assets.appending(path: base + ".m4a")
            do {
                try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
                try await convert(recording, audio)
                embed = "\(vault.mainFolder)/Inbox/_assets/\(base).m4a"
                try? FileManager.default.removeItem(at: recording)
            } catch {
                // The note is still saved, without its recording; the .caf stays for a later look.
                try? FileManager.default.removeItem(at: audio)
            }
        }
        var frontMatter = FrontMatter()
        frontMatter.set("type", .text("voice-note"))
        frontMatter.set("created", .raw(MeetingNote.dateTime(date, in: timeZone)))
        frontMatter.set("source", .text("mindora"))
        var body = [frontMatter.rendered(), "", text.trimmingCharacters(in: .whitespacesAndNewlines)]
        if let embed { body += ["", "![[\(embed)]]"] }
        let content = body.joined(separator: "\n") + "\n"
        let note = inbox.appending(path: base + ".md")
        try await writer.update(note) { existing in existing ?? content }
        return (note, "Inbox")
    }
}

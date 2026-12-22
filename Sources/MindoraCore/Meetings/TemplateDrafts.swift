import Foundation
import Logging

/// Templates drafted for you (MQ3): from the current template, the rewrite instructions you gave in
/// a series and the lines you changed in its summaries, the local model drafts a template. The
/// draft goes to `<main folder>/Templates/Drafts/` (never read as a template) with a line in
/// `Memory/Review.md`. Ticking the line moves it into `Templates/Meeting/` through `VaultWriter`;
/// nothing is written there before, and nothing is applied without the tick.
public enum TemplateDrafts {
    /// What a draft is for.
    public enum Scope: String, Codable, Sendable, CaseIterable {
        /// This recurring meeting.
        case series
        /// Meetings with these people.
        case person
        /// This kind of meeting.
        case type
    }

    /// The review line's last part, which marks a draft (and keeps it from becoming a fact).
    static let marker = "template draft"

    static func draftsFolder(_ vault: Vault) -> String { "\(vault.mainFolder)/Templates/Drafts" }
    static func templatesFolder(_ vault: Vault) -> String { "\(vault.mainFolder)/Templates/Meeting" }

    // MARK: Drafting

    /// The request: the template now, the instructions and edits, and what the draft is for.
    public static func request(
        current: MeetingTemplate, name: String, scope: Scope, instructions: [String], edits: [String]
    ) -> ChatRequest {
        let purpose = switch scope {
        case .series: "every meeting of this recurring series"
        case .person: "meetings with these people"
        case .type: "this kind of meeting"
        }
        var user = ["Current template:\n" + markdown(current)]
        if !instructions.isEmpty { user.append("Rewrite instructions the note-taker gave in these meetings:\n" + instructions.map { "- " + $0 }.joined(separator: "\n")) }
        if !edits.isEmpty { user.append("Lines they changed in the summaries (\"- \" taken out, \"+ \" written in):\n" + edits.joined(separator: "\n\n")) }
        user.append(
            """
            Write a template named "\(name)" for \(purpose). Keep the sections that worked, add what they kept adding, \
            leave out what they kept removing, and say in the guidance what they care about. At most six sections. \
            Don't name or describe any meeting's facts.
            """)
        return ChatRequest(
            messages: [
                .system(
                    """
                    You write meeting-notes templates. A template is a short guidance paragraph, then "## Section" headings, \
                    each with one line saying what goes in it. Reply with the guidance and the sections only: no front matter, \
                    no preamble. The sections Title, Summary, Your notes, Decisions, Action items, Slides and Memories always \
                    exist, so don't write those.
                    """),
                .user(user.joined(separator: "\n\n")),
            ],
            purpose: .summary, privacy: .local, maxTokens: 1_200, thinking: false)
    }

    /// The draft from the model's reply: its guidance and sections, with the front matter set here
    /// (name, and series or people with `carry: open`), never by the model. Nil when the reply has
    /// no sections.
    public static func draft(from reply: String, name: String, scope: Scope, series: String?, people: [String]) -> MeetingTemplate? {
        let body = MeetingSummarizer.strippingFences(reply).components(separatedBy: .newlines)
            .filter { $0.trimmingCharacters(in: .whitespaces) != "---" }.joined(separator: "\n")
        guard var template = MeetingTemplate.parse(body, fallbackName: name, source: .vault), !template.sections.isEmpty else { return nil }
        template.name = name
        template.sections = Array(template.sections.prefix(6))
        switch scope {
        case .series:
            template.series = series
            template.carry = true
            template.previous = 1
        case .person:
            template.people = people
            template.when = .only
            template.carry = true
        case .type:
            break
        }
        return template
    }

    /// A template as its file: front matter, guidance, sections.
    public static func markdown(_ template: MeetingTemplate) -> String {
        var front = FrontMatter()
        front.set("name", .text(template.name))
        if !template.match.isEmpty { front.set("match", .list(template.match)) }
        if let series = template.series { front.set("series", .text(series)) }
        if !template.people.isEmpty {
            front.set("people", .list(template.people.map { "[[\($0)]]" }))
            front.set("when", .text(template.when.rawValue))
        }
        if let language = template.language { front.set("language", .text(language)) }
        if !template.words.isEmpty { front.set("words", .list(template.words)) }
        if template.carry { front.set("carry", .text("open")) }
        if template.previous > 0 { front.set("previous", .raw(String(template.previous))) }
        var parts = [front.rendered()]
        if !template.guidance.isEmpty { parts.append(template.guidance) }
        for section in template.sections { parts.append("## \(section.title)\n\(section.description)") }
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// Saves a draft in `Templates/Drafts/` (a free name) and queues its line in `Memory/Review.md`.
    /// Returns the draft's vault-relative path.
    @discardableResult
    public static func save(_ template: MeetingTemplate, forWhat: String, vault: Vault, writer: VaultWriter) async throws -> String {
        let folder = vault.root.appending(path: draftsFolder(vault), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = AgentPaths.freeName(for: folder.appending(path: Vault.safeFileName(template.name, limit: 80) + ".md"))
        let content = markdown(template)
        try await writer.update(url) { existing in existing ?? content }
        let relative = "\(draftsFolder(vault))/\(url.lastPathComponent)"
        guard let review = vault.url(for: "\(vault.mainFolder)/Memory/Review.md") else { return relative }
        let line = reviewLine(name: template.name, forWhat: forWhat, path: relative)
        try await writer.update(review) { existing in
            var text = existing ?? AgentMemory.reviewHeader
            if text.components(separatedBy: "\n").contains(line) { return nil }
            if !text.hasSuffix("\n") { text += "\n" }
            return text + line + "\n"
        }
        return relative
    }

    /// `- [ ] Template draft: Platform sync, for this series · from [[Mindora/Templates/Drafts/Platform sync]] · template draft`.
    static func reviewLine(name: String, forWhat: String, path: String) -> String {
        let link = String(path.dropLast(path.hasSuffix(".md") ? 3 : 0))
        return "- [ ] Template draft: \(AgentMemory.clean(name)), \(AgentMemory.clean(forWhat))\(AgentMemory.separator)from [[\(link)]]\(AgentMemory.separator)\(marker)"
    }

    /// Whether a review line is a template draft's.
    public static func isDraftLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return (trimmed.hasPrefix("- [ ] ") || trimmed.lowercased().hasPrefix("- [x] "))
            && trimmed.components(separatedBy: AgentMemory.separator).last?.trimmingCharacters(in: .whitespaces) == marker
    }

    // MARK: Ticked

    /// Moves each ticked draft into `Templates/Meeting/` (a free name; a template already there is
    /// never replaced), deletes the draft and takes its line off the review list. Returns how many.
    @discardableResult
    public static func promoteTicked(vault: Vault, writer: VaultWriter, review relativePath: String) async -> Int {
        guard let review = vault.url(for: relativePath), let text = try? String(contentsOf: review, encoding: .utf8) else { return 0 }
        var done: [String] = []
        for line in text.components(separatedBy: "\n") where isDraftLine(line) && line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("- [x] ") {
            guard let link = line.range(of: #"\[\[([^\]]+)\]\]"#, options: .regularExpression) else { continue }
            let target = String(line[link].dropFirst(2).dropLast(2)) + ".md"
            // Only drafts: a line edited to point elsewhere moves nothing.
            guard target.hasPrefix(draftsFolder(vault) + "/"), let source = vault.url(for: target),
                let content = try? String(contentsOf: source, encoding: .utf8)
            else {
                if let source = vault.url(for: target), !FileManager.default.fileExists(atPath: source.path) { done.append(line) }  // Already moved.
                continue
            }
            let folder = vault.root.appending(path: templatesFolder(vault), directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = AgentPaths.freeName(for: folder.appending(path: source.lastPathComponent))
                try await writer.update(destination) { existing in existing == nil ? content : nil }
                try FileManager.default.removeItem(at: source)
                done.append(line)
            } catch {
                Logger(label: "templates").notice("A ticked template draft couldn't be moved yet", metadata: ["error": "\(error)"])
            }
        }
        guard !done.isEmpty else { return 0 }
        let finished = done
        _ = try? await writer.update(review) { existing in
            guard let existing else { return nil }
            return existing.components(separatedBy: "\n").filter { !finished.contains($0) }.joined(separator: "\n")
        }
        return finished.count
    }
}

extension MeetingService {
    /// Drafts kept for your review in a run.
    public static let draftTemplateJob = "draftTemplate"

    /// What the draft job was asked for.
    public struct DraftRequest: Codable, Sendable, Equatable {
        public var meetingID: String
        public var scope: TemplateDrafts.Scope
    }

    /// "Save as template for…" (MQ3): drafts a template for this meeting's series, its people or its
    /// kind, through the local model, into `Templates/Drafts/` with a line in `Memory/Review.md`.
    /// Returns the draft's vault-relative path.
    @discardableResult
    public func draftTemplate(meetingID: String, scope: TemplateDrafts.Scope) async throws -> String {
        guard let complete = quality.complete else { throw MCPToolError("No local model is set up to draft a template.") }
        let meeting = try await existing(meetingID)
        let config = await config.config
        guard let vault = Vault(config.vault), vault.problems().isEmpty else { throw MCPToolError("Drafting a template needs a vault.") }
        let quality = try await store.meetingQuality(meetingID)
        let series = await ensureSeries(meeting)
        let templates = Self.templates(vault)
        let current = templates.first { $0.key == MeetingTemplate.key(quality?.template ?? meeting.summary?.template ?? "General") } ?? MeetingTemplate.general
        let people = meeting.attendees ?? []
        var name: String
        let forWhat: String
        switch scope {
        case .series:
            guard let series else { throw MCPToolError("This meeting isn't part of a series: it needs a title of its own.") }
            name = series.name
            forWhat = "for the series \(series.name)"
        case .person:
            guard !people.isEmpty else { throw MCPToolError("This meeting lists nobody to make a template for.") }
            name = "Meetings with " + people.prefix(3).joined(separator: ", ")
            forWhat = "for meetings with " + people.prefix(3).joined(separator: ", ")
        case .type:
            name = current.name == "General" ? (meeting.title ?? "My meetings") : current.name + " (mine)"
            forWhat = "for this kind of meeting"
        }
        // Never a built-in's name: a series called "Standup" would replace the built-in Standup
        // template for every meeting once ticked (MQ review fix).
        if MeetingTemplate.builtIn.contains(where: { $0.key == MeetingTemplate.key(name) }) {
            name += scope == .series ? " (series)" : " (mine)"
        }
        // The rewrite instructions and edits from this series (or just this meeting).
        var meetings = [meeting]
        if let series { meetings += (try? await store.seriesMeetings(key: series.key, before: meeting.start, limit: 8)) ?? [] }
        var instructions: [String] = []
        var edits: [String] = []
        for other in meetings {
            if let instruction = other.summary?.instruction, !instructions.contains(instruction) { instructions.append(instruction) }
            if let edit = try? await store.meetingQuality(other.id)?.edits, !edit.isEmpty { edits.append(edit) }
        }
        let reply = try await complete(TemplateDrafts.request(current: current, name: name, scope: scope, instructions: instructions, edits: edits))
        guard let draft = TemplateDrafts.draft(from: reply.text, name: name, scope: scope, series: series?.name, people: people) else {
            throw MCPToolError("The model's draft had no sections; try again.")
        }
        let path = try await TemplateDrafts.save(draft, forWhat: forWhat, vault: vault, writer: writer)
        if scope == .series, let series { _ = try? await store.updateSeries(key: series.key) { $0.proposedAt = Date() } }
        return path
    }

    /// Proposes a template for a series you keep changing (MQ3): after its third meeting, once its
    /// summaries were rewritten or edited at least twice, once per series. Queued as a job.
    func proposeTemplateIfDue(_ meetingID: String) async {
        let config = await config.config
        guard config.quality.proposeTemplates, quality.complete != nil, Vault(config.vault) != nil,
            let key = try? await store.meetingQuality(meetingID)?.seriesKey, let series = try? await store.series(key: key),
            series.count >= 3, series.rewrites + series.edits >= 2, series.proposedAt == nil
        else { return }
        _ = try? await store.updateSeries(key: key) { $0.proposedAt = Date() }
        let request = DraftRequest(meetingID: meetingID, scope: .series)
        if let data = try? JSONEncoder().encode(request) { _ = try? await jobs.enqueue(Self.draftTemplateJob, payload: String(decoding: data, as: UTF8.self)) }
    }

    func runDraftTemplate(_ payload: String) async throws {
        guard let request = try? JSONDecoder().decode(DraftRequest.self, from: Data(payload.utf8)) else { return }
        do {
            try await draftTemplate(meetingID: request.meetingID, scope: request.scope)
        } catch let error as MCPToolError {
            throw PermanentJobFailure(error.description)
        }
    }
}

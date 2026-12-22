import Foundation

// M4.2a: the agent's Mac tools. Files, convert, apps and system, clipboard, screen, camera. Every
// path goes through `AgentPaths`; every change that can be put back carries its undo. See
// `docs/specs/M4.2.md`.

public struct MacTools: Sendable {
    let files: any AgentFileServices
    let convert: any AgentConverting
    let system: any AgentSystemServices
    /// The path policy now (your vault can change in Settings).
    let paths: @Sendable () async -> AgentPaths

    public init(
        files: any AgentFileServices, convert: any AgentConverting, system: any AgentSystemServices,
        paths: @escaping @Sendable () async -> AgentPaths
    ) {
        self.files = files
        self.convert = convert
        self.system = system
        self.paths = paths
    }

    public func tools() -> [AgentTool] {
        fileTools() + convertTools() + systemTools()
    }

    // MARK: Helpers

    static func path(_ description: String) -> JSONValue { .property("string", description) }
    static let pathList = JSONValue.object([
        "type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Paths: ~/…, or absolute inside your home"),
    ])

    static func string(_ arguments: JSONValue, _ key: String) throws -> String {
        guard let text = arguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            throw AgentToolError("\(key) is missing")
        }
        return text
    }

    static func strings(_ arguments: JSONValue, _ key: String, max: Int = 100) throws -> [String] {
        guard case .array(let items)? = arguments[key] else { throw AgentToolError("\(key) must be a list") }
        let values = items.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !values.isEmpty else { throw AgentToolError("\(key) is empty") }
        guard values.count <= max else { throw AgentToolError("\(key) can have at most \(max) items") }
        return values
    }

    /// Where an output goes: `folder` (default: beside `near`, or `fallback`) and `name` (default
    /// `defaultName`), with `ext`, never over an existing file.
    static func output(
        _ arguments: JSONValue, paths: AgentPaths, near: URL?, fallback: String = "~/Documents", defaultName: String, ext: String
    ) throws -> URL {
        let folder: URL
        if let given = arguments["folder"]?.stringValue, !given.isEmpty {
            folder = try paths.folder(given)
        } else if let near {
            folder = near.deletingLastPathComponent()
        } else {
            folder = try paths.folder(fallback)
        }
        var name = arguments["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { name = defaultName }
        name = Vault.safeFileName(name)
        if !name.lowercased().hasSuffix("." + ext) { name += "." + ext }
        let url = folder.appending(path: name)
        // The name can't climb out of the folder; checked again by the policy.
        _ = try paths.resolve(url.path)
        return AgentPaths.freeName(for: url)
    }

    /// Undo that moves a file Mindora made to the Trash.
    func trashing(_ urls: [URL], paths: AgentPaths) -> (@Sendable () async throws -> Void) {
        let files = files
        return {
            for url in urls where FileManager.default.fileExists(atPath: url.path) { _ = try files.trash(url) }
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: Files

    func fileTools() -> [AgentTool] {
        let files = files
        let convert = convert
        let paths = paths
        return [
            AgentTool(
                name: "files_search",
                description: "Finds files under the person's home folder whose name or text matches (Spotlight). Gives their paths.",
                parameters: .schema([
                    "query": .property("string", "Words to find"), "folder": Self.path("Only under this folder (default: your home)"),
                    "limit": .property("number", "Most to return (default 20, at most 50)"),
                ], required: ["query"]),
                risk: .read
            ) { arguments, _ in
                let query = try Self.string(arguments, "query")
                let policy = await paths()
                let folder = try policy.folder(arguments["folder"]?.stringValue ?? "~")
                let limit = arguments["limit"]?.clampedInt(1...50) ?? 20
                let found = try await files.search(query, in: folder, excluding: policy.blocked + [policy.home.appending(path: "Library")], limit: 400)
                let allowed = found.compactMap { url in try? policy.resolve(url.path) }.prefix(limit)
                if allowed.isEmpty { return ToolResult(text: "No files match \"\(query)\".") }
                return ToolResult(text: allowed.map { "- \(policy.display($0))" }.joined(separator: "\n"))
            },
            AgentTool(
                name: "file_info", description: "A file's or folder's size, kind, dates and Finder tags.",
                parameters: .schema(["path": Self.path("The file")], required: ["path"]), risk: .read
            ) { arguments, _ in
                let policy = await paths()
                let url = try policy.existing(try Self.string(arguments, "path"))
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let isFolder = (attributes[.type] as? FileAttributeType) == .typeDirectory
                var lines = ["path: \(policy.display(url))", "kind: \(isFolder ? "folder" : (url.pathExtension.isEmpty ? "file" : url.pathExtension.lowercased() + " file"))"]
                if isFolder {
                    let count = (try? FileManager.default.contentsOfDirectory(atPath: url.path).filter { !$0.hasPrefix(".") }.count) ?? 0
                    lines.append("items: \(count)")
                } else {
                    lines.append("size: \(Self.size(Self.fileSize(url)))")
                }
                let formatter = ISO8601DateFormatter()
                if let created = attributes[.creationDate] as? Date { lines.append("created: \(formatter.string(from: created))") }
                if let modified = attributes[.modificationDate] as? Date { lines.append("modified: \(formatter.string(from: modified))") }
                let tags = (try? files.tags(of: url)) ?? []
                if !tags.isEmpty { lines.append("tags: \(tags.joined(separator: ", "))") }
                return ToolResult(text: lines.joined(separator: "\n"))
            },
            AgentTool(
                name: "file_read", description: "The text of a file: plain text, Markdown, CSV, JSON, code, PDF, DOCX, RTF or HTML.",
                parameters: .schema(["path": Self.path("The file")], required: ["path"]), risk: .read
            ) { arguments, _ in
                let policy = await paths()
                let url = try policy.existing(try Self.string(arguments, "path"))
                var isFolder: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
                guard !isFolder.boolValue else { throw AgentToolError("\(policy.display(url)) is a folder") }
                let plain = ["txt", "md", "markdown", "csv", "tsv", "json", "yaml", "yml", "xml", "log", "swift", "py", "js", "ts", "rs", "sh", "html", "htm"]
                var text: String
                if plain.contains(url.pathExtension.lowercased()) {
                    // Only the start of a big text file: the model sees 12,000 characters anyway
                    // (review fix: a 60 MB export was parsed whole).
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    text = String(decoding: try handle.read(upToCount: 256 << 10) ?? Data(), as: UTF8.self)
                } else {
                    text = try await convert.extractText(from: url)
                }
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = "(no text in \(policy.display(url)))" }
                return ToolResult(text: text, untrusted: true)
            },
            AgentTool(
                name: "files_copy", description: "Copies a file or folder into a folder (a taken name gets \" 2\"). Can be undone.",
                parameters: .schema([
                    "from": Self.path("The file or folder to copy"), "to_folder": Self.path("The folder to copy into"),
                    "name": .property("string", "A new name for the copy (optional)"),
                ], required: ["from", "to_folder"]),
                risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let source = try policy.whole(try Self.string(arguments, "from"))
                let folder = try policy.folder(try Self.string(arguments, "to_folder"))
                // Into itself, a copy copies the copy until the path is too long (review fix).
                guard folder.path != source.path, !folder.path.hasPrefix(source.path + "/") else {
                    throw AgentToolError("\(policy.display(source)) can't be copied into itself")
                }
                let name = Vault.safeFileName(arguments["name"]?.stringValue ?? source.lastPathComponent)
                let target = AgentPaths.freeName(for: folder.appending(path: name.isEmpty ? source.lastPathComponent : name))
                _ = try policy.resolve(target.path)
                do {
                    try FileManager.default.copyItem(at: source, to: target)
                } catch {
                    // Mindora's own half-made copy, not yours.
                    try? FileManager.default.removeItem(at: target)
                    throw AgentToolError("The copy failed: \(error.localizedDescription)")
                }
                return ToolResult(text: "Copied to \(policy.display(target)).", undo: trashing([target], paths: policy), undoSummary: "move the copy \(policy.display(target)) to the Trash")
            },
            moveTool(),
            AgentTool(
                name: "files_trash", description: "Moves files or folders to the Trash (never deletes them). Can be undone.",
                parameters: .schema(["paths": Self.pathList], required: ["paths"]), risk: .write
            ) { arguments, _ in
                let policy = await paths()
                let sources = try Self.strings(arguments, "paths").map { path in try policy.movable(path) }
                var moved: [(from: URL, to: URL)] = []
                for source in sources {
                    do {
                        moved.append((source, try files.trash(source)))
                    } catch {
                        // Put back what went, so it's all or nothing.
                        for item in moved.reversed() { try? FileManager.default.moveItem(at: item.to, to: item.from) }
                        throw AgentToolError("\(policy.display(source)) couldn't go to the Trash: \(error.localizedDescription)")
                    }
                }
                let undo: @Sendable () async throws -> Void = { [moved] in
                    for item in moved.reversed() {
                        guard !FileManager.default.fileExists(atPath: item.from.path) else { throw AgentToolError("\(item.from.path) is taken again") }
                        try FileManager.default.moveItem(at: item.to, to: item.from)
                    }
                }
                return ToolResult(
                    text: "Moved to the Trash: " + sources.map(policy.display).joined(separator: ", "), undo: undo,
                    undoSummary: "put \(sources.count == 1 ? policy.display(sources[0]) : "\(sources.count) items") back from the Trash")
            },
            AgentTool(
                name: "files_zip", description: "Zips files or a folder into a .zip beside them (or in folder). Can be undone.",
                parameters: .schema([
                    "paths": Self.pathList, "name": .property("string", "The zip's name (optional)"), "folder": Self.path("Where the zip goes (optional)"),
                ], required: ["paths"]),
                risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let items = try Self.strings(arguments, "paths").map { path in try policy.whole(path) }
                let output = try Self.output(
                    arguments, paths: policy, near: items[0], defaultName: items.count == 1 ? items[0].deletingPathExtension().lastPathComponent : "Archive", ext: "zip")
                // Not inside what's being zipped, which would take in the zip itself (review fix).
                if let inside = items.first(where: { output.path.hasPrefix($0.path + "/") }) {
                    throw AgentToolError("the zip can't go inside \(policy.display(inside)), which is being zipped")
                }
                do {
                    try await files.zip(items, to: output)
                } catch {
                    try? FileManager.default.removeItem(at: output)
                    throw error
                }
                return ToolResult(
                    text: "Zipped into \(policy.display(output)) (\(Self.size(Self.fileSize(output)))).", undo: trashing([output], paths: policy),
                    undoSummary: "move \(policy.display(output)) to the Trash")
            },
            AgentTool(
                name: "files_tag", description: "Sets Finder tags on files: mode \"add\" (default), \"remove\" or \"set\" (replace). Can be undone.",
                parameters: .schema([
                    "paths": Self.pathList,
                    "tags": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                    "mode": .property("string", "add, remove or set"),
                ], required: ["paths", "tags"]),
                risk: .write
            ) { arguments, _ in
                let policy = await paths()
                let targets = try Self.strings(arguments, "paths").map { path in try policy.existing(path) }
                let tags = try Self.strings(arguments, "tags", max: 20)
                let mode = arguments["mode"]?.stringValue ?? "add"
                guard ["add", "remove", "set"].contains(mode) else { throw AgentToolError("mode must be add, remove or set") }
                var before: [(URL, [String])] = []
                for target in targets {
                    let old = (try? files.tags(of: target)) ?? []
                    let new: [String] = switch mode {
                    case "set": tags
                    case "remove": old.filter { !tags.contains($0) }
                    default: old + tags.filter { !old.contains($0) }
                    }
                    do {
                        try files.setTags(new, on: target)
                    } catch {
                        // All or nothing: the files done get their old tags back (review fix).
                        for (url, tags) in before.reversed() { try? files.setTags(tags, on: url) }
                        throw AgentToolError("\(policy.display(target))'s tags couldn't be set: \(error.localizedDescription)")
                    }
                    before.append((target, old))
                }
                let undo: @Sendable () async throws -> Void = { [before] in for (url, old) in before { try files.setTags(old, on: url) } }
                return ToolResult(text: "Tags updated on \(targets.count) item\(targets.count == 1 ? "" : "s").", undo: undo, undoSummary: "put the old tags back")
            },
            AgentTool(
                name: "reveal_in_finder", description: "Shows files in a Finder window, selected.",
                parameters: .schema(["paths": Self.pathList], required: ["paths"]), risk: .read
            ) { arguments, _ in
                let policy = await paths()
                let targets = try Self.strings(arguments, "paths", max: 20).map { path in try policy.existing(path) }
                await files.reveal(targets)
                return ToolResult(text: "Shown in Finder.")
            },
        ]
    }

    /// Moves or renames, all or nothing: every move is checked before any happens, and a failure
    /// partway puts back the ones done.
    func moveTool() -> AgentTool {
        let paths = paths
        return AgentTool(
            name: "files_move",
            description: "Moves or renames files and folders, up to 100 at once, all or nothing. Each move's \"to\" is the new path, or an existing folder to move into (a taken name gets \" 2\"). Missing folders are made. Can be undone.",
            parameters: .schema([
                "moves": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object(["from": .property("string"), "to": .property("string")]),
                        "required": .array([.string("from"), .string("to")]),
                    ]),
                ])
            ], required: ["moves"]),
            risk: .write
        ) { arguments, _ in
            let policy = await paths()
            guard case .array(let items)? = arguments["moves"], !items.isEmpty else { throw AgentToolError("moves is empty") }
            guard items.count <= 100 else { throw AgentToolError("at most 100 moves at once") }
            // The plan: every source and destination checked before anything moves.
            var plan: [(from: URL, to: URL)] = []
            var planned = Set<String>()
            for item in items {
                let source = try policy.movable(try Self.string(item, "from"))
                var target = try policy.resolve(try Self.string(item, "to"))
                var isFolder: ObjCBool = false
                if FileManager.default.fileExists(atPath: target.path, isDirectory: &isFolder), isFolder.boolValue {
                    target = target.appending(path: source.lastPathComponent)
                }
                guard !target.path.hasPrefix(source.path + "/") else { throw AgentToolError("\(policy.display(source)) can't go inside itself") }
                if target.path == source.path { continue }
                target = AgentPaths.freeName(for: target, taken: planned)
                _ = try policy.resolve(target.path)
                planned.insert(target.standardizedFileURL.path)
                plan.append((source, target))
            }
            guard !plan.isEmpty else { return ToolResult(text: "Nothing to move: every file is already there.") }
            var done: [(from: URL, to: URL)] = []
            var madeFolders: [URL] = []
            do {
                for move in plan {
                    let folder = move.to.deletingLastPathComponent()
                    var missing: [URL] = []
                    var walk = folder
                    while !FileManager.default.fileExists(atPath: walk.path) {
                        missing.insert(walk, at: 0)
                        walk = walk.deletingLastPathComponent()
                    }
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    madeFolders += missing
                    try FileManager.default.moveItem(at: move.from, to: move.to)
                    done.append(move)
                }
            } catch {
                for move in done.reversed() { try? FileManager.default.moveItem(at: move.to, to: move.from) }
                for folder in madeFolders.reversed() { try? FileManager.default.removeItem(at: folder) }
                throw AgentToolError("Nothing was moved: \(error.localizedDescription)")
            }
            let undo: @Sendable () async throws -> Void = { [done, madeFolders] in
                for move in done.reversed() {
                    guard !FileManager.default.fileExists(atPath: move.from.path) else { throw AgentToolError("\(move.from.path) is taken again") }
                    try FileManager.default.moveItem(at: move.to, to: move.from)
                }
                // Folders the move made, once empty again.
                for folder in madeFolders.reversed() where ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? ["x"]).allSatisfy({ $0 == ".DS_Store" }) {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
            let lines = done.map { "- \(policy.display($0.from)) → \(policy.display($0.to))" }
            return ToolResult(text: "Moved:\n" + lines.joined(separator: "\n"), undo: undo, undoSummary: "move \(done.count == 1 ? policy.display(done[0].to) : "\(done.count) items") back")
        }
    }

    // MARK: Convert

    func convertTools() -> [AgentTool] {
        let convert = convert
        let paths = paths
        @Sendable func existing(_ policy: AgentPaths, _ path: String, ext: Set<String>? = nil) throws -> URL {
            let url = try policy.existing(path)
            if let ext, !ext.contains(url.pathExtension.lowercased()) {
                throw AgentToolError("\(policy.display(url)) isn't \(ext.sorted().joined(separator: ", "))")
            }
            return url
        }
        let images: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "tiff", "tif", "gif", "bmp", "webp"]
        return [
            AgentTool(
                name: "images_to_pdf", description: "Puts images (HEIC, JPG, PNG…) into one PDF, a page each, in the order given. Can be undone.",
                parameters: .schema([
                    "images": Self.pathList, "name": .property("string", "The PDF's name (optional)"), "folder": Self.path("Where it goes (default: beside the first image)"),
                ], required: ["images"]),
                risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let inputs = try Self.strings(arguments, "images", max: 500).map { try existing(policy, $0, ext: images) }
                let output = try Self.output(arguments, paths: policy, near: inputs[0], defaultName: "Images", ext: "pdf")
                try await convert.imagesToPDF(inputs, output: output)
                return ToolResult(text: "Made \(policy.display(output)) (\(inputs.count) pages).", undo: trashing([output], paths: policy), undoSummary: "move \(policy.display(output)) to the Trash")
            },
            AgentTool(
                name: "pdf_merge", description: "Joins PDFs into one, in the order given. Can be undone.",
                parameters: .schema([
                    "pdfs": Self.pathList, "name": .property("string", "The new PDF's name (optional)"), "folder": Self.path("Where it goes (default: beside the first)"),
                ], required: ["pdfs"]),
                risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let inputs = try Self.strings(arguments, "pdfs", max: 200).map { try existing(policy, $0, ext: ["pdf"]) }
                guard inputs.count >= 2 else { throw AgentToolError("give at least two PDFs") }
                let output = try Self.output(arguments, paths: policy, near: inputs[0], defaultName: "Merged", ext: "pdf")
                try await convert.mergePDFs(inputs, output: output)
                return ToolResult(text: "Made \(policy.display(output)).", undo: trashing([output], paths: policy), undoSummary: "move \(policy.display(output)) to the Trash")
            },
            AgentTool(
                name: "pdf_split", description: "Saves page ranges of a PDF as separate PDFs beside it, such as [\"1-3\", \"4\", \"5-9\"]. Can be undone.",
                parameters: .schema([
                    "pdf": Self.path("The PDF"),
                    "ranges": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Page ranges, 1-based: \"1-3\", \"4\"")]),
                ], required: ["pdf", "ranges"]),
                risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let input = try existing(policy, try Self.string(arguments, "pdf"), ext: ["pdf"])
                let count = try await convert.pageCount(of: input)
                let ranges = try Self.strings(arguments, "ranges", max: 100).map { try Self.pageRange($0, pages: count) }
                let base = input.deletingPathExtension().lastPathComponent
                var taken = Set<String>()
                let outputs = ranges.map { range in
                    let label = range.count == 1 ? "page \(range.lowerBound)" : "pages \(range.lowerBound)-\(range.upperBound)"
                    let url = AgentPaths.freeName(for: input.deletingLastPathComponent().appending(path: "\(base) (\(label)).pdf"), taken: taken)
                    taken.insert(url.standardizedFileURL.path)
                    return url
                }
                try await convert.splitPDF(input, ranges: ranges, outputs: outputs)
                return ToolResult(
                    text: "Made " + outputs.map(policy.display).joined(separator: ", ") + ".", undo: trashing(outputs, paths: policy),
                    undoSummary: "move the \(outputs.count) new PDFs to the Trash")
            },
            AgentTool(
                name: "pdf_compress", description: "Makes a smaller copy of a PDF beside it (images as JPEG, sized for screens). Can be undone.",
                parameters: .schema(["pdf": Self.path("The PDF")], required: ["pdf"]), risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let input = try existing(policy, try Self.string(arguments, "pdf"), ext: ["pdf"])
                let output = AgentPaths.freeName(for: input.deletingLastPathComponent().appending(path: input.deletingPathExtension().lastPathComponent + " (smaller).pdf"))
                try await convert.compressPDF(input, output: output)
                let (before, after) = (Self.fileSize(input), Self.fileSize(output))
                return ToolResult(
                    text: "Made \(policy.display(output)): \(Self.size(after)), from \(Self.size(before)).", undo: trashing([output], paths: policy),
                    undoSummary: "move \(policy.display(output)) to the Trash")
            },
            AgentTool(
                name: "image_convert", description: "Saves a copy of an image as JPG or PNG beside it, optionally scaled down so neither side passes max_pixels. Can be undone.",
                parameters: .schema([
                    "image": Self.path("The image"), "format": .property("string", "jpg or png"), "max_pixels": .property("number", "Longest side, optional"),
                ], required: ["image", "format"]),
                risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let input = try existing(policy, try Self.string(arguments, "image"), ext: images)
                let format = try Self.string(arguments, "format").lowercased().replacingOccurrences(of: "jpeg", with: "jpg")
                guard ["jpg", "png"].contains(format) else { throw AgentToolError("format must be jpg or png") }
                let maxPixels = arguments["max_pixels"]?.clampedInt(16...20_000)
                var name = input.deletingPathExtension().lastPathComponent
                if maxPixels != nil { name += " (small)" }
                let output = AgentPaths.freeName(for: input.deletingLastPathComponent().appending(path: "\(name).\(format)"))
                try await convert.convertImage(input, format: format, maxPixels: maxPixels, output: output)
                return ToolResult(text: "Made \(policy.display(output)) (\(Self.size(Self.fileSize(output)))).", undo: trashing([output], paths: policy), undoSummary: "move \(policy.display(output)) to the Trash")
            },
            AgentTool(
                name: "image_text", description: "Reads the text in an image (OCR, on this Mac): a screenshot, a photo of a page or a receipt.",
                parameters: .schema(["image": Self.path("The image")], required: ["image"]), risk: .read
            ) { arguments, _ in
                let policy = await paths()
                let input = try existing(policy, try Self.string(arguments, "image"), ext: images.union(["pdf"]))
                let text = try await convert.recognizeText(in: input)
                return ToolResult(text: text.isEmpty ? "(no text found)" : text, untrusted: true)
            },
            AgentTool(
                name: "markdown_to_pdf", description: "Writes Markdown text to a PDF. Can be undone.",
                parameters: .schema([
                    "markdown": .property("string", "The text"), "name": .property("string", "The PDF's name"), "folder": Self.path("Where it goes (default ~/Documents)"),
                ], required: ["markdown", "name"]),
                risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let markdown = try Self.string(arguments, "markdown")
                let output = try Self.output(arguments, paths: policy, near: nil, defaultName: "Document", ext: "pdf")
                try await convert.markdownToPDF(String(markdown.prefix(500_000)), output: output)
                return ToolResult(text: "Made \(policy.display(output)).", undo: trashing([output], paths: policy), undoSummary: "move \(policy.display(output)) to the Trash")
            },
            AgentTool(
                name: "media_convert", description: "Saves a copy of an audio file as M4A, or a video as MP4, beside it. Can be undone.",
                parameters: .schema(["file": Self.path("The audio or video"), "format": .property("string", "m4a or mp4")], required: ["file", "format"]),
                risk: .write
            ) { [self] arguments, _ in
                let policy = await paths()
                let input = try existing(policy, try Self.string(arguments, "file"))
                let format = try Self.string(arguments, "format").lowercased()
                guard ["m4a", "mp4"].contains(format) else { throw AgentToolError("format must be m4a or mp4") }
                let output = AgentPaths.freeName(for: input.deletingLastPathComponent().appending(path: input.deletingPathExtension().lastPathComponent + "." + format))
                try await convert.transcode(input, format: format, output: output)
                return ToolResult(text: "Made \(policy.display(output)) (\(Self.size(Self.fileSize(output)))).", undo: trashing([output], paths: policy), undoSummary: "move \(policy.display(output)) to the Trash")
            },
        ]
    }

    /// "3", "1-4" or "5–9" as 1-based pages within `pages`.
    static func pageRange(_ text: String, pages: Int) throws -> ClosedRange<Int> {
        let parts = text.replacingOccurrences(of: "–", with: "-").split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...2).contains(parts.count), let first = Int(parts[0]), let last = parts.count == 2 ? Int(parts[1]) : first,
            first >= 1, last >= first, last <= pages
        else { throw AgentToolError("\"\(text)\" isn't a page range in a \(pages)-page PDF") }
        return first...last
    }

    // MARK: Apps and system

    func systemTools() -> [AgentTool] {
        let system = system
        let paths = paths
        let files = files
        return [
            AgentTool(name: "apps_list", description: "The apps running now, and which one is in front.", parameters: .schema([:]), risk: .read) { _, _ in
                let apps = await system.runningApps()
                return ToolResult(text: apps.map { "- \($0.name)\($0.frontmost ? " (in front)" : "")" }.joined(separator: "\n"))
            },
            AgentTool(
                name: "app_open", description: "Opens an app, or brings it to the front, by name (\"Teams\") or bundle id.",
                parameters: .schema(["app": .property("string", "The app")], required: ["app"]), risk: .write, harmless: true
            ) { arguments, _ in
                let name = try await system.openApp(try Self.string(arguments, "app"))
                return ToolResult(text: "Opened \(name).")
            },
            AgentTool(
                name: "app_quit", description: "Quits a running app by name or bundle id (it may ask to save first).",
                parameters: .schema(["app": .property("string", "The app")], required: ["app"]), risk: .destructive
            ) { arguments, _ in
                let name = try await system.quitApp(try Self.string(arguments, "app"))
                return ToolResult(text: "Asked \(name) to quit.")
            },
            AgentTool(
                name: "url_open", description: "Opens a web address (http or https) in the default browser.",
                parameters: .schema(["url": .property("string", "The address")], required: ["url"]), risk: .external
            ) { arguments, _ in
                let text = try Self.string(arguments, "url")
                guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host() != nil else {
                    throw AgentToolError("only http and https addresses can be opened")
                }
                try await system.openURL(url)
                return ToolResult(text: "Opened \(url.absoluteString).")
            },
            AgentTool(name: "clipboard_read", description: "The text on the clipboard.", parameters: .schema([:]), risk: .read) { _, _ in
                // It can hold anything you copied, a password included: it stays on this Mac.
                let text = await system.clipboardText() ?? ""
                return ToolResult(text: text.isEmpty ? "(the clipboard holds no text)" : text, untrusted: true, localOnly: true)
            },
            AgentTool(
                name: "clipboard_write", description: "Puts text on the clipboard. Can be undone.",
                parameters: .schema(["text": .property("string", "The text")], required: ["text"]), risk: .write
            ) { arguments, _ in
                guard let text = arguments["text"]?.stringValue, !text.isEmpty else { throw AgentToolError("text is empty") }
                let old = await system.clipboardText()
                await system.setClipboardText(String(text.prefix(1_000_000)))
                return ToolResult(
                    text: "On the clipboard.", undo: { await system.setClipboardText(old ?? "") }, undoSummary: "put the clipboard's old text back")
            },
            AgentTool(
                name: "screen_read", description: "Reads the text on the main screen now (OCR). Use it when the person asks about what's on their screen.",
                parameters: .schema([:]), risk: .read, alwaysAsk: true
            ) { _, _ in
                let text = try await system.screenText()
                return ToolResult(text: text.isEmpty ? "(no text on screen)" : text, untrusted: true, localOnly: true)
            },
            AgentTool(
                name: "screenshot", description: "Saves a screenshot of the main screen as a PNG (default on the Desktop). Can be undone.",
                parameters: .schema(["name": .property("string", "The file's name (optional)"), "folder": Self.path("Where it goes (default ~/Desktop)")]),
                risk: .write, alwaysAsk: true
            ) { arguments, _ in
                let policy = await paths()
                let output = try Self.output(arguments, paths: policy, near: nil, fallback: "~/Desktop", defaultName: "Screenshot \(Self.stamp())", ext: "png")
                try await system.screenshot(to: output)
                let undo: @Sendable () async throws -> Void = { if FileManager.default.fileExists(atPath: output.path) { _ = try files.trash(output) } }
                return ToolResult(text: "Saved \(policy.display(output)).", undo: undo, undoSummary: "move \(policy.display(output)) to the Trash")
            },
            AgentTool(
                name: "camera_capture",
                description: "Takes a photo with the Mac's camera (saved as JPG, default in ~/Pictures) and reads any text in it; pdf true also saves it as a PDF, for scanning a receipt or a page.",
                parameters: .schema([
                    "pdf": .property("boolean", "Also save a PDF"), "name": .property("string", "The file's name (optional)"), "folder": Self.path("Where it goes (default ~/Pictures)"),
                ]),
                risk: .write, alwaysAsk: true
            ) { [self] arguments, _ in
                let policy = await paths()
                let photo = try Self.output(arguments, paths: policy, near: nil, fallback: "~/Pictures", defaultName: "Camera \(Self.stamp())", ext: "jpg")
                try await system.cameraStill(to: photo)
                var made = [photo]
                if case .bool(true)? = arguments["pdf"] {
                    let pdf = AgentPaths.freeName(for: photo.deletingPathExtension().appendingPathExtension("pdf"))
                    do {
                        try await convert.imagesToPDF([photo], output: pdf)
                    } catch {
                        // Nothing left behind without an undo (review fix).
                        _ = try? files.trash(photo)
                        throw error
                    }
                    made.append(pdf)
                }
                let text = (try? await convert.recognizeText(in: photo)) ?? ""
                return ToolResult(
                    text: "Saved " + made.map(policy.display).joined(separator: " and ") + ".\n\nText in it:\n" + (text.isEmpty ? "(none)" : text),
                    undo: trashing(made, paths: policy), undoSummary: "move the photo to the Trash", untrusted: true, localOnly: true)
            },
            AgentTool(name: "system_status", description: "Battery, power, Wi-Fi and volume now.", parameters: .schema([:]), risk: .read) { _, _ in
                let status = await system.status()
                var lines: [String] = []
                if let battery = status.battery {
                    lines.append("battery: \(battery)%\(status.charging == true ? ", charging" : "")\(status.onBattery == true ? ", on battery" : ", plugged in")")
                } else {
                    lines.append("battery: none (plugged in)")
                }
                if status.wifiOn == false {
                    lines.append("Wi-Fi: off")
                } else {
                    lines.append("Wi-Fi: \(status.wifi ?? "on (network name not available)")")
                }
                if let volume = status.volume { lines.append("volume: \(volume)%\(status.muted == true ? " (muted)" : "")") }
                return ToolResult(text: lines.joined(separator: "\n"))
            },
            AgentTool(
                name: "volume_set", description: "Sets the output volume, 0 to 100. Can be undone.",
                parameters: .schema(["percent": .property("number", "0 to 100")], required: ["percent"]), risk: .write
            ) { arguments, _ in
                guard let percent = arguments["percent"]?.clampedInt(0...100) else { throw AgentToolError("percent must be a number from 0 to 100") }
                let old = await system.status().volume
                try await system.setVolume(percent)
                var undo: (@Sendable () async throws -> Void)?
                if let old { undo = { try await system.setVolume(old) } }
                return ToolResult(text: "Volume set to \(percent)%.", undo: undo, undoSummary: old.map { "set the volume back to \($0)%" })
            },
        ]
    }

    /// "2026-12-18 at 14.32.05", for file names.
    static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter.string(from: date)
    }
}

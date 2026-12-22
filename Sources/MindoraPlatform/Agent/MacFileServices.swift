import AppKit
import Foundation
import MindoraCore

/// The agent's file services on macOS (M4.2): Spotlight through `mdfind`, the Trash, Finder tags
/// and windows, and zips through `ditto`.
public struct MacFileServices: AgentFileServices {
    public init() {}

    public func search(_ query: String, in folder: URL, excluding: [URL], limit: Int) async throws -> [URL] {
        // Hidden folders and the excluded ones (~/Library, the vault) are left out before the limit,
        // so their matches can't crowd out yours (review fix: Mail's messages filled every slot).
        let root = folder.standardizedFileURL.path
        let skipped = excluding.map { $0.standardizedFileURL.path.lowercased() }
        let output = try await Self.run("/usr/bin/mdfind", ["-onlyin", folder.path, query], timeout: 8, maxBytes: 8 << 20)
        var found: [URL] = []
        for line in output.split(separator: "\n") {
            let path = String(line)
            let lower = path.lowercased()
            if skipped.contains(where: { lower == $0 || lower.hasPrefix($0 + "/") }) { continue }
            let relative = path.hasPrefix(root + "/") ? path.dropFirst(root.count + 1) : Substring(path)
            if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
            found.append(URL(filePath: path))
            if found.count >= limit { break }
        }
        return found
    }

    public func trash(_ url: URL) throws -> URL {
        var placed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &placed)
        guard let placed = placed as URL? else { throw AgentToolError("the Trash didn't say where \(url.lastPathComponent) went") }
        return placed
    }

    public func tags(of url: URL) throws -> [String] {
        try url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
    }

    public func setTags(_ tags: [String], on url: URL) throws {
        try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
    }

    public func reveal(_ urls: [URL]) async {
        await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    public func zip(_ items: [URL], to output: URL) async throws {
        guard let first = items.first else { return }
        if items.count == 1 {
            _ = try await Self.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", first.path, output.path], timeout: 600)
            return
        }
        // Several items: gathered (as clones, which cost no space) in a folder named after the zip.
        let staging = FileManager.default.temporaryDirectory.appending(path: "mindora-zip-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = staging.appending(path: output.deletingPathExtension().lastPathComponent, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var used = Set<String>()
        for item in items {
            var name = item.lastPathComponent
            var number = 2
            while used.contains(name) {
                name = "\(item.deletingPathExtension().lastPathComponent) \(number)" + (item.pathExtension.isEmpty ? "" : ".\(item.pathExtension)")
                number += 1
            }
            used.insert(name)
            try FileManager.default.copyItem(at: item, to: folder.appending(path: name))
        }
        _ = try await Self.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", folder.path, output.path], timeout: 600)
    }

    /// Runs a tool and returns what it printed; throws when it fails or runs past `timeout`.
    static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval, maxBytes: Int = 1 << 20) async throws -> String {
        try await ProcessRunner.output(tool, arguments, timeout: timeout, maxBytes: maxBytes)
    }
}

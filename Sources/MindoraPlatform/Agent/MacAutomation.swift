import Foundation
import MindoraCore

/// Shortcuts, AppleScript/JXA and a sandboxed shell for the agent (M4.2b). Every run is shown to
/// you, verbatim, before it happens.
public struct MacAutomation: AgentAutomation {
    let home: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    public func shortcuts() async throws -> [String] {
        let output = try await ProcessRunner.output("/usr/bin/shortcuts", ["list"], timeout: 20)
        return output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public func runShortcut(_ name: String, input: String?) async throws -> String {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-shortcut-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appending(path: "output.txt")
        var arguments = ["run", name, "--output-path", output.path, "--output-type", "public.plain-text"]
        if let input, !input.isEmpty {
            let file = folder.appending(path: "input.txt")
            try Data(input.utf8).write(to: file)
            arguments += ["--input-path", file.path]
        }
        _ = try await ProcessRunner.output("/usr/bin/shortcuts", arguments, timeout: 120)
        return (try? String(contentsOf: output, encoding: .utf8)) ?? ""
    }

    public func runScript(_ source: String, javaScript: Bool) async throws -> String {
        let arguments = (javaScript ? ["-l", "JavaScript"] : []) + ["-e", source]
        return try await ProcessRunner.output("/usr/bin/osascript", arguments, timeout: 60, maxBytes: 64 << 10)
    }

    public func runShell(_ command: String, folder: URL, blocked: [URL]) async throws -> (output: String, status: Int32) {
        let temporary = Self.realPath(FileManager.default.temporaryDirectory)
        let profile = Self.profile(home: Self.realPath(home), folder: Self.realPath(folder), temporary: temporary, blocked: blocked.map(Self.realPath))
        let environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin", "HOME": home.path, "TMPDIR": temporary.path,
            "LANG": "en_US.UTF-8", "TERM": "dumb",
        ]
        let outcome = try await ProcessRunner.run(
            "/usr/bin/sandbox-exec", ["-p", profile, "/bin/zsh", "-f", "-c", command], folder: folder, environment: environment, timeout: 60,
            maxBytes: 64 << 10)
        var output = outcome.output
        if !outcome.errors.isEmpty { output += (output.isEmpty ? "" : "\n") + outcome.errors }
        if outcome.timedOut { output += "\n(stopped after 60 seconds)" }
        return (output, outcome.status)
    }

    /// The sandbox: everything as usual except no network (its own, or through the system services
    /// that would do it for it), no Apple Events to other apps, no opening apps, writes only
    /// in `folder` and the temporary folder, and never ~/Library, hidden folders in your home or
    /// `blocked` (your vault). Later rules win. Paths must be real ones (`realPath`): no
    /// `standardizedFileURL`, which also drops `/private`.
    static func profile(home: URL, folder: URL, temporary: URL, blocked: [URL]) -> String {
        let homePath = home.path
        var lines = [
            "(version 1)",
            "(allow default)",
            "(deny network*)",
            "(deny appleevent-send)",
            // No getting a system service to do it instead (review fix): no launchd jobs, no
            // preference writes through cfprefsd, no opening apps or URLs through LaunchServices, no
            // downloads through nsurlsessiond, no DNS lookups (data can leave in a name), no
            // pasteboard, no Shortcuts.
            "(deny job-creation)",
            "(deny user-preference-write)",
            "(deny mach-lookup (global-name-regex #\"^com\\.apple\\.(coreservices\\.launchservicesd|lsd\\.|nsurlsessiond|dnssd\\.service|networkd|pasteboard\\.|shortcuts|WorkflowKit|siri|tccd)\"))",
            "(deny file-write*)",
            "(allow file-write* (subpath \(quoted(folder.path))) (subpath \(quoted(temporary.path)))"
                + " (literal \"/dev/null\") (literal \"/dev/zero\") (literal \"/dev/tty\") (regex #\"^/dev/fd/\") (regex #\"^/dev/ttys\"))",
        ]
        var secret = ["(subpath \(quoted(homePath + "/Library")))", "(regex #\"^\(regexEscaped(homePath))/\\.\")"]
        secret += blocked.map { "(subpath \(quoted($0.path)))" }
        lines.append("(deny file-read* " + secret.joined(separator: " ") + ")")
        lines.append("(deny file-write* " + secret.joined(separator: " ") + ")")
        return lines.joined(separator: "\n")
    }

    /// The path the sandbox sees: symlinks resolved, `/private` kept (`resolvingSymlinksInPath()`
    /// drops it from /private/var, and then no rule matched).
    static func realPath(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(resolved) }
        return URL(filePath: String(cString: resolved))
    }

    /// A string for the sandbox profile.
    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// A path inside a sandbox `#"…"` regex: its special characters escaped.
    static func regexEscaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\.^$|?*+()[]{}\"".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}

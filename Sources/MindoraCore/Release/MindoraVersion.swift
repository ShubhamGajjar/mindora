import Foundation

/// Mindora's version, as `docs/RELEASES.md` defines it: Semantic Versioning (`MAJOR.MINOR.PATCH`)
/// with a release channel. A pre-release (alpha, beta, release candidate) carries a number, so
/// `1.5.0-beta.1` is the first beta of 1.5.0; a stable release has none (`1.5.0`).
///
/// macOS wants `CFBundleShortVersionString` to be plain numbers, so the bundle keeps the parts
/// apart: `CFBundleShortVersionString` is `1.5.0`, `MindoraChannel` is `beta`, `MindoraPrerelease`
/// is `1`, and `CFBundleVersion` is the build number, which only ever goes up.
public struct MindoraVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// Who a build is for, from the least to the most finished.
    public enum Channel: String, Sendable, CaseIterable, Comparable {
        /// Features still landing; for the developer and close testers. Data is still safe.
        case alpha
        /// Feature-complete for its version, with known issues listed; for testers and friends.
        case beta
        /// Release candidate: what will ship unless a serious bug turns up.
        case rc
        /// For everyone.
        case stable

        /// How it reads after the version number: "Beta", "Release Candidate"; nothing for stable.
        public var displayName: String {
            switch self {
            case .alpha: "Alpha"
            case .beta: "Beta"
            case .rc: "Release Candidate"
            case .stable: ""
            }
        }

        private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
        public static func < (a: Channel, b: Channel) -> Bool { a.rank < b.rank }
    }

    public var major: Int
    public var minor: Int
    public var patch: Int
    public var channel: Channel
    /// The pre-release's number within its channel (beta 1, beta 2…); nil for stable.
    public var prerelease: Int?
    /// `CFBundleVersion`: one more for every build that leaves this Mac, never reused.
    public var build: Int?

    public init(major: Int, minor: Int, patch: Int, channel: Channel = .stable, prerelease: Int? = nil, build: Int? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.channel = channel
        self.prerelease = channel == .stable ? nil : (prerelease ?? 1)
        self.build = build
    }

    /// From the bundle's parts. A missing or unknown channel reads as stable, a missing number as 1.
    public init?(marketing: String, channel: String?, prerelease: String?, build: String?) {
        let numbers = marketing.split(separator: ".").map { Int($0) }
        guard (1...3).contains(numbers.count), numbers.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        let parts = numbers.map { $0! } + Array(repeating: 0, count: 3 - numbers.count)
        let channel = channel.flatMap { Channel(rawValue: $0.lowercased().trimmingCharacters(in: .whitespaces)) } ?? .stable
        self.init(
            major: parts[0], minor: parts[1], patch: parts[2], channel: channel,
            prerelease: prerelease.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) },
            build: build.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) })
    }

    /// From a SemVer string: "1.5.0", "1.5.0-beta.2", "1.5.0-rc.1".
    public init?(_ text: String) {
        let pieces = text.split(separator: "-", maxSplits: 1).map(String.init)
        guard let marketing = pieces.first else { return nil }
        var channel: String?
        var number: String?
        if pieces.count == 2 {
            let label = pieces[1].split(separator: ".").map(String.init)
            guard let name = label.first, Channel(rawValue: name) != nil, name != Channel.stable.rawValue else { return nil }
            channel = name
            number = label.count > 1 ? label[1] : nil
        }
        self.init(marketing: marketing, channel: channel, prerelease: number, build: nil)
    }

    /// The running app's version, from its Info.plist.
    public static func bundle(_ info: [String: Any]?) -> MindoraVersion? {
        guard let marketing = info?["CFBundleShortVersionString"] as? String else { return nil }
        return MindoraVersion(
            marketing: marketing, channel: info?["MindoraChannel"] as? String, prerelease: info?["MindoraPrerelease"] as? String,
            build: info?["CFBundleVersion"] as? String)
    }

    /// `1.5.0`: the numbers only, as `CFBundleShortVersionString`.
    public var marketing: String { "\(major).\(minor).\(patch)" }

    /// `1.5.0-beta.1`: what scripts, file names and `mindora status` use.
    public var semver: String {
        guard channel != .stable, let prerelease else { return marketing }
        return "\(marketing)-\(channel.rawValue).\(prerelease)"
    }

    /// `1.5.0 Beta 1`: what people read.
    public var displayName: String {
        guard channel != .stable, let prerelease else { return marketing }
        return "\(marketing) \(channel.displayName) \(prerelease)"
    }

    /// `1.5.0 Beta 1 (3)`: with the build number, for the About window and bug reports.
    public var displayNameWithBuild: String {
        build.map { "\(displayName) (\($0))" } ?? displayName
    }

    /// The disk image's file name: `Mindora-1.5.0-beta.1.dmg`.
    public var diskImageName: String { "Mindora-\(semver).dmg" }

    public var description: String { semver }

    /// SemVer precedence: numbers first, then alpha < beta < rc < stable, then the pre-release
    /// number. The build number doesn't take part.
    public static func < (a: MindoraVersion, b: MindoraVersion) -> Bool {
        if (a.major, a.minor, a.patch) != (b.major, b.minor, b.patch) {
            return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
        }
        if a.channel != b.channel { return a.channel < b.channel }
        return (a.prerelease ?? 0) < (b.prerelease ?? 0)
    }

    public static func == (a: MindoraVersion, b: MindoraVersion) -> Bool {
        (a.major, a.minor, a.patch, a.channel, a.prerelease) == (b.major, b.minor, b.patch, b.channel, b.prerelease)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(channel)
        hasher.combine(prerelease)
    }

    /// Whether a build on `self`'s channel should be offered `other` as an update (for a future
    /// updater): a newer version on the same channel or a more finished one. A beta tester gets
    /// betas, release candidates and stable releases; a stable user gets only stable ones.
    public func accepts(update other: MindoraVersion) -> Bool {
        other > self && other.channel >= channel
    }
}

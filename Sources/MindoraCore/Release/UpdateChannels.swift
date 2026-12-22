/// Which update channels a build may take (U1). Stable releases carry no channel in the feed and
/// are always allowed; betas and release candidates carry `beta`; alphas carry `alpha`.
public enum UpdateChannels {
    public static let beta = "beta"
    public static let alpha = "alpha"

    /// Whether "Get beta versions" starts on: yes on an alpha, beta or release candidate.
    public static func includesBetaByDefault(installed: MindoraVersion.Channel) -> Bool {
        installed != .stable
    }

    /// The feed channels to accept besides stable. Turning beta off on a beta build accepts only
    /// stable releases from then on: the next stable newer than this build.
    public static func allowed(installed: MindoraVersion.Channel, includeBeta: Bool) -> Set<String> {
        var channels: Set<String> = []
        if includeBeta { channels.insert(beta) }
        if includeBeta, installed == .alpha { channels.insert(alpha) }
        return channels
    }

    /// The feed channel a release is published on: nil for stable.
    public static func feedChannel(for version: MindoraVersion) -> String? {
        switch version.channel {
        case .stable: nil
        case .beta, .rc: beta
        case .alpha: alpha
        }
    }
}

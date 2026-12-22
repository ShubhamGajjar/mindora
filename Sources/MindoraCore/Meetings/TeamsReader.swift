import Foundation

// Reading who's in a call and who's speaking from the call app's accessibility tree (M1.4).
//
// The Teams rules are adapted from Yogurt (MIT, Copyright (c) Frigade Inc., github.com/FrigadeHQ/yogurt,
// app/src/main/callNames/parse.ts), whose reporters worked them out on real calls: see
// THIRD_PARTY_NOTICES.md. Mindora reads the tree read-only: nothing in the call app is clicked or changed.

/// One element of a call window's accessibility tree, as copied out by the platform. The short
/// keys keep recorded fixtures small: role, subrole, description, title, value, identifier
/// (AXIdentifier or AXDOMIdentifier), DOM classes, children.
public struct CallTreeNode: Codable, Sendable, Equatable {
    public var r: String
    public var s: String?
    public var d: String?
    public var t: String?
    public var v: String?
    public var i: String?
    public var c: [String]?
    public var k: [CallTreeNode]?

    public init(
        r: String, s: String? = nil, d: String? = nil, t: String? = nil, v: String? = nil, i: String? = nil, c: [String]? = nil,
        k: [CallTreeNode]? = nil
    ) {
        self.r = r
        self.s = s
        self.d = d
        self.t = t
        self.v = v
        self.i = i
        self.c = c
        self.k = k
    }

    /// Its words: description, title, value.
    var texts: [String] { [d, t, v].compactMap { $0?.isEmpty == false ? $0 : nil } }

    /// Visits this node and everything under it, with the path of ancestors.
    func walk(_ visit: (CallTreeNode, [CallTreeNode]) -> Void, up: [CallTreeNode] = []) {
        visit(self, up)
        for child in k ?? [] { child.walk(visit, up: up + [self]) }
    }
}

/// One call window: its tree and title.
public struct CallWindowTree: Codable, Sendable, Equatable {
    public var title: String?
    public var tree: CallTreeNode

    public init(title: String? = nil, tree: CallTreeNode) {
        self.title = title
        self.tree = tree
    }
}

/// What one reading of the call app showed.
public struct CallReading: Codable, Sendable, Equatable {
    /// Who the app marks as speaking right now.
    public var speaking: [String]
    /// Everyone it shows in the call: tiles and the People panel.
    public var participants: [String]
    /// Your own name, when your tile or roster row says so.
    public var me: String?
    /// Speaking was inferred from being the only one unmuted.
    public var byMute: Bool

    public init(speaking: [String] = [], participants: [String] = [], me: String? = nil, byMute: Bool = false) {
        self.speaking = speaking
        self.participants = participants
        self.me = me
        self.byMute = byMute
    }
}

/// Microsoft Teams (the new one, Chromium in a web view) on the Mac.
public enum TeamsReader {
    static let speakingPatterns = [
        #"^(.{2,60}?)(?:,\s*|\s+is\s+)(?:speaking|talking)\b"#,
        #"\b(?:active speaker|now speaking|speaking now)[:,]?\s+(.{2,60})$"#,
        #"^(.{2,60}?),\s*spricht(?:\s+gerade)?(?:,|$)"#,
        #"\b(?:aktive[rs]? sprecher(?:in)?|spricht gerade)[:,]?\s+(.{2,60})$"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    static let status = regex(#"^(?:muted|unmuted|mic(?:rophone)? (?:on|off)|video (?:is )?(?:on|off)|camera (?:is )?(?:on|off)|stummgeschaltet|nicht stummgeschaltet|stummschaltung aufgehoben|mikrofon (?:ist )?(?:an|aus|ein)|(?:kamera|video) (?:ist )?(?:an|aus|ein))$"#)
    static let role = regex(#"^(?:organizer|presenter|guest|external|co-?organizer|attendee|host|co-?host|interpreter|(?:mit)?organisator(?:in)?|referent(?:in)?|gast|extern|teilnehmer(?:in)?|moderator(?:in)?|dolmetscher(?:in)?)$"#)
    static let says = regex(#"^(?:speaking|talking|active speaker|now speaking|spricht(?: gerade)?)$"#)
    static let muted = regex(#"^(?:muted|stummgeschaltet|mic(?:rophone)? (?:is )?off|mikrofon (?:ist )?aus)$"#)
    static let unmuted = regex(#"^(?:unmuted|stummschaltung aufgehoben|nicht stummgeschaltet|mic(?:rophone)? (?:is )?on|mikrofon (?:ist )?(?:an|ein))$"#)
    static let hint = regex(#"^(?:context menu is available|has context menu|kontextmenü ist verfügbar)$"#)
    static let myself = regex(#"^myself video,\s*"#)
    static let badge = regex(#"^(?:[^,]*\b(?:network|connection|netzwerk|verbindung)\b[^,]*|[^,]*\bindicator|(?:raised hand|hand raised|pinned|spotlighted))\s*(?:,\s*|$)"#)
    static let selfTag = "you|me|sie|du|ich"
    static let meInLabel = regex("^(.{2,60}?)\\s*\\((?:\(selfTag))\\)")
    static let selfLabel = regex("^\\((?:\(selfTag))\\)$")
    static let rosterListName = regex(#"^(?:meeting )?(?:participants|attendees|people|in (?:this|the) meeting|teilnehm(?:er|ende)|personen|in dieser besprechung)(?![\p{L}])"#)
    static let windowTitle = try! NSRegularExpression(pattern: #"^([^|]+?)\s*\|\s*Microsoft Teams(?:\s+[-–—].*)?$"#)

    static let staticText: Set<String> = ["AXStaticText", "static", "label", "text", "paragraph", "heading", "caption"]
    static let tileRoles: Set<String> = ["menu item", "AXMenuItem"]
    static let imageRoles: Set<String> = ["image", "AXImage"]
    static let barRoles: Set<String> = ["tool bar", "menu bar", "title bar", "AXToolbar", "AXMenuBar"]
    static let rowRoles: Set<String> = ["tree item", "table row", "list item", "row", "AXRow"]
    static let listRoles: Set<String> = ["tree", "tree table", "table", "list", "list box", "outline", "AXOutline", "AXTable"]
    static let oneToOneButtons: Set<String> = ["hold-button", "transfer-button", "consultative-transfer-button"]
    /// While someone talks, the last child of their tile carries this class; it moves with the purple ring.
    static let talkingClass = "vdi-frame-occlusion"
    static let popups = "fluent-default-layer-host"
    static let rosterRow = "calling-roster-item-"
    static let rosterName = "roster-avatar-img-"

    static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    struct Tile {
        var name: String
        var speaking: Bool
        var me: Bool
        var muted: Bool?
    }

    /// Who's in the call and who's speaking, from Teams' call windows. `myNames` are names you
    /// might appear under (your account's full name), to tell your own tile apart.
    public static func read(_ windows: [CallWindowTree], myNames: [String] = []) -> CallReading {
        var speaking: [String] = [], participants: [String] = []
        var me: String?
        var byMute = false
        for window in windows {
            var call = false, oneToOne = false, unread = false
            var mutes: [String: Bool] = [:]
            var tiles: [Tile] = []
            window.tree.walk { node, _ in
                if node.i == "hangup-button" { call = true }
                if let id = node.i, oneToOneButtons.contains(id) { oneToOne = true }
            }
            window.tree.walk { node, up in
                if node.i == popups || up.contains(where: { $0.i == popups }) { return }
                let inStage = call && !up.contains(where: { barRoles.contains($0.r) })
                if inStage && imageRoles.contains(node.r) { imageMutes(node, into: &mutes) }
                var tile: Tile?
                if tileRoles.contains(node.r) {
                    tile = teamsTile(node, alone: inStage, mine: myNames)
                } else if inStage && imageRoles.contains(node.r) {
                    tile = ownTile(node, mine: myNames)
                }
                if var found = tile {
                    if talkingMark(node) { found.speaking = true }
                    participants.append(found.name)
                    tiles.append(found)
                    if found.speaking { speaking.append(found.name) }
                    if found.me { me = found.name }
                } else if inStage && tileRoles.contains(node.r) && (node.t ?? "").split(separator: ",").count >= 3 {
                    unread = true
                }
                if let listed = rosterName(node, up: up) { participants.append(listed) }
                let roster = inRoster(node, up: up)
                // "Rahul is speaking" counts only on a tile or a roster row, never in chat or captions.
                let personal = roster || tileRoles.contains(node.r) || up.contains { tileRoles.contains($0.r) }
                for label in node.texts {
                    for pattern in personal ? speakingPatterns : [] {
                        if let name = first(pattern, in: label) {
                            let cleaned = withoutStates(name)
                            if cleaned.count >= 2, !test(regex("^(\(selfTag))\\b"), cleaned) { speaking.append(cleaned) }
                        }
                    }
                    if roster, let persona = persona(label) {
                        participants.append(persona.name)
                        if persona.speaking { speaking.append(persona.name) }
                    }
                    if roster, let mine = first(meInLabel, in: label) {
                        me = clean(mine)
                        participants.append(clean(mine))
                    }
                }
            }
            // A 1:1 call: the other person, when nobody is marked (Teams marks less in 1:1s).
            if call && oneToOne && speaking.isEmpty {
                let others = unique(tiles.map(\.name)).filter { me == nil || low($0) != low(me!) }
                let titled = titleName(window.title)
                let other: String? = if let titled {
                    others.isEmpty || others.contains(where: { low($0) == low(titled) }) ? titled : nil
                } else {
                    others.count == 1 ? others[0] : nil
                }
                if let other {
                    speaking.append(other)
                    participants.append(other)
                }
            }
            // A group call with nobody marked: the only other person unmuted is the one talking.
            if call && !oneToOne && speaking.isEmpty && !unread {
                for index in tiles.indices {
                    if let muted = mutes[low(tiles[index].name)] { tiles[index].muted = muted }
                }
                let others = tiles.filter { !$0.me && (me == nil || low($0.name) != low(me!)) }
                let open = others.filter { $0.muted == false }
                if others.count >= 2 && others.allSatisfy({ $0.muted != nil }) && open.count == 1 {
                    speaking.append(open[0].name)
                    byMute = true
                }
            }
        }
        return CallReading(
            speaking: unique(speaking), participants: unique(participants.filter { $0.count >= 2 }), me: me, byMute: byMute)
    }

    static func talkingMark(_ tile: CallTreeNode) -> Bool {
        tile.k?.last?.c?.contains(talkingClass) ?? false
    }

    /// A video tile's person: "Dana Smith, Unmuted, Has context menu", with the name repeated in
    /// a static text inside on the Mac. Nil when the menu item isn't a tile.
    static func teamsTile(_ node: CallTreeNode, alone: Bool, mine: [String]) -> Tile? {
        let full = (node.t ?? node.d ?? "").precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
        let isMyself = test(myself, full)
        var label = replace(myself, in: full)
        while test(badge, label) { label = replace(badge, in: label) }
        var inner: [String] = [], heads: [String] = []
        var isRoot = true
        node.walk { child, _ in
            if isRoot { isRoot = false; return }
            let said = child.texts.map { $0.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces) }
            inner += said
            if staticText.contains(child.r) { heads += said }
        }
        let words = split(label)
        let leading = words.prefix(max(1, words.count - 1))
        let twoLabels = unique(heads.filter { !$0.isEmpty && leading.contains($0) }).count > 1
        for raw in twoLabels ? [] : heads {
            let own = ownLabel(raw)
            let head = own.flatMap { own in !label.hasPrefix(raw) && label.hasPrefix("\(own),") ? own : nil } ?? raw
            guard !head.isEmpty, label.hasPrefix(head), head != label || alone else { continue }
            var rest = String(label.dropFirst(head.count))
            rest = rest.replacingOccurrences(of: #"^\s*\([^()]*\)(?=\s*,)"#, with: "", options: .regularExpression)
            let run = rest.split(separator: ",", omittingEmptySubsequences: false).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let restTrimmed = rest.trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty && rest.range(of: #"^\s*,"#, options: .regularExpression) == nil && !inner.contains(restTrimmed) && !inner.contains(run) {
                continue
            }
            let name = clean(head)
            guard nameLike(name) else { continue }
            let fields = split(rest).filter { !$0.isEmpty }
            return Tile(
                name: name, speaking: fields.contains { test(says, $0) },
                me: isMyself || head != raw || test(meInLabel, head) || isMine(name, mine, loose: false),
                muted: fields.isEmpty ? nil : fields.contains { test(muted, $0) })
        }
        let fields = split(label)
        if heads.contains(where: { !$0.isEmpty && label.hasPrefix($0) }) || fields.count < 3 || !test(hint, fields.last ?? "") {
            return ownTile(node, mine: mine)
        }
        let name = clean(fields[0])
        guard nameLike(name) else { return nil }
        let rest = fields.dropFirst()
        let own = isMyself || test(meInLabel, fields[0]) || heads.contains { test(selfLabel, $0) } || isMine(name, mine, loose: false)
        return Tile(name: name, speaking: rest.contains { test(says, $0) }, me: own, muted: rest.contains { test(muted, $0) })
    }

    /// Your own tile, which on a Mac reads "Myself video, Name, …, Unmuted, Has context menu".
    static func ownTile(_ node: CallTreeNode, mine: [String]) -> Tile? {
        let fields = split((node.t ?? node.d ?? "").precomposedStringWithCompatibilityMapping).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard fields.count >= 3 else { return nil }
        guard let at = fields.indices.first(where: { isMine(fields[$0], mine, loose: $0 > 0 && $0 < fields.count - 1) }) else { return nil }
        let name = clean(fields[at])
        guard nameLike(name) else { return nil }
        let rest = fields[(at + 1)...]
        return Tile(
            name: name, speaking: rest.contains { test(says, $0) }, me: true,
            muted: rest.contains { test(muted, $0) } ? true : rest.contains { test(unmuted, $0) } ? false : nil)
    }

    /// What a tile's video image says about mute: "…, Unmuted, video is on, …, Dana Smith".
    static func imageMutes(_ node: CallTreeNode, into mutes: inout [String: Bool]) {
        let fields = split((node.t ?? node.d ?? "").precomposedStringWithCompatibilityMapping).filter { !$0.isEmpty }
        let isMuted = fields.contains { test(muted, $0) }
        guard isMuted != fields.contains(where: { test(unmuted, $0) }) else { return }
        for field in fields { mutes[low(field)] = isMuted }
    }

    /// The person in a People panel row, by Teams' element ids (the same in every language).
    static func rosterName(_ node: CallTreeNode, up: [CallTreeNode]) -> String? {
        guard node.i?.hasPrefix(rosterName) == true else { return nil }
        var name = (node.d ?? node.t ?? "").precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
        if name.isEmpty {
            node.walk { child, _ in
                if name.isEmpty, staticText.contains(child.r) {
                    name = (child.v ?? child.t ?? "").precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
                }
            }
        }
        let row = up.last { $0.i?.hasPrefix(rosterRow) == true }
        let said = (row?.t ?? row?.d ?? "").precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
        return nameLike(name) && (said == name || said.hasPrefix("\(name),")) ? name : nil
    }

    /// Whether an element sits in the People panel: a row inside a list named Participants, Attendees or People.
    static func inRoster(_ node: CallTreeNode, up: [CallTreeNode]) -> Bool {
        guard rowRoles.contains(node.r) || up.contains(where: { rowRoles.contains($0.r) }) else { return false }
        return up.contains { listRoles.contains($0.r) && test(rosterListName, ($0.d ?? $0.t ?? "").trimmingCharacters(in: .whitespaces)) }
    }

    /// "Dana Smith, Organizer, Unmuted" → Dana Smith; "Smith, Dana, Organizer, Unmuted" → Smith, Dana.
    static func persona(_ label: String) -> (name: String, speaking: Bool)? {
        let fields = split(label.precomposedStringWithCompatibilityMapping)
        guard let state = fields.firstIndex(where: { test(status, $0) }), state >= 1 else { return nil }
        var before = Array(fields[..<state])
        while before.count > 1, test(role, before.last!) { before.removeLast() }
        let name = clean(before.joined(separator: ", "))
        guard (2...60).contains(name.count) else { return nil }
        return (name, fields.contains { test(says, $0) })
    }

    /// A 1:1 call's window is titled with the other person's name: "Anna Becker | Microsoft Teams".
    static func titleName(_ title: String?) -> String? {
        guard let title, let name = first(windowTitle, in: title.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces))
        else { return nil }
        let cleaned = clean(name)
        guard (2...60).contains(cleaned.count), cleaned.contains(where: \.isLetter),
            cleaned.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789+:/@")) == nil,
            cleaned.split(separator: " ").count <= 5
        else { return nil }
        return cleaned
    }

    // MARK: Text helpers

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(
            of: "\\s*\\((?:organizer|presenter|guest|external|organisator(?:in)?|referent(?:in)?|gast|extern|\(selfTag))\\)", with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        .replacingOccurrences(of: #"[,.:;]+$"#, with: "", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
    }

    /// A name caught by a "…, speaking" pattern without the states and roles before that word:
    /// "Smith, Dana, Muted" → "Smith, Dana".
    static func withoutStates(_ text: String) -> String {
        var fields = split(text)
        while fields.count > 1, let last = fields.last, test(status, last) || test(role, last) { fields.removeLast() }
        return clean(fields.joined(separator: ", "))
    }

    static func nameLike(_ text: String) -> Bool {
        (2...60).contains(text.count) && text.contains(where: \.isLetter) && text.rangeOfCharacter(from: CharacterSet(charactersIn: "+0123456789")) == nil
    }

    /// "Christa, Ich": your own tile's label adds a short word after the name.
    static func ownLabel(_ text: String) -> String? {
        guard let match = try? NSRegularExpression(pattern: #"^(.+?),\s*(\p{L}{1,5})$"#).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    static func isMine(_ word: String, _ mine: [String], loose: Bool) -> Bool {
        let a = low(clean(word)).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let named = loose && word.trimmingCharacters(in: .whitespaces).split(separator: " ").allSatisfy { !($0.first?.isLowercase ?? false) }
        return mine.contains { m in
            let b = low(m).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            let squash = { (s: String) in s.replacingOccurrences(of: #"[\s._-]+"#, with: "", options: .regularExpression) }
            return b.count >= 2 && (a == b || named && (a.hasPrefix("\(b) ") || squash(a) == squash(b)))
        }
    }

    static func split(_ text: String) -> [String] {
        text.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func low(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased().trimmingCharacters(in: .whitespaces)
    }

    static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for name in names where seen.insert(name.lowercased()).inserted { out.append(name) }
        return out
    }

    static func test(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func first(_ regex: NSRegularExpression, in text: String) -> String? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), match.numberOfRanges > 1,
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    static func replace(_ regex: NSRegularExpression, in text: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }
}

/// Turns readings of the call app, taken a few times a second, into speaking marks (M1.4).
public struct SpeakingTimeline: Sendable {
    /// Readings further apart than this don't join into one mark.
    public let gap: Double
    private var open: [String: (start: Double, last: Double)] = [:]
    public private(set) var marks: [SpeakingMark] = []
    /// Everyone seen in the call, in order of first sight.
    public private(set) var participants: [String] = []
    public private(set) var me: String?

    public init(gap: Double = 1.5) {
        self.gap = gap
    }

    /// Adds a reading taken at `time` (seconds from the meeting's start). Your own name is left out:
    /// the Me track already says when you talk.
    public mutating func add(_ reading: CallReading, at time: Double, myNames: [String] = []) {
        if let me = reading.me { self.me = me }
        for name in reading.participants where !participants.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            participants.append(name)
        }
        let mine = Set((myNames + [me].compactMap { $0 }).map { $0.lowercased() })
        let now = Set(reading.speaking.filter { !mine.contains($0.lowercased()) })
        for (name, span) in open where !now.contains(name) || time - span.last > gap {
            close(name, at: min(time, span.last + gap / 2))
        }
        for name in now {
            if let span = open[name] { open[name] = (span.start, time) } else { open[name] = (time, time) }
        }
    }

    /// Closes every open mark, at the end of the meeting.
    public mutating func finish(at time: Double) {
        for name in open.keys { close(name, at: min(time, open[name]!.last + gap / 2)) }
    }

    private mutating func close(_ name: String, at end: Double) {
        guard let span = open.removeValue(forKey: name) else { return }
        marks.append(SpeakingMark(name: name, start: span.start, end: max(end, span.start + 0.25)))
    }

    /// The other participants: everyone seen but you.
    public var others: [String] {
        participants.filter { me == nil || $0.caseInsensitiveCompare(me!) != .orderedSame }
    }
}

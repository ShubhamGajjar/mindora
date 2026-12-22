import Foundation

/// MQ4: every summary point checked against the transcript, in code. For each point with a
/// `[mm:ss]`, the transcript ±45 s around it (and the text of a slide it names or that was up then)
/// must hold the point's checkable parts: numbers (15k = 15,000 = "fifteen thousand", "dedh lakh"),
/// dates and weekdays, money and percentages, names and quoted words. Names also count when
/// they're a speaker, an attendee, a People alias or a listed term (MQ2). A point without a time
/// is checked against the whole transcript. Only these parts are checked, never the wording, so a
/// paraphrase isn't flagged. A point that fails moves under "Not found in the transcript"; nothing
/// is dropped.
public enum SummaryCheck {
    /// Seconds either side of a cited time.
    public static let window: Double = 45

    /// What a point is checked against.
    public struct Context: Sendable {
        public var transcript: [TranscriptSegment]
        public var slides: [MeetingSummarizer.Slide]
        /// Speakers, attendees, People aliases and listed terms.
        public var names: [String]
        /// The meeting's day, for "Friday" and "kal".
        public var date: Date
        public var timeZone: TimeZone

        public init(
            transcript: [TranscriptSegment], slides: [MeetingSummarizer.Slide] = [], names: [String] = [], date: Date,
            timeZone: TimeZone = .current
        ) {
            self.transcript = transcript.filter { !$0.isPartial }
            self.slides = slides
            self.names = names
            self.date = date
            self.timeZone = timeZone
        }
    }

    /// A part of a point that has to be found.
    public enum Atom: Sendable, Equatable, Hashable {
        case number(Double, text: String)
        case weekday(Int, text: String)
        case relativeDay(Int, text: String)
        case monthDay(month: Int, day: Int, text: String)
        case name(String)
        case quote(String)

        /// As the note shows it under "Not found in the transcript".
        public var text: String {
            switch self {
            case .number(_, let text), .weekday(_, let text), .relativeDay(_, let text), .monthDay(_, _, let text): text
            case .name(let name): name
            case .quote(let quote): "\u{201C}\(quote)\u{201D}"
            }
        }
    }

    /// One point's verdict: the parts that couldn't be found (empty: it's supported).
    public struct Verdict: Sendable, Equatable {
        public var missing: [String]
        public var checked: Bool
        public var supported: Bool { missing.isEmpty }
    }

    // MARK: Checking a summary

    /// What `apply` did, for the counts.
    public struct Report: Sendable, Equatable {
        /// Points that had something to check.
        public var checked = 0
        public var flagged = 0
        /// Due dates taken off because no date was said near the task.
        public var dueDropped = 0
    }

    /// The summary with every point that fails moved under `unverified`, due dates said nowhere
    /// near their task taken off, and what was done. A summary that ignored the format is left as it is.
    public static func apply(to summary: MeetingSummary, context: Context) -> (summary: MeetingSummary, report: Report) {
        guard !summary.unformatted else { return (summary, Report()) }
        var result = summary
        var report = Report()
        var unverified = summary.unverified

        func check(_ text: String, section: String, kind: UnverifiedPoint.Kind, index: Int? = nil) -> Bool {
            let verdict = self.verdict(for: text, context: context)
            if verdict.checked { report.checked += 1 }
            guard !verdict.supported else { return true }
            report.flagged += 1
            unverified.append(UnverifiedPoint(section: section, text: text, missing: verdict.missing, kind: kind, index: index))
            return false
        }

        result.decisions = summary.decisions.filter { check($0, section: "Decisions", kind: .decision) }
        result.sections = summary.sections.map { section in
            SummarySection(title: section.title, lines: section.lines.filter { check($0, section: section.title, kind: .section) })
        }
        result.notes = summary.notes.enumerated().map { index, note in
            ExpandedNote(line: note.line, bullets: note.bullets.filter { check($0, section: "Your notes", kind: .note, index: index) })
        }
        result.slides = summary.slides.map { slide in
            SlideSummary(
                number: slide.number, bullets: slide.bullets.filter { check($0, section: "Slide \(slide.number)", kind: .slide, index: slide.number) },
                quote: slide.quote.flatMap { quote in check(quote, section: "Slide \(slide.number)", kind: .slideQuote, index: slide.number) ? quote : nil })
        }
        var actions: [ActionItem] = []
        for var item in summary.actionItems {
            let owned = ownerSupported(item.owner, context: context)
            let verdict = self.verdict(for: item.task, context: context)
            if verdict.checked || item.owner != nil || item.due != nil { report.checked += 1 }
            var missing = verdict.missing
            if !owned, let owner = item.owner { missing.insert(owner, at: 0) }
            if let due = item.due {
                switch dueSupport(due, near: item.task, context: context) {
                case .supported: break
                case .noDateSaid:
                    item.due = nil
                    report.dueDropped += 1
                case .otherDate:
                    missing.append(due)
                }
            }
            if missing.isEmpty {
                actions.append(item)
            } else {
                report.flagged += 1
                unverified.append(UnverifiedPoint(
                    section: "Action items", text: actionText(item), missing: missing, kind: .actionItem, action: item))
            }
        }
        result.actionItems = actions
        result.unverified = unverified
        return (result, report)
    }

    /// "Owner: task" as the note writes an action item.
    static func actionText(_ item: ActionItem) -> String {
        (item.owner.map { "\($0): " } ?? "") + item.task
    }

    // MARK: One point

    /// The parts of `text` that can't be found near the times it cites (or anywhere, without one).
    public static func verdict(for text: String, context: Context) -> Verdict {
        let times = citedTimes(in: text)
        let stripped = withoutTimes(text)
        let atoms = atoms(in: stripped)
        guard !atoms.isEmpty else { return Verdict(missing: [], checked: false) }
        let evidence = Evidence(window(times: times, slides: slideNumbers(in: stripped), context: context))
        let missing = atoms.filter { !found($0, in: evidence, context: context) }.map(\.text)
        return Verdict(missing: missing, checked: true)
    }

    /// The transcript lines (and slide text) a point is checked against: ±45 s around each cited
    /// time, or everything when it cites none.
    static func window(times: [Double], slides named: [Int], context: Context) -> String {
        var parts: [String] = []
        if times.isEmpty {
            parts = context.transcript.map { "\($0.displayName): \($0.text)" }
            parts += context.slides.map { [$0.title ?? "", $0.text].joined(separator: " ") }
        } else {
            for line in context.transcript where times.contains(where: { line.end >= $0 - window && line.start <= $0 + window }) {
                parts.append("\(line.displayName): \(line.text)")
            }
            let ordered = context.slides.sorted { $0.start < $1.start }
            for (index, slide) in ordered.enumerated() {
                let next = index + 1 < ordered.count ? ordered[index + 1].start : .infinity
                let upThen = times.contains { slide.start <= $0 + window && next >= $0 - window }
                if upThen || named.contains(slide.number) { parts.append([slide.title ?? "", slide.text].joined(separator: " ")) }
            }
        }
        return parts.joined(separator: "\n")
    }

    /// The window's words and numbers, worked out once per point.
    struct Evidence {
        let text: String
        let lower: String
        let words: [String]
        let keys: Set<String>
        let numbers: [Double]
        let weekdays: Set<Int>
        let offsets: Set<Int>
        /// Days of the month said: 1–31 in digits or words, and ordinals ("nineteenth", "19th").
        let days: Set<Int>
        /// Months said by name ("may" and "march" only before a number: they're common words).
        let months: Set<Int>

        init(_ text: String) {
            self.text = text
            lower = text.lowercased()
            words = Eval.words(text)
            keys = Set(words.map(LooseSpelling.key))
            numbers = SummaryCheck.numbers(in: text).map(\.value)
            weekdays = SummaryCheck.weekdays(in: words)
            offsets = SummaryCheck.relativeDays(in: words, text: text.lowercased())
            var days = Set(numbers.filter { $0 >= 1 && $0 <= 31 && $0 == $0.rounded() }.map { Int($0) })
            for (index, word) in words.enumerated() {
                let digits = word.prefix { $0.isNumber }
                if !digits.isEmpty, ["st", "nd", "rd", "th"].contains(String(word.dropFirst(digits.count))), let day = Int(digits), (1...31).contains(day) {
                    days.insert(day)
                } else if let ordinal = SummaryCheck.ordinals[word] {
                    let tens = index > 0 ? (words[index - 1] == "twenty" ? 20 : words[index - 1] == "thirty" ? 30 : 0) : 0
                    days.insert(ordinal + (ordinal < 10 ? tens : 0))
                }
            }
            self.days = days
            var months = Set<Int>()
            for (index, word) in words.enumerated() {
                guard let month = SummaryCheck.months[word] else { continue }
                if word == "may" || word == "march" || word == "mar" {
                    let next = index + 1 < words.count ? words[index + 1] : ""
                    guard next.first?.isNumber == true || SummaryCheck.ordinals[next] != nil else { continue }
                }
                months.insert(month)
            }
            self.months = months
        }
    }

    static let ordinals: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10,
        "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14, "fifteenth": 15, "sixteenth": 16, "seventeenth": 17,
        "eighteenth": 18, "nineteenth": 19, "twentieth": 20, "thirtieth": 30,
    ]

    static func found(_ atom: Atom, in evidence: Evidence, context: Context) -> Bool {
        switch atom {
        case .number(let value, _):
            return evidence.numbers.contains { close($0, value) }
        case .weekday(let weekday, _):
            if evidence.weekdays.contains(weekday) { return true }
            return evidence.offsets.contains { offset in self.weekday(context.date, plus: offset, in: context.timeZone) == weekday }
        case .relativeDay(let offset, _):
            if evidence.offsets.contains(offset) { return true }
            return evidence.weekdays.contains(weekday(context.date, plus: offset, in: context.timeZone))
        case .monthDay(let month, let day, _):
            if evidence.days.contains(day) { return true }
            guard let date = resolve(month: month, day: day, after: context.date, in: context.timeZone) else { return false }
            let weekday = self.weekday(date, plus: 0, in: context.timeZone)
            if evidence.weekdays.contains(weekday), daysBetween(context.date, date, in: context.timeZone) <= 7 { return true }
            return evidence.offsets.contains { daysBetween(context.date, date, in: context.timeZone) == $0 }
        case .name(let name):
            return nameFound(name, in: evidence, known: context.names)
        case .quote(let quote):
            let words = Eval.words(quote)
            guard !words.isEmpty else { return true }
            let present = words.filter { evidence.keys.contains(LooseSpelling.key($0)) }.count
            return Double(present) / Double(words.count) >= 0.8
        }
    }

    /// Numbers match when equal, or within 2% at a thousand and up (the summary rounds "14,800" to "15k").
    static func close(_ a: Double, _ b: Double) -> Bool {
        if a == b { return true }
        guard max(abs(a), abs(b)) >= 1_000 else { return abs(a - b) < 0.001 }
        return abs(a - b) / max(abs(a), abs(b)) <= 0.02
    }

    // MARK: Names and owners

    /// A name is fine when it's known (a speaker, an attendee, an alias, a listed term) or said in the window.
    static func nameFound(_ name: String, in evidence: Evidence, known: [String]) -> Bool {
        let parts = Eval.words(name)
        guard !parts.isEmpty else { return true }
        if parts.allSatisfy({ evidence.keys.contains(LooseSpelling.key($0)) }) { return true }
        return known.contains { looselySame(name, $0) }
    }

    /// "Priya" and "Priya Sharma", "Ravi" and "Ravee", "Sharma" and "Priya Sharma".
    static func looselySame(_ a: String, _ b: String) -> Bool {
        let x = Eval.words(a), y = Eval.words(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let shorter = x.count <= y.count ? x : y
        let longer = x.count <= y.count ? y : x
        // Every word of the shorter name is a word of the longer one, loosely spelled.
        let keys = Set(longer.map(LooseSpelling.key))
        if shorter.allSatisfy({ keys.contains(LooseSpelling.key($0)) }) { return true }
        if shorter.count == 1, longer.count == 1, shorter[0].count >= 5 {
            return CorrectionLearner.editDistance(shorter[0], longer[0]) <= 1
        }
        return false
    }

    /// An action item's owner must be a speaker, an attendee, "Me" or "Them".
    static func ownerSupported(_ owner: String?, context: Context) -> Bool {
        guard let owner = owner?.trimmingCharacters(in: .whitespaces), !owner.isEmpty else { return true }
        let known = Array(Set(context.transcript.map(\.displayName))) + context.names
        func isKnown(_ name: String) -> Bool {
            let lower = name.lowercased()
            if ["me", "them", "everyone", "all", "team", "the team", "both", "we", "us", "i"].contains(lower) { return true }
            return known.contains { looselySame(name, $0) }
        }
        if isKnown(owner) { return true }
        // "Priya and Ravi", "Priya, Ravi & Me": each of them.
        let parts = owner.replacingOccurrences(of: " and ", with: ",").split(whereSeparator: { $0 == "," || $0 == "&" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.count > 1 && parts.allSatisfy(isKnown)
    }

    // MARK: Due dates

    public enum DueSupport: Sendable, Equatable {
        case supported
        /// No date or day was said near the task: the date came from the model alone.
        case noDateSaid
        /// Days were said, and none of them is this date.
        case otherDate
    }

    /// Whether a due date (`YYYY-MM-DD`) has a date phrase behind it near the task's time.
    public static func dueSupport(_ due: String, near task: String, context: Context) -> DueSupport {
        let evidence = Evidence(window(times: citedTimes(in: task), slides: [], context: context))
        guard let date = isoDate(due, in: context.timeZone) else { return .noDateSaid }
        let offset = daysBetween(context.date, date, in: context.timeZone)
        let weekday = self.weekday(date, plus: 0, in: context.timeZone)
        let vague = vaguePhrases.contains { contains($0, in: evidence.lower) }
        let calendar = Calendar.gregorian(in: context.timeZone)
        let monthDay = !evidence.months.isEmpty && !evidence.days.isEmpty
        let anyPhrase = !evidence.weekdays.isEmpty || !evidence.offsets.isEmpty || vague || monthDay
        guard anyPhrase else { return .noDateSaid }
        if evidence.offsets.contains(offset) { return .supported }
        if evidence.weekdays.contains(weekday), offset >= 0, offset <= 13 { return .supported }
        if evidence.months.contains(calendar.component(.month, from: date)), evidence.days.contains(calendar.component(.day, from: date)) {
            return .supported
        }
        // "next week", "end of the month": a date the phrase can't pin down, so it stands.
        if vague { return .supported }
        return .otherDate
    }

    /// Phrases that name a time without pinning a day.
    static let vaguePhrases = [
        "next week", "this week", "end of the week", "end of week", "end of the month", "end of month", "eow", "eod", "eom", "next month",
        "agle hafte", "agle hafta", "is hafte", "agle mahine", "mahine ke end", "aavta athvadiye", "aavte athvadiye",
    ]

    // MARK: Finding the parts

    /// The parts of a point to find: numbers, days and dates, names, quotes. Slide numbers, clock
    /// times, years and "1:1" aren't checked.
    public static func atoms(in text: String) -> [Atom] {
        var atoms: [Atom] = []
        var rest = text
        // Quotes first, and out of the rest: their words are checked together.
        for quote in quotes(in: text) {
            atoms.append(.quote(quote))
            rest = rest.replacingOccurrences(of: quote, with: " ")
        }
        rest = rest.replacingOccurrences(of: #"(?i)\bslides?\s+\d+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\b\d{1,2}:\d{2}\b"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\b\d{4}-\d{2}-\d{2}\b"#, with: " ", options: .regularExpression)
        for number in numbers(in: rest) where number.value >= 2 && !(number.value >= 1_900 && number.value <= 2_100 && number.text.count == 4) {
            if !atoms.contains(where: { if case .number(let value, _) = $0 { value == number.value } else { false } }) {
                atoms.append(.number(number.value, text: number.text))
            }
        }
        let lower = rest.lowercased()
        for raw in rest.split(whereSeparator: { $0.isWhitespace }) {
            let token = raw.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
            let word = token.lowercased()
            // Full names in any case; "Fri", "Sat" only capitalized ("sat", "sun" are words).
            if let weekday = weekdayNames[word] ?? (token.first?.isUppercase == true ? weekdayAbbreviations[word] : nil),
                !atoms.contains(.weekday(weekday, text: token))
            {
                atoms.append(.weekday(weekday, text: token))
            }
        }
        for (phrase, offset) in relativePhrases where phrase.count > 3 && contains(phrase, in: lower) {
            // "day after tomorrow" holds "tomorrow": the longer phrase wins, as on the evidence's
            // side (MQ review fix: it was flagged as missing "tomorrow").
            if phrase == "tomorrow", contains("day after tomorrow", in: lower),
                !contains("tomorrow", in: lower.replacingOccurrences(of: "day after tomorrow", with: " "))
            {
                continue
            }
            atoms.append(.relativeDay(offset, text: phrase))
        }
        for match in monthDays(in: rest) { atoms.append(.monthDay(month: match.month, day: match.day, text: match.text)) }
        for name in names(in: rest) { atoms.append(.name(name)) }
        return atoms
    }

    /// Quoted words of two or more words: "…", “…”.
    static func quotes(in text: String) -> [String] {
        var found: [String] = []
        for pattern in [#"\u{201C}([^\u{201D}]{3,300})\u{201D}"#, #""([^"]{3,300})""#] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let quote = String(text[range]).trimmingCharacters(in: .whitespaces)
                if quote.split(separator: " ").count >= 2 { found.append(quote) }
            }
        }
        return found
    }

    // MARK: Numbers

    /// Numbers written in digits ("15,000", "$1.5m", "30%", "2 lakh") or words ("fifteen thousand",
    /// "two point five million", "dedh lakh"), with their values.
    public static func numbers(in text: String) -> [(value: Double, text: String)] {
        var found: [(value: Double, text: String)] = []
        let pattern = #"(?i)(?<![\p{L}\d.])[$₹€£]?\s?(\d{1,3}(?:,\d{2,3})+|\d+)(?:\.(\d+))?\s?(k|m|mn|bn|b|million|billion|thousand|lakhs?|crores?|cr|%|percent)?(?![\p{L}\d])"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let whole = Range(match.range, in: text), let digits = Range(match.range(at: 1), in: text) else { continue }
                var value = Double(text[digits].replacingOccurrences(of: ",", with: "")) ?? 0
                if let fraction = Range(match.range(at: 2), in: text) { value += Double("0." + text[fraction]) ?? 0 }
                if let unit = Range(match.range(at: 3), in: text) { value *= multiplier(String(text[unit]).lowercased()) }
                found.append((value, String(text[whole]).trimmingCharacters(in: .whitespaces)))
            }
        }
        found += numberWords(in: text)
        return found
    }

    static func multiplier(_ unit: String) -> Double {
        switch unit {
        case "k", "thousand": 1_000
        case "m", "mn", "million": 1_000_000
        case "b", "bn", "billion": 1_000_000_000
        case "lakh", "lakhs": 100_000
        case "crore", "crores", "cr": 10_000_000
        default: 1
        }
    }

    static let units: [String: Double] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11,
        "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    static let scales: [String: Double] = [
        "hundred": 100, "thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000, "lakh": 100_000, "lakhs": 100_000,
        "crore": 10_000_000, "crores": 10_000_000, "sau": 100, "hazaar": 1_000, "hazar": 1_000, "hajar": 1_000,
    ]
    /// Hindi counts, read only before a scale ("do lakh", "dedh hazaar"): alone they're common words.
    static let hindiUnits: [String: Double] = [
        "ek": 1, "do": 2, "teen": 3, "char": 4, "chaar": 4, "paanch": 5, "panch": 5, "saat": 7, "aath": 8, "nau": 9, "das": 10,
        "bees": 20, "pachaas": 50, "pachas": 50, "dedh": 1.5, "dhai": 2.5, "dhaai": 2.5, "sava": 1.25,
    ]

    /// Runs of number words, as values.
    static func numberWords(in text: String) -> [(value: Double, text: String)] {
        // Words, with "|" wherever digits or punctuation stand between them: "fifteen thousand,
        // 1.5 million" is two numbers, never one.
        var words: [String] = []
        var current = ""
        for character in text.lowercased() {
            if character.isLetter {
                current.append(character)
                continue
            }
            if !current.isEmpty { words.append(current) }
            current = ""
            if character != " " && character != "-" && character != "\t" { words.append("|") }
        }
        if !current.isEmpty { words.append(current) }
        var found: [(value: Double, text: String)] = []
        var index = 0
        while index < words.count {
            var total = 0.0, current = 0.0
            var used: [String] = []
            var any = false
            var decimal: Double?
            // The unit just before, and whether a scale word came: "five six" and "ten and twelve"
            // are two numbers each, never 11 or 22 (MQ review fix); "twenty five" and "two hundred
            // and five" stay one.
            var lastUnit: Double?
            var sawScale = false
            var j = index
            while j < words.count {
                let word = words[j]
                if let unit = units[word] {
                    if let place = decimal {
                        current += unit * place
                        decimal = place / 10
                    } else if let previous = lastUnit, !(previous >= 20 && previous < 100 && previous.truncatingRemainder(dividingBy: 10) == 0 && unit < 10) {
                        break
                    } else {
                        current += unit
                    }
                    lastUnit = decimal == nil ? unit : nil
                    any = true
                } else if let unit = hindiUnits[word], j + 1 < words.count, scales[words[j + 1]] != nil {
                    current += unit
                    lastUnit = nil
                    any = true
                } else if let scale = scales[word], any || current > 0 {
                    if scale == 100 {
                        current = max(current, 1) * scale
                    } else {
                        total += max(current, 1) * scale
                        current = 0
                    }
                    lastUnit = nil
                    sawScale = true
                } else if word == "point", any, decimal == nil {
                    decimal = 0.1
                    lastUnit = nil
                } else if word == "and", any, sawScale, j + 1 < words.count, let next = units[words[j + 1]], next < 100 {
                    // "two hundred and five"
                    lastUnit = nil
                } else {
                    break
                }
                used.append(word)
                j += 1
            }
            if any, !used.isEmpty {
                found.append((total + current, used.joined(separator: " ")))
                index = j
            } else {
                index += 1
            }
        }
        return found
    }

    // MARK: Days and dates

    static let weekdayNames: [String: Int] = [
        "sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7,
        // Hindi and Gujarati.
        "ravivar": 1, "somvar": 2, "mangalvar": 3, "budhvar": 4, "guruvar": 5, "shukravar": 6, "shanivar": 7,
    ]

    static let weekdayAbbreviations: [String: Int] = [
        "sun": 1, "mon": 2, "tue": 3, "tues": 3, "wed": 4, "thu": 5, "thurs": 5, "fri": 6, "sat": 7,
    ]

    /// Phrases and how many days after the meeting they mean.
    static let relativePhrases: [(String, Int)] = [
        ("day after tomorrow", 2), ("tomorrow", 1), ("today", 0), ("tonight", 0), ("this evening", 0), ("parso", 2), ("kal", 1),
        ("kale", 1), ("aaj", 0), ("aavtikale", 1),
    ]

    static func weekdays(in words: [String]) -> Set<Int> {
        Set(words.compactMap { weekdayNames[$0] })
    }

    static func relativeDays(in words: [String], text: String) -> Set<Int> {
        var offsets = Set<Int>()
        for (phrase, offset) in relativePhrases where contains(phrase, in: text) {
            // "day after tomorrow" also holds "tomorrow": the longer phrase wins.
            if phrase == "tomorrow", contains("day after tomorrow", in: text), !text.replacingOccurrences(of: "day after tomorrow", with: "").contains("tomorrow") {
                continue
            }
            offsets.insert(offset)
        }
        return offsets
    }

    /// Whether `phrase` is in `text` as whole words.
    static func contains(_ phrase: String, in text: String) -> Bool {
        text.range(of: #"(?<![\p{L}])"# + NSRegularExpression.escapedPattern(for: phrase) + #"(?![\p{L}])"#, options: .regularExpression) != nil
    }

    static let months: [String: Int] = [
        "january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6, "july": 7, "august": 8, "september": 9, "october": 10,
        "november": 11, "december": 12, "jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "sept": 9,
        "oct": 10, "nov": 11, "dec": 12,
    ]

    /// "Dec 19", "19 December", "December 19th": capitalized month names only ("may 5" is a verb).
    static func monthDays(in text: String) -> [(month: Int, day: Int, text: String)] {
        var found: [(month: Int, day: Int, text: String)] = []
        let names = months.keys.sorted { $0.count > $1.count }.map(\.capitalized).joined(separator: "|")
        for pattern in [#"\b(\#(names))\.?\s+(\d{1,2})(?:st|nd|rd|th)?\b"#, #"\b(\d{1,2})(?:st|nd|rd|th)?\s+(?:of\s+)?(\#(names))\b"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let whole = Range(match.range, in: text), let a = Range(match.range(at: 1), in: text), let b = Range(match.range(at: 2), in: text)
                else { continue }
                let (monthText, dayText) = Int(text[a]) == nil ? (text[a], text[b]) : (text[b], text[a])
                guard let month = months[monthText.lowercased()], let day = Int(dayText), (1...31).contains(day) else { continue }
                found.append((month, day, String(text[whole])))
            }
        }
        return found
    }

    static func weekday(_ date: Date, plus days: Int, in timeZone: TimeZone) -> Int {
        let calendar = Calendar.gregorian(in: timeZone)
        let moved = calendar.date(byAdding: .day, value: days, to: date) ?? date
        return calendar.component(.weekday, from: moved)
    }

    static func daysBetween(_ from: Date, _ to: Date, in timeZone: TimeZone) -> Int {
        let calendar = Calendar.gregorian(in: timeZone)
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: from), to: calendar.startOfDay(for: to)).day ?? 0
    }

    /// The next `month`/`day` on or after the meeting.
    static func resolve(month: Int, day: Int, after date: Date, in timeZone: TimeZone) -> Date? {
        let calendar = Calendar.gregorian(in: timeZone)
        let year = calendar.component(.year, from: date)
        for candidate in [year, year + 1] {
            if let resolved = calendar.date(from: DateComponents(year: candidate, month: month, day: day)),
                resolved >= calendar.startOfDay(for: date)
            {
                return resolved
            }
        }
        return nil
    }

    static func isoDate(_ text: String, in timeZone: TimeZone) -> Date? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.gregorian(in: timeZone).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    // MARK: Times and names

    /// The seconds of each `[mm:ss]` or `[h:mm:ss]` (also "[10:52, 11:15]").
    public static func citedTimes(in text: String) -> [Double] {
        var times: [Double] = []
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") {
            for stamp in rest[rest.index(after: open)..<close].split(separator: ",") {
                if let seconds = MeetingNote.seconds(Substring(stamp.trimmingCharacters(in: .whitespaces))) { times.append(Double(seconds)) }
            }
            rest = rest[rest.index(after: close)...]
        }
        return times
    }

    /// The text without its time brackets and links.
    static func withoutTimes(_ text: String) -> String {
        text.replacingOccurrences(of: #"\(\[[\d:, ]+\]\([^)]*\)\)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[[\d:, ]+\]"#, with: " ", options: .regularExpression)
    }

    /// The slides a point names ("Slide 3").
    static func slideNumbers(in text: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)\bslides?\s+(\d+)"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) }
        }
    }

    /// Capitalized words that read as names: "Priya", "Priya Sharma", "Acme Corp". Words that start
    /// a sentence, days, months, "I", acronyms and common words aren't names.
    static func names(in text: String) -> [String] {
        var found: [String] = []
        var run: [String] = []
        var sentenceStart = true
        func flush() {
            if !run.isEmpty { found.append(run.joined(separator: " ")) }
            run = []
        }
        for raw in text.split(whereSeparator: { $0.isWhitespace }) {
            let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'‘’()[]*_,;:!?.…"))
            let endsSentence = raw.last.map { ".!?:".contains($0) } ?? false
            let isName: Bool = {
                guard let first = token.first, first.isUppercase, token.count >= 2 else { return false }
                if token.allSatisfy({ $0.isUppercase || $0.isNumber }) { return false }  // Acronyms, "Q3".
                if token.contains(where: \.isNumber) { return false }
                let lower = token.lowercased()
                if weekdayNames[lower] != nil || months[lower] != nil || commonCapitalized.contains(lower) { return false }
                return !sentenceStart
            }()
            if isName {
                run.append(token)
            } else {
                flush()
            }
            if raw.last == "," || raw.last == ";" { flush() }
            sentenceStart = endsSentence || token.isEmpty && sentenceStart
            if endsSentence { flush() }
        }
        flush()
        // "Me" and "Them" are the note's own words.
        return found.filter { !["me", "them"].contains($0.lowercased()) }
    }

    /// Words a summary capitalizes that aren't names.
    static let commonCapitalized: Set<String> = [
        "i", "me", "them", "we", "you", "they", "he", "she", "it", "the", "a", "an", "slide", "slides", "none", "summary", "decisions",
        "action", "items", "notes", "agreed", "decided", "will", "to", "and", "or", "but", "also", "next", "follow-up", "follow-ups",
        "done", "open", "dropped", "still", "english", "hindi", "gujarati", "hinglish", "gujlish", "ok", "okay", "yes", "no", "eod",
    ]
}

/// A summary point the check couldn't back up (MQ4), shown under "Not found in the transcript"
/// with what couldn't be found. It keeps where it came from, so the local model's second look
/// can put it back.
public struct UnverifiedPoint: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case decision, section, note, slide, slideQuote, actionItem
    }

    /// "Decisions", a template section's title, "Your notes", "Slide 3", "Action items".
    public var section: String
    public var text: String
    /// What couldn't be found: "15,000", "Friday", "Priya".
    public var missing: [String]
    public var kind: Kind
    /// The note's index (for a note's bullet) or the slide's number.
    public var index: Int?
    /// The action item itself, for `kind == .actionItem`.
    public var action: ActionItem?

    public init(section: String, text: String, missing: [String], kind: Kind, index: Int? = nil, action: ActionItem? = nil) {
        self.section = section
        self.text = text
        self.missing = missing
        self.kind = kind
        self.index = index
        self.action = action
    }
}

extension Calendar {
    /// Gregorian in `timeZone`, for dates said in a meeting.
    static func gregorian(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

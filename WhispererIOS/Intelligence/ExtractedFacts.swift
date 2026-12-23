//
//  ExtractedFacts.swift
//  WhispererIOS
//
//  The model-agnostic shape one extraction pass yields, before validation. Both the
//  Foundation Models path and tests produce this, so `EvidenceValidator` can be tested
//  without a language model.
//

import Foundation

nonisolated struct ExtractedFacts: Sendable, Equatable {
    nonisolated struct Item: Sendable, Equatable {
        var text: String
        var sourceIDs: [SegmentKey]
    }

    nonisolated struct Action: Sendable, Equatable {
        var task: String
        var owner: String?
        var dueDate: String?
        var sourceIDs: [SegmentKey]
    }

    var topics: [Item] = []
    var decisions: [Item] = []
    var actions: [Action] = []
    var openQuestions: [Item] = []
    var highlights: [Item] = []

    static let empty = ExtractedFacts()

    var itemCount: Int { topics.count + decisions.count + actions.count + openQuestions.count + highlights.count }
    var isEmpty: Bool { itemCount == 0 }

    /// Concatenates chunk results, deduplicating by normalized text and unioning the
    /// source ids of duplicates (overlapping chunks report the same fact twice).
    static func merge(_ parts: [ExtractedFacts]) -> ExtractedFacts {
        func mergeItems(_ lists: [[Item]]) -> [Item] {
            var out: [Item] = []
            var index: [String: Int] = [:]
            for item in lists.joined() {
                let key = TextNormalizer.fold(item.text)
                guard !key.isEmpty else { continue }
                if let i = index[key] {
                    out[i].sourceIDs = union(out[i].sourceIDs, item.sourceIDs)
                } else {
                    index[key] = out.count
                    out.append(item)
                }
            }
            return out
        }
        var actions: [Action] = []
        var actionIndex: [String: Int] = [:]
        for action in parts.flatMap(\.actions) {
            let key = TextNormalizer.fold(action.task)
            guard !key.isEmpty else { continue }
            if let i = actionIndex[key] {
                actions[i].sourceIDs = union(actions[i].sourceIDs, action.sourceIDs)
                if actions[i].owner == nil { actions[i].owner = action.owner }
                if actions[i].dueDate == nil { actions[i].dueDate = action.dueDate }
            } else {
                actionIndex[key] = actions.count
                actions.append(action)
            }
        }
        return ExtractedFacts(topics: mergeItems(parts.map(\.topics)),
                              decisions: mergeItems(parts.map(\.decisions)),
                              actions: actions,
                              openQuestions: mergeItems(parts.map(\.openQuestions)),
                              highlights: mergeItems(parts.map(\.highlights)))
    }

    static func union(_ a: [SegmentKey], _ b: [SegmentKey]) -> [SegmentKey] {
        var seen = Set(a)
        return a + b.filter { seen.insert($0).inserted }
    }

    func artifact(summary: String) -> MeetingArtifact {
        MeetingArtifact(
            summary: summary,
            topics: topics.map { EvidenceItem(text: $0.text, sourceIDs: $0.sourceIDs) },
            decisions: decisions.map { EvidenceItem(text: $0.text, sourceIDs: $0.sourceIDs) },
            actions: actions.map { ActionItem(task: $0.task, owner: $0.owner, dueDate: $0.dueDate, sourceIDs: $0.sourceIDs) },
            openQuestions: openQuestions.map { EvidenceItem(text: $0.text, sourceIDs: $0.sourceIDs) },
            highlights: highlights.map { EvidenceItem(text: $0.text, sourceIDs: $0.sourceIDs) })
    }
}

// MARK: - Text helpers

nonisolated enum TextNormalizer {
    /// Lowercased, diacritic- and width-folded, whitespace-collapsed. Hebrew niqqud and
    /// Russian ё/е fold away, so a literal check is not defeated by vowel marks.
    static func fold(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "ё", with: "е")
        return folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
    }

    /// True when `needle` occurs in `haystack` as whole words (folded).
    static func containsPhrase(_ haystack: String, _ needle: String) -> Bool {
        let h = " " + wordsOnly(fold(haystack)) + " "
        let n = wordsOnly(fold(needle))
        guard !n.isEmpty else { return false }
        return h.contains(" " + n + " ")
    }

    /// Letters and digits separated by single spaces.
    static func wordsOnly(_ text: String) -> String {
        text.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : " " }.joined()
            .split(separator: " ").joined(separator: " ")
    }

    /// Words of 3+ characters, minus common stop words (en/he/ru).
    static func contentWords(_ text: String) -> [String] {
        wordsOnly(fold(text)).split(separator: " ").map(String.init)
            .filter { $0.count > 2 && !stopWords.contains($0) }
    }

    static let stopWords: Set<String> = [
        "the", "and", "for", "are", "was", "were", "what", "who", "when", "where", "why", "how",
        "did", "does", "about", "that", "this", "with", "from", "have", "has", "had", "you", "your",
        "they", "them", "there", "their", "which", "will", "would", "could", "should", "can",
        "any", "all", "our", "but", "not", "say", "said", "tell", "meeting", "transcript",
        "של", "את", "על", "מה", "מי", "זה", "היה", "אנחנו", "הם", "עם", "לא", "כן", "איך", "למה", "מתי",
        "что", "кто", "как", "это", "был", "была", "были", "для", "про", "или", "где", "когда", "почему", "мы",
    ]

    /// Splits text into sentences, keeping terminal punctuation.
    static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        let terminators: Set<Character> = [".", "!", "?", "？", "؟", "。", "…"]
        for ch in text {
            current.append(ch)
            if terminators.contains(ch) {
                let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, t.contains(where: { $0.isLetter || $0.isNumber }) { out.append(t) }
                else if !t.isEmpty, var last = out.popLast() { last += t; out.append(last) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { out.append(tail) }
        return out
    }

    /// Normalizes a model-cited id ("S5", "[s5]", " s5 ") to the canonical "s5".
    static func segmentKey(_ raw: String) -> SegmentKey {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]() ,.;:#").union(.whitespacesAndNewlines)).lowercased()
    }

    /// Hides prompt delimiters inside untrusted transcript text so it can never close the
    /// data block it sits in.
    static func neutralizeDelimiters(_ text: String) -> String {
        text.replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: ">", with: "›")
    }
}

// MARK: - Date phrases

nonisolated enum DatePhrase {
    private static let enMonths = "january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sept|sep|october|oct|november|nov|december|dec"
    private static let ruMonths = "января|февраля|марта|апреля|мая|июня|июля|августа|сентября|октября|ноября|декабря"
    private static let heMonths = "ינואר|פברואר|מרץ|אפריל|מאי|יוני|יולי|אוגוסט|ספטמבר|אוקטובר|נובמבר|דצמבר"
    private static let day = #"(?:[12]\d|3[01]|0?[1-9])"#

    /// Words and exact month names only (never a prefix of a longer word: the global trailing
    /// look-ahead rejects "market 20", "decision 5", "средства"). Numeric dates are captured in
    /// named groups and validated in code (ranges, separators, year, context).
    private static let pattern: NSRegularExpression = {
        let en = #"(?:(?:by|on|until|before|next|this)\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|tomorrow|tonight|today|end of (?:the )?(?:day|week|month|quarter|year)|eod|eow|this week|next week|this month|next month|(?:\#(enMonths))\.?\s+\#(day)(?:st|nd|rd|th)?|\#(day)(?:st|nd|rd|th)?\s+(?:of\s+)?(?:\#(enMonths)))"#
        let numeric = #"(?:(?<ctx>by|on|until|before|due on|due|עד|до|к)\s+)?(?:(?<iso>\d{4}-\d{2}-\d{2})|(?<d1>\d{1,2})(?<sep>[./])(?<d2>\d{1,2})(?:\k<sep>(?<yr>\d{4}|\d{2}))?)"#
        let he = #"(?:עד\s+)?(?:מחר|היום|השבוע|שבוע הבא|בשבוע הבא|ב?יום (?:ראשון|שני|שלישי|רביעי|חמישי|שישי)|סוף (?:השבוע|החודש)|החודש|\#(day)\s+ב?(?:\#(heMonths)))"#
        let ru = #"(?:(?:до|к|в|во)\s+)?(?:завтра|сегодня|послезавтра|понедельник(?:а|у|е|ом)?|вторник(?:а|у|е|ом)?|сред(?:а|у|ы|е|ой)|четверг(?:а|у|е|ом)?|пятниц(?:а|у|ы|е|ей)|суббот(?:а|у|ы|е|ой)|воскресень(?:е|я|ю|ем)|на этой неделе|на следующей неделе|конца (?:недели|месяца)|\#(day)\s+(?:\#(ruMonths)))"#
        return try! NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}./-])(?:\#(en)|\#(numeric)|\#(he)|\#(ru))(?![\p{L}\p{N}]|[./]\d)"#,
            options: [.caseInsensitive])
    }()

    /// The first date phrase in `text`, literally as written (leading "by"/"until" stripped).
    static func first(in text: String) -> String? {
        let ns = text as NSString
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            func group(_ name: String) -> String? {
                let r = m.range(withName: name)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            var phrase = ns.substring(with: m.range).trimmingCharacters(in: .whitespaces)
            if group("iso") != nil || group("d1") != nil {
                guard plausibleNumeric(iso: group("iso"), d1: group("d1"), sep: group("sep"), d2: group("d2"),
                                       year: group("yr"), hasContext: group("ctx") != nil) else { continue }
            }
            for prefix in ["by ", "until ", "before ", "on ", "due on ", "due ", "עד ", "до ", "к ", "во ", "в "]
            where phrase.lowercased().hasPrefix(prefix) {
                phrase = String(phrase.dropFirst(prefix.count)); break
            }
            if !phrase.isEmpty { return phrase }
        }
        return nil
    }

    /// Numeric dates need a plausible day/month, and either a four-digit year or an explicit
    /// date-context word ("by 3/5"). Never "3.5" or "2.1.3".
    private static func plausibleNumeric(iso: String?, d1: String?, sep: String?, d2: String?,
                                         year: String?, hasContext: Bool) -> Bool {
        if let iso {
            let parts = iso.split(separator: "-").compactMap { Int($0) }
            return parts.count == 3 && (1...12).contains(parts[1]) && (1...31).contains(parts[2]) && parts[0] >= 1900
        }
        guard let d1, let d2, let a = Int(d1), let b = Int(d2) else { return false }
        let dayMonthOK = ((1...31).contains(a) && (1...12).contains(b)) || ((1...12).contains(a) && (1...31).contains(b))
        guard dayMonthOK else { return false }
        if let year, year.count == 4 { return Int(year).map { (1900...2200).contains($0) } ?? false }
        // Dotted forms are decimals/versions unless a context word says otherwise.
        return hasContext
    }
}

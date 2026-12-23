//
//  ExtractiveNotes.swift
//  WhispererIOS
//
//  Deterministic "basic notes" (provider `.extractive`) for when Apple Intelligence is off,
//  unsupported on the device, or does not support the transcript's language. Every item is
//  a sentence quoted from the transcript with its segment id; nothing is generated, so the
//  output cannot contain anything the transcript does not. Transcript text that looks like
//  instructions is just more sentences here.
//

import Foundation

nonisolated enum ExtractiveNotes {

    /// Cues that are themselves an agreement statement.
    static let decisionCues = [
        "agreed", "we agree", "let's go with", "lets go with", "we'll go with", "we will go with",
        "decision is", "final answer is", "we're going with",
        "הוחלט", "החלטנו", "סגרנו", "סוכם", "מסכימים", "מוסכם",
        "решили", "решено", "договорились", "согласны", "согласовали",
    ]
    /// Bare verbs: a decision only with a first-person-plural subject just before ("we decided").
    static let subjectDecisionCues = ["decided", "settled on"]
    static let pluralSubjects = ["we", "we've", "we'd", "let's", "our", "everyone", "team", "all", "мы", "все", "אנחנו"]
    static let negations = ["not", "never", "don't", "didn't", "doesn't", "haven't", "hasn't", "hadn't", "wasn't",
                            "isn't", "aren't", "no", "ни", "не", "לא"]
    /// A request that is only about the call itself ("can you hear me?") is not an action.
    static let metaCues = [
        "hear", "see my", "see me", "see the screen", "see us", "repeat", "say that again", "speak up", "louder",
        "unmute", "mute", "hear me",
        "שומע", "שומעת", "רואה", "רואים", "לחזור", "שוב",
        "слышно", "слышите", "слышишь", "видно", "видите", "видишь", "повторить", "ещё раз", "еще раз",
    ]
    static let commitmentCues = [
        "i'll ", "i will ", "i can ", "i'm going to ", "i am going to ", "i'll take", "action item",
        "אני אעשה", "אני אבדוק", "אני אשלח", "אני אטפל", "אני אכין", "אעשה", "אבדוק", "אשלח",
        "я сделаю", "я проверю", "я отправлю", "я подготовлю", "сделаю", "проверю", "отправлю",
    ]
    static let requestCues = [
        "can you ", "could you ", "will you ", "would you ", "please ",
        "תוכל ל", "תוכלי ל", "אתה יכול ל", "את יכולה ל", "בבקשה",
        "можешь ", "можете ", "сможешь ", "пожалуйста",
    ]
    static let deferralCues = [
        "not decided", "not sure", "don't know", "do not know", "come back to", "later", "tbd",
        "next time", "open question", "no idea",
        "לא ידוע", "לא החלטנו", "נחזור", "לא בטוח", "עדיין לא",
        "не решили", "не знаю", "вернёмся", "вернемся", "пока не", "потом",
    ]
    static let topicCues = [
        "the goal", "goal today", "agenda", "today we", "let's talk about", "next topic", "moving on to",
        "the topic", "we need to discuss",
        "המטרה", "הנושא", "על סדר היום", "היום נדבר",
        "цель", "тема", "повестка", "сегодня обсудим", "давайте обсудим",
    ]
    static let highlightCues = ["important", "key point", "critical", "the main", "must ", "חשוב", "קריטי", "важно", "главное"]

    private static let questionMarks: Set<Character> = ["?", "？", "؟"]

    static func notes(for segments: [TranscriptSegment], speakerNames: [String: String] = [:]) -> (facts: ExtractedFacts, summary: String) {
        var facts = ExtractedFacts()
        let ordered = segments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        for (index, segment) in ordered.enumerated() {
            let sentences = TextNormalizer.sentences(segment.text)
            let folded = TextNormalizer.fold(segment.text)

            // Decisions: the segment's agreement plus what was agreed. A bare "Agreed." is
            // dropped from the text when the segment says more.
            if isDecision(sentences: sentences), !isNegated(folded) {
                let substantive = sentences.filter { TextNormalizer.contentWords($0).count >= 2 }
                let text = (substantive.isEmpty ? sentences : substantive).joined(separator: " ")
                facts.decisions.append(.init(text: text, sourceIDs: [segment.key]))
            }

            for sentence in sentences {
                let f = " " + TextNormalizer.fold(sentence) + " "
                let isQuestion = sentence.last.map { questionMarks.contains($0) } ?? false
                let commitment = has(f, commitmentCues)
                let request = has(f, requestCues) && !has(f, metaCues)
                if commitment || request {
                    // Owner: a real, user-assigned name for the speaker of a first-person
                    // commitment. An opaque id ("S1") is never an owner; requests have none.
                    let owner: String? = commitment ? segment.speakerID.flatMap { speakerNames[$0] }?
                        .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil
                    facts.actions.append(.init(task: sentence, owner: owner, dueDate: DatePhrase.first(in: sentence),
                                               sourceIDs: [segment.key]))
                } else if isQuestion, !has(f, metaCues), isUnresolved(after: index, in: ordered) {
                    let ids = [segment.key] + (ordered.indices.contains(index + 1) ? [ordered[index + 1].key] : [])
                    facts.openQuestions.append(.init(text: sentence, sourceIDs: ids))
                }
                if has(f, topicCues) || (index == 0 && sentence == sentences.first && !isQuestion && TextNormalizer.contentWords(sentence).count >= 3) {
                    facts.topics.append(.init(text: sentence, sourceIDs: [segment.key]))
                }
                if has(f, highlightCues) || (sentence.contains(where: \.isNumber) && TextNormalizer.contentWords(sentence).count >= 4) {
                    facts.highlights.append(.init(text: sentence, sourceIDs: [segment.key]))
                }
            }
        }
        facts.topics = Array(facts.topics.prefix(6))
        facts.highlights = Array(facts.highlights.prefix(6))
        facts = ExtractedFacts.merge([facts])

        var summaryParts: [String] = []
        if let first = facts.decisions.first { summaryParts.append(first.text) }
        summaryParts += facts.topics.prefix(2).map(\.text).filter { !summaryParts.contains($0) }
        if summaryParts.isEmpty, let first = ordered.first {
            summaryParts = Array(TextNormalizer.sentences(first.text).prefix(2))
        }
        return (facts, summaryParts.joined(separator: " "))
    }

    /// A question is open when the reply defers it, when nothing follows, or when the reply
    /// is itself a question.
    static func isUnresolved(after index: Int, in segments: [TranscriptSegment]) -> Bool {
        guard segments.indices.contains(index + 1) else { return true }
        let reply = segments[index + 1].text
        if has(" " + TextNormalizer.fold(reply) + " ", deferralCues) { return true }
        return reply.trimmingCharacters(in: .whitespaces).last.map { questionMarks.contains($0) } ?? false
    }

    private static func isNegated(_ folded: String) -> Bool {
        ["not decided", "haven't decided", "have not decided", "undecided", "не решили", "לא החלטנו", "לא הוחלט"]
            .contains { folded.contains($0) }
    }

    /// A sentence states a decision when an agreement cue is present and not negated, or a bare
    /// decision verb follows a first-person-plural subject.
    static func isDecision(sentences: [String]) -> Bool {
        for sentence in sentences {
            let f = normalized(sentence)
            for cue in decisionCues {
                for range in occurrences(of: cue, in: f) where !negated(before: range, in: f) { return true }
            }
            for cue in subjectDecisionCues {
                for range in occurrences(of: cue, in: f) where !negated(before: range, in: f) {
                    let before = words(in: String(f[..<range.lowerBound])).suffix(4)
                    if before.contains(where: { pluralSubjects.contains($0) }) { return true }
                }
            }
        }
        return false
    }

    /// Words (letters, digits, inner apostrophes) of an already-normalized string.
    private static func words(in text: String) -> [String] {
        text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map(String.init)
    }

    private static func negated(before range: Range<String.Index>, in f: String) -> Bool {
        let prior = String(f[..<range.lowerBound])
        // Only the current clause: stop at sentence punctuation.
        let clause = prior.split(whereSeparator: { ".!?;:,".contains($0) }).last.map(String.init) ?? ""
        return words(in: clause).suffix(3).contains { negations.contains($0) }
    }

    /// Folded, apostrophe-normalized, space-padded form used for cue search.
    private static func normalized(_ text: String) -> String {
        " " + TextNormalizer.fold(text).replacingOccurrences(of: "’", with: "'") + " "
    }

    private static let hebrewPrefixes: Set<Character> = ["ו", "ש", "ה", "ב", "כ", "ל", "מ"]

    private static func isBoundary(_ ch: Character) -> Bool { !(ch.isLetter || ch.isNumber || ch == "'") }

    /// Ranges of `cue` in `f` that start on a word boundary (a single Hebrew prefix letter is
    /// allowed before a Hebrew cue). Cues ending in a space require the following boundary.
    static func occurrences(of cue: String, in f: String) -> [Range<String.Index>] {
        let c = cueForm(cue)
        guard !c.isEmpty else { return [] }
        var out: [Range<String.Index>] = []
        var from = f.startIndex
        while let r = f.range(of: c, range: from..<f.endIndex) {
            from = r.upperBound
            guard r.lowerBound > f.startIndex else { out.append(r); continue }
            let prev = f[f.index(before: r.lowerBound)]
            if isBoundary(prev) { out.append(r); continue }
            if hebrewPrefixes.contains(prev), c.first.map({ $0.unicodeScalars.first.map { (0x590...0x5FF).contains($0.value) } ?? false }) ?? false {
                let pp = r.lowerBound > f.index(after: f.startIndex) ? f[f.index(r.lowerBound, offsetBy: -2)] : " "
                if isBoundary(pp) { out.append(r) }
            }
        }
        return out
    }

    static func has(_ folded: String, _ cues: [String]) -> Bool {
        let f = folded.replacingOccurrences(of: "’", with: "'")
        let padded = f.hasPrefix(" ") ? f : " " + f
        return cues.contains { !occurrences(of: $0, in: padded).isEmpty }
    }

    /// Cues keep their trailing space (word boundary) through folding.
    private static func cueForm(_ cue: String) -> String {
        cue.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "ё", with: "е")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

//
//  LocalRewriteService.swift
//  WhispererIOS
//
//  Spec S06. `clean` is deterministic and always available (`DictationCleaner`). The
//  other styles run on Apple Foundation Models on device; with no model they throw
//  `notesUnavailable` and the UI keeps the plain transcript. Nothing is ever uploaded.
//
//  A rewrite must keep the facts: every number and every capitalized name (Latin or
//  Cyrillic) in the input has to appear in the output. A reply that drops one is retried
//  once, then rejected with `notesMalformed`.
//

import Foundation

nonisolated struct LocalRewriteService: RewriteService {
    let model: NotesLanguageModel

    init() { self.init(model: OnDeviceNotesModel()) }
    init(model: NotesLanguageModel) { self.model = model }

    func clean(_ text: String, language: String?) -> String {
        DictationCleaner.clean(text, language: language)
    }

    func rewrite(_ text: String, style: RewriteStyle, instruction: String?, language: String?) async throws -> String {
        let input = clean(text, language: language)
        if style == .clean { return input }
        guard model.isAvailable(language: language) else { throw WhispererErrorCode.notesUnavailable }

        for attempt in 1...2 {
            do {
                let output = try await model.rewrite(input, style: style, instruction: instruction, language: language)
                let missing = FactCheck.missingFacts(input: input, output: output)
                if missing == 0 { return output }
                Logger.warning("Rewrite: \(style.rawValue) dropped \(missing) fact(s), attempt \(attempt)", subsystem: .transcription)
            } catch NotesModelError.unavailable, NotesModelError.unsupportedLanguage {
                throw WhispererErrorCode.notesUnavailable
            } catch NotesModelError.malformed {
                Logger.warning("Rewrite: \(style.rawValue) malformed reply, attempt \(attempt)", subsystem: .transcription)
            }
        }
        throw WhispererErrorCode.notesMalformed
    }

    func isAvailable() async -> Bool { model.isAvailable(language: nil) }
}

// MARK: - Fact preservation

nonisolated enum FactCheck {
    /// Numbers (digits only, separators ignored) and capitalized non-initial words in the
    /// input that the output lacks.
    static func missingFacts(input: String, output: String) -> Int {
        let outDigits = Set(numbers(in: output))
        let outWords = Set(TextNormalizer.wordsOnly(TextNormalizer.fold(output)).split(separator: " ").map(String.init))
        let missingNumbers = numbers(in: input).filter { !outDigits.contains($0) }.count
        let missingNames = names(in: input).filter { !outWords.contains(TextNormalizer.fold($0)) }.count
        return missingNumbers + missingNames
    }

    static func numbers(in text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"\d+(?:[.,:]\d+)*"#)
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range).filter(\.isNumber)
        }
    }

    /// Capitalized Latin/Cyrillic words that do not start a sentence ("I" excluded).
    static func names(in text: String) -> [String] {
        var out: [String] = []
        var sentenceStart = true
        for raw in text.split(whereSeparator: { $0.isWhitespace }) {
            let word = raw.trimmingCharacters(in: .punctuationCharacters)
            if let first = word.first, !sentenceStart, first.isUppercase, word.count > 1,
               word.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) || $0 == "-" }) {
                out.append(word)
            }
            sentenceStart = raw.last.map { ".!?…".contains($0) } ?? false
        }
        return out
    }
}

// MARK: - Deterministic cleanup

/// Conservative dictation cleanup for en/he/ru: filler words, immediate word repeats,
/// spacing around punctuation, sentence capitalization (Latin/Cyrillic), standalone "i".
/// Numbers, names and everything else are left untouched.
nonisolated enum DictationCleaner {
    private static let boundaryL = #"(?<![\p{L}\p{N}])"#
    private static let boundaryR = #"(?![\p{L}\p{N}])"#

    /// Always fillers.
    private static let fillerPatterns = [
        "u+m+", "u+h+m*", "e+r+m+", "h+m+", "m+h+m+",
        "א+ה+", "א+מ+", "אמממ+", "אהה+",
        "э+(?:-э+)*", "э+м+", "м-м+", "ммм+",   // not "мм" (millimetres)
    ]
    /// Fillers only when set off by commas or at the start of a sentence ("like" and "ну"
    /// are real words otherwise).
    private static let softFillers = ["like", "you know", "i mean", "ну", "типа", "כאילו", "נו"]

    private static let hardRegex = try! NSRegularExpression(
        pattern: "\(boundaryL)(?:\(fillerPatterns.joined(separator: "|")))\(boundaryR)[,，]?",
        options: [.caseInsensitive])
    private static let softRegexes: [NSRegularExpression] = softFillers.flatMap { f in [
        // ", like," → ","
        try! NSRegularExpression(pattern: ",\\s*\(f)\\s*,", options: [.caseInsensitive]),
        // Sentence-initial "Like, " / "Ну, "
        try! NSRegularExpression(pattern: "(^|[.!?]\\s+)\(f)\\s*,\\s*", options: [.caseInsensitive]),
    ] }
    private static let repeatRegex = try! NSRegularExpression(
        pattern: "\(boundaryL)(\\p{L}+)(?:\\s+\\1)+\(boundaryR)", options: [.caseInsensitive])

    static func clean(_ text: String, language: String?) -> String {
        var s = text.replacingOccurrences(of: "\n", with: " \n ")
        s = replace(hardRegex, in: s, with: "")
        for (i, regex) in softRegexes.enumerated() {
            s = replace(regex, in: s, with: i % 2 == 0 ? "," : "$1")
        }
        s = replace(repeatRegex, in: s, with: "$1")
        s = fixSpacing(s)
        s = capitalize(s, english: language == nil || language?.hasPrefix("en") == true)
        return s
    }

    private static func replace(_ regex: NSRegularExpression, in s: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
    }

    private static func fixSpacing(_ input: String) -> String {
        var s = input
        let rules: [(String, String)] = [
            (#"[ \t]+"#, " "),                       // runs of spaces
            (#" ?\n ?"#, "\n"),                      // spaces around line breaks
            (#" +([,.;:!?…])"#, "$1"),               // no space before punctuation
            (#",(\s*,)+"#, ","),                     // ",," left by filler removal
            (#",\s*([.!?])"#, "$1"),                 // ", ." → "."
            (#"([,;!?])(?=[\p{L}])"#, "$1 "),        // space after , ; ! ? before a letter
            (#"^[\s,;]+"#, ""),                      // leading commas
            (#"(\n)[ ,;]+"#, "$1"),
        ]
        for (pattern, template) in rules {
            let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            s = replace(regex, in: s, with: template)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Uppercases the first letter of each sentence when it is Latin or Cyrillic, and a
    /// standalone English "i".
    private static func capitalize(_ s: String, english: Bool) -> String {
        var out = ""
        var atStart = true
        // A terminator starts a sentence only once whitespace follows it ("file.txt", "e.g").
        var afterTerminator = false
        for ch in s {
            if atStart, ch.isLetter {
                out.append(isCased(ch) ? Character(ch.uppercased()) : ch)
                atStart = false
                continue
            }
            out.append(ch)
            if ch == "\n" { atStart = true; afterTerminator = false }
            else if ".!?…".contains(ch) { afterTerminator = true; atStart = false }
            else if ch.isWhitespace { if afterTerminator { atStart = true; afterTerminator = false } }
            else if atStart && "\"'«(“".contains(ch) { continue }
            else { atStart = false; afterTerminator = false }
        }
        guard english else { return out }
        let iRegex = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}'])i(?=(?:'(?:m|ll|d|ve|s))?(?![\p{L}\p{N}]))"#)
        return replace(iRegex, in: out, with: "I")
    }

    private static func isCased(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F: return true   // Latin
        case 0x400...0x52F: return true                             // Cyrillic
        default: return false
        }
    }
}

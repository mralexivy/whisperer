//
//  SearchText.swift
//  WhispererIOS
//
//  Text normalization for the FTS5 index and the matching query sanitizer.
//
//  The index stores a normalized copy of every searchable string and the same
//  normalization is applied to queries, so these all match each other:
//    • Hebrew with or without niqqud / cantillation (U+0591–U+05C7 stripped),
//      and final letters folded (ך→כ ם→מ ן→נ ף→פ ץ→צ);
//    • Russian ё / е;
//    • any case (lowercased here, and unicode61 folds again).
//  Hebrew punctuation inside that block (maqaf, paseq, sof pasuq, nun hafukha)
//  becomes a space instead of vanishing, so "בית־ספר" still splits into two words.
//

import Foundation

nonisolated enum SearchText {

    /// Normalized text plus, for each normalized scalar, the index of the source
    /// scalar it came from (used to map FTS snippets back to the original text).
    struct Mapped {
        var scalars: [Unicode.Scalar]
        var sourceIndex: [Int]
        var string: String {
            var s = String.UnicodeScalarView()
            s.append(contentsOf: scalars)
            return String(s)
        }
    }

    static func normalize(_ text: String) -> String { mapped(text).string }

    static func mapped(_ text: String) -> Mapped {
        var out: [Unicode.Scalar] = []
        var src: [Int] = []
        out.reserveCapacity(text.unicodeScalars.count)
        src.reserveCapacity(text.unicodeScalars.count)
        for (i, scalar) in text.unicodeScalars.enumerated() {
            for s in fold(scalar) {
                out.append(s)
                src.append(i)
            }
        }
        return Mapped(scalars: out, sourceIndex: src)
    }

    private static let space: Unicode.Scalar = " "

    private static func fold(_ s: Unicode.Scalar) -> [Unicode.Scalar] {
        switch s.value {
        case 0x05BE, 0x05C0, 0x05C3, 0x05C6:              // Hebrew punctuation
            return [space]
        case 0x0591...0x05C7:                               // niqqud + cantillation
            return []
        case 0x05DA: return ["\u{05DB}"]                    // ך → כ
        case 0x05DD: return ["\u{05DE}"]                    // ם → מ
        case 0x05DF: return ["\u{05E0}"]                    // ן → נ
        case 0x05E3: return ["\u{05E4}"]                    // ף → פ
        case 0x05E5: return ["\u{05E6}"]                    // ץ → צ
        case 0x0451, 0x0401: return ["\u{0435}"]            // ё, Ё → е
        default:
            if s.isASCII {
                if (0x41...0x5A).contains(s.value), let l = Unicode.Scalar(s.value + 0x20) { return [l] }
                return [s]
            }
            if s.properties.changesWhenLowercased {
                return Array(String(s).lowercased().unicodeScalars)
            }
            return [s]
        }
    }

    // MARK: - Query sanitizing

    /// Words of the normalized query, each safe to quote. Empty when nothing searchable.
    static func terms(_ query: String) -> [String] {
        normalize(query)
            .split(whereSeparator: { $0.isWhitespace })
            .map { String($0) }
            .filter { word in word.unicodeScalars.contains { $0.properties.isAlphabetic || $0.properties.numericType != nil } }
    }

    /// FTS5 MATCH expression for "every word, last one as a prefix" (as-you-type
    /// search). Every word is a quoted string, so user input can never inject FTS
    /// operators (`OR`, `NEAR(`, `*`, `^`, column filters, unbalanced quotes).
    static func matchAll(_ query: String) -> String? {
        let words = terms(query)
        guard !words.isEmpty else { return nil }
        return words.enumerated().map { i, w in
            quote(w) + (i == words.count - 1 ? "*" : "")
        }.joined(separator: " ")
    }

    /// FTS5 MATCH expression for "any of these words" (ranked retrieval for Ask
    /// Meeting). Words shorter than 3 characters are dropped unless that leaves nothing.
    static func matchAny(_ query: String) -> String? {
        var words = terms(query)
        let long = words.filter { $0.count >= 3 }
        if !long.isEmpty { words = long }
        guard !words.isEmpty else { return nil }
        var seen = Set<String>()
        return words.filter { seen.insert($0).inserted }
            .map { quote($0) + ($0.count >= 4 ? "*" : "") }
            .joined(separator: " OR ")
    }

    private static func quote(_ word: String) -> String {
        "\"" + word.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: - Snippets

    static let ellipsis = "…"

    /// Maps a snippet produced by FTS5 `snippet()` over the normalized column back
    /// onto the original text, so the user sees their own spelling (final letters,
    /// niqqud, capitals). Falls back to the snippet itself.
    static func denormalize(snippet: String, original: String) -> String {
        var core = snippet
        var leading = false, trailing = false
        if core.hasPrefix(ellipsis) { core.removeFirst(); leading = true }
        if core.hasSuffix(ellipsis) { core.removeLast(); trailing = true }
        let needle = Array(core.unicodeScalars)
        guard !needle.isEmpty else { return snippet }
        let map = mapped(original)
        guard let start = firstIndex(of: needle, in: map.scalars) else { return snippet }
        let endNorm = start + needle.count - 1
        let source = Array(original.unicodeScalars)
        let from = map.sourceIndex[start]
        var to = map.sourceIndex[endNorm]
        // Keep marks that were stripped after the last letter (niqqud on the final letter).
        while to + 1 < source.count, fold(source[to + 1]).isEmpty { to += 1 }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: source[from...to])
        return (leading ? ellipsis : "") + String(view) + (trailing ? ellipsis : "")
    }

    private static func firstIndex(of needle: [Unicode.Scalar], in hay: [Unicode.Scalar]) -> Int? {
        guard needle.count <= hay.count else { return nil }
        let first = needle[0]
        var i = 0
        let last = hay.count - needle.count
        while i <= last {
            if hay[i] == first {
                var j = 1
                while j < needle.count, hay[i + j] == needle[j] { j += 1 }
                if j == needle.count { return i }
            }
            i += 1
        }
        return nil
    }
}

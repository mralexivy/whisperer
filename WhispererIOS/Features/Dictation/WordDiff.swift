//
//  WordDiff.swift
//  WhispererIOS
//
//  Word-level diff (LCS) for "Show changes" on dictation rewrites. Rendering never
//  relies on color alone: deletions are struck through, insertions underlined, and the
//  VoiceOver text spells out "removed" / "added".
//

import SwiftUI

nonisolated enum WordDiff {
    enum Op: Equatable { case same(String), inserted(String), deleted(String) }

    static func diff(_ old: String, _ new: String) -> [Op] {
        let a = old.split(whereSeparator: \.isWhitespace).map(String.init)
        let b = new.split(whereSeparator: \.isWhitespace).map(String.init)
        // Guard against quadratic blowup on very long dictations.
        guard a.count * b.count <= 4_000_000 else {
            return a.map(Op.deleted) + b.map(Op.inserted)
        }
        var lcs = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var ops: [Op] = []
        var i = 0, j = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] { ops.append(.same(a[i])); i += 1; j += 1 }
            else if lcs[i + 1][j] >= lcs[i][j + 1] { ops.append(.deleted(a[i])); i += 1 }
            else { ops.append(.inserted(b[j])); j += 1 }
        }
        while i < a.count { ops.append(.deleted(a[i])); i += 1 }
        while j < b.count { ops.append(.inserted(b[j])); j += 1 }
        return ops
    }

    @MainActor static func attributed(_ ops: [Op]) -> AttributedString {
        var out = AttributedString()
        for (index, op) in ops.enumerated() {
            if index > 0 { out += AttributedString(" ") }
            switch op {
            case .same(let w):
                out += AttributedString(w)
            case .deleted(let w):
                var s = AttributedString(w)
                s.strikethroughStyle = .single
                s.foregroundColor = Palette.textSecondary
                out += s
            case .inserted(let w):
                var s = AttributedString(w)
                s.underlineStyle = .single
                s.foregroundColor = Palette.accent
                s.inlinePresentationIntent = .stronglyEmphasized
                out += s
            }
        }
        return out
    }

    /// Plain-language version for VoiceOver.
    static func spoken(_ ops: [Op]) -> String {
        var parts: [String] = []
        var run: (kind: Int, words: [String])?
        func flush() {
            guard let r = run else { return }
            let text = r.words.joined(separator: " ")
            switch r.kind {
            case 1: parts.append(String(localized: "added: \(text)."))
            case 2: parts.append(String(localized: "removed: \(text)."))
            default: parts.append(text)
            }
            run = nil
        }
        for op in ops {
            let (kind, word): (Int, String) = switch op {
            case .same(let w): (0, w)
            case .inserted(let w): (1, w)
            case .deleted(let w): (2, w)
            }
            if run?.kind != kind { flush(); run = (kind, []) }
            run?.words.append(word)
        }
        flush()
        return parts.joined(separator: " ")
    }
}

//
//  TextDirection.swift
//  WhispererIOS
//
//  Transcript, dictation and notes text can be in any language regardless of the UI
//  language (a Hebrew meeting in an English UI, or the reverse). SwiftUI `Text` lays out
//  and aligns a paragraph by the *environment's* layout direction, so Hebrew text in an
//  English UI would hug the left edge. `naturalTextDirection(_:)` aligns by the text's
//  first strong character instead, so mixed-script lines start on the correct side.
//  Apply it AFTER the `.frame(maxWidth: .infinity, alignment: .leading)` that positions
//  the text, so "leading" resolves in the text's own direction.
//

import SwiftUI

nonisolated enum TextDirection {
    /// `.rightToLeft` when the first letter is Hebrew/Arabic/Syriac/Thaana etc.; `.leftToRight` for
    /// any other letter; nil when the text has no letters (digits, punctuation only).
    static func detect(_ text: String) -> LayoutDirection? {
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF:
                return .rightToLeft
            default:
                return .leftToRight
            }
        }
        return nil
    }
}

private struct NaturalTextDirection: ViewModifier {
    let text: String
    @Environment(\.layoutDirection) private var inherited

    func body(content: Content) -> some View {
        content.environment(\.layoutDirection, TextDirection.detect(text) ?? inherited)
    }
}

extension View {
    /// Aligns and flows this view by the writing direction of `text`, not of the UI language.
    func naturalTextDirection(_ text: String) -> some View {
        modifier(NaturalTextDirection(text: text))
    }
}

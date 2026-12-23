//
//  TextDirectionTests.swift
//  WhispererIOSTests
//
//  First-strong-character direction used to align transcript text independently of the UI language.
//

import SwiftUI
import Testing
@testable import WhispererIOS

struct TextDirectionTests {
    @Test func hebrewIsRightToLeft() {
        #expect(TextDirection.detect("שלום עולם") == .rightToLeft)
    }

    @Test func latinAndCyrillicAreLeftToRight() {
        #expect(TextDirection.detect("Hello") == .leftToRight)
        #expect(TextDirection.detect("Привет") == .leftToRight)
    }

    @Test func firstLetterWinsOverLeadingPunctuationAndDigits() {
        #expect(TextDirection.detect("12:30 — שלום hello") == .rightToLeft)
        #expect(TextDirection.detect("“שלום” said Dana") == .rightToLeft)
        #expect(TextDirection.detect("(Dana) אמרה") == .leftToRight)
    }

    @Test func textWithoutLettersHasNoDirection() {
        #expect(TextDirection.detect("12:30") == nil)
        #expect(TextDirection.detect("") == nil)
    }
}

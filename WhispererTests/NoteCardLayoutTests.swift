//
//  NoteCardLayoutTests.swift
//  WhispererTests
//
//  A meeting note card is as tall as its text: an empty one is a single line, one with line
//  breaks grows by a line per break, and the editor inside never stretches the card.
//

import AppKit
import SwiftUI
import XCTest
@testable import whisperer

@MainActor
final class NoteCardLayoutTests: XCTestCase {

    private static var keepAlive: [AnyObject] = []

    private func height(of text: String) -> CGFloat {
        let note = MeetingNote(kind: .note, timestamp: 12, text: text)
        let host = NSHostingView(rootView: NoteCard(note: note).frame(width: 340))
        Self.keepAlive.append(host)
        return host.fittingSize.height
    }

    func testEmptyCardIsOneLineTall() {
        let empty = height(of: "")
        XCTAssertGreaterThan(empty, 40)
        XCTAssertLessThan(empty, 80, "an empty note is a header and one line, not a tall box")
    }

    func testEachLineBreakAddsALine() {
        let one = height(of: "one")
        let three = height(of: "one\ntwo\nthree")
        XCTAssertGreaterThan(three, one + 20, "line breaks make the card taller")
        XCTAssertGreaterThan(height(of: "one\n"), one, "a trailing line break is a visible line")
    }
}

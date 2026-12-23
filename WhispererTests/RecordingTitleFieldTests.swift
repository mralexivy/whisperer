//
//  RecordingTitleFieldTests.swift
//  WhispererTests
//
//  With the cursor in a recording's title, clicking another recording wrote that one's title into
//  the first (user report 2026-12-23): one draft was shared by every recording the reader showed.
//

import AppKit
import SwiftUI
import XCTest
@testable import whisperer

@MainActor
final class RecordingTitleFieldTests: XCTestCase {
    private static var keepAlive: [AnyObject] = []

    private final class Shown: ObservableObject {
        @Published var document: (id: String, title: String)? = ("A", "DevOps Days")
        var renames: [String] = []
    }

    /// Switches documents the way the reader does: the old one goes, a skeleton, then the new one.
    private struct Reader: View {
        @ObservedObject var shown: Shown
        var body: some View {
            if let document = shown.document {
                RecordingTitleField(title: document.title) { shown.renames.append("\(document.id)=\($0)") }
                    .id(document.id)
            } else {
                Text("Loading")
            }
        }
    }

    private final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }

    private var window: NSWindow!
    private let shown = Shown()

    override func setUp() async throws {
        let host = NSHostingView(rootView: Reader(shown: shown).frame(width: 500, height: 100))
        window = KeyWindow(contentRect: NSRect(x: 40, y: 40, width: 500, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        Self.keepAlive += [host, window, shown]
        pump(0.4)
    }

    override func tearDown() async throws { window.orderOut(nil) }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }

    private func field(_ view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.field($0) }.first
    }

    private func focus() throws -> NSText {
        let field = try XCTUnwrap(field(window.contentView!))
        XCTAssertTrue(window.makeFirstResponder(field))
        pump(0.3)
        return try XCTUnwrap(field.currentEditor())
    }

    private func switchToB() {
        shown.document = nil
        pump(0.3)
        shown.document = ("B", "Data Structuring")
        pump(0.5)
        window.makeFirstResponder(nil)
        pump(0.3)
    }

    func testSwitchingWithTheCursorInTheTitleRenamesNothing() throws {
        _ = try focus()
        switchToB()
        XCTAssertEqual(shown.renames, [])
    }

    func testAnUnfinishedEditGoesToTheRecordingItWasTypedOn() throws {
        let editor = try focus()
        editor.selectAll(nil)
        editor.insertText("Julia call")
        pump(0.3)
        switchToB()
        XCTAssertEqual(shown.renames, ["A=Julia call"])
    }
}

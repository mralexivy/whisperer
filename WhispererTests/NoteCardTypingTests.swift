//
//  NoteCardTypingTests.swift
//  WhispererTests
//
//  Typing in a meeting note with real key events: Return adds a line break (it used to end the
//  edit), and every keystroke reaches the store through `onUpdate`.
//

import AppKit
import SwiftUI
import XCTest
@testable import whisperer

@MainActor
final class NoteCardTypingTests: XCTestCase {

    private static var keepAlive: [AnyObject] = []
    private var window: NSWindow!
    private var scope = ""
    private var saved: [String] = []

    override func setUp() async throws {
        scope = "note-\(UUID().uuidString)"
        saved = []
        let note = MeetingNote(kind: .note, timestamp: 12, text: "")
        let card = NoteCard(note: note, onUpdate: { [unowned self] in saved.append($0.text) })
            .environment(\.uiTestScope, scope)
            .frame(width: 340, alignment: .topLeading)
            .padding(10)
        let host = NSHostingView(rootView: card)
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 200)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua)
        window.makeKeyAndOrderFront(nil)
        Self.keepAlive += [window, host]
        pump(0.5)
    }

    override func tearDown() async throws { window?.orderOut(nil) }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }

    private func clickEditor() throws {
        let f = try XCTUnwrap(UITestFrames.frames[UITestFrames.key(scope: scope, id: "note.editor")], "no editor frame")
        let point = NSPoint(x: f.minX + 20, y: (window.contentView?.bounds.height ?? 0) - f.minY - 8)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            pump(0.05)
        }
        pump(0.3)
    }

    private func press(_ chars: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: keyCode)))
        }
        pump(0.1)
    }

    func testReturnAndShiftReturnInsertLineBreaks() throws {
        try clickEditor()
        try press("a", keyCode: 0)
        try press("\r", keyCode: 36)
        try press("b", keyCode: 11)
        try press("\r", keyCode: 36, modifiers: .shift)
        try press("c", keyCode: 8)
        XCTAssertEqual(saved.last, "a\nb\nc", "both Return and Shift+Return break the line; the note keeps going")
    }
}

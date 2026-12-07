//
//  SpeakerHeaderClickTests.swift
//  WhispererTests
//
//  The speaker header in a real window, driven with real mouse events: double-click the name,
//  then pick a person from the invite. The tap on the chip used to do nothing because the field
//  losing focus closed the editor before the click arrived.
//

import AppKit
import SwiftUI
import XCTest
@testable import whisperer

@MainActor
final class SpeakerHeaderClickTests: XCTestCase {

    private static var keepAlive: [AnyObject] = []
    private var window: NSWindow!
    private var scope = ""
    private var applied: [(Int, String)] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        scope = "speaker-click-\(UUID().uuidString)"
        applied = []
        let action = SpeakerRenameAction(
            roster: { [(index: 0, name: "Speaker 1")] },
            suggestions: { ["Me", "Volvovskyj"] },
            apply: { [unowned self] index, name in applied.append((index, name)) })
        let header = MeetingLiveSpeakerHeader(name: "Speaker 1", index: 0, seconds: 0, isRTL: false,
                                              rename: action, fontSize: 14, showsTime: false)
            .environment(\.uiTestScope, scope)
            .padding(20)
            .frame(width: 400, height: 200, alignment: .topLeading)
        let hosting = NSHostingView(rootView: header)
        let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: 400, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        self.window = window
        Self.keepAlive += [hosting, window]
        pump(0.3)
    }

    override func tearDownWithError() throws {
        window.orderOut(nil)
        try super.tearDownWithError()
    }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }

    private func frame(_ id: String) -> CGRect? { UITestFrames.frames[UITestFrames.key(scope: scope, id: id)] }

    private func click(_ id: String, count: Int = 1) throws {
        pump(0.3)
        let f = try XCTUnwrap(frame(id), "no frame for \(id)")
        let height = window.contentView?.bounds.height ?? 0
        let point = NSPoint(x: f.midX, y: height - f.midY)
        for n in 1...count {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1))
                window.sendEvent(event)
                pump(0.03)
            }
        }
        pump(0.5)
    }

    func testPickingAnInvitedPersonNamesTheVoice() throws {
        try click("speaker.name", count: 2)
        XCTAssertNotNil(frame("speaker.chip.Volvovskyj"), "the invite names are offered while editing")
        try click("speaker.chip.Volvovskyj")
        XCTAssertEqual(applied.count, 1)
        XCTAssertEqual(applied.first?.0, 0)
        XCTAssertEqual(applied.first?.1, "Volvovskyj")
        XCTAssertNil(frame("speaker.chip.Volvovskyj"), "the editor closes after naming")
    }

    func testFirstChipWorksToo() throws {
        try click("speaker.name", count: 2)
        try click("speaker.chip.Me")
        XCTAssertEqual(applied.map(\.1), ["Me"])
    }
}

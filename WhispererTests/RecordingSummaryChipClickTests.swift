//
//  RecordingSummaryChipClickTests.swift
//  WhispererTests
//
//  The "1 decision · 2 actions ›" pill in a recording's header opens the Overview. It looked
//  just as clickable on the Overview itself, where it did nothing; it is now drawn only where
//  it works.
//

import AppKit
import SwiftUI
import XCTest
@testable import whisperer

@MainActor
final class RecordingSummaryChipClickTests: XCTestCase {

    private static var keepAlive: [AnyObject] = []
    private var window: NSWindow!
    private var scope = ""

    override func setUp() async throws { scope = "chip-\(UUID().uuidString)" }
    override func tearDown() async throws { window?.orderOut(nil) }

    private func fixture(overview: String = "We agreed the plan.") -> RecordingsWorkspaceFixture {
        var meeting = MeetingRecord(id: UUID(), title: "Weekly sync", language: "en", modelUsed: "m")
        meeting.isInProgress = false
        meeting.duration = 30
        meeting.segments = (0..<4).map {
            MeetingSegment(timestamp: Double($0) * 5, endTimestamp: Double($0) * 5 + 4, text: "Segment \($0) said at length.",
                           speakerName: "Alex", speakerIndex: 0)
        }
        meeting.aiSummary = MeetingAISummary(
            overview: overview, keyTopics: [],
            decisions: [DecisionItem(label: "Ship", text: "Ship in May")], openQuestions: [], nextMeeting: nil,
            actionItems: [MeetingActionItem(text: "Draft spec"), MeetingActionItem(text: "Book room")], generatedAt: nil)
        let document = TranscriptDocument(meeting: meeting)
        return RecordingsWorkspaceFixture(document: document, record: meeting)
    }

    private func open(overview: String = "We agreed the plan.") {
        let playback = RecordingPlaybackController()
        let size = CGSize(width: 1320, height: 820)
        let host = NSHostingView(rootView: RecordingsWorkspaceView(fixture: fixture(overview: overview), playback: playback, testScope: scope)
            .frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: .darkAqua)
        window.orderFront(nil)
        Self.keepAlive += [playback, window, host]
        pump(1.2)
    }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }

    private func frame(_ id: String) -> CGRect? { UITestFrames.frames[UITestFrames.key(scope: scope, id: id)] }

    private func click(_ id: String) throws {
        pump(0.3)
        let f = try XCTUnwrap(frame(id), "no frame for \(id)")
        let point = NSPoint(x: f.midX, y: (window.contentView?.bounds.height ?? 0) - f.midY)
        for (type, hold) in [(NSEvent.EventType.mouseMoved, 0.1), (.leftMouseDown, 0.1), (.leftMouseUp, 0.05)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            pump(hold)
        }
        pump(0.4)
    }

    func testChipScrollsALongOverviewToTheDecisions() throws {
        open(overview: String(repeating: "We talked about the plan at length and in detail. ", count: 200))
        try click("recordings.summaryChip")
        pump(1.0)

        let decisions = try XCTUnwrap(frame("recordings.overview.decisions"))
        XCTAssertLessThan(decisions.maxY, window.contentView?.bounds.height ?? 0, "the decisions are on screen")
        XCTAssertGreaterThan(decisions.minY, 0)
    }

    func testChipOpensTheOverviewAndIsNotDrawnThere() throws {
        open()
        XCTAssertNotNil(frame("recordings.summaryChip"), "the pill is on the Transcript tab")

        try click("recordings.summaryChip")
        XCTAssertNil(frame("recordings.summaryChip"), "on the Overview the pill has nothing to open, so it is gone")
        let overviewTab = try XCTUnwrap(frame("recordings.tab.overview"))
        XCTAssertGreaterThan(overviewTab.width, 0)

        try click("recordings.tab.transcript")
        XCTAssertNotNil(frame("recordings.summaryChip"), "back on the Transcript tab it returns")
    }
}

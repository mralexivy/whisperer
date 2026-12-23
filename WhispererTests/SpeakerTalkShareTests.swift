//
//  SpeakerTalkShareTests.swift
//  WhispererTests
//
//  How much each speaker talked: the arithmetic, and the header strip in a real window.
//

import AppKit
import SwiftUI
import XCTest
@testable import whisperer

@MainActor
final class SpeakerTalkShareTests: XCTestCase {

    private static var keepAlive: [AnyObject] = []

    private func paragraph(_ name: String, _ index: Int, _ start: Double?, _ end: Double?, words: Int = 3) -> TranscriptParagraph {
        TranscriptParagraph(id: UUID().uuidString, text: Array(repeating: "word", count: words).joined(separator: " "),
                            start: start, end: end, speakerName: name, speakerIndex: index)
    }

    func testShareIsSpeakingTimeLargestFirst() {
        let shares = SpeakerShare.shares(of: [
            paragraph("Me", 0, 0, 30, words: 90), paragraph("Volvovskyj", 1, 40, 110), paragraph("Me", 0, 110, 120)])
        XCTAssertEqual(shares.map(\.name), ["Volvovskyj", "Me"])
        XCTAssertEqual(shares.map(\.percent), [64, 36])
        XCTAssertEqual(shares.map(\.speakerIndex), [1, 0])
    }

    func testPercentagesAlwaysAddUpToAHundred() {
        let shares = SpeakerShare.shares(of: (0..<3).map { paragraph("S\($0)", $0, Double($0), Double($0) + 1) })
        XCTAssertEqual(shares.map(\.percent).reduce(0, +), 100)
        XCTAssertEqual(shares.map(\.percent), [34, 33, 33])
    }

    func testWordsCountWhenThereIsNoTiming() {
        let shares = SpeakerShare.shares(of: [paragraph("A", 0, nil, nil, words: 1), paragraph("B", 1, nil, nil, words: 3)])
        XCTAssertEqual(shares.map(\.percent), [75, 25])
    }

    func testAShortInterjectionIsNotShownAsZero() {
        let shares = SpeakerShare.shares(of: [paragraph("A", 0, 0, 1000), paragraph("B", 1, 1000, 1001)])
        XCTAssertEqual(shares.last?.percentLabel, "<1%")
    }

    // MARK: Merge

    private func card(_ name: String, _ index: Int, _ start: Double, _ length: Double = 5) -> MeetingSegment {
        MeetingSegment(timestamp: start, endTimestamp: start + length, text: "Some words said.", speakerName: name, speakerIndex: index)
    }

    func testMergeMovesEveryCardAndUndoPutsThemBack() {
        var segments = [card("Alex", 0, 0), card("Speaker 3", 2, 5), card("Dana", 1, 10)]
        let before = segments.speakerLabels
        segments.merge([SpeakerMerge(source: "Speaker 3", target: "Alex")])
        XCTAssertEqual(segments.map(\.speakerName), ["Alex", "Alex", "Dana"])
        XCTAssertEqual(segments.map(\.speakerIndex), [0, 0, 1])
        segments.restore(before)
        XCTAssertEqual(segments.speakerLabels, before)
    }

    func testSuggestsTheSameVoiceAndTheStrayVoiceButNotARealOne() {
        let segments = [
            card("Speaker 1", 0, 0), card("Alex", 0, 5, 100), card("Speaker 3", 2, 105, 3), card("Alex", 0, 108, 100),
            card("Dana", 1, 208, 60), card("Speaker 4", 3, 268, 60)]
        let paragraphs = TranscriptDocument(meeting: meetingRecord(segments)).paragraphs
        let found = SpeakerMergeSuggestion.suggestions(for: paragraphs)
        XCTAssertEqual(found.map(\.merge), [SpeakerMerge(source: "Speaker 1", target: "Alex"),
                                            SpeakerMerge(source: "Speaker 3", target: "Alex")])
        XCTAssertEqual(found.map(\.reason), [.sameVoice, .insideTurns])
    }

    func testStoredMergeSavesAndUndoes() async throws {
        let manager = MeetingManager(database: HistoryDatabase(inMemory: true))
        Self.keepAlive.append(manager)
        let id = await manager.beginSession(title: "Sync", language: "en", modelUsed: "m")
        await manager.updateSegments(meetingID: id, segments: [card("Alex", 0, 0), card("Speaker 2", 1, 5)])

        let before = await manager.mergeSpeakers(meetingID: id, [SpeakerMerge(source: "Speaker 2", target: "Alex")])
        let merged = await manager.meeting(id: id)
        XCTAssertEqual(merged?.segments.map(\.speakerName), ["Alex", "Alex"])

        await manager.restoreSpeakers(meetingID: id, try XCTUnwrap(before))
        let restored = await manager.meeting(id: id)
        XCTAssertEqual(restored?.segments.map(\.speakerName), ["Alex", "Speaker 2"])
    }

    private func meetingRecord(_ segments: [MeetingSegment]) -> MeetingRecord {
        var meeting = MeetingRecord(id: UUID(), title: "Sync", language: "en", modelUsed: "m")
        meeting.isInProgress = false
        meeting.segments = segments
        return meeting
    }

    func testClickingMergeAsksForTheSuggestedMerge() throws {
        let scope = "merge-\(UUID().uuidString)"
        var asked: [SpeakerMerge] = []
        let suggestion = SpeakerMergeSuggestion(merge: .init(source: "Speaker 3", target: "Me"), reason: .sameVoice)
        let shares = SpeakerShare.shares(of: [paragraph("Me", 0, 0, 60), paragraph("Speaker 3", 0, 60, 66)])
        let host = NSHostingView(rootView: SpeakerTalkBreakdown(shares: shares, suggestions: [suggestion], canMerge: true,
                                                              merge: { asked += $0 })
            .environment(\.uiTestScope, scope)
            .frame(width: 320, height: 420, alignment: .top))
        let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: 320, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        Self.keepAlive += [host, window]
        pump(0.6)

        let frame = try XCTUnwrap(UITestFrames.frames[UITestFrames.key(scope: scope, id: "speakers.merge.Speaker 3")])
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: frame.midX, y: 420 - frame.midY), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
            pump(0.1)
        }
        pump(0.4)
        XCTAssertEqual(asked, [suggestion.merge])
        window.orderOut(nil)
    }

    func testHeaderStripShowsAndOpensTheBreakdown() throws {
        var meeting = MeetingRecord(id: UUID(), title: "DevOpsDays Meet with Julia", language: "en", modelUsed: "m")
        meeting.isInProgress = false
        meeting.duration = 120
        meeting.segments = [
            MeetingSegment(timestamp: 0, endTimestamp: 70, text: "A long answer about the talk.", speakerName: "Volvovskyj", speakerIndex: 1),
            MeetingSegment(timestamp: 70, endTimestamp: 110, text: "A shorter reply.", speakerName: "Me", speakerIndex: 0),
            MeetingSegment(timestamp: 110, endTimestamp: 116, text: "Right.", speakerName: "Speaker 3", speakerIndex: 0)]
        meeting.aiSummary = MeetingAISummary(
            overview: "Plan.", keyTopics: [], decisions: [DecisionItem(label: "Ship", text: "Ship in May")],
            openQuestions: [], nextMeeting: nil, actionItems: [MeetingActionItem(text: "Draft")], generatedAt: nil)
        let fixture = RecordingsWorkspaceFixture(document: TranscriptDocument(meeting: meeting), record: meeting)

        for width in [1320.0, 900.0] {
            let scope = "talk-\(UUID().uuidString)"
            let playback = RecordingPlaybackController()
            let size = CGSize(width: width, height: 760)
            let host = NSHostingView(rootView: RecordingsWorkspaceView(fixture: fixture, playback: playback, testScope: scope)
                .frame(width: size.width, height: size.height))
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.appearance = NSAppearance(named: .darkAqua)
            window.orderFront(nil)
            Self.keepAlive += [playback, window, host]
            pump(1.2)
            try snapshot(host, "talk-header-\(Int(width))")

            let frame = try XCTUnwrap(UITestFrames.frames[UITestFrames.key(scope: scope, id: "recordings.talkShare")])
            let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
            let point = NSPoint(x: frame.midX, y: size.height - frame.midY)
            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                pump(0.1)
            }
            pump(0.8)
            let popover = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) },
                                        "clicking the speakers opens the talk time breakdown")
            if let content = popover.contentView { try snapshot(content, "talk-popover-\(Int(width))") }
            popover.orderOut(nil)
            window.orderOut(nil)
        }
    }

    private func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }

    private func snapshot(_ view: NSView, _ name: String) throws {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).png")
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        print("SNAPSHOT \(url.path)")
    }
}

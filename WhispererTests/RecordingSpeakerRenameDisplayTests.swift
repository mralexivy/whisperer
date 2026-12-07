//
//  RecordingSpeakerRenameDisplayTests.swift
//  WhispererTests
//
//  Naming a voice in the Recordings reader shows the name at once, only on that voice, and
//  only on the recording that is open.
//

import XCTest
@testable import whisperer

@MainActor
final class RecordingSpeakerRenameDisplayTests: XCTestCase {

    private static var keepAlive: [AnyObject] = []

    private func record() -> MeetingRecord {
        var m = MeetingRecord(title: "Sync", language: "en", modelUsed: "test")
        m.isInProgress = false
        m.segments = [
            MeetingSegment(timestamp: 0, endTimestamp: 2, text: "one", speakerName: "Speaker 1", speakerIndex: 0),
            MeetingSegment(timestamp: 2, endTimestamp: 4, text: "two", speakerName: "Speaker 2", speakerIndex: 1),
            MeetingSegment(timestamp: 4, endTimestamp: 6, text: "three", speakerName: "Speaker 1", speakerIndex: 0),
        ]
        return m
    }

    func testRenameShowsOnEveryParagraphOfThatVoiceOnly() {
        let model = RecordingDetailModel()
        Self.keepAlive.append(model)
        let r = record()
        model.showForTesting(document: TranscriptDocument(meeting: r), record: r)

        model.applySpeakerRename(index: 0, name: "Dana")

        XCTAssertEqual(model.document?.paragraphs.map(\.speakerName), ["Dana", "Speaker 2", "Dana"])
        XCTAssertEqual(model.meetingRecord?.segments.map(\.speakerName), ["Dana", "Speaker 2", "Dana"])
        XCTAssertEqual(model.shownParagraphs.map(\.speakerIndex), [0, 1, 0], "the voice keeps its index, so its color stays")
    }

    func testRenameWithNoDocumentIsHarmless() {
        let model = RecordingDetailModel()
        Self.keepAlive.append(model)
        model.applySpeakerRename(index: 0, name: "Dana")
        XCTAssertNil(model.document)
    }
}

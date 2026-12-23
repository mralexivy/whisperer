//
//  TranscriptEditingTests.swift
//  WhispererIOSTests
//
//  Pure transcript-editor operations (S10) and the notes merge / stale rules used
//  by Meeting Detail (S09).
//

import Foundation
import Testing
@testable import WhispererIOS

@Suite struct TranscriptEditingTests {
    private let rec = UUID(), rev = UUID()

    private func seg(_ key: String, _ start: Double, _ end: Double, _ raw: String, edited: String? = nil) -> TranscriptSegment {
        TranscriptSegment(recordingID: rec, revisionID: rev, key: key, start: start, end: end, rawText: raw, editedText: edited, speakerID: "S1")
    }

    @Test func mergeKeepsFirstKeyAndSpansBoth() throws {
        let list = [seg("s0", 0, 5, "Hello"), seg("s1", 5, 9, "world"), seg("s2", 9, 12, "again")]
        let merged = try #require(TranscriptEditorModel.merged(list, at: 0))
        #expect(merged.map(\.key) == ["s0", "s2"])
        #expect(merged[0].start == 0 && merged[0].end == 9)
        #expect(merged[0].rawText == "Hello world")
        #expect(merged[0].editedText == nil)
        #expect(TranscriptEditorModel.merged(list, at: 2) == nil)
    }

    @Test func mergeCarriesEditsWithoutLosingRaw() throws {
        let list = [seg("s0", 0, 5, "helo", edited: "Hello"), seg("s1", 5, 9, "world")]
        let merged = try #require(TranscriptEditorModel.merged(list, at: 0))
        #expect(merged[0].rawText == "helo world")
        #expect(merged[0].editedText == "Hello world")
    }

    @Test func splitUneditedSplitsRawAndDerivesKey() throws {
        let list = [seg("s4", 10, 20, "first half second half")]
        let split = try #require(TranscriptEditorModel.split(list, at: 0, offset: 11))
        #expect(split.map(\.key) == ["s4", "s4.1"])
        #expect(split[0].id == list[0].id)
        #expect(split[0].rawText == "first half")
        #expect(split[1].rawText == "second half")
        #expect(split[0].end == split[1].start)
        #expect(split[1].start > 10 && split[1].start < 20)
        #expect(TranscriptEditorModel.split(list, at: 0, offset: 0) == nil)
    }

    @Test func splitEditedKeepsOriginalOnFirstHalf() throws {
        let list = [seg("s1", 0, 4, "raw words here", edited: "Edited words here")]
        let split = try #require(TranscriptEditorModel.split(list, at: 0, offset: 6))
        #expect(split[0].rawText == "raw words here")
        #expect(split[0].editedText == "Edited")
        #expect(split[1].editedText == "words here")
    }

    @Test func uniqueKeyAvoidsCollisions() {
        #expect(TranscriptEditorModel.uniqueKey(base: "s4", existing: ["s4", "s4.1"]) == "s4.2")
    }

    @Test func findAndReplaceCountsAndKeepsRaw() {
        let list = [seg("s0", 0, 1, "Hebrew test set, hebrew data"), seg("s1", 1, 2, "nothing"), seg("s2", 2, 3, "HEBREW")]
        let count = TranscriptEditorModel.matchCount(list, find: "hebrew")
        #expect(count.matches == 3 && count.segments == 2)
        let replaced = TranscriptEditorModel.replacingAll(list, find: "hebrew", with: "Hebrew")
        #expect(replaced[0].rawText == list[0].rawText)
        #expect(replaced[0].editedText == "Hebrew test set, Hebrew data")
        #expect(replaced[1] == list[1])
        #expect(replaced[2].editedText == "Hebrew")
    }

    @Test func copyFormatting() {
        let list = [seg("s0", 75, 80, "Hi"), seg("s1", 3700, 3710, "Bye")]
        let text = TranscriptEditorModel.format(list, timestamps: true, speaker: { _ in "Dana" })
        #expect(text == "[01:15] Dana: Hi\n[1:01:40] Dana: Bye")
        #expect(TranscriptEditorModel.format(list, timestamps: false, speaker: { _ in nil }) == "Hi\n\nBye")
    }

    @Test func regenerationKeepsUserEditedActions() {
        var edited = ActionItem(task: "Run benchmarks", owner: "Dana", dueDate: nil, sourceIDs: ["s6"])
        edited.isUserEdited = true
        edited.isDone = true
        let untouched = ActionItem(task: "Old item", owner: nil, dueDate: nil, sourceIDs: ["s1"])
        let fresh = [ActionItem(task: "Run device benchmarks", owner: "S3", dueDate: "this week", sourceIDs: ["s6"]),
                     ActionItem(task: "Share latency numbers", owner: nil, dueDate: "Friday", sourceIDs: ["s10"])]
        let merged = MeetingDetailModel.mergeActions(old: [edited, untouched], fresh: fresh)
        #expect(merged.map(\.task) == ["Run benchmarks", "Share latency numbers"])
        #expect(merged[0].isDone && merged[0].owner == "Dana")
    }

    @Test func staleWhenEditedAfterNotes() {
        let defaults = UserDefaults(suiteName: "stale.\(UUID().uuidString)")!
        var revision = SampleContent.revision
        let recording = SampleContent.recording
        var artifact = SampleContent.artifact
        #expect(!TranscriptEditStamp.isStale(artifact: artifact, revision: revision, recording: recording, defaults: defaults))
        revision.hasUserEdits = true
        // Edited, edit time unknown → stale.
        #expect(TranscriptEditStamp.isStale(artifact: artifact, revision: revision, recording: recording, defaults: defaults))
        TranscriptEditStamp.markEdited(recording.id, at: artifact.createdAt.addingTimeInterval(-60), defaults: defaults)
        #expect(!TranscriptEditStamp.isStale(artifact: artifact, revision: revision, recording: recording, defaults: defaults))
        TranscriptEditStamp.markEdited(recording.id, at: artifact.createdAt.addingTimeInterval(60), defaults: defaults)
        #expect(TranscriptEditStamp.isStale(artifact: artifact, revision: revision, recording: recording, defaults: defaults))
        artifact.revisionID = UUID()
        revision.hasUserEdits = false
        #expect(TranscriptEditStamp.isStale(artifact: artifact, revision: revision, recording: recording, defaults: defaults))
    }

    @MainActor @Test func librarySectionsGroupByDay() {
        let cal = Calendar(identifier: .gregorian)
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 12))!
        func r(_ daysAgo: Int) -> Recording {
            Recording(kind: .meeting, title: "\(daysAgo)", createdAt: cal.date(byAdding: .day, value: -daysAgo, to: now)!)
        }
        let sections = LibrarySections.group([r(0), r(1), r(3), r(30)], now: now, calendar: cal)
        #expect(sections.map(\.title) == ["Today", "Yesterday", "This week", "Earlier"])
    }
}

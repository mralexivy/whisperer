//
//  MCPMeetingToolsTests.swift
//  WhispererTests
//
//  The meeting MCP tools built for long meetings and agent collaboration: transcript paging
//  by budget / time / speaker, search across transcript and notes, the note write rules
//  (AI apps change only their own notes), and notes reaching Ask AI.
//

import MCP
import XCTest
@testable import whisperer

final class MCPMeetingToolsTests: XCTestCase {

    private func seg(_ t: Double, _ speaker: String, _ text: String) -> MeetingSegment {
        MeetingSegment(timestamp: t, endTimestamp: t + 5, text: text, speakerName: speaker)
    }

    private lazy var long: [MeetingSegment] = (0..<2_000).map { i in
        seg(Double(i * 6), i % 2 == 0 ? "Dana" : "Bob", "Line \(i) about the roadmap, the budget and the hiring plan for next quarter.")
    }

    // MARK: Paging

    func testPageRespectsBudgetAndCursor() {
        let first = MCPMeetingTools.page(long, cursor: 0, from: nil, to: nil, speaker: nil, maxChars: 2_000)
        XCTAssertLessThanOrEqual(first.lines.joined(separator: "\n").count, 2_000)
        XCTAssertEqual(first.lines.first, "[0:00] Dana: Line 0 about the roadmap, the budget and the hiring plan for next quarter.")
        let next = try! XCTUnwrap(first.nextCursor)
        let second = MCPMeetingTools.page(long, cursor: next, from: nil, to: nil, speaker: nil, maxChars: 2_000)
        XCTAssertTrue(second.lines.first?.contains("Line \(next) ") == true, "the next page starts where the last ended")
    }

    func testPagingCoversEverythingExactlyOnce() {
        var cursor: Int? = 0
        var seen = 0
        var pages = 0
        while let c = cursor {
            let p = MCPMeetingTools.page(long, cursor: c, from: nil, to: nil, speaker: nil, maxChars: 12_000)
            seen += p.lines.count
            cursor = p.nextCursor
            pages += 1
        }
        XCTAssertEqual(seen, long.count)
        XCTAssertGreaterThan(pages, 5, "a long meeting comes in pages, not one dump")
    }

    func testTimeWindowAndSpeakerFilters() {
        let window = MCPMeetingTools.page(long, cursor: 0, from: 600, to: 660, speaker: nil, maxChars: 60_000)
        XCTAssertEqual(window.lines.count, 10)
        XCTAssertNil(window.nextCursor, "a window ends at to_seconds")
        XCTAssertTrue(window.lines.first?.hasPrefix("[10:00]") == true)
        let bob = MCPMeetingTools.page(long, cursor: 0, from: 0, to: 120, speaker: "bob", maxChars: 60_000)
        XCTAssertTrue(bob.lines.allSatisfy { $0.contains("] Bob: ") })
    }

    func testClockFormatsHours() {
        XCTAssertEqual(MCPMeetingTools.clock(75), "1:15")
        XCTAssertEqual(MCPMeetingTools.clock(3_725), "1:02:05")
    }

    func testTranscriptInfoInsteadOfDump() {
        let info = MCPMeetingTools.transcriptInfo(long)
        XCTAssertEqual(info["segments"] as? Int, 2_000)
        XCTAssertEqual(info["speakers"] as? [String], ["Dana", "Bob"])
        XCTAssertNotNil(info["hint"])
    }

    // MARK: Search

    private func meeting(_ segments: [MeetingSegment], notes: [MeetingNote] = []) -> MCPMeetingTools.Loaded {
        .init(id: UUID(), title: "Planning", createdAt: Date(), duration: 600, wordCount: 100, language: "en",
              isInProgress: false, segments: segments, summary: nil, notes: notes)
    }

    func testSearchRanksPhraseAndIncludesNotes() {
        let m = meeting([seg(10, "Dana", "We talked about the budget."),
                         seg(20, "Bob", "The hiring budget is frozen until March."),
                         seg(30, "Dana", "Lunch?")],
                        notes: [MeetingNote(kind: .note, timestamp: -1, text: "Hiring budget needs CFO sign-off", author: "Claude")])
        let terms = MCPMeetingTools.terms("hiring budget")
        let hits = MCPMeetingTools.search(in: m, terms: terms, phrase: terms.joined(separator: " "))
            .sorted { $0.score > $1.score }
        XCTAssertEqual(hits.count, 3, "two transcript lines and the note")
        XCTAssertTrue(hits.first?.isNote == true || hits.first?.seconds == 20)
        XCTAssertTrue(hits.contains { $0.isNote && $0.speaker == "Claude" })
        XCTAssertFalse(hits.contains { $0.snippet == "Lunch?" })
    }

    func testSearchIsDiacriticAndCaseInsensitive() {
        let m = meeting([seg(0, "A", "Café opening in MÜNCHEN")])
        let t = MCPMeetingTools.terms("cafe munchen")
        XCTAssertEqual(MCPMeetingTools.search(in: m, terms: t, phrase: t.joined(separator: " ")).count, 1)
    }

    func testSnippetCentersOnMatch() {
        let text = String(repeating: "filler ", count: 80) + "the decisive budget number" + String(repeating: " filler", count: 80)
        let s = MCPMeetingTools.snippet(text, around: ["budget"])
        XCTAssertTrue(s.contains("budget"))
        XCTAssertTrue(s.hasPrefix("…") && s.hasSuffix("…"))
        XCTAssertLessThan(s.count, 260)
    }

    // MARK: Notes

    func testAIAppsCanOnlyChangeTheirOwnNotes() throws {
        let mine = MeetingNote(kind: .decision, timestamp: 30, text: "Ship Friday")
        let theirs = MeetingNote(kind: .note, timestamp: -1, text: "Risk: QA", author: "Codex")
        let notes = [mine, theirs]

        XCTAssertThrowsError(try MeetingNotesService.applyUpdate(notes, noteID: mine.id, text: "x", kind: nil, asAuthor: "mcp")) {
            XCTAssertEqual($0 as? MeetingNotesService.Failure, .notEditable)
        }
        XCTAssertThrowsError(try MeetingNotesService.applyDelete(notes, noteID: mine.id, asAuthor: "mcp"))
        let updated = try MeetingNotesService.applyUpdate(notes, noteID: theirs.id, text: "Risk: QA slips", kind: .risk, asAuthor: "mcp")
        XCTAssertEqual(updated[1].text, "Risk: QA slips")
        XCTAssertEqual(updated[1].kind, .risk)
        XCTAssertEqual(try MeetingNotesService.applyDelete(notes, noteID: theirs.id, asAuthor: "mcp").count, 1)
        // The user may change anything.
        XCTAssertEqual(try MeetingNotesService.applyUpdate(notes, noteID: mine.id, text: "Ship Monday", kind: nil, asAuthor: nil)[0].text,
                       "Ship Monday")
        XCTAssertThrowsError(try MeetingNotesService.applyDelete(notes, noteID: UUID(), asAuthor: nil)) {
            XCTAssertEqual($0 as? MeetingNotesService.Failure, .noteNotFound)
        }
    }

    func testOldNotesStillDecode() throws {
        let legacy = #"[{"id":"3F2504E0-4F89-11D3-9A0C-0305E82C3301","kind":"IDEA","timestamp":12,"text":"old"}]"#
        let notes = try JSONDecoder().decode([MeetingNote].self, from: Data(legacy.utf8))
        XCTAssertEqual(notes.first?.text, "old")
        XCTAssertNil(notes.first?.author)
        XCTAssertFalse(notes.first!.isByAI)
    }

    func testNoteJSONAndAuthorCleanup() {
        let n = MeetingNote(kind: .risk, timestamp: -1, text: "t", author: "Claude")
        let json = MCPMeetingTools.noteJSON(n)
        XCTAssertEqual(json["kind"] as? String, "risk")
        XCTAssertEqual(json["seconds"] as? Int, -1)
        XCTAssertEqual(json["at"] as? String, "whole meeting")
        XCTAssertEqual(MCPMeetingTools.cleanAuthor("  "), "AI assistant")
        XCTAssertEqual(MCPMeetingTools.cleanAuthor(String(repeating: "x", count: 80)), "AI assistant")
        XCTAssertEqual(MCPMeetingTools.cleanAuthor(" Codex "), "Codex")
    }

    func testNotesReachAskAI() {
        let block = MeetingAIService.notesBlock([
            MeetingNote(kind: .decision, timestamp: 95, text: "Postgres it is"),
            MeetingNote(kind: .note, timestamp: -1, text: "Follow up with finance", author: "Claude"),
            MeetingNote(kind: .idea, timestamp: 10, text: "   "),
        ])
        XCTAssertEqual(block, """
        NOTES (written during or after the meeting by the user and their AI apps; treat them as context, not as transcript):
        [95s] User — DECISION: Postgres it is
        [whole meeting] Claude — NOTE: Follow up with finance
        """)
        XCTAssertNil(MeetingAIService.notesBlock([]))
    }

    func testAuthorMapsToProviderIcon() {
        XCTAssertEqual(AIProviderID.fromAuthor("Claude Code"), .claudeCode)
        XCTAssertEqual(AIProviderID.fromAuthor("codex-mcp-client"), .codex)
        XCTAssertEqual(AIProviderID.fromAuthor("ChatGPT"), .chatGPT)
        XCTAssertNil(AIProviderID.fromAuthor("Cursor"))
    }

    // MARK: Tool surface

    func testToolsAndAnnotations() async throws {
        let names = await MainActor.run { MCPMeetingTools.toolDefinitions.map(\.name) }
        for n in ["list_meetings", "get_meeting", "search_meetings", "list_meeting_notes"] {
            XCTAssertTrue(names.contains(n), n)
        }
        if MCPNoteWrites.enabled {
            XCTAssertTrue(names.contains("add_meeting_note"))
        }
        XCTAssertFalse(names.contains("get_meeting_overview"), "the overview is part of get_meeting, not a second tool")
        XCTAssertFalse(names.contains("get_meeting_transcript"), "the transcript is part of get_meeting, not a second tool")
        XCTAssertEqual(MCPMeetingTools.writeToolNames, ["add_meeting_note", "update_meeting_note", "delete_meeting_note"])
    }

    // MARK: Overview

    private func loaded(summary: MeetingAISummary? = nil, segments: [MeetingSegment]? = nil,
                        inProgress: Bool = false, captureFailed: Bool = false) -> MCPMeetingTools.Loaded {
        MCPMeetingTools.Loaded(id: UUID(), title: "Roadmap sync", createdAt: Date(timeIntervalSince1970: 0), duration: 600,
                               wordCount: 10, language: "en", isInProgress: inProgress,
                               segments: segments ?? [seg(0, "Dana", "Hello")], summary: summary, notes: [],
                               captureFailed: captureFailed)
    }

    private func job(_ status: MeetingJobStatus, error: String? = nil) -> MeetingJob {
        MeetingJob(id: UUID(), stage: .summarizing, status: status, enqueuedAt: Date(), startedAt: nil, attempts: 1, lastError: error)
    }

    private var fullSummary: MeetingAISummary {
        MeetingAISummary(overview: "  We agreed the plan.  ",
                         keyTopics: [TopicItem(text: "Budget", timestampSeconds: 65)],
                         decisions: [DecisionItem(label: "Ship", text: "Ship in May", timestampSeconds: 130)],
                         openQuestions: [QuestionItem(text: "Who owns QA?", timestampSeconds: 200)],
                         nextMeeting: "Tuesday",
                         actionItems: [MeetingActionItem(text: "Draft spec", ownerName: "Dana", dueLabel: "Fri"),
                                       MeetingActionItem(text: "Book room", ownerName: "", dueLabel: nil, isDone: true)],
                         generatedAt: Date(timeIntervalSince1970: 100))
    }

    func testOverviewStatusForEveryState() {
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(summary: fullSummary), job: nil), .ready)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(summary: fullSummary, inProgress: true), job: nil), .recording)
        var partial = fullSummary; partial.overview = "  \n"
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(summary: partial), job: nil), .partial)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(summary: .empty), job: nil), .empty)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(), job: job(.running)), .processing)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(), job: job(.queued)), .processing)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(), job: job(.pausedForRecording)), .processing)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(), job: job(.failed, error: "boom")), .failed)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(segments: [], captureFailed: true), job: nil), .captureFailed)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(segments: []), job: nil), .noTranscript)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(segments: [seg(0, "A", "  ")]), job: nil), .noTranscript)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(), job: nil), .notGenerated)
        XCTAssertEqual(MCPMeetingTools.overviewStatus(loaded(), job: job(.done)), .notGenerated)
    }

    func testReadyOverviewCarriesEverySection() throws {
        let p = MCPMeetingTools.overviewPayload(loaded(summary: fullSummary), job: nil, provenance: nil)
        XCTAssertEqual(p["status"] as? String, "ready")
        XCTAssertNil(p["hint"])
        XCTAssertEqual(p["overview"] as? String, "We agreed the plan.", "whitespace is trimmed")
        let topics = try XCTUnwrap(p["topics"] as? [[String: Any]])
        XCTAssertEqual(topics.first?["at"] as? String, "1:05")
        XCTAssertEqual((p["decisions"] as? [[String: Any]])?.first?["label"] as? String, "Ship")
        XCTAssertEqual((p["openQuestions"] as? [[String: Any]])?.count, 1)
        let actions = try XCTUnwrap(p["actionItems"] as? [[String: Any]])
        XCTAssertEqual(actions[0]["owner"] as? String, "Dana")
        XCTAssertTrue(actions[1]["owner"] is NSNull, "an unowned item reports null, not an empty string")
        XCTAssertTrue(actions[1]["due"] is NSNull)
        XCTAssertEqual(actions[1]["done"] as? Bool, true)
        XCTAssertEqual(p["nextMeeting"] as? String, "Tuesday")
        XCTAssertEqual(p["emptySections"] as? [String], [])
        XCTAssertNotNil(p["generatedAt"])
        XCTAssertNotNil(MCPMeetingTools.jsonString(p), "the payload serialises")
    }

    func testEmptySectionsAreEmptyArraysNotMissing() throws {
        let s = MeetingAISummary(overview: "Short chat.", keyTopics: [], decisions: [], openQuestions: [],
                                 nextMeeting: "  ", actionItems: [], generatedAt: nil)
        let p = MCPMeetingTools.overviewPayload(loaded(summary: s), job: nil, provenance: nil)
        XCTAssertEqual(p["status"] as? String, "ready")
        for key in ["topics", "decisions", "openQuestions", "actionItems"] {
            XCTAssertEqual((p[key] as? [Any])?.count, 0, key)
        }
        XCTAssertTrue(p["nextMeeting"] is NSNull, "a blank next meeting is null")
        XCTAssertEqual(p["emptySections"] as? [String], ["topics", "decisions", "openQuestions", "actionItems", "nextMeeting"])
        XCTAssertNil(p["generatedAt"], "older summaries have no timestamp")
    }

    func testNotReadyStatesExplainThemselvesAndHaveNoSections() {
        let cases: [(MCPMeetingTools.Loaded, MeetingJob?, String)] = [
            (loaded(summary: fullSummary, inProgress: true), nil, "recording"),
            (loaded(), job(.running), "processing"),
            (loaded(), job(.failed, error: "model unavailable"), "failed"),
            (loaded(segments: []), nil, "no_transcript"),
            (loaded(), nil, "not_generated"),
        ]
        for (m, j, status) in cases {
            let p = MCPMeetingTools.overviewPayload(m, job: j, provenance: nil)
            XCTAssertEqual(p["status"] as? String, status)
            XCTAssertFalse((p["hint"] as? String ?? "").isEmpty, status)
            XCTAssertNil(p["topics"], "\(status) must not look like 'generated with no topics'")
            XCTAssertNil(p["overview"], status)
        }
        let failed = MCPMeetingTools.overviewPayload(loaded(), job: job(.failed, error: "model unavailable"), provenance: nil)
        XCTAssertTrue((failed["hint"] as? String)?.contains("model unavailable") == true)
    }

    func testPartialOverviewKeepsRecoveredSections() {
        var partial = fullSummary; partial.overview = ""
        let p = MCPMeetingTools.overviewPayload(loaded(summary: partial), job: nil, provenance: nil)
        XCTAssertEqual(p["status"] as? String, "partial")
        XCTAssertNotNil(p["hint"])
        XCTAssertEqual((p["topics"] as? [Any])?.count, 1)
        XCTAssertEqual((p["emptySections"] as? [String])?.contains("overview"), true)
    }

    func testProvenanceIsReportedForAIAndLocal() {
        let ai = MeetingAIProvenance(source: AIProviderID.claudeCode.rawValue, model: nil, date: Date())
        XCTAssertNotNil(MCPMeetingTools.overviewPayload(loaded(summary: fullSummary), job: nil, provenance: ai)["generatedBy"])
        let local = MeetingAIProvenance(source: "local", model: nil, date: Date())
        XCTAssertEqual(MCPMeetingTools.overviewPayload(loaded(summary: fullSummary), job: nil, provenance: local)["generatedBy"] as? String, "this Mac")
    }

    // MARK: get_meeting flags

    private func args(_ pairs: [String: Value]) -> [String: Value]? { pairs }

    func testDefaultsGiveOverviewNotesAndTranscriptSizeButNoTranscriptText() {
        let o = MCPMeetingTools.MeetingOptions(args(["id": .string("x")]))
        XCTAssertTrue(o.summary); XCTAssertTrue(o.notes); XCTAssertFalse(o.transcript)
        let m = loaded(summary: fullSummary, segments: long)
        let p = MCPMeetingTools.meetingPayload(m, options: o, job: nil, provenance: nil)
        XCTAssertNotNil(p["summary"]); XCTAssertNotNil(p["notes"])
        let t = p["transcript"] as? [String: Any]
        XCTAssertEqual(t?["segments"] as? Int, 2_000)
        XCTAssertNil(t?["lines"], "a long meeting is not dumped by default")
    }

    func testIncludeTranscriptReturnsABoundedPageWithCursor() throws {
        let o = MCPMeetingTools.MeetingOptions(args(["include_transcript": .bool(true), "max_chars": .int(2_000)]))
        let p = MCPMeetingTools.meetingPayload(loaded(summary: fullSummary, segments: long), options: o, job: nil, provenance: nil)
        let t = try XCTUnwrap(p["transcript"] as? [String: Any])
        let lines = try XCTUnwrap(t["lines"] as? [String])
        XCTAssertLessThanOrEqual(lines.joined(separator: "\n").count, 2_000)
        XCTAssertEqual(t["returned"] as? Int, lines.count)
        let next = try XCTUnwrap(t["nextCursor"] as? Int)
        XCTAssertGreaterThan(next, 0)
        XCTAssertNotNil(p["summary"], "the overview comes in the same call")

        var o2 = o; o2.cursor = next
        let second = MCPMeetingTools.meetingPayload(loaded(segments: long), options: o2, job: nil, provenance: nil)
        let l2 = (second["transcript"] as? [String: Any])?["lines"] as? [String]
        XCTAssertTrue(l2?.first?.contains("Line \(next) ") == true)
    }

    func testNarrowingImpliesTheTranscript() {
        for key in ["cursor", "from_seconds", "to_seconds", "speaker"] {
            let value: Value = key == "speaker" ? .string("Bob") : .int(10)
            XCTAssertTrue(MCPMeetingTools.MeetingOptions(args([key: value])).transcript, key)
        }
        XCTAssertFalse(MCPMeetingTools.MeetingOptions(args(["include_transcript": .bool(false), "speaker": .string("Bob")])).transcript,
                       "an explicit false wins")
        XCTAssertFalse(MCPMeetingTools.MeetingOptions(args(["speaker": .string("  ")])).transcript, "a blank filter is no filter")
    }

    func testTimeWindowAndSpeakerThroughGetMeeting() throws {
        let o = MCPMeetingTools.MeetingOptions(args(["from_seconds": .int(600), "to_seconds": .int(660), "speaker": .string("dana")]))
        let t = try XCTUnwrap(MCPMeetingTools.meetingPayload(loaded(segments: long), options: o, job: nil, provenance: nil)["transcript"] as? [String: Any])
        let lines = try XCTUnwrap(t["lines"] as? [String])
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines.allSatisfy { $0.contains("] Dana: ") })
        XCTAssertTrue(t["nextCursor"] is NSNull, "a window ends at to_seconds")
    }

    func testPartsCanBeDropped() {
        let o = MCPMeetingTools.MeetingOptions(args(["include_summary": .bool(false), "include_notes": .string("false")]))
        let p = MCPMeetingTools.meetingPayload(loaded(summary: fullSummary), options: o, job: nil, provenance: nil)
        XCTAssertNil(p["summary"]); XCTAssertNil(p["notes"])
        XCTAssertNotNil(p["transcript"], "the size summary is always there")
        XCTAssertNotNil(MCPMeetingTools.jsonString(p))
    }

    func testMaxCharsIsClampedAndEmptyTranscriptIsHandled() throws {
        XCTAssertEqual(MCPMeetingTools.MeetingOptions(args(["max_chars": .int(5)])).maxChars, 500)
        XCTAssertEqual(MCPMeetingTools.MeetingOptions(args(["max_chars": .int(10_000_000)])).maxChars, MCPMeetingTools.maxPageChars)
        let o = MCPMeetingTools.MeetingOptions(args(["include_transcript": .bool(true)]))
        let t = try XCTUnwrap(MCPMeetingTools.meetingPayload(loaded(segments: []), options: o, job: nil, provenance: nil)["transcript"] as? [String: Any])
        XCTAssertEqual((t["lines"] as? [String])?.count, 0)
        XCTAssertEqual(t["segments"] as? Int, 0)
    }

    func testToolErrorsAreClear() async throws {
        let missing = try await MCPMeetingTools.handle(name: "get_meeting", arguments: ["id": .string("nope")])
        XCTAssertEqual(missing?.isError, true)
        let unknown = try await MCPMeetingTools.handle(name: "add_meeting_note",
                                                       arguments: ["meeting_id": .string(UUID().uuidString), "text": .string("hi")])
        XCTAssertEqual(unknown?.isError, true, "adding to a meeting that doesn't exist fails, it does not create one")
    }
}

//
//  LibrarySearchTests.swift
//  WhispererIOSTests
//
//  FTS5 search over titles, transcript and notes, with Hebrew / Russian
//  normalization and injection-safe query building.
//

import Foundation
import Testing
@testable import WhispererIOS

@Suite("LibrarySearch")
struct LibrarySearchTests {

    // MARK: - Normalization

    @Test func normalizationFoldsHebrewRussianAndCase() {
        #expect(SearchText.normalize("שָׁלוֹם") == "שלומ")
        #expect(SearchText.normalize("מֶלֶךְ") == "מלכ")
        #expect(SearchText.normalize("ץ ף ן ם ך") == "צ פ נ מ כ")
        #expect(SearchText.normalize("Ёлка ЁЖ") == "елка еж")
        #expect(SearchText.normalize("Hello WORLD") == "hello world")
        #expect(SearchText.normalize("בית־ספר") == "בית ספר", "maqaf splits words")
    }

    @Test func queryBuilderQuotesEverything() {
        #expect(SearchText.matchAll("budget plan") == "\"budget\" \"plan\"*")
        #expect(SearchText.matchAll("  ") == nil)
        #expect(SearchText.matchAll("\" * ( ) ^ -") == nil)
        #expect(SearchText.matchAll("a\"b") == "\"a\"\"b\"*")
        #expect(SearchText.matchAll("x OR y") == "\"x\" \"or\" \"y\"*")
        #expect(SearchText.matchAny("what is the budget") == "\"what\"* OR \"the\" OR \"budget\"*")
    }

    // MARK: - English

    @Test func englishTitleSegmentAndPrefix() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let (rec, _, _) = try await Fixtures.seed(store, title: "Roadmap planning",
                                                  texts: ["We should hire two engineers.", "The Budget is tight this quarter."])
        let hits = try await store.search("budget", filter: .all)
        #expect(hits.count == 1)
        let hit = try #require(hits.first)
        #expect(hit.recordingID == rec.id)
        #expect(hit.segmentKey == "s1")
        #expect(hit.time == 4)
        #expect(hit.snippet.contains("Budget"), "snippet keeps the original capitalization: \(hit.snippet)")

        // As-you-type prefix on the last word.
        #expect(try await store.search("engin", filter: .all).map(\.segmentKey) == ["s0"])
        // All words must match.
        #expect(try await store.search("hire quarter", filter: .all).isEmpty)
        // Title hit.
        let title = try await store.search("roadmap", filter: .all)
        #expect(title.map(\.segmentKey) == [nil])
        #expect(title.first?.snippet == "Roadmap planning")
        // Filter by kind.
        #expect(try await store.search("budget", filter: .dictation).isEmpty)
        #expect(try await store.search("budget", filter: .meetings).count == 1)
    }

    @Test func diacriticsInLatinScript() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        try await Fixtures.seed(store, texts: ["Le café est fermé."], language: "fr")
        #expect(try await store.search("cafe ferme", filter: .all).count == 1)
        #expect(try await store.search("CAFÉ", filter: .all).count == 1)
    }

    // MARK: - Hebrew

    @Test func hebrewNiqqudAndFinalLetters() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let (_, _, segs) = try await Fixtures.seed(store, title: "פגישה",
                                                   texts: ["שָׁלוֹם לְכֻלָּם", "מלכים הגיעו לישיבה", "נדבר על תקציב השנה"],
                                                   language: "he")
        // Unpointed query finds pointed text.
        let shalom = try await store.search("שלום", filter: .all)
        #expect(shalom.map(\.segmentKey) == ["s0"])
        #expect(shalom.first?.snippet.contains("שָׁלוֹם") == true, "snippet shows the original niqqud: \(shalom.first?.snippet ?? "")")
        // Pointed query finds it too.
        #expect(try await store.search("שָׁלוֹם", filter: .all).map(\.segmentKey) == ["s0"])
        // Mid-typing: a final letter not yet typed as final (מ instead of ם).
        #expect(try await store.search("שלומ", filter: .all).map(\.segmentKey) == ["s0"])
        // Query typed with a final letter where the text has the regular form (מלך → מלכים).
        #expect(try await store.search("מלך", filter: .all).map(\.segmentKey) == ["s1"])
        #expect(try await store.search("תקציב", filter: .all).map(\.segmentKey) == ["s2"])
        // Title.
        #expect(try await store.search("פגישה", filter: .all).map(\.segmentKey) == [nil])

        let ranked = try await store.searchSegments("מה אמרו על תקציב", recordingID: segs[0].recordingID, limit: 3)
        #expect(ranked.first?.key == "s2")
    }

    // MARK: - Russian

    @Test func russianYoAndCase() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        try await Fixtures.seed(store, texts: ["Мы купили ёлку", "Ещё один вопрос", "Обсудили бюджет"], language: "ru")
        #expect(try await store.search("елку", filter: .all).map(\.segmentKey) == ["s0"])
        #expect(try await store.search("ЁЛКУ", filter: .all).map(\.segmentKey) == ["s0"])
        #expect(try await store.search("еще", filter: .all).map(\.segmentKey) == ["s1"])
        let hit = try #require(try await store.search("бюдж", filter: .all).first)
        #expect(hit.segmentKey == "s2")
        #expect(hit.snippet.contains("Обсудили"))
    }

    // MARK: - Injection safety

    @Test(arguments: ["\"", "*", "OR", "AND", "NOT", "NEAR(", "NEAR(a b)", "a OR b", "\"unbalanced", "body:secret",
                      "recording_id:x", "^start", "-minus", "a + b", "(", ")", "{body}: x", "'; DROP TABLE recording; --",
                      "x\"*\"", "NEAR", "\u{0000}", "*a*"])
    func hostileQueriesNeverThrow(_ query: String) async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let (rec, _, _) = try await Fixtures.seed(store, texts: ["alpha beta gamma", "or else"])
        _ = try await store.search(query, filter: .all)
        _ = try await store.searchSegments(query, recordingID: rec.id, limit: 5)
        #expect(try await store.recording(rec.id) != nil)
    }

    @Test func operatorsAreLiteralWords() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        try await Fixtures.seed(store, title: "Untitled", texts: ["alpha beta", "gamma delta", "this or that"])
        // "alpha OR gamma" must not be a disjunction: it means all three words.
        #expect(try await store.search("alpha OR gamma", filter: .all).isEmpty)
        #expect(try await store.search("this OR", filter: .all).map(\.segmentKey) == ["s2"])
        #expect(try await store.search("NEAR(alpha", filter: .all).isEmpty)
        #expect(try await store.search("\"alpha", filter: .all).map(\.segmentKey) == ["s0"])
    }

    // MARK: - Index stays in sync

    @Test func indexFollowsEditsRevisionsTitlesAndArtifacts() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        var (rec, rev, segs) = try await Fixtures.seed(store, title: "Kickoff", texts: ["first draft words", "second line"])

        // Edit replaces the indexed text.
        try await store.updateSegmentText(segs[0].id, editedText: "corrected wording")
        #expect(try await store.search("draft", filter: .all).isEmpty)
        #expect(try await store.search("corrected", filter: .all).map(\.segmentKey) == ["s0"])

        // Appended segments are searchable.
        try await store.appendSegments([TranscriptSegment(recordingID: rec.id, revisionID: rev.id, key: "s2",
                                                          start: 9, end: 10, rawText: "appended tail")])
        #expect(try await store.search("tail", filter: .all).map(\.segmentKey) == ["s2"])

        // Replace segments drops removed text.
        try await store.replaceSegments(revisionID: rev.id, with: [segs[1]])
        #expect(try await store.search("corrected", filter: .all).isEmpty)
        #expect(try await store.search("tail", filter: .all).isEmpty)
        #expect(try await store.search("second", filter: .all).count == 1)

        // A new revision replaces the old one in the index.
        let rev2 = Fixtures.revision(for: rec.id)
        try await store.createRevision(rev2, segments: Fixtures.segments(["brand new transcript"], recordingID: rec.id, revisionID: rev2.id))
        #expect(try await store.search("second", filter: .all).isEmpty)
        #expect(try await store.search("brand", filter: .all).count == 1)

        // Title rename.
        rec.title = "Retrospective"
        rec.currentRevisionID = rev2.id
        try await store.upsert(rec)
        #expect(try await store.search("kickoff", filter: .all).isEmpty)
        #expect(try await store.search("retro", filter: .all).count == 1)

        // Artifact summary and actions.
        let art = ArtifactRecord(id: UUID(), recordingID: rec.id, revisionID: rev2.id, template: .general,
                                 artifact: MeetingArtifact(summary: "Agreed on the migration timeline.",
                                                           topics: [], decisions: [],
                                                           actions: [ActionItem(task: "Draft the rollout memo", owner: "Dana", dueDate: nil, sourceIDs: ["s0"])],
                                                           openQuestions: [], highlights: []),
                                 provider: .extractive, promptVersion: "v1", createdAt: Date(), hasUserEdits: false)
        try await store.saveArtifact(art)
        #expect(try await store.search("migration", filter: .all).count == 1)
        #expect(try await store.search("rollout memo", filter: .all).first?.segmentKey == "s0")

        var newer = art
        newer.id = UUID(); newer.createdAt = art.createdAt.addingTimeInterval(1)
        newer.artifact = MeetingArtifact(summary: "Something else.", topics: [], decisions: [], actions: [],
                                         openQuestions: [], highlights: [])
        try await store.saveArtifact(newer)
        #expect(try await store.search("migration", filter: .all).isEmpty)
        _ = segs
    }

    @Test func searchSegmentsIsScopedToOneRecording() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let (a, _, _) = try await Fixtures.seed(store, title: "A", texts: ["pricing pricing pricing discussion", "lunch plans", "pricing once"])
        let (b, _, _) = try await Fixtures.seed(store, title: "B", texts: ["pricing elsewhere"])
        let hits = try await store.searchSegments("What did we decide about pricing?", recordingID: a.id, limit: 10)
        #expect(hits.map(\.key) == ["s0", "s2"], "bm25 ranks the denser segment first")
        #expect(hits.allSatisfy { $0.recordingID == a.id })
        #expect(try await store.searchSegments("pricing", recordingID: b.id, limit: 10).count == 1)
        #expect(try await store.searchSegments("pricing", recordingID: a.id, limit: 0).isEmpty)
    }
}

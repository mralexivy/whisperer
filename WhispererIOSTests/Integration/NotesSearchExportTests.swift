//
//  NotesSearchExportTests.swift
//  WhispererIOSTests
//
//  Transcript -> real MeetingAnalyzer notes -> FTS search (he/ru/en) -> real LocalExportService
//  (txt/md/srt/vtt/json/pdf) -> permanent delete verified against the raw SQLite file.
//  See the header of ImportToTranscriptTests.swift for how to run.
//

import AVFoundation
import Foundation
import PDFKit
import SQLite3
import Testing
@testable import WhispererIOS

/// Read-only second connection to the library file, to look at the tables the store hides.
nonisolated struct RawDB {
    let url: URL

    private func open() throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { throw WhispererErrorCode.databaseFailed }
        return db
    }

    private func scalar(_ db: OpaquePointer, _ sql: String) -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func strings(_ db: OpaquePointer, _ sql: String, col: Int32 = 0) -> [String] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, col) { out.append(String(cString: c)) }
        return out
    }

    var tables: [String] {
        guard let db = try? open() else { return [] }
        defer { sqlite3_close(db) }
        return strings(db, "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
    }

    /// Tables (and columns) where any cell, cast to text, contains `needle`.
    func occurrences(of needle: String) throws -> [String] {
        let db = try open()
        defer { sqlite3_close(db) }
        var found: [String] = []
        for table in tables {
            let cols = strings(db, "SELECT name FROM pragma_table_info('\(table)')")
            for col in cols {
                let n = scalar(db, "SELECT count(*) FROM \"\(table)\" WHERE CAST(\"\(col)\" AS TEXT) LIKE '%\(needle)%'")
                if n > 0 { found.append("\(table).\(col)=\(n)") }
            }
        }
        return found
    }
}

@MainActor
@Suite("Notes, search, export, delete (real store)")
struct NotesSearchExportTests {

    static let english = ["Welcome everyone, this is the weekly sync.",
                          "We decided to hire two engineers before the end of the quarter.",
                          "Dana will send the budget report by Friday.",
                          "Who owns the launch checklist?"]
    static let hebrew = ["שָׁלוֹם לְכֻלָּם, זו ישיבת הצוות.", "החלטנו לאשר את תקציב השנה.", "דנה תשלח את הדוח עד יום חמישי.", "מלכים הגיעו לישיבה"]
    static let russian = ["Ёлка стоит в углу, начинаем встречу.", "Мы решили отправить отчёт в пятницу.", "Иван подготовит план запуска до среды."]

    func seedAll(_ store: SQLiteLibraryStore) async throws -> (en: Recording, he: Recording, ru: Recording) {
        let en = try await Fixtures.seed(store, title: "Weekly sync", texts: Self.english, language: "en").0
        let he = try await Fixtures.seed(store, title: "ישיבת צוות", texts: Self.hebrew, language: "he").0
        let ru = try await Fixtures.seed(store, title: "Планёрка", texts: Self.russian, language: "ru").0
        return (en, he, ru)
    }

    // MARK: - Notes

    @Test func analyzerProducesGroundedNotesThatArePersistedAndSearchable() async throws {
        let h = try E2E()
        let r = try await seedAll(h.store)
        let analyzer = MeetingAnalyzer(store: h.store)
        for (rec, lang) in [(r.en, "en"), (r.he, "he"), (r.ru, "ru")] {
            let record = try await analyzer.analyze(recordingID: rec.id, template: .general)
            try await h.store.saveArtifact(record)
            let keys = Set(try await h.segments(rec.id).map(\.key))
            let a = record.artifact
            print("[e2e] notes \(lang): provider=\(record.provider) summary=\(a.summary.prefix(80)) decisions=\(a.decisions.count) actions=\(a.actions.count)")
            #expect(!a.summary.isEmpty, "\(lang): empty summary")
            // Every evidence id exists in the transcript (no fabricated sources).
            let ids = (a.topics + a.decisions + a.openQuestions + a.highlights).flatMap(\.sourceIDs) + a.actions.flatMap(\.sourceIDs)
            #expect(ids.allSatisfy(keys.contains), "\(lang): unknown source ids \(Set(ids).subtracting(keys))")
            let saved = try #require(try await h.store.latestArtifact(recordingID: rec.id))
            #expect(saved.artifact == a)
            // Owners and dates must come from the transcript.
            let text = try await h.segments(rec.id).fullText
            for action in a.actions {
                if let owner = action.owner { #expect(text.contains(owner), "\(lang): owner \(owner) not in transcript") }
                if let due = action.dueDate { #expect(text.localizedCaseInsensitiveContains(due), "\(lang): date \(due) not in transcript") }
            }
        }
        // English notes found the decision and the action.
        let en = try #require(try await h.store.latestArtifact(recordingID: r.en.id))
        if en.provider == .extractive {
            #expect(en.artifact.decisions.contains { $0.text.localizedCaseInsensitiveContains("hire") })
            #expect(en.artifact.actions.contains { $0.task.localizedCaseInsensitiveContains("budget") })
        }
    }

    @Test func schedulerEnrichStageSavesAnArtifactForAPipelineTranscript() async throws {
        let h = try E2E()
        let id = try await h.importFile("test-sentences-en.wav", language: LanguageChoice(rawValue: "en"))
        h.makeScheduler(engines: [ControlledEngine(chunkSeconds: 6)], intelligence: MeetingAnalyzer(store: h.store))
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .ready)
        #expect(rec.errorCode == nil, "notes failed: \(rec.errorCode ?? "")")
        let artifact = try #require(try await h.store.latestArtifact(recordingID: id))
        #expect(artifact.revisionID == rec.currentRevisionID)
        let jobs = try await h.store.jobs(recordingID: id)
        #expect(Set(jobs.map(\.stage)) == [.transcribe, .clean, .enrich], "stages: \(jobs.map(\.stage))")
        #expect(jobs.allSatisfy { $0.state == .done })
    }

    // MARK: - Search

    @Test func searchFindsHebrewWithoutNiqqudRussianYoAndEnglish() async throws {
        let h = try E2E()
        let r = try await seedAll(h.store)

        // Hebrew: pointed text found by unpointed query, and the final-letter form (מלכים / מלך).
        let he1 = try await h.store.search("שלום", filter: .all)
        #expect(he1.contains { $0.recordingID == r.he.id && $0.segmentKey == "s0" })
        #expect(try await h.store.search("לכלם", filter: .all).contains { $0.recordingID == r.he.id })
        #expect(try await h.store.search("תקציב", filter: .all).contains { $0.recordingID == r.he.id && $0.segmentKey == "s1" })
        #expect(try await h.store.search("ישיבת", filter: .all).contains { $0.recordingID == r.he.id })
        // Pointed query finds the same.
        #expect(try await h.store.search("שָׁלוֹם", filter: .all).contains { $0.recordingID == r.he.id })
        // Hebrew never leaks into the English recording.
        #expect(!(try await h.store.search("שלום", filter: .all)).contains { $0.recordingID == r.en.id })

        // Russian: ё/е both ways, and title.
        #expect(try await h.store.search("елка", filter: .all).contains { $0.recordingID == r.ru.id && $0.segmentKey == "s0" })
        #expect(try await h.store.search("Ёлка", filter: .all).contains { $0.recordingID == r.ru.id })
        #expect(try await h.store.search("отчет", filter: .all).contains { $0.recordingID == r.ru.id && $0.segmentKey == "s1" })
        #expect(try await h.store.search("отчёт", filter: .all).contains { $0.recordingID == r.ru.id })
        #expect(try await h.store.search("планерка", filter: .all).contains { $0.recordingID == r.ru.id && $0.segmentKey == nil })

        // English, prefix, case.
        let en = try await h.store.search("BUDGET", filter: .all)
        #expect(en.contains { $0.recordingID == r.en.id && $0.segmentKey == "s2" })
        #expect(try await h.store.search("engin", filter: .all).contains { $0.recordingID == r.en.id })
        #expect(try await h.store.search("nonexistentword", filter: .all).isEmpty)
        // Hostile query text is inert.
        _ = try await h.store.search("\" OR 1=1 -- * (", filter: .all)
    }

    @Test func notesAreIndexedAndRemovedWhenTheTranscriptIsRevisedThenSearchStillWorks() async throws {
        let h = try E2E()
        let r = try await seedAll(h.store)
        let record = try await MeetingAnalyzer(store: h.store).analyze(recordingID: r.en.id, template: .general)
        try await h.store.saveArtifact(record)
        let hits = try await h.store.search("Friday", filter: .all)
        #expect(hits.contains { $0.recordingID == r.en.id })
        // Editing a segment is reflected in search.
        let segs = try await h.segments(r.en.id)
        try await h.store.updateSegmentText(segs[0].id, editedText: "Willkommen zur wöchentlichen Besprechung")
        #expect(try await h.store.search("besprechung", filter: .all).contains { $0.recordingID == r.en.id && $0.segmentKey == "s0" })
        #expect(!(try await h.store.search("welcome", filter: .all)).contains { $0.recordingID == r.en.id && $0.segmentKey == "s0" })
    }

    // MARK: - Export

    struct SRTCue { var index: Int; var start: Double; var end: Double; var text: String }

    static func parseSRT(_ text: String) -> [SRTCue] {
        func seconds(_ s: Substring) -> Double {
            let p = s.replacingOccurrences(of: ",", with: ".").split(separator: ":")
            return Double(p[0])! * 3600 + Double(p[1])! * 60 + Double(p[2])!
        }
        return text.components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true)
            guard lines.count >= 3, let index = Int(lines[0]), lines[1].contains(" --> ") else { return nil }
            let times = lines[1].components(separatedBy: " --> ")
            return SRTCue(index: index, start: seconds(Substring(times[0])), end: seconds(Substring(times[1])),
                          text: lines[2...].joined(separator: " "))
        }
    }

    @Test func allSixFormatsExportAndSRTRoundTrips() async throws {
        let h = try E2E()
        let r = try await seedAll(h.store)
        try await h.store.saveArtifact(try await MeetingAnalyzer(store: h.store).analyze(recordingID: r.he.id, template: .general))
        var service = LocalExportService(store: h.store)
        service.recordingsDirectory = h.recordingsDirectory
        service.exportsDirectory = h.sandbox.exports
        let options = ExportOptions()

        for rec in [r.en, r.he, r.ru] {
            let segs = try await h.segments(rec.id)
            var urls: [ExportFormat: URL] = [:]
            for format in [ExportFormat.plainText, .markdown, .srt, .vtt, .json, .pdf] {
                let url = try await service.export(recordingID: rec.id, format: format, options: options)
                urls[format] = url
                #expect(url.pathExtension == format.fileExtension)
                #expect(((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 100, "\(format) too small")
                #expect(url.path.hasPrefix(h.sandbox.exports.path))
            }
            // Plain text / markdown contain the transcript (first segment, unpointed-insensitive by exact string).
            for f in [ExportFormat.plainText, .markdown] {
                let text = try String(contentsOf: urls[f]!, encoding: .utf8)
                #expect(text.contains(segs[0].text), "\(f): first segment missing")
                #expect(text.contains(segs.last!.text), "\(f): last segment missing")
            }
            // SRT: same number of cues, same order, same timing, same text.
            let srt = Self.parseSRT(try String(contentsOf: urls[.srt]!, encoding: .utf8))
            #expect(srt.count == segs.count, "SRT cues \(srt.count) vs segments \(segs.count)")
            #expect(srt.map(\.index) == Array(1...max(1, segs.count)).prefix(srt.count).map { $0 })
            for (cue, seg) in zip(srt, segs) {
                #expect(abs(cue.start - seg.start) < 0.001)
                #expect(abs(cue.end - max(seg.end, seg.start + 0.5)) < 0.001)
                #expect(cue.text.hasSuffix(seg.text), "cue text \(cue.text) vs \(seg.text)")
            }
            // VTT: header + same cue count.
            let vtt = try String(contentsOf: urls[.vtt]!, encoding: .utf8)
            #expect(vtt.hasPrefix("WEBVTT"))
            #expect(vtt.components(separatedBy: " --> ").count - 1 == segs.count)
            // JSON decodes and carries every segment.
            let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: urls[.json]!)) as? [String: Any])
            let jsonSegs = (json["segments"] as? [[String: Any]]) ?? (json["transcript"] as? [[String: Any]]) ?? []
            #expect(jsonSegs.count == segs.count, "JSON keys \(json.keys.sorted())")
            // PDF opens, has a page, and contains the title text.
            let pdf = try #require(PDFDocument(url: urls[.pdf]!))
            #expect(pdf.pageCount >= 1)
            let pdfText = pdf.string ?? ""
            print("[e2e] pdf \(rec.title): \(pdf.pageCount) page(s), \(pdfText.count) chars")
            #expect(pdfText.count > 20, "PDF has no extractable text")
            for url in urls.values { service.cleanUp(url) }
            #expect(!FileManager.default.fileExists(atPath: urls[.pdf]!.path))
        }
    }

    // MARK: - Delete

    @Test func deletingARecordingLeavesNothingInAnyTableOrOnDisk() async throws {
        let h = try E2E()
        let keep = try await Fixtures.seed(h.store, title: "Keep me", texts: ["Persistent zebra content stays"], language: "en").0

        // A full pipeline recording: import -> transcribe -> notes, plus every kind of dependent row.
        let id = try await h.importFile("test-dynamic-yield.m4a", language: LanguageChoice(rawValue: "en"))
        h.makeScheduler(engines: [ControlledEngine(chunkSeconds: 6)], intelligence: MeetingAnalyzer(store: h.store))
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .ready)
        let revID = try #require(rec.currentRevisionID)
        // Make the transcript carry a unique token, so FTS leftovers are detectable.
        let segs = try await h.store.segments(revisionID: revID)
        try await h.store.updateSegmentText(segs[0].id, editedText: "quokkafluff unique token")
        try await h.store.addBookmark(Bookmark(id: UUID(), recordingID: id, time: 2, note: "mark", createdAt: Date()))
        try await h.store.setSpeakerLabel(SpeakerLabel(recordingID: id, speakerID: "A", displayName: "Dana"))
        try await h.store.saveRewrite(RewriteVersion(id: UUID(), recordingID: id, style: .clean, customInstruction: nil,
                                                     text: "rewritten quokkafluff", provider: .extractive, createdAt: Date()))
        var service = LocalExportService(store: h.store)
        service.recordingsDirectory = h.recordingsDirectory
        service.exportsDirectory = h.sandbox.exports
        let export = try await service.export(recordingID: id, format: .markdown, options: ExportOptions())
        #expect(FileManager.default.fileExists(atPath: export.path))

        let raw = RawDB(url: h.sandbox.databaseURL)
        let before = try raw.occurrences(of: id.uuidString)
        print("[e2e] rows mentioning the recording before delete: \(before)")
        #expect(before.count >= 6, "expected rows in several tables, got \(before)")
        #expect(try await h.store.search("quokkafluff", filter: .all).count >= 1)
        let dir = h.recordingsDirectory.appendingPathComponent(id.uuidString)
        #expect(FileManager.default.fileExists(atPath: dir.path))

        try await h.store.delete(id)

        #expect(try await h.store.recording(id) == nil)
        let after = try raw.occurrences(of: id.uuidString)
        #expect(after.isEmpty, "rows left after delete: \(after)")
        #expect(try raw.occurrences(of: "quokkafluff").isEmpty, "text left in a table or FTS shadow table")
        #expect(try await h.store.search("quokkafluff", filter: .all).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.path), "audio directory still on disk")
        #expect(!FileManager.default.fileExists(atPath: export.path), "export still on disk after delete")
        _ = await FileStoreReconciler(store: h.store, exportMaxAge: 0).reconcile()
        #expect(!FileManager.default.fileExists(atPath: export.path), "the reconciler sweep must remove stale exports")
        #expect(try await h.store.jobs(recordingID: id).isEmpty)
        #expect(try await h.store.bookmarks(recordingID: id).isEmpty)
        #expect(try await h.store.rewrites(recordingID: id).isEmpty)
        #expect(try await h.store.latestArtifact(recordingID: id) == nil)
        // Nothing else was touched.
        #expect(try await h.store.recording(keep.id) != nil)
        #expect(try await h.store.search("zebra", filter: .all).count == 1)
    }
}

//
//  RewriteAndExportTests.swift
//  WhispererIOSTests
//
//  Deterministic dictation cleanup (en/he/ru), rewrite fact checks, subtitle timing and
//  numbering, the JSON export shape, and a Hebrew PDF read back with PDFKit.
//

import Foundation
import PDFKit
import Testing
@testable import WhispererIOS

// MARK: - Clean

@Suite struct DictationCleanTests {
    let service = LocalRewriteService(model: FakeNotesModel(available: false))

    @Test(arguments: [
        ("um so i think we should uh ship it on Friday", "en", "So I think we should ship it on Friday"),
        ("Um, the the meeting is at 10:30 , right ?", "en", "The meeting is at 10:30, right?"),
        ("we need, like, three more days. it costs 1,500 dollars.", "en", "We need, three more days. It costs 1,500 dollars."),
        ("I like this plan", "en", "I like this plan"),
        ("hello  world.this stays", "en", "Hello world.this stays"),
    ])
    func english(_ input: String, _ language: String, _ expected: String) {
        #expect(service.clean(input, language: language) == expected)
    }

    @Test func hebrew() {
        #expect(service.clean("אה אני חושב ש אממ נסיים מחר", language: "he") == "אני חושב ש נסיים מחר")
        #expect(service.clean("זה זה עולה 200 שקל ,נכון ?", language: "he") == "זה עולה 200 שקל, נכון?")
    }

    @Test func russian() {
        #expect(service.clean("э-э я думаю мы закончим завтра", language: "ru") == "Я думаю мы закончим завтра")
        #expect(service.clean("ну, давайте начнём. это стоит 5 мм", language: "ru") == "Давайте начнём. Это стоит 5 мм")
        #expect(service.clean("Ну что ж, Иван Петров придёт", language: "ru") == "Ну что ж, Иван Петров придёт")
    }

    @Test func rewriteWithoutModelThrowsUnavailable() async {
        await #expect(throws: WhispererErrorCode.notesUnavailable) {
            _ = try await service.rewrite("send it to Dana by 5", style: .email, instruction: nil, language: "en")
        }
    }

    @Test func cleanStyleNeedsNoModel() async throws {
        #expect(try await service.rewrite("um hello", style: .clean, instruction: nil, language: "en") == "Hello")
    }

    @Test func rewriteDroppingFactsRetriesThenThrows() async {
        let model = FakeNotesModel(available: true)
        model.rewriteReplies = ["Send it soon."]
        let svc = LocalRewriteService(model: model)
        await #expect(throws: WhispererErrorCode.notesMalformed) {
            _ = try await svc.rewrite("Send the report to Dana by 5 pm", style: .professional, instruction: nil, language: "en")
        }
        #expect(model.rewriteCalls == 2)
    }

    @Test func rewriteKeepingFactsIsAccepted() async throws {
        let model = FakeNotesModel(available: true)
        model.rewriteReplies = ["Send it.", "Please send the report to Dana by 5 pm."]
        let out = try await LocalRewriteService(model: model)
            .rewrite("send the report to Dana by 5 pm", style: .professional, instruction: nil, language: "en")
        #expect(out == "Please send the report to Dana by 5 pm.")
        #expect(model.rewriteCalls == 2)
    }
}

// MARK: - Export

private func sampleDocument(segments: [TranscriptSegment] = SampleContent.segments) -> ExportDocument {
    ExportDocument(recording: SampleContent.recording, segments: segments,
                   speakerNames: ["S1": "Alex"], artifact: SampleContent.artifact)
}

@Suite struct ExportFormatTests {
    @Test func subtitleTimestamps() {
        #expect(ExportFormatters.subtitleTime(0, separator: ",") == "00:00:00,000")
        #expect(ExportFormatters.subtitleTime(3723.456, separator: ",") == "01:02:03,456")
        #expect(ExportFormatters.subtitleTime(59.9996, separator: ".") == "00:01:00.000")
        #expect(ExportFormatters.subtitleTime(-2, separator: ".") == "00:00:00.000")
        #expect(ExportFormatters.subtitleTime(36_000.5, separator: ",") == "10:00:00,500")
    }

    @Test func srtNumbersCuesSequentially() {
        let srt = ExportFormatters.srt(sampleDocument(), options: ExportOptions())
        let blocks = srt.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        #expect(blocks.count == SampleContent.segments.count)
        for (i, block) in blocks.enumerated() {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
            #expect(lines[0] == "\(i + 1)")
            #expect(lines[1].contains(" --> "))
        }
        #expect(blocks[0].hasPrefix("1\n00:00:00,000 --> 00:00:14,000\nAlex: Thanks everyone."))
        #expect(blocks[1].contains("S2: My proposal"))
    }

    @Test func srtWithoutSpeakers() {
        var options = ExportOptions(); options.includeSpeakers = false
        let srt = ExportFormatters.srt(sampleDocument(), options: options)
        #expect(!srt.contains("Alex:"))
        #expect(srt.contains("\nThanks everyone."))
    }

    @Test func vttHeaderTimesAndVoices() {
        let vtt = ExportFormatters.vtt(sampleDocument(), options: ExportOptions())
        #expect(vtt.hasPrefix("WEBVTT\n\n1\n00:00:00.000 --> 00:00:14.000\n<v Alex>Thanks everyone."))
        #expect(vtt.contains("\n11\n00:02:36.000 --> 00:02:48.000\n<v S2>I'll look at"))
        #expect(!vtt.contains(","+"000 -->"))
    }

    @Test func jsonHasSpecShapeAndSegments() throws {
        let data = try ExportFormatters.json(sampleDocument(), options: ExportOptions())
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["recording_id"] as? String == SampleContent.recordingID.uuidString)
        let notes = try #require(object["notes"] as? [String: Any])
        for key in ["summary", "topics", "decisions", "actions", "open_questions", "highlights", "provider", "prompt_version", "revision_id"] {
            #expect(notes[key] != nil, "missing \(key)")
        }
        let decision = try #require((notes["decisions"] as? [[String: Any]])?.first)
        #expect(decision["source_ids"] as? [String] == ["s5"])
        let action = try #require((notes["actions"] as? [[String: Any]])?.first)
        #expect(Set(action.keys) == ["task", "owner", "due_date", "done", "source_ids"])
        let segments = try #require(object["segments"] as? [[String: Any]])
        #expect(segments.count == SampleContent.segments.count)
        #expect(segments[0]["id"] as? String == "s0")
        #expect(segments[0]["speaker"] as? String == "Alex")
        // Round-trips through the Codable mirror.
        let decoded = try JSONDecoder().decode(ExportFormatters.JSONExport.self, from: data)
        #expect(decoded.segments.last?.id == "s10")
    }

    @Test func markdownHonorsOptions() {
        var options = ExportOptions()
        options.includeSummary = false; options.includeActions = false; options.includeTimestamps = false
        let md = ExportFormatters.markdown(sampleDocument(), options: options)
        #expect(!md.contains("## Summary"))
        #expect(!md.contains("## Action items"))
        #expect(md.contains("**Alex:** Thanks everyone."))
        #expect(!md.contains("[00:00]"))
        let full = ExportFormatters.markdown(sampleDocument(), options: ExportOptions(includeSourceReferences: true))
        #expect(full.contains("## Decisions"))
        #expect(full.contains("[s5]"))
    }

    @Test func fileNamesAreSanitized() {
        #expect(ExportFormatters.sanitizedFileName("Sample: Architecture/review?") == "Sample Architecture review")
        #expect(ExportFormatters.sanitizedFileName("..hidden") == "hidden")
        #expect(ExportFormatters.sanitizedFileName("  \n ") == "Recording")
        #expect(ExportFormatters.sanitizedFileName("פגישת צוות") == "פגישת צוות")
        #expect(ExportFormatters.sanitizedFileName(String(repeating: "a", count: 200)).count == 80)
    }

    @Test func pdfContainsHebrewText() async throws {
        let store = InMemoryLibraryStore()
        store.seedSample()
        var recording = SampleContent.recording
        recording.title = "פגישת צוות"
        try await store.upsert(recording)
        var segments = SampleContent.segments
        segments[0].rawText = "שלום לכולם, היום נחליט על המנוע"
        segments[1].rawText = "Привет всем, это русский текст"
        try await store.createRevision(SampleContent.revision, segments: segments)

        let service = LocalExportService(store: store)
        let url = try await service.export(recordingID: SampleContent.recordingID, format: .pdf, options: ExportOptions())
        defer { service.cleanUp(url) }
        #expect(url.lastPathComponent == "פגישת צוות.pdf")
        let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        #expect(size > 1000)
        let pdf = try #require(PDFDocument(url: url))
        let text = try #require(pdf.string)
        #expect(text.contains("שלום") || text.contains("םולש"))
        #expect(text.contains("Привет"))
        #expect(text.contains("Thanks") == false)   // replaced segment
        #expect(PDFExporter.isRightToLeft("[00:00] S1: שלום לכולם"))
        #expect(!PDFExporter.isRightToLeft("[00:14] S2: Привет всем"))
    }

    @Test func exportWritesAndCleansUp() async throws {
        let store = InMemoryLibraryStore()
        store.seedSample()
        let service = LocalExportService(store: store)
        let a = try await service.export(recordingID: SampleContent.recordingID, format: .srt, options: ExportOptions())
        let b = try await service.export(recordingID: SampleContent.recordingID, format: .srt, options: ExportOptions())
        #expect(a != b)
        // Exports live in <exports>/<recordingID>/ so deleting the recording can remove them.
        #expect(a.deletingLastPathComponent().lastPathComponent == SampleContent.recordingID.uuidString)
        #expect(a.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == FileLocations.exportsDirectory.standardizedFileURL)
        service.cleanUp(a); service.cleanUp(b)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        // Never deletes outside the exports directory.
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("keep-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: outside)
        service.cleanUp(outside)
        #expect(FileManager.default.fileExists(atPath: outside.path))
        try? FileManager.default.removeItem(at: outside)
    }

    @Test func audioExportWithoutPartsFails() async throws {
        let store = InMemoryLibraryStore()
        store.seedSample()
        await #expect(throws: WhispererErrorCode.writeFailed) {
            _ = try await LocalExportService(store: store).export(recordingID: SampleContent.recordingID, format: .audio, options: ExportOptions())
        }
    }
}

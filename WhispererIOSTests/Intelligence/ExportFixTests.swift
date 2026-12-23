//
//  ExportFixTests.swift
//  WhispererIOSTests
//
//  Review fixes: notes sections in every text format, empty speaker labels, original audio
//  for imports, PDF pagination.
//

import Foundation
import PDFKit
import Testing
@testable import WhispererIOS

private func doc(artifact: MeetingArtifact?, names: [String: String] = [:], segments: [TranscriptSegment] = SampleContent.segments) -> ExportDocument {
    var record = SampleContent.artifact
    if let artifact { record.artifact = artifact }
    return ExportDocument(recording: SampleContent.recording, segments: segments, speakerNames: names,
                          artifact: artifact == nil ? nil : record)
}

private let fullNotes = MeetingArtifact(
    summary: "", topics: [EvidenceItem(text: "TopicAlpha", sourceIDs: ["s1"])],
    decisions: [EvidenceItem(text: "DecisionBeta", sourceIDs: ["s2"])],
    actions: [ActionItem(task: "ActionGamma", owner: nil, dueDate: nil, sourceIDs: ["s3"])],
    openQuestions: [EvidenceItem(text: "QuestionDelta", sourceIDs: ["s4"])],
    highlights: [EvidenceItem(text: "HighlightEpsilon", sourceIDs: ["s5"])])

@Suite struct ExportFixTests {
    @Test func allSectionsExportInTextFormatsEvenWithEmptySummary() {
        for text in [ExportFormatters.plainText(doc(artifact: fullNotes), options: ExportOptions()),
                     ExportFormatters.markdown(doc(artifact: fullNotes), options: ExportOptions())] {
            for needle in ["TopicAlpha", "DecisionBeta", "ActionGamma", "QuestionDelta", "HighlightEpsilon"] {
                #expect(text.contains(needle), "\(needle)")
            }
        }
    }

    @Test func includeSummaryOffDropsNotesButKeepsActionsWhenAsked() {
        var options = ExportOptions(); options.includeSummary = false
        for text in [ExportFormatters.plainText(doc(artifact: fullNotes), options: options),
                     ExportFormatters.markdown(doc(artifact: fullNotes), options: options)] {
            #expect(!text.contains("TopicAlpha") && !text.contains("DecisionBeta"))
            #expect(!text.contains("QuestionDelta") && !text.contains("HighlightEpsilon"))
            #expect(text.contains("ActionGamma"))
        }
    }

    @Test func emptySpeakerLabelNeverProducesBarePrefix() {
        let names = ["S1": "", "S2": "   "]
        let d = doc(artifact: nil, names: names)
        let options = ExportOptions()
        let outputs = [ExportFormatters.srt(d, options: options), ExportFormatters.vtt(d, options: options),
                       ExportFormatters.plainText(d, options: options), ExportFormatters.markdown(d, options: options)]
        for out in outputs {
            #expect(!out.contains("\n: "), "bare prefix in output")
            #expect(!out.contains("**:**") && !out.contains("<v >"))
            #expect(!out.contains("] : "))
        }
        // The labelled speaker (S3 has no entry) still shows its id fallback.
        #expect(ExportFormatters.srt(d, options: options).contains("S3: "))
    }

    @Test func importedRecordingExportsItsOriginalFile() async throws {
        let store = InMemoryLibraryStore()
        store.seedSample()
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("origexp-\(UUID().uuidString)")
        let recDir = tmp.appendingPathComponent(SampleContent.recordingID.uuidString)
        try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        let payload = Data("ORIGINAL-BYTES".utf8)
        try payload.write(to: recDir.appendingPathComponent("original.mp3"))
        var service = LocalExportService(store: store)
        service.recordingsDirectory = tmp
        service.exportsDirectory = tmp.appendingPathComponent("out")
        let url = try await service.export(recordingID: SampleContent.recordingID, format: .audio, options: ExportOptions())
        #expect(url.pathExtension == "mp3")
        #expect(try Data(contentsOf: url) == payload)
        try? FileManager.default.removeItem(at: tmp)
    }

    @Test func pdfPaginatesLongDocumentsAndUnbrokenTokens() async throws {
        var segments: [TranscriptSegment] = []
        for i in 0..<400 {
            segments.append(TranscriptSegment(recordingID: SampleContent.recordingID, revisionID: SampleContent.revisionID,
                                              key: "s\(i)", start: Double(i), end: Double(i) + 1,
                                              rawText: "Line number \(i) with some words to fill the width of the page nicely.", speakerID: "S1"))
        }
        segments.append(TranscriptSegment(recordingID: SampleContent.recordingID, revisionID: SampleContent.revisionID,
                                          key: "s400", start: 400, end: 401, rawText: String(repeating: "x", count: 30_000) + " ENDMARK", speakerID: "S1"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdf-\(UUID().uuidString).pdf")
        try PDFExporter.render(doc(artifact: fullNotes, segments: segments), options: ExportOptions(), to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let pdf = try #require(PDFDocument(url: url))
        #expect(pdf.pageCount > 8)
        let text = pdf.string ?? ""
        #expect(text.contains("Line number 399"))
        #expect(text.contains("ENDMARK"))
        #expect(text.contains("HighlightEpsilon"))
    }
}

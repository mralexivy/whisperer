//
//  SampleContent.swift
//  WhispererIOS
//
//  The bundled sample meeting (spec S01/S02): explorable without microphone,
//  download or payment. Clearly labeled "Sample" wherever shown. Also used by
//  previews and the in-memory store.
//

import Foundation

nonisolated enum SampleContent {
    static let recordingID = UUID(uuidString: "5A3B1E00-0000-4000-8000-00000000A001")!
    static let revisionID = UUID(uuidString: "5A3B1E00-0000-4000-8000-00000000B001")!

    static var recording: Recording {
        Recording(id: recordingID, kind: .meeting, title: "Sample: Architecture review",
                  createdAt: Date(timeIntervalSinceNow: -3600), duration: 2538, status: .ready,
                  language: .auto, detectedLanguages: ["en"], template: .engineering,
                  modelID: "sample", currentRevisionID: revisionID)
    }

    private static let lines: [(Double, String, String)] = [
        (0, "S1", "Thanks everyone. The goal today is to decide how the iPhone app shares the transcription engine with the Mac."),
        (14, "S2", "My proposal is one shared inference core, so we fix a bug once instead of twice."),
        (31, "S1", "What about memory? The large model is around five hundred megabytes."),
        (44, "S2", "We only keep one large model loaded at a time, and we release it under memory pressure."),
        (62, "S3", "I'd like us to benchmark on real devices before we promise anything about speed."),
        (78, "S1", "Agreed. Let's use the shared inference core and treat device benchmarks as the gate."),
        (96, "S3", "I can run the device benchmarks this week on the older phones."),
        (112, "S2", "Who owns the Hebrew test set? We still need more noisy recordings."),
        (128, "S1", "Not decided yet. Let's come back to that next time."),
        (141, "S3", "One more thing: live preview latency felt slow on the last build."),
        (156, "S2", "I'll look at the latency numbers and share them by Friday."),
    ]

    static var segments: [TranscriptSegment] {
        lines.enumerated().map { i, line in
            let end = i + 1 < lines.count ? lines[i + 1].0 : line.0 + 12
            return TranscriptSegment(recordingID: recordingID, revisionID: revisionID, key: "s\(i)",
                                     start: line.0, end: end, rawText: line.2, language: "en",
                                     speakerID: line.1)
        }
    }

    static var revision: TranscriptRevision {
        TranscriptRevision(id: revisionID, recordingID: recordingID, parentID: nil, modelID: "sample",
                           modelVersion: "1", createdAt: Date(timeIntervalSinceNow: -3500), hasUserEdits: false)
    }

    static var artifact: ArtifactRecord {
        ArtifactRecord(
            id: UUID(uuidString: "5A3B1E00-0000-4000-8000-00000000C001")!,
            recordingID: recordingID, revisionID: revisionID, template: .engineering,
            artifact: MeetingArtifact(
                summary: "The team agreed to build one shared inference core for iPhone and Mac, with device benchmarks as the release gate. Ownership of the Hebrew test set is still open.",
                topics: [EvidenceItem(text: "Sharing the engine between iPhone and Mac", sourceIDs: ["s0", "s1"]),
                         EvidenceItem(text: "Memory budget for large models", sourceIDs: ["s2", "s3"])],
                decisions: [EvidenceItem(text: "Use the shared inference core; device benchmarks are the gate", sourceIDs: ["s5"])],
                actions: [ActionItem(task: "Run device benchmarks on older phones", owner: "S3", dueDate: "this week", sourceIDs: ["s6"]),
                          ActionItem(task: "Share live preview latency numbers", owner: "S2", dueDate: "Friday", sourceIDs: ["s10"])],
                openQuestions: [EvidenceItem(text: "Who owns the Hebrew test set?", sourceIDs: ["s7", "s8"])],
                highlights: [EvidenceItem(text: "Only one large model stays loaded at a time", sourceIDs: ["s3"])]),
            provider: .extractive, promptVersion: "sample", createdAt: Date(timeIntervalSinceNow: -3400),
            hasUserEdits: false)
    }
}

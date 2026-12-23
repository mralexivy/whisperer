//
//  PersistenceTestSupport.swift
//  WhispererIOSTests
//
//  A throwaway sandbox per test: its own database file and directories under the
//  temp directory, so tests never touch the real app containers.
//

import Foundation
@testable import WhispererIOS

nonisolated final class PersistenceSandbox: @unchecked Sendable {
    let root: URL
    let databaseURL: URL
    let recordings: URL
    let models: URL
    let exports: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("persistence-tests-\(UUID().uuidString)", isDirectory: true)
        databaseURL = root.appendingPathComponent("library.sqlite")
        recordings = root.appendingPathComponent("Recordings", isDirectory: true)
        models = root.appendingPathComponent("Models", isDirectory: true)
        exports = root.appendingPathComponent("Exports", isDirectory: true)
        for dir in [recordings, models, exports] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    func makeStore() throws -> SQLiteLibraryStore {
        try SQLiteLibraryStore(databaseURL: databaseURL, recordingsDirectory: recordings,
                               modelsDirectory: models, exportsDirectory: exports)
    }

    func recordingDir(_ id: UUID) throws -> URL {
        let url = recordings.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func writeFile(_ name: String, in dir: URL, bytes: Int = 1024) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    deinit {
        // Restore permissions a test may have removed, then clean up.
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recordings.path)
        try? FileManager.default.removeItem(at: root)
    }
}

nonisolated enum Fixtures {
    static func recording(kind: RecordingKind = .meeting, title: String = "Weekly sync",
                          status: RecordingStatus = .ready, createdAt: Date = Date()) -> Recording {
        Recording(kind: kind, title: title, createdAt: createdAt, duration: 61.5, status: status,
                  language: LanguageChoice(rawValue: "en"), detectedLanguages: ["en", "he"],
                  template: .engineering, quality: .high, audioParts: ["part-000.caf", "part-001.caf"],
                  contentHash: "abc123", sourceFileName: "sync.m4a", isFavorite: true, modelID: "whisper-v3",
                  errorCode: nil)
    }

    static func revision(for recordingID: UUID, id: UUID = UUID()) -> TranscriptRevision {
        TranscriptRevision(id: id, recordingID: recordingID, parentID: nil, modelID: "whisper-v3",
                           modelVersion: "1.0", createdAt: Date(), hasUserEdits: false)
    }

    static func segments(_ texts: [String], recordingID: UUID, revisionID: UUID, language: String? = "en") -> [TranscriptSegment] {
        texts.enumerated().map { i, text in
            TranscriptSegment(recordingID: recordingID, revisionID: revisionID, key: "s\(i)",
                              start: Double(i) * 4, end: Double(i) * 4 + 3.5, rawText: text,
                              language: language, speakerID: i.isMultiple(of: 2) ? "A" : nil,
                              confidence: 0.875)
        }
    }

    /// Inserts a recording with a current revision made of `texts`.
    @discardableResult
    static func seed(_ store: SQLiteLibraryStore, title: String = "Weekly sync", kind: RecordingKind = .meeting,
                     texts: [String], language: String? = "en") async throws -> (Recording, TranscriptRevision, [TranscriptSegment]) {
        let rec = recording(kind: kind, title: title)
        try await store.upsert(rec)
        let rev = revision(for: rec.id)
        let segs = segments(texts, recordingID: rec.id, revisionID: rev.id, language: language)
        try await store.createRevision(rev, segments: segs)
        return (rec, rev, segs)
    }

    static func job(recordingID: UUID, key: String, state: JobState = .pending) -> ProcessingJob {
        ProcessingJob(id: UUID(), recordingID: recordingID, stage: .transcribe, state: state, idempotencyKey: key,
                      checkpoint: 12.5, total: 60, attempts: 1, errorCode: nil, updatedAt: Date())
    }
}

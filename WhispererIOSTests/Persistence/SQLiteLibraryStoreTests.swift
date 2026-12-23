//
//  SQLiteLibraryStoreTests.swift
//  WhispererIOSTests
//

import Foundation
import Testing
@testable import WhispererIOS

@Suite("SQLiteLibraryStore")
struct SQLiteLibraryStoreTests {

    // MARK: - Round trips

    @Test func recordingRoundTrip() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        #expect(try await store.recording(rec.id) == rec)

        var edited = rec
        edited.title = "Renamed"; edited.isFavorite = false; edited.contentHash = nil
        try await store.upsert(edited)
        #expect(try await store.recording(rec.id) == edited)
        #expect(try await store.recordings(filter: .all, limit: nil).count == 1)
    }

    @Test func recordingsFilterSortAndLimit() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let base = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let old = Fixtures.recording(kind: .meeting, title: "old", createdAt: base)
        let mid = Fixtures.recording(kind: .dictation, title: "mid", createdAt: base + 10)
        let new = Fixtures.recording(kind: .imported, title: "new", createdAt: base + 20)
        for r in [old, mid, new] { try await store.upsert(r) }

        #expect(try await store.recordings(filter: .all, limit: nil).map(\.title) == ["new", "mid", "old"])
        #expect(try await store.recordings(filter: .all, limit: 2).map(\.title) == ["new", "mid"])
        #expect(try await store.recordings(filter: .dictation, limit: nil).map(\.title) == ["mid"])
        #expect(try await store.recordings(filter: .imports, limit: nil).map(\.title) == ["new"])
        #expect(try await store.findByContentHash("abc123") != nil)
        #expect(try await store.findByContentHash("nope") == nil)
    }

    @Test func setStatusIsAtomicAndEmits() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording(status: .transcribing)
        try await store.upsert(rec)
        try await store.setStatus(rec.id, .failed, errorCode: "asrFailed")
        let got = try #require(try await store.recording(rec.id))
        #expect(got.status == .failed)
        #expect(got.errorCode == "asrFailed")
        #expect(got.updatedAt >= rec.updatedAt)
        // Unknown id is a no-op, not a crash.
        try await store.setStatus(UUID(), .ready, errorCode: nil)
    }

    @Test func transcriptRoundTrip() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let (rec, rev, segs) = try await Fixtures.seed(store, texts: ["hello there", "general kenobi", "you are a bold one"])

        #expect(try await store.revision(rev.id) == rev)
        #expect(try await store.segments(revisionID: rev.id) == segs)
        #expect(try await store.recording(rec.id)?.currentRevisionID == rev.id)

        // A stale copy without the revision pointer must not detach the transcript.
        try await store.upsert(rec)
        #expect(try await store.recording(rec.id)?.currentRevisionID == rev.id)

        // Append (checkpointed transcription).
        let more = TranscriptSegment(recordingID: rec.id, revisionID: rev.id, key: "s3", start: 20, end: 22, rawText: "kill him")
        try await store.appendSegments([more])
        #expect(try await store.segments(revisionID: rev.id).map(\.key) == ["s0", "s1", "s2", "s3"])
        // Re-appending the same segment (resume after crash) does not duplicate it.
        try await store.appendSegments([more])
        #expect(try await store.segments(revisionID: rev.id).count == 4)

        // Edit.
        try await store.updateSegmentText(segs[1].id, editedText: "General Kenobi!")
        let edited = try await store.segments(revisionID: rev.id)[1]
        #expect(edited.text == "General Kenobi!")
        #expect(edited.rawText == "general kenobi")
        #expect(try await store.revision(rev.id)?.hasUserEdits == true)

        // Replace (merge s0 + s1).
        let merged = TranscriptSegment(recordingID: rec.id, revisionID: rev.id, key: "s0", start: 0, end: 7.5,
                                       rawText: "hello there general kenobi")
        try await store.replaceSegments(revisionID: rev.id, with: [merged] + Array(try await store.segments(revisionID: rev.id).dropFirst(2)))
        #expect(try await store.segments(revisionID: rev.id).map(\.key) == ["s0", "s2", "s3"])

        // A new revision becomes current.
        let rev2 = Fixtures.revision(for: rec.id)
        try await store.createRevision(rev2, segments: Fixtures.segments(["only"], recordingID: rec.id, revisionID: rev2.id))
        #expect(try await store.recording(rec.id)?.currentRevisionID == rev2.id)
        #expect(try await store.segments(revisionID: rev.id).count == 3, "old revision is kept")
    }

    @Test func revisionForUnknownRecordingThrows() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rev = Fixtures.revision(for: UUID())
        await #expect(throws: (any Error).self) { try await store.createRevision(rev, segments: []) }
        #expect(try await store.revision(rev.id) == nil)
    }

    @Test func bookmarksSpeakersRewritesRoundTrip() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)

        let b2 = Bookmark(id: UUID(), recordingID: rec.id, time: 30, note: nil, createdAt: Date())
        let b1 = Bookmark(id: UUID(), recordingID: rec.id, time: 5, note: "Decision", createdAt: Date())
        try await store.addBookmark(b2); try await store.addBookmark(b1)
        #expect(try await store.bookmarks(recordingID: rec.id) == [b1, b2])

        try await store.setSpeakerLabel(SpeakerLabel(recordingID: rec.id, speakerID: "A", displayName: "Alex"))
        try await store.setSpeakerLabel(SpeakerLabel(recordingID: rec.id, speakerID: "A", displayName: "Alexander"))
        try await store.setSpeakerLabel(SpeakerLabel(recordingID: rec.id, speakerID: "B", displayName: "Dana"))
        #expect(try await store.speakerLabels(recordingID: rec.id).map(\.displayName) == ["Alexander", "Dana"])

        let w1 = RewriteVersion(id: UUID(), recordingID: rec.id, style: .email, customInstruction: nil, text: "Hi,",
                                provider: .appleIntelligence, createdAt: Date())
        let w2 = RewriteVersion(id: UUID(), recordingID: rec.id, style: .custom, customInstruction: "pirate", text: "Arr",
                                provider: .extractive, createdAt: Date().addingTimeInterval(1))
        try await store.saveRewrite(w1); try await store.saveRewrite(w2)
        #expect(try await store.rewrites(recordingID: rec.id) == [w1, w2])
    }

    @Test func artifactRoundTripAndLatest() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let (rec, rev, _) = try await Fixtures.seed(store, texts: ["a"])
        let artifact = MeetingArtifact(
            summary: "We shipped the beta.",
            topics: [EvidenceItem(text: "Beta", sourceIDs: ["s0"])],
            decisions: [EvidenceItem(text: "Ship Friday", sourceIDs: ["s0"])],
            actions: [ActionItem(task: "Email testers", owner: nil, dueDate: "Friday", sourceIDs: ["s0"], isDone: true, isUserEdited: true)],
            openQuestions: [], highlights: [EvidenceItem(text: "Great feedback", sourceIDs: [])])
        let first = ArtifactRecord(id: UUID(), recordingID: rec.id, revisionID: rev.id, template: .engineering,
                                   artifact: artifact, provider: .appleIntelligence, promptVersion: "p1",
                                   createdAt: Date(), hasUserEdits: true)
        try await store.saveArtifact(first)
        #expect(try await store.latestArtifact(recordingID: rec.id) == first)

        var second = first
        second.id = UUID(); second.createdAt = first.createdAt.addingTimeInterval(5); second.artifact.summary = "Newer."
        try await store.saveArtifact(second)
        #expect(try await store.latestArtifact(recordingID: rec.id) == second)
    }

    @Test func modelInstallRoundTrip() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        var m = ModelInstall(id: "whisper-v3-q5", version: "3", checksum: "sha", sizeBytes: 574_000_000,
                             runtime: "whisper.cpp-metal", license: "MIT", state: .downloading,
                             bytesDownloaded: 1000, isActive: false)
        try await store.upsertModelInstall(m)
        m.state = .installed; m.bytesDownloaded = m.sizeBytes; m.isActive = true
        try await store.upsertModelInstall(m)
        #expect(try await store.modelInstalls() == [m])
    }

    // MARK: - Jobs

    @Test func jobRoundTripAndIdempotencyKey() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)

        var job = Fixtures.job(recordingID: rec.id, key: "\(rec.id)/rev/whisper-v3/default")
        try await store.upsertJob(job)
        #expect(try await store.jobs(recordingID: rec.id) == [job])

        // Same key, different id: no second job; the existing row (and id) is updated.
        var dup = Fixtures.job(recordingID: rec.id, key: job.idempotencyKey, state: .running)
        dup.checkpoint = 30
        try await store.upsertJob(dup)
        let jobs = try await store.jobs(recordingID: rec.id)
        #expect(jobs.count == 1)
        #expect(jobs.first?.id == job.id)
        #expect(jobs.first?.state == .running)
        #expect(jobs.first?.checkpoint == 30)

        job.state = .done
        try await store.upsertJob(job)
        #expect(try await store.pendingJobs().isEmpty)

        let other = Fixtures.job(recordingID: rec.id, key: "other", state: .paused)
        try await store.upsertJob(other)
        #expect(try await store.pendingJobs().map(\.id) == [other.id])
    }

    // MARK: - Changes

    @Test func changesMulticastAfterCommit() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let a = store.changes(), b = store.changes()
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        try await store.delete(rec.id)

        var ia = a.makeAsyncIterator(), ib = b.makeAsyncIterator()
        #expect(await ia.next() == .recording(rec.id))
        #expect(await ib.next() == .recording(rec.id))
        #expect(await ia.next() == .deleted(rec.id))
        #expect(await ib.next() == .deleted(rec.id))
    }

    @Test func failedWriteDoesNotEmit() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let stream = store.changes()
        let orphan = Fixtures.revision(for: UUID())
        _ = try? await store.createRevision(orphan, segments: [])
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        var it = stream.makeAsyncIterator()
        #expect(await it.next() == .recording(rec.id), "the failed write must not have emitted first")
    }

    // MARK: - Delete

    @Test func deleteCascadesRowsIndexAndFiles() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let (rec, rev, segs) = try await Fixtures.seed(store, title: "Budget review", texts: ["quarterly budget numbers"])
        try await store.addBookmark(Bookmark(id: UUID(), recordingID: rec.id, time: 1, note: nil, createdAt: Date()))
        try await store.upsertJob(Fixtures.job(recordingID: rec.id, key: "k"))
        let dir = try box.recordingDir(rec.id)
        try box.writeFile("part-000.caf", in: dir)
        #expect(try await store.search("budget", filter: .all).count == 2)

        try await store.delete(rec.id)

        #expect(try await store.recording(rec.id) == nil)
        #expect(try await store.revision(rev.id) == nil)
        #expect(try await store.segments(revisionID: rev.id).isEmpty)
        #expect(try await store.bookmarks(recordingID: rec.id).isEmpty)
        #expect(try await store.jobs(recordingID: rec.id).isEmpty)
        #expect(try await store.search("budget", filter: .all).isEmpty)
        #expect(try store.db.scalarInt("SELECT count(*) FROM search_index") == 0)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(try await store.tombstonePaths().isEmpty)
        _ = segs
    }

    @Test func failedFileDeleteWritesTombstoneAndRetries() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        let dir = try box.recordingDir(rec.id)
        try box.writeFile("part-000.caf", in: dir)

        // Parent not writable → the directory cannot be removed.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: box.recordings.path)
        try await store.delete(rec.id)
        #expect(try await store.recording(rec.id) == nil, "rows are gone even when files are not")
        #expect(try await store.tombstonePaths() == [dir.path])

        // Still failing: tombstone kept.
        #expect(try await store.retryTombstones() == 0)
        #expect(try await store.tombstonePaths().count == 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: box.recordings.path)
        #expect(try await store.retryTombstones() == 1)
        #expect(try await store.tombstonePaths().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    // MARK: - Storage

    @Test func storageUsageAndDeleteAllKeepsModels() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let (rec, _, _) = try await Fixtures.seed(store, texts: ["hello"])
        try box.writeFile("part-000.caf", in: try box.recordingDir(rec.id), bytes: 100_000)
        try box.writeFile("model.bin", in: box.models, bytes: 50_000)
        try box.writeFile("Sample.pdf", in: box.exports, bytes: 10_000)
        let model = ModelInstall(id: "m", version: "1", checksum: "c", sizeBytes: 50_000, runtime: "r",
                                 license: "MIT", state: .installed, bytesDownloaded: 50_000, isActive: true)
        try await store.upsertModelInstall(model)

        let usage = try await store.storageUsage()
        #expect(usage.audioBytes >= 100_000)
        #expect(usage.modelBytes >= 50_000)
        #expect(usage.exportBytes >= 10_000)
        #expect(usage.transcriptBytes > 0)

        try await store.deleteAllUserData()
        #expect(try await store.recordings(filter: .all, limit: nil).isEmpty)
        #expect(try await store.search("hello", filter: .all).isEmpty)
        #expect(try await store.modelInstalls() == [model])
        #expect(FileManager.default.fileExists(atPath: box.models.appendingPathComponent("model.bin").path))
        let after = try await store.storageUsage()
        #expect(after.audioBytes == 0)
        #expect(after.exportBytes == 0)
    }

    // MARK: - Performance

    @Test func longTranscriptInsertsQuickly() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        let rev = Fixtures.revision(for: rec.id)
        // 180 minutes ≈ 3000 segments of ~3.6 s.
        let segs = (0..<3000).map { i in
            TranscriptSegment(recordingID: rec.id, revisionID: rev.id, key: "s\(i)", start: Double(i) * 3.6,
                              end: Double(i) * 3.6 + 3.4,
                              rawText: "Segment \(i) talks about the roadmap, hiring and the quarterly budget plan.")
        }
        let clock = ContinuousClock()
        let elapsed = try await clock.measure { try await store.createRevision(rev, segments: segs) }
        #expect(elapsed < .seconds(3), "3000 segments took \(elapsed)")
        #expect(try await store.segments(revisionID: rev.id).count == 3000)
        let hits = try await store.searchSegments("roadmap budget", recordingID: rec.id, limit: 5)
        #expect(hits.count == 5)
    }
}

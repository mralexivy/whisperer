//
//  PersistenceDataFixTests.swift
//  WhispererIOSTests
//
//  Regression tests for reviewer findings #5 (delete crash window / tombstones) and #24 (CAF repair,
//  original.* files, unreadable parts) in the persistence layer.
//

import AVFoundation
import Foundation
import Testing
@testable import WhispererIOS

@Suite("Persistence data fixes")
struct PersistenceDataFixTests {
    struct Killed: Error {}

    private func titles(_ store: SQLiteLibraryStore) async throws -> [String] {
        try await store.recordings(filter: .all, limit: nil).map(\.title)
    }

    // MARK: #5

    @Test func killBetweenDeleteCommitAndFileRemovalDoesNotResurrectTheRecording() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        let dir = try box.recordingDir(rec.id)
        try box.writeFile("part-000.caf", in: dir)

        store.testAfterDeleteCommit = { throw Killed() }
        await #expect(throws: Killed.self) { try await store.delete(rec.id) }
        #expect(FileManager.default.fileExists(atPath: dir.path), "the kill left the files behind")
        #expect(try await store.recording(rec.id) == nil)
        #expect(try await store.tombstonePaths() == [dir.path])

        // Relaunch: a new store on the same files, then the launch reconcile.
        store.testAfterDeleteCommit = nil
        let relaunched = try box.makeStore()
        let report = await FileStoreReconciler(store: relaunched).reconcile()
        #expect(report.recoveredRecordings.isEmpty)
        #expect(try await titles(relaunched).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.path), "the pending delete is finished")
        #expect(try await relaunched.tombstonePaths().isEmpty)
    }

    @Test func aTombstonedDirectoryIsNeverRecoveredEvenWhenItCannotBeRemoved() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        let dir = try box.recordingDir(rec.id)
        try box.writeFile("part-000.caf", in: dir)
        store.testAfterDeleteCommit = { throw Killed() }
        _ = try? await store.delete(rec.id)
        store.testAfterDeleteCommit = nil

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: box.recordings.path)
        let report = await FileStoreReconciler(store: store).reconcile()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: box.recordings.path)
        #expect(report.recoveredRecordings.isEmpty)
        #expect(try await titles(store).isEmpty)
    }

    @Test func tombstonePathsAreStoredRelativeToTheRecordingsDirectory() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        _ = try box.recordingDir(rec.id)
        store.testAfterDeleteCommit = { throw Killed() }
        _ = try? await store.delete(rec.id)

        let raw = try store.db.query("SELECT path FROM tombstone") { $0.string(0) }
        #expect(raw == ["recordings/\(rec.id.uuidString)"])
        #expect(store.resolveTombstonePath(raw[0]).path == store.recordingDirectory(rec.id).path)
        // A legacy absolute entry still resolves.
        #expect(store.resolveTombstonePath("/tmp/x").path == "/tmp/x")
    }

    @Test func deleteAllLeavesTombstonesUntilTheFilesAreGone() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let a = Fixtures.recording(title: "A"), b = Fixtures.recording(title: "B")
        try await store.upsert(a); try await store.upsert(b)
        let dirA = try box.recordingDir(a.id), dirB = try box.recordingDir(b.id)
        try box.writeFile("part-000.caf", in: dirA); try box.writeFile("part-000.caf", in: dirB)
        let export = try box.writeFile("x.pdf", in: box.exports)

        store.testAfterDeleteCommit = { throw Killed() }
        await #expect(throws: Killed.self) { try await store.deleteAllUserData() }
        #expect(try Set(store.db.query("SELECT path FROM tombstone") { $0.string(0) })
                == ["recordings/\(a.id.uuidString)", "recordings/\(b.id.uuidString)", "exports/x.pdf"])

        let relaunched = try box.makeStore()
        let report = await FileStoreReconciler(store: relaunched).reconcile()
        #expect(report.recoveredRecordings.isEmpty)
        #expect(try await titles(relaunched).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dirA.path))
        #expect(!FileManager.default.fileExists(atPath: dirB.path))
        #expect(!FileManager.default.fileExists(atPath: export.path))
    }

    @Test func normalDeleteAndDeleteAllLeaveNoTombstones() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let a = Fixtures.recording(), b = Fixtures.recording()
        try await store.upsert(a); try await store.upsert(b)
        try box.writeFile("part-000.caf", in: try box.recordingDir(a.id))
        try box.writeFile("part-000.caf", in: try box.recordingDir(b.id))
        try await store.delete(a.id)
        #expect(try await store.tombstonePaths().isEmpty)
        try await store.deleteAllUserData()
        #expect(try await store.tombstonePaths().isEmpty)
        #expect((try FileManager.default.contentsOfDirectory(atPath: box.recordings.path)).isEmpty)
    }
}

// MARK: - #24

@Suite("Part repair and timeline")
struct PartRepairDataFixTests {
    private func openPart(_ url: URL, frames: Int) throws {
        let part = try CAFPartFile(creating: url, sampleRate: 16_000)   // never closed: data size stays -1
        try CaptureTestSupport.sine(frames: frames, rate: 16_000).withUnsafeBufferPointer { try part.appendFloat($0) }
        part.synchronize()
    }

    private func dataSize(_ url: URL) throws -> Int64 {
        let data = try Data(contentsOf: url)
        return Int64(bitPattern: data[56..<64].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
    }

    @Test func reconcileRepairsCrashLeftPartsAndIgnoresTheOriginal() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        var rec = Fixtures.recording(status: .recording)
        rec.audioParts = []
        rec.duration = 0
        try await store.upsert(rec)
        let dir = try box.recordingDir(rec.id)
        let part = dir.appendingPathComponent("part-000.caf")
        try openPart(part, frames: 16_000)
        try box.writeFile("original.m4a", in: dir, bytes: 4096)
        #expect(try dataSize(part) == -1)

        let orphan = UUID()
        let orphanDir = try box.recordingDir(orphan)
        let orphanPart = orphanDir.appendingPathComponent("part-000.caf")
        try openPart(orphanPart, frames: 8_000)

        let reconciler = FileStoreReconciler(store: store)
        #expect(reconciler.audioParts(in: dir) == ["part-000.caf"], "original.* is not a part")
        _ = await reconciler.reconcile()

        #expect(try dataSize(part) > 0)
        #expect(try dataSize(orphanPart) > 0)
        let repaired = try #require(try await store.recording(rec.id))
        #expect(repaired.audioParts == ["part-000.caf"])
        #expect(abs(repaired.duration - 1) < 0.01)
        let spans = AudioTimeline.spans(for: [part])
        #expect(spans.count == 1 && !spans[0].isGap && abs(spans[0].duration - 1) < 0.01)
        let samples = try AVAudioFileChunkSource(urls: [part]).samples(part: 0, from: 0, to: 1)
        #expect(samples.count == 16_000)
        let recovered = try #require(try await store.recording(orphan))
        #expect(recovered.audioParts == ["part-000.caf"])
    }

    @Test func anUnreadablePartBecomesAGapSoLaterTimestampsDoNotDrift() throws {
        let dir = CaptureTestSupport.tempDirectory("Timeline")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("part-000.caf"), b = dir.appendingPathComponent("part-001.caf"),
            c = dir.appendingPathComponent("part-002.caf")
        for url in [a, c] {
            let part = try CAFPartFile(creating: url, sampleRate: 16_000)
            try CaptureTestSupport.sine(frames: 16_000, rate: 16_000).withUnsafeBufferPointer { try part.appendFloat($0) }
            try part.close()
        }
        // Garbage of 2 s worth of bytes (68-byte header + 64 000 bytes of 16-bit mono at 16 kHz).
        try Data(repeating: 9, count: 68 + 64_000).write(to: b)

        let spans = AudioTimeline.spans(for: [a, b, c])
        #expect(spans.map(\.isGap) == [false, true, false])
        #expect(abs(spans[1].duration - 2) < 0.01)
        #expect(abs(spans[2].offset - 3) < 0.01, "the last part keeps its true start")

        let source = AVAudioFileChunkSource(urls: [a, b, c])
        let gap = try source.samples(part: 1, from: 1, to: 3)
        #expect(gap.count == 32_000 && gap.allSatisfy { $0 == 0 })
        #expect(try source.samples(part: 2, from: 3, to: 4).count == 16_000)
    }
}

@Suite("Narrow audio update")
struct RecordingAudioUpdatingTests {
    @Test func setAudioDoesNotTouchStatusOrOtherFields() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        var rec = Fixtures.recording(status: .paused)
        rec.audioParts = ["part-000.caf"]
        try await store.upsert(rec)
        // A stale copy of the row (status .recording) must not come back through this path.
        try await (store as any LibraryStore as? any RecordingAudioUpdating)?
            .setAudio(rec.id, parts: ["part-000.caf", "part-001.caf"], duration: 12.5)
        let after = try #require(try await store.recording(rec.id))
        #expect(after.audioParts == ["part-000.caf", "part-001.caf"])
        #expect(after.duration == 12.5)
        #expect(after.status == .paused)
        #expect(after.title == rec.title)
        #expect((store as any LibraryStore) is any RecordingAudioUpdating)
    }
}

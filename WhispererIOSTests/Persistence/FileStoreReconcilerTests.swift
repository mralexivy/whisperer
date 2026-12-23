//
//  FileStoreReconcilerTests.swift
//  WhispererIOSTests
//

import AVFoundation
import Foundation
import Testing
@testable import WhispererIOS

@Suite("FileStoreReconciler")
struct FileStoreReconcilerTests {

    /// Writes a real 16 kHz mono CAF of `seconds` length.
    private func writeCAF(_ url: URL, seconds: Double) throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    @Test func openRecordingWithAudioBecomesInterrupted() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        var rec = Fixtures.recording(status: .recording)
        rec.audioParts = ["part-000.caf"]
        rec.duration = 0
        try await store.upsert(rec)
        let dir = try box.recordingDir(rec.id)
        try writeCAF(dir.appendingPathComponent("part-000.caf"), seconds: 1)
        // A second part the capture never got to record in the row.
        try writeCAF(dir.appendingPathComponent("part-001.caf"), seconds: 0.5)

        var paused = Fixtures.recording(status: .paused)
        paused.audioParts = []
        try await store.upsert(paused)
        try box.writeFile("part-000.caf", in: try box.recordingDir(paused.id))

        let report = await FileStoreReconciler(store: store).reconcile()

        #expect(Set(report.recoveredRecordings) == [rec.id, paused.id])
        let got = try #require(try await store.recording(rec.id))
        #expect(got.status == .interrupted)
        #expect(got.audioParts == ["part-000.caf", "part-001.caf"])
        #expect(abs(got.duration - 1.5) < 0.01)
        #expect(try await store.recording(paused.id)?.status == .interrupted)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("part-000.caf").path), "audio is never touched")
    }

    @Test func openRecordingWithoutAudioFails() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording(status: .recording)
        try await store.upsert(rec)
        let created = Fixtures.recording(status: .created)
        try await store.upsert(created)
        let ready = Fixtures.recording(status: .ready)
        try await store.upsert(ready)

        let report = await FileStoreReconciler(store: store).reconcile()

        #expect(report.recoveredRecordings.isEmpty)
        let got = try #require(try await store.recording(rec.id))
        #expect(got.status == .failed)
        #expect(got.errorCode == WhispererErrorCode.writeFailed.rawValue)
        #expect(try await store.recording(created.id)?.status == .created)
        #expect(try await store.recording(ready.id)?.status == .ready)
    }

    @Test func orphanAudioDirectoryBecomesRecoveredRecording() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let orphanID = UUID()
        let dir = try box.recordingDir(orphanID)
        try writeCAF(dir.appendingPathComponent("part-000.caf"), seconds: 2)
        try box.writeFile("notes.json", in: dir)            // not audio

        let emptyOrphan = try box.recordingDir(UUID())
        let notAUUID = box.recordings.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: notAUUID, withIntermediateDirectories: true)

        let report = await FileStoreReconciler(store: store).reconcile()

        #expect(report.recoveredRecordings == [orphanID])
        let rec = try #require(try await store.recording(orphanID))
        #expect(rec.status == .interrupted)
        #expect(rec.kind == .meeting)
        #expect(rec.title.hasPrefix("Recovered recording "))
        #expect(rec.audioParts == ["part-000.caf"])
        #expect(abs(rec.duration - 2) < 0.01)
        #expect(!FileManager.default.fileExists(atPath: emptyOrphan.path), "empty orphan dirs are removed")
        #expect(FileManager.default.fileExists(atPath: notAUUID.path), "unknown entries are left alone")
        #expect(report.removedOrphans == 1)
        #expect(try await store.search("recovered", filter: .meetings).count == 1)

        // Idempotent: a second launch recovers nothing new.
        let again = await FileStoreReconciler(store: store).reconcile()
        #expect(again.recoveredRecordings == [])
    }

    @Test func runningJobsAreRequeued() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let rec = Fixtures.recording()
        try await store.upsert(rec)
        let running = Fixtures.job(recordingID: rec.id, key: "a", state: .running)
        let done = Fixtures.job(recordingID: rec.id, key: "b", state: .done)
        let paused = Fixtures.job(recordingID: rec.id, key: "c", state: .paused)
        for j in [running, done, paused] { try await store.upsertJob(j) }

        let report = await FileStoreReconciler(store: store).reconcile()

        #expect(report.requeuedJobs == 1)
        let jobs = Dictionary(uniqueKeysWithValues: try await store.jobs(recordingID: rec.id).map { ($0.id, $0) })
        #expect(jobs[running.id]?.state == .pending)
        #expect(jobs[running.id]?.checkpoint == running.checkpoint, "resumes from its checkpoint")
        #expect(jobs[done.id]?.state == .done)
        #expect(jobs[paused.id]?.state == .paused)
    }

    @Test func retriesTombstonesAndRemovesStaleExports() async throws {
        let box = try PersistenceSandbox()
        let store = try box.makeStore()
        let leftover = try box.recordingDir(UUID())
        try box.writeFile("part-000.caf", in: leftover)
        try await store.addTombstone(path: leftover.path, recordingID: nil)

        let stale = try box.writeFile("old.pdf", in: box.exports)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 86_400)], ofItemAtPath: stale.path)
        let fresh = try box.writeFile("new.pdf", in: box.exports)

        let report = await FileStoreReconciler(store: store).reconcile()

        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(try await store.tombstonePaths().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(report.recoveredRecordings.isEmpty, "a tombstoned dir is not recovered")
        #expect(report.removedOrphans == 1)
    }
}

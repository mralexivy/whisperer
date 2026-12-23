//
//  PipelineRecoveryTests.swift
//  WhispererIOSTests
//
//  Kill-and-resume, idempotency and orphan recovery with the real store, importer, scheduler,
//  journal, chunk driver and CAF writer. The only substitution is the speech decoder: a
//  deterministic word-per-second decoder behind the real `ChunkedTranscriptionDriver` and the real
//  `AVAudioFileChunkSource` reading the real imported audio, so the transcript is predictable and a
//  resumed run can be compared exactly against an uninterrupted one. See the header of
//  ImportToTranscriptTests.swift for how to run.
//

import AVFoundation
import Foundation
import Testing
@testable import WhispererIOS

/// A real chunk driver over real audio parts, with a gate that holds the run after N chunks so a
/// test can stop it mid-way.
nonisolated final class ControlledEngine: ASREngine, @unchecked Sendable {
    let id: String
    let chunkSeconds: Double
    private let lock = NSLock()
    private var gateAfter: Int?
    private var _reached = false
    private var _starts: [TimeInterval] = []

    init(id: String = AppleSpeechEngine.modelID, chunkSeconds: Double = 4, gateAfterChunks: Int? = nil) {
        self.id = id; self.chunkSeconds = chunkSeconds; self.gateAfter = gateAfterChunks
    }
    var reachedGate: Bool { lock.withLock { _reached } }
    var startPoints: [TimeInterval] { lock.withLock { _starts } }
    var runs: Int { startPoints.count }

    func prepare() async throws {}
    func unload() async {}

    func transcribe(_ input: ASRInput, options: ASROptions) -> AsyncThrowingStream<ASREvent, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: ASREvent.self, throwing: Error.self)
        let gate: Int? = lock.withLock { _starts.append(input.startAt); let g = gateAfter; gateAfter = nil; return g }
        let chunk = chunkSeconds
        let task = Task.detached {
            do {
                let source = AVAudioFileChunkSource(urls: input.audioURLs)
                let decoder = FakeChunkDecoder()
                let driver = ChunkedTranscriptionDriver(chunkSeconds: chunk, overlap: 1)
                decoder.expectWindows(ChunkPlanner.windows(parts: source.parts, startAt: input.startAt,
                                                           chunkSeconds: chunk, overlap: 1).map(\.decodeStart))
                let counter = Counter()
                try await driver.run(source: source, decoder: decoder, startAt: input.startAt, language: options.language,
                                     emit: { continuation.yield($0) },
                                     betweenChunks: { [self] in
                    let n = counter.next()
                    if let gate, n == gate {
                        lock.withLock { _reached = true }
                        while true { try await Task.sleep(for: .milliseconds(20)) }   // until cancelled
                    }
                })
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}

nonisolated private final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n - 1 } }
}

@MainActor
@Suite("Pipeline recovery (real store, scheduler, writer)")
struct PipelineRecoveryTests {
    let en = LanguageChoice(rawValue: "en")

    func waitFor(_ timeout: Double = 15, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("timed out waiting for condition")
    }

    func transcribeJob(_ store: any LibraryStore, _ id: UUID) async throws -> ProcessingJob? {
        try await store.jobs(recordingID: id).first { $0.stage == .transcribe }
    }

    /// Transcript of an uninterrupted run over the same audio, for exact comparison.
    func control(_ h: E2E, file: String) async throws -> [TranscriptSegment] {
        let src = try TestAudio.copy(file, into: h.sandbox.root)
        let out = await h.importer().importFiles([src], language: en, allowDuplicate: true)
        guard case .imported(let cid, _)? = out.first else { Issue.record("control import failed"); return [] }
        let engine = ControlledEngine()
        h.makeScheduler(engines: [engine])
        await h.scheduler.enqueue(cid)
        await h.scheduler.waitUntilIdle()
        #expect(try await h.store.recording(cid)?.status == .ready)
        return try await h.segments(cid)
    }

    func assertSameTranscript(_ got: [TranscriptSegment], _ want: [TranscriptSegment],
                              sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!want.isEmpty, sourceLocation: sourceLocation)
        #expect(got.map(\.key) == (0..<got.count).map { "s\($0)" }, "keys not contiguous: \(got.map(\.key))", sourceLocation: sourceLocation)
        #expect(Set(got.map(\.key)).count == got.count, "duplicate keys", sourceLocation: sourceLocation)
        #expect(got.map(\.rawText) == want.map(\.rawText), "text differs from the uninterrupted run", sourceLocation: sourceLocation)
        #expect(zip(got, want).allSatisfy { abs($0.start - $1.start) < 0.001 && abs($0.end - $1.end) < 0.001 },
                "timestamps differ from the uninterrupted run", sourceLocation: sourceLocation)
    }

    // MARK: - Kill and resume

    @Test func suspendedJobResumesOnANewSchedulerAndStoreWithoutDuplicatesOrGaps() async throws {
        let h = try E2E()
        let id = try await h.importFile("test-sentences-en.wav", language: en)
        let engine = ControlledEngine(gateAfterChunks: 2)
        h.makeScheduler(engines: [engine])
        await h.scheduler.enqueue(id)
        try await waitFor { engine.reachedGate }
        try await waitFor { (try await transcribeJob(h.store, id))?.checkpoint ?? 0 >= 6.9 }
        await h.scheduler.suspendCurrent()

        let mid = try #require(try await transcribeJob(h.store, id))
        let midSegs = try await h.segments(id)
        #expect(try await h.store.recording(id)?.status == .queued)
        #expect(mid.state == .paused)
        #expect(mid.checkpoint >= 6.9 && mid.checkpoint < 17)
        #expect(!midSegs.isEmpty)

        // "Relaunch": a second connection to the same database file and a new scheduler.
        let store2 = try h.sandbox.makeStore()
        let engine2 = ControlledEngine()
        h.makeScheduler(store: store2, engines: [engine2])
        await h.scheduler.resumePending()
        await h.scheduler.waitUntilIdle()

        let rec = try #require(try await store2.recording(id))
        #expect(rec.status == .ready)
        let job = try #require(try await transcribeJob(store2, id))
        #expect(job.state == .done)
        #expect(job.checkpoint >= mid.checkpoint)
        #expect(abs(job.checkpoint - rec.duration) < 0.01)
        #expect(engine2.startPoints.count == 1 && engine2.startPoints[0] >= mid.checkpoint - 0.001,
                "resume must start at the checkpoint, not 0: \(engine2.startPoints)")
        let revs = try await store2.jobs(recordingID: id).filter { $0.stage == .transcribe }
        #expect(revs.count == 1, "resume created a second transcribe job")

        let final = try await store2.segments(revisionID: try #require(rec.currentRevisionID))
        // The first run's segments are still there, unchanged.
        #expect(Array(final.prefix(midSegs.count)).map(\.rawText) == midSegs.map(\.rawText))
        assertSameTranscript(final, try await control(h, file: "test-sentences-en.wav"))
    }

    @Test func killedRunLeftRunningIsRequeuedByTheReconcilerAndResumes() async throws {
        let h = try E2E()
        let id = try await h.importFile("test-sentences-en.wav", language: en)
        let engine = ControlledEngine(gateAfterChunks: 2)
        h.makeScheduler(engines: [engine])
        await h.scheduler.enqueue(id)
        try await waitFor { engine.reachedGate }
        try await waitFor { (try await transcribeJob(h.store, id))?.checkpoint ?? 0 >= 6.9 }
        await h.scheduler.suspendCurrent()

        // Make the database look exactly like a process kill: recording .transcribing, job .running.
        var job = try #require(try await transcribeJob(h.store, id))
        job.state = .running
        try await h.store.upsertJob(job)
        try await h.store.setStatus(id, .transcribing, errorCode: nil)

        let store2 = try h.sandbox.makeStore()
        let report = await FileStoreReconciler(store: store2).reconcile()
        #expect(report.requeuedJobs >= 1)
        #expect(try await transcribeJob(store2, id)?.state != .running)

        let engine2 = ControlledEngine()
        h.makeScheduler(store: store2, engines: [engine2])
        await h.scheduler.resumePending()
        await h.scheduler.waitUntilIdle()
        #expect(try await store2.recording(id)?.status == .ready)
        let rec = try #require(try await store2.recording(id))
        let final = try await store2.segments(revisionID: try #require(rec.currentRevisionID))
        assertSameTranscript(final, try await control(h, file: "test-sentences-en.wav"))
    }

    @Test func segmentsWrittenButCheckpointNotAdvancedAreNotDuplicated() async throws {
        let h = try E2E()
        let id = try await h.importFile("test-sentences-en.wav", language: en)
        let engine = ControlledEngine(gateAfterChunks: 2)
        h.makeScheduler(engines: [engine])
        await h.scheduler.enqueue(id)
        try await waitFor { engine.reachedGate }
        try await waitFor { (try await transcribeJob(h.store, id))?.checkpoint ?? 0 >= 6.9 }
        await h.scheduler.suspendCurrent()

        // Die between `appendSegments` and the checkpoint write: a third chunk's segments exist,
        // the job checkpoint still says 7 s.
        let rec0 = try #require(try await h.store.recording(id))
        let revID = try #require(rec0.currentRevisionID)
        let have = try await h.store.segments(revisionID: revID)
        let lastEnd = try #require(have.map(\.end).max())
        let extra = ["w7", "w8", "w9", "w10"].enumerated().map { i, t in
            TranscriptSegment(recordingID: id, revisionID: revID, key: "s\(have.count + i)",
                              start: 7 + Double(i), end: 7.8 + Double(i), rawText: t, language: "en", confidence: nil)
        }
        #expect(lastEnd <= 7.0)
        try await h.store.appendSegments(extra)
        let job = try #require(try await transcribeJob(h.store, id))
        #expect(job.checkpoint < 10)

        let store2 = try h.sandbox.makeStore()
        let engine2 = ControlledEngine()
        h.makeScheduler(store: store2, engines: [engine2])
        await h.scheduler.resumePending()
        await h.scheduler.waitUntilIdle()

        let rec = try #require(try await store2.recording(id))
        #expect(rec.status == .ready)
        #expect(engine2.startPoints.first.map { $0 >= 10.8 - 0.001 } == true, "resume point \(engine2.startPoints)")
        let final = try await store2.segments(revisionID: revID)
        assertSameTranscript(final, try await control(h, file: "test-sentences-en.wav"))
    }

    @Test func userCancelKeepsTheAudioAndACanceledRecordingThatCanBeRetried() async throws {
        let h = try E2E()
        let id = try await h.importFile("hebrew_sample.wav", language: LanguageChoice(rawValue: "he"))
        let engine = ControlledEngine(chunkSeconds: 2, gateAfterChunks: 1)
        h.makeScheduler(engines: [engine])
        await h.scheduler.enqueue(id)
        try await waitFor { engine.reachedGate }
        await h.scheduler.cancel(id)
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .canceled)
        #expect(!rec.audioParts.isEmpty)
        for p in rec.audioParts {
            #expect(FileManager.default.fileExists(atPath: h.recordingsDirectory.appendingPathComponent(id.uuidString).appendingPathComponent(p).path))
        }
        await h.scheduler.retry(id)
        await h.scheduler.waitUntilIdle()
        #expect(try await h.store.recording(id)?.status == .ready)
        let segs = try await h.segments(id)
        #expect(segs.map(\.key) == (0..<segs.count).map { "s\($0)" })
    }

    // MARK: - Idempotency

    @Test func reEnqueueIsIdempotent() async throws {
        let h = try E2E()
        let id = try await h.importFile("test-dynamic-yield.m4a", language: en)
        let engine = ControlledEngine(gateAfterChunks: 1)
        h.makeScheduler(engines: [engine])
        // Three enqueues while the first is running/queued: one run.
        await h.scheduler.enqueue(id)
        await h.scheduler.enqueue(id)
        try await waitFor { engine.reachedGate }
        await h.scheduler.enqueue(id)
        await h.scheduler.suspendCurrent()
        #expect(engine.runs == 1)

        let engine2 = ControlledEngine()
        h.makeScheduler(engines: [engine2])
        await h.scheduler.enqueue(id)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        #expect(try await h.store.recording(id)?.status == .ready)
        let first = try await h.segments(id)
        let jobsAfter = try await h.store.jobs(recordingID: id)

        // Enqueue a finished recording: nothing is decoded again, nothing is duplicated.
        let runsBefore = engine2.runs
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        #expect(engine2.runs == runsBefore)
        #expect(try await h.store.recording(id)?.status == .ready)
        let second = try await h.segments(id)
        #expect(second.map(\.key) == first.map(\.key) && second.map(\.rawText) == first.map(\.rawText))
        let jobsFinal = try await h.store.jobs(recordingID: id)
        #expect(jobsFinal.count == jobsAfter.count)
        #expect(jobsFinal.filter { $0.stage == .transcribe }.count == 1)
        #expect(second.map(\.key) == (0..<second.count).map { "s\($0)" })
    }

    // MARK: - Orphan audio

    /// Real CAF parts written by SegmentedAudioWriter, copied while the last part is still open
    /// (as a crash leaves it) and then cut in the middle of a frame.
    func makeCrashedDirectory(in recordings: URL, id: UUID, seconds: Double, cutMidFrame: Bool, closeFirst: Bool = false) throws -> (dir: URL, parts: [String]) {
        let live = CaptureTestSupport.tempDirectory("Live")
        defer { try? FileManager.default.removeItem(at: live) }
        let ring = CaptureRingBuffer(slotCapacity: 1_600, slotCount: 64)
        let writer = SegmentedAudioWriter(directory: live, ring: ring, partSeconds: 1, freeBytes: { _ in 50_000_000_000 })
        try writer.openPart(inputSampleRate: 16_000)
        let total = Int(seconds * 16_000)
        var written = 0
        while written < total {
            let n = min(1_600, total - written)
            CaptureTestSupport.sine(frames: n, rate: 16_000, phase: written).withUnsafeBufferPointer { ring.write(mono: $0) }
            writer.drainNow()
            written += n
        }
        writer.drainNow()
        if closeFirst { writer.finish() }   // header says the full length, as after a clean close
        // Snapshot while the writer still has the last part open: the "crashed" state.
        let dir = recordings.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let names = writer.parts
        for name in names { try FileManager.default.copyItem(at: live.appendingPathComponent(name), to: dir.appendingPathComponent(name)) }
        writer.cancel()
        if cutMidFrame, let last = names.last {
            let handle = try FileHandle(forUpdating: dir.appendingPathComponent(last))
            let size = try handle.seekToEnd()
            try handle.truncate(atOffset: size - 1_001)   // odd number of bytes: mid-frame
            try handle.close()
        }
        return (dir, names)
    }

    /// A properly closed part whose tail never reached the disk: the header claims more audio than the file holds.
    @Test func closedPartWithTruncatedTailIsStillReadableAndDurationMatches() async throws {
        let h = try E2E()
        let id = UUID()
        let (dir, names) = try makeCrashedDirectory(in: h.recordingsDirectory, id: id, seconds: 2.5, cutMidFrame: true, closeFirst: true)
        let report = await FileStoreReconciler(store: h.store).reconcile()
        #expect(report.recoveredRecordings == [id])
        let rec = try #require(try await h.store.recording(id))
        let source = AVAudioFileChunkSource(urls: names.map { dir.appendingPathComponent($0) })
        var seconds = 0.0
        for (i, span) in source.parts.enumerated() { seconds += Double(try source.samples(part: i, from: span.offset, to: span.end).count) / 16_000 }
        print("[e2e] truncated closed part: recording.duration=\(rec.duration) readable=\(seconds)")
        #expect(rec.duration > 2.3, "duration \(rec.duration)")
        #expect(abs(seconds - rec.duration) < 0.05, "reader saw \(seconds) s, recording says \(rec.duration) s")
    }

    @Test func orphanDirectoryWithATornPartBecomesARecoverableRecordingWithReadableAudio() async throws {
        let h = try E2E()
        let id = UUID()
        let (dir, names) = try makeCrashedDirectory(in: h.recordingsDirectory, id: id, seconds: 3.4, cutMidFrame: true)
        #expect(names.count >= 3)
        try Data("junk".utf8).write(to: h.recordingsDirectory.appendingPathComponent(UUID().uuidString + ".txt"))
        let emptyOrphan = h.recordingsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: emptyOrphan, withIntermediateDirectories: true)

        let report = await FileStoreReconciler(store: h.store).reconcile()
        #expect(report.recoveredRecordings == [id])
        #expect(report.removedOrphans >= 1)                       // the empty directory
        #expect(!FileManager.default.fileExists(atPath: emptyOrphan.path))

        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .interrupted)
        #expect(rec.audioParts == names)
        print("[e2e] recovered orphan duration \(rec.duration) s from parts \(names)")
        #expect(rec.duration > 3.0 && rec.duration < 3.5, "recovered duration \(rec.duration)")

        // The repaired audio is readable end to end by the same reader the scheduler uses.
        let urls = rec.audioParts.map { dir.appendingPathComponent($0) }
        let source = AVAudioFileChunkSource(urls: urls)
        var seconds = 0.0
        for (i, span) in source.parts.enumerated() {
            let samples = try source.samples(part: i, from: span.offset, to: span.end)
            seconds += Double(samples.count) / 16_000
            #expect(samples.contains { abs($0) > 0.05 }, "part \(i) has no audio")
        }
        #expect(abs(seconds - rec.duration) < 0.05, "reader saw \(seconds) s, recording says \(rec.duration) s")
        // `FileStoreReconciler` does not rewrite part headers; AVFoundation reads a crash-open part
        // (data size -1) and a torn tail on its own, which is what this asserts above.

        // And it can be transcribed (finalize → queue → ready) like any other recording.
        var recQueued = rec
        recQueued.status = .finalized
        try await h.store.upsert(recQueued)
        let engine = ControlledEngine(chunkSeconds: 2)
        h.makeScheduler(engines: [engine])
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        #expect(try await h.store.recording(id)?.status == .ready)
        #expect(!(try await h.segments(id)).isEmpty)
    }
}

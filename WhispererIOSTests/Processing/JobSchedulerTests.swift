//
//  JobSchedulerTests.swift
//  WhispererIOSTests
//

import Foundation
import Testing
@testable import WhispererIOS

@MainActor
@Suite("JobScheduler")
struct JobSchedulerTests {

    struct Harness {
        let store: InMemoryLibraryStore
        let state: ProcessingState
        let scheduler: JobScheduler
        let engine: FakeASREngine
        let usage: UsageBox
    }

    final class UsageBox {
        var allowed = true
        var recorded: TimeInterval = 0
    }

    func make(engine: FakeASREngine = FakeASREngine(), intelligence: (any MeetingIntelligence)? = FakeIntelligence(),
              allowed: Bool = true) -> Harness {
        let store = InMemoryLibraryStore()
        let state = Keep.alive(ProcessingState())
        let usage = Keep.alive(UsageBox())
        usage.allowed = allowed
        let deps = JobScheduler.Dependencies(
            store: store, state: state, engines: [engine.id: engine],
            activeModelID: { engine.id },
            canTranscribe: { _ in usage.allowed },
            recordTranscribed: { usage.recorded += $0 },
            intelligence: intelligence,
            recordingsDirectory: FileManager.default.temporaryDirectory)
        let scheduler = Keep.alive(JobScheduler(deps))
        return Harness(store: store, state: state, scheduler: scheduler, engine: engine, usage: usage)
    }

    func recording(_ h: Harness, kind: RecordingKind = .meeting, duration: TimeInterval = 100) async throws -> UUID {
        let rec = Recording(kind: kind, title: "Test", duration: duration, status: .finalized, audioParts: ["part-000.caf"])
        try await h.store.upsert(rec)
        return rec.id
    }

    func segments(_ h: Harness, _ id: UUID) async throws -> [TranscriptSegment] {
        let rec = try #require(try await h.store.recording(id))
        let rev = try #require(rec.currentRevisionID)
        return try await h.store.segments(revisionID: rev)
    }

    // MARK: -

    @Test func happyPathReachesReadyWithOrderedKeys() async throws {
        let h = make()
        let id = try await recording(h)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()

        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .ready)
        #expect(rec.errorCode == nil)
        #expect(rec.detectedLanguages == ["en"])
        let segs = try await segments(h, id)
        #expect(segs.count == h.engine.allSegments.count)
        #expect(segs.map(\.key) == (0..<segs.count).map { "s\($0)" })
        #expect(h.state.items[id] == nil)
        #expect(h.usage.recorded == 100)
        let jobs = try await h.store.jobs(recordingID: id)
        #expect(Set(jobs.map(\.stage)) == [.transcribe, .clean, .enrich])
        #expect(jobs.allSatisfy { $0.state == .done })
        #expect(try await h.store.latestArtifact(recordingID: id) != nil)
    }

    @Test func failureThenRetryResumesFromCheckpointWithoutDuplicates() async throws {
        let h = make(engine: FakeASREngine(failAfterProgress: 4))
        let id = try await recording(h)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        var rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .failed)
        #expect(rec.errorCode == WhispererErrorCode.asrFailed.rawValue)
        #expect(h.state.items[id]?.errorCode == .asrFailed)
        let partial = try await segments(h, id)
        #expect(partial.count == 8)                      // 4 checkpoints × 2 segments
        let job = try #require(try await h.store.jobs(recordingID: id).first { $0.stage == .transcribe })
        #expect(job.checkpoint == 40)

        await h.scheduler.retry(id)
        await h.scheduler.waitUntilIdle()
        rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .ready)
        #expect(h.engine.startPoints == [0, 40])
        let segs = try await segments(h, id)
        #expect(segs.map(\.rawText) == h.engine.allSegments.map(\.text))
        #expect(Set(segs.map(\.key)).count == segs.count)
        #expect(segs.map(\.key) == (0..<segs.count).map { "s\($0)" })
    }

    @Test func crashBetweenAppendAndCheckpointResumesFromLastSegment() async throws {
        let h = make()
        let id = try await recording(h)
        let rec = try #require(try await h.store.recording(id))
        let journal = JobJournal(store: h.store)
        let hash = JobKey.configHash(language: .auto, chunkSeconds: 30)
        let plan = try await journal.plan(recording: rec, modelID: h.engine.id, modelVersion: "system",
                                          configHash: hash, total: 100, forceNewRevision: false)
        // `plan` no longer writes anything; the run that crashed had committed its first batch (`begin`).
        try await journal.begin(plan, job: plan.job)
        // Segments for 0–20 s persisted, but the checkpoint write never happened (still 0).
        let persisted = h.engine.allSegments.prefix(4).enumerated().map { i, s in
            TranscriptSegment(recordingID: id, revisionID: plan.key.revisionID, key: "s\(i)",
                              start: s.start, end: s.end, rawText: s.text)
        }
        try await h.store.appendSegments(Array(persisted))

        await h.scheduler.retry(id)
        await h.scheduler.waitUntilIdle()
        let segs = try await segments(h, id)
        #expect(segs.map(\.rawText) == h.engine.allSegments.map(\.text))
        #expect(segs.map(\.key) == (0..<segs.count).map { "s\($0)" })
        #expect(h.engine.startPoints == [persisted.last!.end])
    }

    @Test func cancelKeepsAudioAndRetryCompletes() async throws {
        let engine = FakeASREngine()
        engine.eventDelay = .milliseconds(20)
        let h = make(engine: engine)
        let id = try await recording(h)
        let run = Task { await h.scheduler.enqueue(id) }
        await run.value
        try await Task.sleep(for: .milliseconds(150))
        await h.scheduler.cancel(id)
        await h.scheduler.waitUntilIdle()
        var rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .canceled)
        #expect(rec.audioParts == ["part-000.caf"])
        #expect(h.state.items[id] == nil)

        await h.scheduler.retry(id)
        await h.scheduler.waitUntilIdle()
        rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .ready)
        let segs = try await segments(h, id)
        #expect(segs.map(\.rawText) == engine.allSegments.map(\.text))
    }

    @Test func entitlementBlockReturnsToFinalizedBeforeCompute() async throws {
        let h = make(allowed: false)
        let id = try await recording(h)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .finalized)
        #expect(rec.errorCode == WhispererErrorCode.entitlementRequired.rawValue)
        #expect(h.state.items[id]?.errorCode == .entitlementRequired)
        #expect(h.engine.runs == 0)
        #expect(h.usage.recorded == 0)

        h.usage.allowed = true
        await h.scheduler.retry(id)
        await h.scheduler.waitUntilIdle()
        #expect(try await h.store.recording(id)?.status == .ready)
    }

    @Test func notesFailureLeavesTranscriptUsable() async throws {
        let h = make(intelligence: FakeIntelligence(fails: true))
        let id = try await recording(h)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .ready)
        #expect(rec.errorCode == WhispererErrorCode.notesUnavailable.rawValue)
        #expect(try await segments(h, id).isEmpty == false)
    }

    @Test func dictationSkipsEnrich() async throws {
        let h = make(intelligence: FakeIntelligence(fails: true))
        let id = try await recording(h, kind: .dictation, duration: 20)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .ready)
        #expect(rec.errorCode == nil)
        let stages = try await h.store.jobs(recordingID: id).map(\.stage)
        #expect(!stages.contains(.enrich))
    }

    @Test func reprocessStartsANewRevision() async throws {
        let h = make()
        let id = try await recording(h)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        let first = try #require(try await h.store.recording(id)?.currentRevisionID)

        await h.scheduler.reprocess(id, language: LanguageChoice(rawValue: "he"))
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.currentRevisionID != first)
        #expect(rec.language.rawValue == "he")
        #expect(try await h.store.revision(rec.currentRevisionID!)?.parentID == first)
        #expect(try await segments(h, id).count == h.engine.allSegments.count)
    }

    @Test func enqueueOfFinishedRecordingIsIdempotent() async throws {
        let h = make()
        let id = try await recording(h)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        #expect(h.engine.runs == 1)
        #expect(try await segments(h, id).count == h.engine.allSegments.count)
    }
}

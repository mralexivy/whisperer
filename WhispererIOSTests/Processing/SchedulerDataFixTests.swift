//
//  SchedulerDataFixTests.swift
//  WhispererIOSTests
//
//  Regression tests for the reviewer's data-layer findings #1, #2, #12 and #22, on a real SQLite store.
//

import Foundation
import Testing
@testable import WhispererIOS

nonisolated struct PrepareFailingEngine: ASREngine {
    let id: String
    let error: WhispererErrorCode
    func prepare() async throws { throw error }
    func unload() async {}
    func transcribe(_ input: ASRInput, options: ASROptions) -> AsyncThrowingStream<ASREvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }
}

@MainActor
final class SQLiteSchedulerHarness {
    let sandbox: PersistenceSandbox
    let store: SQLiteLibraryStore
    let state = Keep.alive(ProcessingState())
    var allowed = true
    /// Free seconds left; nil = unlimited. Used when `meter` is on.
    var freeLeft: TimeInterval?
    var recorded: TimeInterval = 0
    var scheduler: JobScheduler!

    init() throws {
        sandbox = try PersistenceSandbox()
        store = try sandbox.makeStore()
        _ = Keep.alive(sandbox)
    }

    @discardableResult
    func makeScheduler(engine: any ASREngine) -> JobScheduler {
        let deps = JobScheduler.Dependencies(
            store: store, state: state, engines: [engine.id: engine],
            activeModelID: { engine.id },
            canTranscribe: { [unowned self] seconds in
                if let left = freeLeft { return seconds <= left }
                return allowed
            },
            recordTranscribed: { [unowned self] s in
                recorded += s
                if let left = freeLeft { freeLeft = max(0, left - s) }
            },
            intelligence: FakeIntelligence(),
            recordingsDirectory: sandbox.recordings)
        let s = Keep.alive(JobScheduler(deps))
        scheduler = s
        return s
    }

    func addRecording(duration: TimeInterval = 100) async throws -> UUID {
        let rec = Recording(kind: .meeting, title: "Test", duration: duration, status: .finalized, audioParts: ["part-000.caf"])
        try await store.upsert(rec)
        return rec.id
    }

    func current(_ id: UUID) async throws -> UUID? { try await store.recording(id)?.currentRevisionID }

    func texts(_ id: UUID) async throws -> [String] {
        guard let rev = try await current(id) else { return [] }
        return try await store.segments(revisionID: rev).map { $0.editedText ?? $0.rawText }
    }

    /// Runs the pipeline to ready and edits the first segment to "zebra edited".
    func readyWithEdit(engine: FakeASREngine = FakeASREngine()) async throws -> (id: UUID, revision: UUID) {
        makeScheduler(engine: engine)
        let id = try await addRecording()
        await scheduler.enqueue(id)
        await scheduler.waitUntilIdle()
        let revision = try #require(try await current(id))
        let first = try #require(try await store.segments(revisionID: revision).first)
        try await store.updateSegmentText(first.id, editedText: "zebra edited")
        return (id, revision)
    }

    func expectUntouched(_ id: UUID, revision: UUID) async throws {
        #expect(try await current(id) == revision)
        #expect(try await texts(id).first == "zebra edited")
        let hits = try await store.search("zebra", filter: .all)
        #expect(hits.contains { $0.recordingID == id })
        let revs = try await store.jobs(recordingID: id).filter { $0.stage == .transcribe }.count
        #expect(revs == 1)
    }
}

@MainActor
@Suite("Scheduler data fixes")
struct SchedulerDataFixTests {

    // MARK: #1

    @Test func replanAfterFullPipelineResumesInsteadOfCreatingARevision() async throws {
        let h = try SQLiteSchedulerHarness()
        let (id, revision) = try await h.readyWithEdit()
        let jobs = try await h.store.jobs(recordingID: id)
        #expect(Set(jobs.map(\.stage)) == [.transcribe, .clean, .enrich])
        #expect(Set(jobs.map(\.idempotencyKey)).count == 3)

        let rec = try #require(try await h.store.recording(id))
        let journal = JobJournal(store: h.store)
        let plan = try await journal.plan(recording: rec, modelID: "apple-speech", modelVersion: "system",
                                          configHash: JobKey.configHash(language: rec.language, chunkSeconds: 30),
                                          total: 100, forceNewRevision: false)
        #expect(plan.key.revisionID == revision)
        #expect(plan.transcribeDone)
        #expect(!plan.isNew)

        // A re-enqueue after relaunch does not transcribe again and keeps the edit.
        let engine = FakeASREngine()
        h.makeScheduler(engine: engine)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        #expect(engine.runs == 0)
        try await h.expectUntouched(id, revision: revision)
    }

    // MARK: #2

    @Test func gateBlockedReprocessKeepsTheEditedTranscript() async throws {
        let h = try SQLiteSchedulerHarness()
        let (id, revision) = try await h.readyWithEdit()
        h.allowed = false
        await h.scheduler.reprocess(id, language: LanguageChoice(rawValue: "he"))
        await h.scheduler.waitUntilIdle()
        try await h.expectUntouched(id, revision: revision)
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.errorCode == WhispererErrorCode.entitlementRequired.rawValue)
    }

    @Test func modelMissingReprocessKeepsTheEditedTranscript() async throws {
        let h = try SQLiteSchedulerHarness()
        let (id, revision) = try await h.readyWithEdit()
        h.makeScheduler(engine: PrepareFailingEngine(id: "apple-speech", error: .modelMissing))
        await h.scheduler.reprocess(id, language: LanguageChoice(rawValue: "he"))
        await h.scheduler.waitUntilIdle()
        try await h.expectUntouched(id, revision: revision)
        #expect(try await h.store.recording(id)?.errorCode == WhispererErrorCode.modelMissing.rawValue)
    }

    @Test func cancelBeforeFirstSegmentKeepsTheEditedTranscript() async throws {
        let h = try SQLiteSchedulerHarness()
        let (id, revision) = try await h.readyWithEdit()
        let slow = FakeASREngine()
        slow.eventDelay = .seconds(5)
        h.makeScheduler(engine: slow)
        await h.scheduler.reprocess(id, language: LanguageChoice(rawValue: "he"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(h.scheduler.activeRecordingID == id)
        await h.scheduler.cancel(id)
        await h.scheduler.waitUntilIdle()
        try await h.expectUntouched(id, revision: revision)
        #expect(try await h.store.recording(id)?.status == .ready)
    }

    // MARK: #12

    @Test func reprocessRightAfterCancelOfARunningJobIsNotDropped() async throws {
        let h = try SQLiteSchedulerHarness()
        let engine = FakeASREngine()
        engine.eventDelay = .milliseconds(20)
        h.makeScheduler(engine: engine)
        let id = try await h.addRecording()
        await h.scheduler.enqueue(id)
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.scheduler.activeRecordingID == id)
        await h.scheduler.reprocess(id, language: LanguageChoice(rawValue: "he"))
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .ready)
        #expect(rec.language.rawValue == "he")
        let heHash = JobKey.configHash(language: LanguageChoice(rawValue: "he"), chunkSeconds: 30)
        let jobs = try await h.store.jobs(recordingID: id).filter { $0.stage == .transcribe && $0.state == .done }
        #expect(jobs.contains { $0.idempotencyKey.hasSuffix(heHash) })
        #expect(try await h.texts(id).count == engine.allSegments.count)
    }

    // MARK: #22

    @Test func freeAllowanceProcessesOnlyTheRemainingSecondsAndKeepsThePartialTranscript() async throws {
        let h = try SQLiteSchedulerHarness()
        h.freeLeft = 31
        h.makeScheduler(engine: FakeASREngine(total: 100))
        let id = try await h.addRecording(duration: 100)
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        let rec = try #require(try await h.store.recording(id))
        #expect(rec.status == .finalized)
        #expect(rec.errorCode == WhispererErrorCode.entitlementRequired.rawValue)
        let texts = try await h.texts(id)
        #expect(!texts.isEmpty)
        #expect(texts.count < 20)
        #expect(h.recorded > 0 && h.recorded <= 31.5)
        let job = try #require(try await h.store.jobs(recordingID: id).first { $0.stage == .transcribe })
        #expect(job.state == .paused)
        #expect(job.checkpoint <= 31.5)
    }

    @Test func zeroFreeSecondsBlocksBeforeAnyCompute() async throws {
        let h = try SQLiteSchedulerHarness()
        h.freeLeft = 0
        let engine = FakeASREngine()
        h.makeScheduler(engine: engine)
        let id = try await h.addRecording()
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        #expect(engine.runs == 0)
        #expect(try await h.store.recording(id)?.errorCode == WhispererErrorCode.entitlementRequired.rawValue)
        #expect(try await h.current(id) == nil)
    }

    @Test func failureChargesOnlyCommittedAudio() async throws {
        let h = try SQLiteSchedulerHarness()
        h.makeScheduler(engine: FakeASREngine(total: 100, failAfterProgress: 3))
        let id = try await h.addRecording()
        await h.scheduler.enqueue(id)
        await h.scheduler.waitUntilIdle()
        #expect(try await h.store.recording(id)?.status == .failed)
        #expect(h.recorded == 30)
    }
}

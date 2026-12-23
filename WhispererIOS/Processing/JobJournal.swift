//
//  JobJournal.swift
//  WhispererIOS
//
//  Persistence side of the scheduler: idempotent job rows, revision creation, and the commit of
//  segments + checkpoint at each progress event. An actor, so commits for a recording are serial
//  and the main actor only ever awaits small results.
//

import CryptoKit
import Foundation

nonisolated struct JobKey: Equatable, Sendable {
    var recordingID: UUID
    var revisionID: UUID
    var modelID: String
    var configHash: String

    var string: String { "\(recordingID.uuidString)/\(revisionID.uuidString)/\(modelID)/\(configHash)" }

    init(recordingID: UUID, revisionID: UUID, modelID: String, configHash: String) {
        self.recordingID = recordingID; self.revisionID = revisionID
        self.modelID = modelID; self.configHash = configHash
    }

    init?(_ string: String) {
        // Stage jobs other than transcribe carry a "#stage" suffix (see `stageJob`).
        let base = string.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? string
        let parts = base.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, let r = UUID(uuidString: parts[0]), let v = UUID(uuidString: parts[1]) else { return nil }
        self.init(recordingID: r, revisionID: v, modelID: parts[2], configHash: parts[3])
    }

    /// Stable short hash of everything that changes the transcript besides the model.
    static func configHash(language: LanguageChoice, chunkSeconds: Double) -> String {
        let text = "lang=\(language.rawValue);chunk=\(Int(chunkSeconds));v=1"
        return SHA256.hash(data: Data(text.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

/// A transcription run being resumed or started.
nonisolated struct TranscribePlan: Sendable {
    var key: JobKey
    var job: ProcessingJob
    /// Resume point: max(job checkpoint, end of the last persisted segment).
    var startAt: TimeInterval
    /// Index for the next "sN" key.
    var nextIndex: Int
    /// True when the transcribe stage already finished for this key.
    var transcribeDone: Bool
    /// The revision to create on the first committed batch; nil when resuming an existing one.
    /// Nothing is written for a new plan until `JobJournal.begin`, so a gate block, a missing model or a
    /// cancel before the first segment leaves the recording's current transcript untouched.
    var pendingRevision: TranscriptRevision?
    var isNew: Bool { pendingRevision != nil }
}

actor JobJournal {
    let store: any LibraryStore
    init(store: any LibraryStore) { self.store = store }

    /// Finds the resumable transcribe job for (recording, model, config) or plans a new revision (not yet written).
    func plan(recording: Recording, modelID: String, modelVersion: String, configHash: String,
              total: TimeInterval?, forceNewRevision: Bool) async throws -> TranscribePlan {
        let jobs = try await store.jobs(recordingID: recording.id)
        if !forceNewRevision,
           let existing = jobs
            .filter({ $0.stage == .transcribe })
            .compactMap({ job in JobKey(job.idempotencyKey).map { (job, $0) } })
            .filter({ $0.1.modelID == modelID && $0.1.configHash == configHash })
            .max(by: { $0.0.updatedAt < $1.0.updatedAt }),
           try await store.revision(existing.1.revisionID) != nil {
            let (job, key) = existing
            let segments = try await store.segments(revisionID: key.revisionID)
            let lastEnd = segments.map(\.end).max() ?? 0
            var resumed = job
            resumed.total = total ?? job.total
            return TranscribePlan(key: key, job: resumed, startAt: max(job.checkpoint, lastEnd),
                                  nextIndex: Self.nextIndex(segments), transcribeDone: job.state == .done,
                                  pendingRevision: nil)
        }

        let revision = TranscriptRevision(id: UUID(), recordingID: recording.id, parentID: recording.currentRevisionID,
                                          modelID: modelID, modelVersion: modelVersion, createdAt: Date(), hasUserEdits: false)
        let key = JobKey(recordingID: recording.id, revisionID: revision.id, modelID: modelID, configHash: configHash)
        let job = ProcessingJob(id: UUID(), recordingID: recording.id, stage: .transcribe, state: .pending,
                                idempotencyKey: key.string, checkpoint: 0, total: total, attempts: 0,
                                errorCode: nil, updatedAt: Date())
        return TranscribePlan(key: key, job: job, startAt: 0, nextIndex: 0, transcribeDone: false, pendingRevision: revision)
    }

    /// Creates the new revision (making it current) and persists the job. Idempotent per plan.
    func begin(_ plan: TranscribePlan, job: ProcessingJob) async throws {
        guard let revision = plan.pendingRevision else { return }
        try await store.createRevision(revision, segments: [])
        var saved = job
        saved.updatedAt = Date()
        try await store.upsertJob(saved)
    }

    /// Next "sN" index after the highest existing key.
    static func nextIndex(_ segments: [TranscriptSegment]) -> Int {
        (segments.compactMap { Int($0.key.dropFirst()) }.max() ?? -1) + 1
    }

    /// Appends `pending` and then moves the checkpoint. If the app dies between the two writes, the
    /// next plan resumes from the last persisted segment end, so nothing is written twice.
    func commit(_ pending: [TranscriptSegment], job: ProcessingJob) async throws {
        if !pending.isEmpty { try await store.appendSegments(pending) }
        var updated = job
        updated.updatedAt = Date()
        try await store.upsertJob(updated)
    }

    func save(_ job: ProcessingJob) async throws {
        var updated = job
        updated.updatedAt = Date()
        try await store.upsertJob(updated)
    }

    /// The job for `stage` under `key`, creating it when absent.
    func stageJob(_ stage: JobStage, key: JobKey) async throws -> ProcessingJob {
        // The store's `idempotency_key` is UNIQUE and `upsertJob` rewrites a row that has the same key,
        // so every stage needs its own key: sharing the transcribe key turned the transcribe row into
        // the clean row, and the next run no longer found its checkpoint and transcribed again.
        let stageKey = "\(key.string)#\(stage.rawValue)"
        let jobs = try await store.jobs(recordingID: key.recordingID)
        if let found = jobs.first(where: { $0.stage == stage && $0.idempotencyKey == stageKey }) { return found }
        let job = ProcessingJob(id: UUID(), recordingID: key.recordingID, stage: stage, state: .pending,
                                idempotencyKey: stageKey, checkpoint: 0, total: nil, attempts: 0,
                                errorCode: nil, updatedAt: Date())
        try await store.upsertJob(job)
        return job
    }
}

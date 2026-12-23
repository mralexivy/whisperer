//
//  JobScheduler.swift
//  WhispererIOS
//
//  ProcessingService: transcribe → clean → enrich, one transcription at a time, journaled in the
//  LibraryStore so a killed app resumes from the checkpoint. Main-actor facade (it writes
//  `ProcessingState`); persistence goes through the `JobJournal` actor and compute runs inside the
//  engines' own detached tasks.
//
//  Recording status: queued → transcribing → enriching → ready. `failed` carries a sanitized
//  errorCode; `canceled` keeps the audio; an entitlement block returns it to `finalized` with
//  `entitlementRequired`. Enrich failures never fail the recording (errorCode `notesUnavailable`).
//

import Foundation

@MainActor
final class JobScheduler: ProcessingService {
    struct Dependencies {
        var store: any LibraryStore
        var state: ProcessingState
        /// Engines by model id. "apple-speech" is the fallback.
        var engines: [String: any ASREngine]
        var activeModelID: @MainActor () -> String
        /// Entitlement gate (Store/). Checked before any compute with the seconds still to do.
        var canTranscribe: @MainActor (TimeInterval) -> Bool
        var recordTranscribed: @MainActor (TimeInterval) -> Void
        var intelligence: (any MeetingIntelligence)?
        var recordingsDirectory: URL = FileLocations.recordingsDirectory
        var chunkSeconds: Double = 30
        var modelVersion: @MainActor (String) -> String = { id in
            id == WhisperCppEngine.modelID ? "large-v3-turbo-q5_0" : "system"
        }
    }

    private struct Request: Equatable {
        var recordingID: UUID
        var language: LanguageChoice?
        var forceNewRevision: Bool
    }

    private enum StopReason { case cancel, suspend }

    private let deps: Dependencies
    private let journal: JobJournal
    private var queue: [Request] = []
    private var runner: Task<Void, Never>?
    private var currentID: UUID?
    private var currentTask: Task<Void, Never>?
    private var stopReason: StopReason?
    private var thermalObserver: NSObjectProtocol?
    /// Background bridge (BGContinuedProcessingTask / BGProcessingTask); optional.
    var background: BackgroundProcessing?

    init(_ deps: Dependencies) {
        self.deps = deps
        self.journal = JobJournal(store: deps.store)
    }

    var isIdle: Bool { currentID == nil && queue.isEmpty }
    var activeRecordingID: UUID? { currentID }

    // MARK: - ProcessingService

    func enqueue(_ recordingID: UUID) async {
        await schedule(Request(recordingID: recordingID, language: nil, forceNewRevision: false), userInitiated: true)
    }

    func cancel(_ recordingID: UUID) async {
        if let index = queue.firstIndex(where: { $0.recordingID == recordingID }) {
            queue.remove(at: index)
            deps.state.items[recordingID] = nil
            try? await deps.store.setStatus(recordingID, .canceled, errorCode: nil)
            await markJobs(recordingID, state: .canceled)
            return
        }
        guard currentID == recordingID, let task = currentTask else { return }
        stopReason = .cancel
        task.cancel()
        await task.value
        // The runner clears `currentID` only after it resumes from the job; wait for that so a request made
        // right after the cancel (reprocess) is not mistaken for "already running".
        while currentID == recordingID { await Task.yield() }
    }

    func retry(_ recordingID: UUID) async {
        await schedule(Request(recordingID: recordingID, language: nil, forceNewRevision: false), userInitiated: true)
    }

    func reprocess(_ recordingID: UUID, language: LanguageChoice) async {
        if currentID == recordingID { await cancel(recordingID) }
        if var rec = try? await deps.store.recording(recordingID) {
            rec.language = language
            rec.updatedAt = Date()
            try? await deps.store.upsert(rec)
        }
        await schedule(Request(recordingID: recordingID, language: language, forceNewRevision: true), userInitiated: true)
    }

    func resumePending() async {
        var ids: [UUID] = []
        if let jobs = try? await deps.store.pendingJobs() { ids.append(contentsOf: jobs.map(\.recordingID)) }
        if let recs = try? await deps.store.recordings(filter: .all, limit: nil) {
            ids.append(contentsOf: recs.filter { $0.status.isProcessing }.map(\.id))
        }
        var seen = Set<UUID>()
        for id in ids where seen.insert(id).inserted {
            guard let rec = try? await deps.store.recording(id), rec.status.isProcessing else { continue }
            await schedule(Request(recordingID: id, language: nil, forceNewRevision: false), userInitiated: false)
        }
    }

    /// Stops compute without failing anything: the job stays resumable and the recording `.queued`.
    /// Used when the system expires a background task.
    func suspendCurrent() async {
        // Queued items stay `.queued` in the store; `resumePending` picks them up later.
        queue.removeAll()
        guard let task = currentTask else { return }
        stopReason = .suspend
        task.cancel()
        await task.value
    }

    // MARK: - Queue

    private func schedule(_ request: Request, userInitiated: Bool) async {
        if let i = queue.firstIndex(where: { $0.recordingID == request.recordingID }) {
            if request.forceNewRevision { queue[i] = request }
            return
        }
        if currentID == request.recordingID {
            // Running now. A reprocess must still happen once it ends (the language was already changed);
            // anything else is the same work and is dropped.
            guard request.forceNewRevision else { return }
        }
        queue.append(request)
        deps.state.items[request.recordingID] = .init(recordingID: request.recordingID, stage: .transcribe, progress: 0,
                                                      partialText: "", isPausedForThermal: false, errorCode: nil)
        try? await deps.store.setStatus(request.recordingID, .queued, errorCode: nil)
        if userInitiated { background?.userStartedProcessing(request.recordingID) }
        startRunnerIfNeeded()
    }

    private func startRunnerIfNeeded() {
        guard runner == nil else { return }
        observeThermal()
        runner = Task { [weak self] in
            while let self, !self.queue.isEmpty {
                let next = self.queue.removeFirst()
                self.currentID = next.recordingID
                self.stopReason = nil
                let work = Task { [weak self] () -> Void in await self?.process(next) }
                self.currentTask = work
                await work.value
                self.currentTask = nil
                self.currentID = nil
                self.background?.jobEnded(next.recordingID)
            }
            self?.runner = nil
            self?.background?.queueDrained()
        }
    }

    /// Waits until the queue is empty and nothing is running (tests, background tasks).
    func waitUntilIdle() async {
        while let r = runner { await r.value }
    }

    // MARK: - Pipeline

    private func process(_ request: Request) async {
        let id = request.recordingID
        let store = deps.store
        guard let recording = try? await store.recording(id) else {
            deps.state.items[id] = nil
            return
        }
        guard !recording.audioParts.isEmpty else {
            await fail(id, .asrFailed, job: nil)
            return
        }
        let urls = recording.audioParts.map {
            deps.recordingsDirectory.appendingPathComponent(id.uuidString, isDirectory: true).appendingPathComponent($0)
        }
        let language = request.language ?? recording.language
        let modelID = deps.engines[deps.activeModelID()] != nil ? deps.activeModelID() : AppleSpeechEngine.modelID
        guard let engine = deps.engines[modelID] else {
            await fail(id, .modelMissing, job: nil)
            return
        }
        let configHash = JobKey.configHash(language: language, chunkSeconds: deps.chunkSeconds)
        let total = recording.duration > 0 ? recording.duration : AudioTimeline.spans(for: urls).last?.end

        let plan: TranscribePlan
        do {
            plan = try await journal.plan(recording: recording, modelID: modelID, modelVersion: deps.modelVersion(modelID),
                                          configHash: configHash, total: total, forceNewRevision: request.forceNewRevision)
        } catch {
            await fail(id, .databaseFailed, job: nil)
            return
        }

        if !plan.transcribeDone {
            guard await transcribe(recording: recording, urls: urls, language: language, engine: engine, plan: plan) else { return }
        } else if var rec = try? await store.recording(id), rec.currentRevisionID != plan.key.revisionID {
            rec.currentRevisionID = plan.key.revisionID
            try? await store.upsert(rec)
        }

        if Task.isCancelled {
            deps.state.items[id] = nil
            try? await store.setStatus(id, stopReason == .suspend ? .queued : .canceled, errorCode: nil)
            return
        }

        // Clean: raw text stays immutable; whitespace was normalized when segments were built.
        if var clean = try? await journal.stageJob(.clean, key: plan.key), clean.state != .done {
            clean.state = .done
            try? await journal.save(clean)
        }

        let notesError = await enrich(recording: recording, key: plan.key)
        // An unreadable part became a gap in the timeline (see `AudioTimeline`); surface that instead of hiding it.
        let hasGap = zip(AudioTimeline.spans(for: urls), urls).contains {
            $0.0.isGap && FileManager.default.fileExists(atPath: $0.1.path)
        }
        deps.state.items[id] = nil
        try? await store.setStatus(id, .ready, errorCode: (notesError ?? (hasGap ? .importCorrupt : nil))?.rawValue)
    }

    /// Seconds of audio (up to `limit`) the entitlement gate lets this job process. The gate contract only
    /// answers "does `seconds` fit?", which is monotonic, so the remaining allowance is found by bisection.
    /// Less than a second counts as nothing left.
    private func allowedSeconds(limit: TimeInterval) -> TimeInterval {
        if deps.canTranscribe(limit) { return limit }
        guard deps.canTranscribe(1) else { return 0 }
        var lo = 1.0, hi = limit
        for _ in 0..<16 where hi - lo > 0.5 {
            let mid = (lo + hi) / 2
            if deps.canTranscribe(mid) { lo = mid } else { hi = mid }
        }
        return lo
    }

    /// Returns false when the pipeline must stop (failed, canceled, blocked, suspended).
    private func transcribe(recording: Recording, urls: [URL], language: LanguageChoice,
                            engine: any ASREngine, plan: TranscribePlan) async -> Bool {
        let id = recording.id
        let store = deps.store
        var job = plan.job
        // A new revision is written only when the first batch commits (`began`), so everything that stops the
        // run before that (gate, missing model, cancel, failure) leaves the current transcript as it was.
        var began = !plan.isNew
        let hadTranscript = recording.currentRevisionID != nil
        let knownTotal = job.total ?? (recording.duration > 0 ? recording.duration : nil)
        let remaining = max(0, (knownTotal ?? 0) - plan.startAt)

        // Entitlement gate: before any compute. A job may start while any free seconds remain; it then
        // processes only up to the allowance (spec §9).
        let unknownTotalCap: TimeInterval = 24 * 3600
        let allowed = allowedSeconds(limit: knownTotal == nil ? unknownTotalCap : remaining)
        let limited = allowed < (knownTotal == nil ? unknownTotalCap : remaining)
        if remaining > 0 || knownTotal == nil, allowed < 1 {
            await blockedByEntitlement(id, job: began ? job : nil)
            return false
        }
        let cutoff: TimeInterval? = limited ? plan.startAt + allowed : nil

        try? await store.setStatus(id, .transcribing, errorCode: nil)
        job.state = .running
        job.attempts += 1
        job.errorCode = nil
        if began { try? await journal.save(job) }
        deps.state.items[id] = .init(recordingID: id, stage: .transcribe, progress: job.progress ?? 0,
                                     partialText: began ? await tailText(plan.key.revisionID) : "",
                                     isPausedForThermal: false, errorCode: nil)

        var nextIndex = plan.nextIndex
        var pending: [TranscriptSegment] = []
        var languages = Set(recording.detectedLanguages)
        let floor = plan.startAt
        var charged = plan.startAt
        var hitLimit = false

        func commit() async throws {
            if !began {
                try await journal.begin(plan, job: job)
                began = true
            }
            try await journal.commit(pending, job: job)
        }
        /// Usage is recorded per committed chunk, so a crash or failure only charges what was kept.
        func charge() {
            let delta = job.checkpoint - charged
            if delta > 0 { deps.recordTranscribed(delta); charged = job.checkpoint }
        }

        do {
            try await engine.prepare()
            let input = ASRInput(audioURLs: urls, startAt: plan.startAt)
            let options = ASROptions(language: language, chunkSeconds: deps.chunkSeconds)
            for try await event in engine.transcribe(input, options: options) {
                switch event {
                case let .segment(start, end, text, lang, confidence):
                    let clean = SeamDeduplicator.normalize(text)
                    guard !clean.isEmpty, end > floor + 0.01 else { continue }
                    pending.append(TranscriptSegment(recordingID: id, revisionID: plan.key.revisionID, key: "s\(nextIndex)",
                                                     start: max(start, floor), end: end, rawText: clean,
                                                     language: lang, confidence: confidence))
                    nextIndex += 1
                case let .progress(processed, totalSeconds):
                    if let totalSeconds, totalSeconds > 0 { job.total = totalSeconds }
                    job.checkpoint = max(job.checkpoint, processed)
                    if let cutoff, job.checkpoint > cutoff {
                        pending.removeAll { $0.start >= cutoff }
                        job.checkpoint = cutoff
                        hitLimit = true
                    }
                    if began || !pending.isEmpty || hitLimit {
                        try await commit()
                        charge()
                    }
                    let committed = pending
                    pending.removeAll()
                    updateProgress(id, job: job, appended: committed)
                case let .languageDetected(code):
                    languages.insert(code)
                }
                if hitLimit { break }
            }
            try Task.checkCancellation()
            if hitLimit {
                job.state = .paused
                job.errorCode = WhispererErrorCode.entitlementRequired.rawValue
                try await journal.save(job)
                await finishPartial(id, revisionID: plan.key.revisionID, engine: engine, languages: languages, job: job)
                await blockedByEntitlement(id, job: nil, keepPartial: true)
                return false
            }
            job.checkpoint = max(job.checkpoint, job.total ?? job.checkpoint)
            job.state = .done
            try await commit()
            charge()
            pending.removeAll()
        } catch {
            let reason = stopReason
            if reason != nil || error is CancellationError || Task.isCancelled {
                if reason == .suspend {
                    job.state = .paused
                    if began { try? await journal.save(job) }
                    try? await store.setStatus(id, .queued, errorCode: nil)
                } else {
                    job.state = .canceled
                    if began { try? await journal.save(job) }
                    deps.state.items[id] = nil
                    try? await store.setStatus(id, !began && hadTranscript ? .ready : .canceled, errorCode: nil)
                }
                return false
            }
            let code = Self.sanitize(error)
            await fail(id, code, job: began ? job : nil)
            return false
        }

        await finishPartial(id, revisionID: plan.key.revisionID, engine: engine, languages: languages, job: job)
        return true
    }

    /// Points the recording at the revision that was written and stamps model, languages and duration.
    private func finishPartial(_ id: UUID, revisionID: UUID, engine: any ASREngine, languages: Set<String>, job: ProcessingJob) async {
        if var rec = try? await deps.store.recording(id) {
            rec.modelID = engine.id
            rec.currentRevisionID = revisionID
            rec.detectedLanguages = Array(languages).sorted()
            if rec.duration <= 0, let total = job.total { rec.duration = total }
            rec.updatedAt = Date()
            try? await deps.store.upsert(rec)
        }
    }

    /// The free allowance is used up: back to `finalized` with `entitlementRequired`. Whatever was already
    /// committed stays readable.
    private func blockedByEntitlement(_ id: UUID, job: ProcessingJob?, keepPartial: Bool = false) async {
        if var job {
            job.state = .paused
            job.errorCode = WhispererErrorCode.entitlementRequired.rawValue
            try? await journal.save(job)
        }
        if deps.state.items[id] == nil {
            deps.state.items[id] = .init(recordingID: id, stage: .transcribe, progress: nil, partialText: "",
                                         isPausedForThermal: false, errorCode: .entitlementRequired)
        } else {
            deps.state.items[id]?.errorCode = .entitlementRequired
        }
        try? await deps.store.setStatus(id, .finalized, errorCode: WhispererErrorCode.entitlementRequired.rawValue)
        Logger.info("Transcription blocked by entitlement gate", subsystem: .transcription)
    }

    private func enrich(recording: Recording, key: JobKey) async -> WhispererErrorCode? {
        guard recording.kind != .dictation, let intelligence = deps.intelligence else { return nil }
        guard var job = try? await journal.stageJob(.enrich, key: key) else { return .notesUnavailable }
        if job.state == .done { return nil }
        try? await deps.store.setStatus(recording.id, .enriching, errorCode: nil)
        deps.state.items[recording.id]?.stage = .enrich
        deps.state.items[recording.id]?.progress = nil
        job.state = .running
        job.attempts += 1
        try? await journal.save(job)
        do {
            let artifact = try await intelligence.analyze(recordingID: recording.id, template: recording.template)
            try await deps.store.saveArtifact(artifact)
            job.state = .done
            job.errorCode = nil
            try? await journal.save(job)
            return nil
        } catch {
            Logger.warning("Notes unavailable for recording (transcript kept)", subsystem: .transcription)
            job.state = .failed
            job.errorCode = WhispererErrorCode.notesUnavailable.rawValue
            try? await journal.save(job)
            return .notesUnavailable
        }
    }

    // MARK: - Helpers

    private func fail(_ id: UUID, _ code: WhispererErrorCode, job: ProcessingJob?) async {
        if var job {
            job.state = .failed
            job.errorCode = code.rawValue
            try? await journal.save(job)
        }
        if deps.state.items[id] == nil {
            deps.state.items[id] = .init(recordingID: id, stage: .transcribe, progress: nil, partialText: "",
                                         isPausedForThermal: false, errorCode: code)
        } else {
            deps.state.items[id]?.errorCode = code
            deps.state.items[id]?.isPausedForThermal = false
        }
        try? await deps.store.setStatus(id, .failed, errorCode: code.rawValue)
        Logger.error("Processing failed: \(code.rawValue)", subsystem: .transcription)
    }

    private func markJobs(_ id: UUID, state: JobState) async {
        guard let jobs = try? await deps.store.jobs(recordingID: id) else { return }
        for var job in jobs where [.pending, .running, .paused].contains(job.state) {
            job.state = state
            try? await journal.save(job)
        }
    }

    private func updateProgress(_ id: UUID, job: ProcessingJob, appended: [TranscriptSegment]) {
        guard var item = deps.state.items[id] else { return }
        item.stage = .transcribe
        item.progress = job.progress
        if !appended.isEmpty {
            let added = appended.map(\.rawText).joined(separator: " ")
            let joined = item.partialText.isEmpty ? added : item.partialText + " " + added
            item.partialText = String(joined.suffix(400))
        }
        deps.state.items[id] = item
        background?.progress(id, fraction: job.progress)
    }

    private func tailText(_ revisionID: UUID) async -> String {
        guard let segs = try? await deps.store.segments(revisionID: revisionID), !segs.isEmpty else { return "" }
        return String(segs.suffix(40).map(\.rawText).joined(separator: " ").suffix(400))
    }

    static func sanitize(_ error: Error) -> WhispererErrorCode {
        if let code = error as? WhispererErrorCode { return code }
        if error is CancellationError { return .canceled }
        if let w = error as? WhisperError, case .modelCorrupted = w { return .modelChecksum }
        return .asrFailed
    }

    private func observeThermal() {
        guard thermalObserver == nil else { return }
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.thermalChanged() }
        }
    }

    private func thermalChanged() {
        let serious = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        setThermalPause(serious)
    }

    /// Also called by engines (via the composition root) when they actually pause.
    func setThermalPause(_ paused: Bool) {
        guard let id = currentID, deps.state.items[id] != nil else { return }
        deps.state.items[id]?.isPausedForThermal = paused
    }
}

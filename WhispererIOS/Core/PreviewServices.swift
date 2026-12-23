//
//  PreviewServices.swift
//  WhispererIOS
//
//  In-memory implementations of every service protocol, for SwiftUI previews,
//  UI tests (`-uiTestingPreviewServices`) and unit tests of views. They behave
//  plausibly (state transitions, fake progress) but touch no microphone, model,
//  network or StoreKit.
//

import Foundation

extension AppServices {
    /// Seeded with the sample meeting.
    static func preview(seed: Bool = true) -> AppServices {
        let store = InMemoryLibraryStore()
        if seed { store.seedSample() }
        let capture = CaptureState(), processing = ProcessingState()
        let models = ModelCatalogState(), entitlements = EntitlementState()
        models.entries = PreviewModelManager.defaultEntries
        let fakeCapture = PreviewCaptureService(state: capture, store: store)
        return AppServices(
            library: store, reconciler: PreviewReconciler(), capture: fakeCapture,
            importer: PreviewImportService(store: store),
            processing: PreviewProcessingService(state: processing, store: store),
            models: PreviewModelManager(state: models), intelligence: PreviewIntelligence(),
            rewrite: PreviewRewrite(), export: PreviewExport(),
            entitlements: PreviewEntitlements(state: entitlements), diagnostics: PreviewDiagnostics(),
            captureState: capture, processingState: processing, modelState: models,
            entitlementState: entitlements)
    }
}

// MARK: - Store

nonisolated final class InMemoryLibraryStore: LibraryStore, @unchecked Sendable {
    private let lock = NSLock()
    private var recs: [UUID: Recording] = [:]
    private var revs: [UUID: TranscriptRevision] = [:]
    private var segs: [UUID: [TranscriptSegment]] = [:]
    private var marks: [UUID: [Bookmark]] = [:]
    private var speakers: [UUID: [SpeakerLabel]] = [:]
    private var arts: [UUID: ArtifactRecord] = [:]
    private var rws: [UUID: [RewriteVersion]] = [:]
    private var jobsByID: [UUID: ProcessingJob] = [:]
    private var installs: [String: ModelInstall] = [:]
    private var continuations: [UUID: AsyncStream<LibraryChange>.Continuation] = [:]

    private func sync<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    private func emit(_ c: LibraryChange) { let conts = sync { Array(continuations.values) }; conts.forEach { $0.yield(c) } }

    func seedSample() {
        sync {
            recs[SampleContent.recordingID] = SampleContent.recording
            revs[SampleContent.revisionID] = SampleContent.revision
            segs[SampleContent.revisionID] = SampleContent.segments
            arts[SampleContent.recordingID] = SampleContent.artifact
            let dict = Recording(kind: .dictation, title: "Follow-up note", duration: 14, status: .ready)
            recs[dict.id] = dict
        }
    }

    func recordings(filter: LibraryFilter, limit: Int?) async throws -> [Recording] {
        sync {
            let all = recs.values.filter { filter.kind == nil || $0.kind == filter.kind }.sorted { $0.createdAt > $1.createdAt }
            return limit.map { Array(all.prefix($0)) } ?? all
        }
    }
    func recording(_ id: UUID) async throws -> Recording? { sync { recs[id] } }
    func upsert(_ r: Recording) async throws { sync { recs[r.id] = r }; emit(.recording(r.id)) }
    func setStatus(_ id: UUID, _ s: RecordingStatus, errorCode: String?) async throws {
        sync { recs[id]?.status = s; recs[id]?.errorCode = errorCode; recs[id]?.updatedAt = Date() }; emit(.recording(id))
    }
    func setTitle(_ id: UUID, _ t: String) async throws { sync { recs[id]?.title = t }; emit(.recording(id)) }
    func setFavorite(_ id: UUID, _ f: Bool) async throws { sync { recs[id]?.isFavorite = f }; emit(.recording(id)) }
    func setTemplate(_ id: UUID, _ t: MeetingTemplate) async throws { sync { recs[id]?.template = t }; emit(.recording(id)) }
    func setLanguage(_ id: UUID, _ l: LanguageChoice) async throws { sync { recs[id]?.language = l }; emit(.recording(id)) }
    func delete(_ id: UUID) async throws { sync { recs[id] = nil; arts[id] = nil }; emit(.deleted(id)) }
    func findByContentHash(_ h: String) async throws -> Recording? { sync { recs.values.first { $0.contentHash == h } } }
    func createRevision(_ r: TranscriptRevision, segments: [TranscriptSegment]) async throws {
        sync { revs[r.id] = r; segs[r.id] = segments; recs[r.recordingID]?.currentRevisionID = r.id }; emit(.recording(r.recordingID))
    }
    func appendSegments(_ s: [TranscriptSegment]) async throws {
        guard let first = s.first else { return }
        sync { segs[first.revisionID, default: []].append(contentsOf: s) }; emit(.recording(first.recordingID))
    }
    func revision(_ id: UUID) async throws -> TranscriptRevision? { sync { revs[id] } }
    func segments(revisionID: UUID) async throws -> [TranscriptSegment] { sync { segs[revisionID] ?? [] } }
    func updateSegmentText(_ id: UUID, editedText: String?) async throws {
        var rid: UUID?
        sync {
            for (k, list) in segs { if let i = list.firstIndex(where: { $0.id == id }) {
                segs[k]![i].editedText = editedText; revs[k]?.hasUserEdits = true; rid = list[i].recordingID } }
        }
        if let rid { emit(.recording(rid)) }
    }
    func replaceSegments(revisionID: UUID, with s: [TranscriptSegment]) async throws {
        sync { segs[revisionID] = s; revs[revisionID]?.hasUserEdits = true }
        if let r = s.first?.recordingID { emit(.recording(r)) }
    }
    func bookmarks(recordingID: UUID) async throws -> [Bookmark] { sync { marks[recordingID] ?? [] } }
    func addBookmark(_ b: Bookmark) async throws { sync { marks[b.recordingID, default: []].append(b) }; emit(.recording(b.recordingID)) }
    func speakerLabels(recordingID: UUID) async throws -> [SpeakerLabel] { sync { speakers[recordingID] ?? [] } }
    func setSpeakerLabel(_ l: SpeakerLabel) async throws {
        sync { speakers[l.recordingID, default: []].removeAll { $0.speakerID == l.speakerID }; speakers[l.recordingID]!.append(l) }
        emit(.recording(l.recordingID))
    }
    func latestArtifact(recordingID: UUID) async throws -> ArtifactRecord? { sync { arts[recordingID] } }
    func saveArtifact(_ a: ArtifactRecord) async throws { sync { arts[a.recordingID] = a }; emit(.recording(a.recordingID)) }
    func rewrites(recordingID: UUID) async throws -> [RewriteVersion] { sync { rws[recordingID] ?? [] } }
    func saveRewrite(_ v: RewriteVersion) async throws { sync { rws[v.recordingID, default: []].append(v) }; emit(.recording(v.recordingID)) }
    func jobs(recordingID: UUID) async throws -> [ProcessingJob] { sync { jobsByID.values.filter { $0.recordingID == recordingID } } }
    func pendingJobs() async throws -> [ProcessingJob] { sync { jobsByID.values.filter { [.pending, .running, .paused].contains($0.state) } } }
    func upsertJob(_ j: ProcessingJob) async throws { sync { jobsByID[j.id] = j } }
    func modelInstalls() async throws -> [ModelInstall] { sync { Array(installs.values) } }
    func upsertModelInstall(_ m: ModelInstall) async throws { sync { installs[m.id] = m } }
    func search(_ q: String, filter: LibraryFilter) async throws -> [SearchHit] {
        let needle = q.lowercased()
        return sync {
            var hits: [SearchHit] = []
            for r in recs.values where filter.kind == nil || r.kind == filter.kind {
                if r.title.lowercased().contains(needle) { hits.append(SearchHit(recordingID: r.id, segmentKey: nil, snippet: r.title, time: nil)) }
                if let rid = r.currentRevisionID {
                    for s in segs[rid] ?? [] where s.text.lowercased().contains(needle) {
                        hits.append(SearchHit(recordingID: r.id, segmentKey: s.key, snippet: s.text, time: s.start))
                    }
                }
            }
            return hits
        }
    }
    func searchSegments(_ q: String, recordingID: UUID, limit: Int) async throws -> [TranscriptSegment] {
        let words = q.lowercased().split(separator: " ").map(String.init).filter { $0.count > 2 }
        return sync {
            guard let rid = recs[recordingID]?.currentRevisionID else { return [] }
            return Array((segs[rid] ?? []).filter { s in words.contains { s.text.lowercased().contains($0) } }.prefix(limit))
        }
    }
    func storageUsage() async throws -> StorageUsage { StorageUsage(audioBytes: 42_000_000, transcriptBytes: 120_000, modelBytes: 0, exportBytes: 0) }
    func deleteAllUserData() async throws { sync { recs = [:]; revs = [:]; segs = [:]; arts = [:]; rws = [:] }; emit(.all) }
    func changes() -> AsyncStream<LibraryChange> {
        AsyncStream { cont in
            let id = UUID()
            sync { continuations[id] = cont }
            cont.onTermination = { [weak self] _ in self?.sync { self?.continuations[id] = nil } }
        }
    }
}

nonisolated struct PreviewReconciler: LaunchReconciler {
    func reconcile() async -> ReconcileReport { ReconcileReport() }
}

// MARK: - Capture

@MainActor final class PreviewCaptureService: CaptureService {
    private let state: CaptureState
    private let store: InMemoryLibraryStore
    private var ticker: Task<Void, Never>?
    init(state: CaptureState, store: InMemoryLibraryStore) { self.state = state; self.store = store }

    func start(_ request: CaptureRequest) async throws -> UUID {
        let rec = Recording(kind: request.kind, title: request.title.isEmpty ? "New meeting" : request.title, status: .recording)
        try await store.upsert(rec)
        state.recordingID = rec.id; state.kind = request.kind; state.title = rec.title
        state.phase = .recording; state.elapsed = 0; state.levels = []
        state.isLivePreviewAvailable = request.livePreview
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.state.phase == .recording else { continue }
                self.state.elapsed += 0.1
                self.state.levels.append(Float.random(in: 0.05...0.8)); if self.state.levels.count > 120 { self.state.levels.removeFirst() }
            }
        }
        return rec.id
    }
    func pause() async { state.phase = .paused(reason: .user) }
    func resume() async throws { state.phase = .recording }
    func stop() async throws -> UUID {
        ticker?.cancel(); state.phase = .idle
        let id = state.recordingID ?? UUID()
        try await store.setStatus(id, .finalized, errorCode: nil)
        return id
    }
    func discard() async { ticker?.cancel(); if let id = state.recordingID { try? await store.delete(id) }; state.phase = .idle }
    func addBookmark(note: String?) async {
        guard let id = state.recordingID else { return }
        try? await store.addBookmark(Bookmark(id: UUID(), recordingID: id, time: state.elapsed, note: note, createdAt: Date()))
    }
}

nonisolated struct PreviewImportService: ImportService {
    let store: InMemoryLibraryStore
    func importFiles(_ urls: [URL], language: LanguageChoice, allowDuplicate: Bool) async -> [ImportOutcome] {
        var out: [ImportOutcome] = []
        for url in urls {
            let rec = Recording(kind: .imported, title: url.deletingPathExtension().lastPathComponent, status: .queued, sourceFileName: url.lastPathComponent)
            try? await store.upsert(rec); out.append(.imported(rec.id, fileName: url.lastPathComponent))
        }
        return out
    }
    func drainShareInbox() async -> [ImportOutcome] { [] }
}

// MARK: - Processing & models

@MainActor final class PreviewProcessingService: ProcessingService {
    private let state: ProcessingState
    private let store: InMemoryLibraryStore
    init(state: ProcessingState, store: InMemoryLibraryStore) { self.state = state; self.store = store }
    func enqueue(_ id: UUID) async {
        state.items[id] = .init(recordingID: id, stage: .transcribe, progress: 0, partialText: "", isPausedForThermal: false, errorCode: nil)
        try? await store.setStatus(id, .transcribing, errorCode: nil)
        for step in 1...10 {
            try? await Task.sleep(for: .milliseconds(150))
            state.items[id]?.progress = Double(step) / 10
            state.items[id]?.partialText += "Sample words \(step). "
        }
        state.items[id]?.stage = .enrich
        try? await store.setStatus(id, .ready, errorCode: nil)
        state.items[id] = nil
    }
    func cancel(_ id: UUID) async { state.items[id] = nil; try? await store.setStatus(id, .canceled, errorCode: nil) }
    func retry(_ id: UUID) async { await enqueue(id) }
    func reprocess(_ id: UUID, language: LanguageChoice) async { await enqueue(id) }
    func resumePending() async {}
}

@MainActor final class PreviewModelManager: ModelManaging {
    static let defaultEntries: [ModelCatalogState.Entry] = [
        .init(id: "apple-speech", displayName: String(localized: "Apple on-device speech"), summary: String(localized: "Built into iOS. No download. Fast, good for most languages."),
              sizeBytes: 0, languages: String(localized: "Depends on iOS"), license: "Apple", version: "system", runtime: "apple-speech",
              state: .installed, progress: 1, isActive: true, isSystem: true, isSupportedOnThisDevice: true),
        .init(id: "whisper-v3-q5", displayName: "Whisperer V3", summary: String(localized: "Highest accuracy, 99 languages including Hebrew and Russian."),
              sizeBytes: 574_041_195, languages: String(localized: "99 languages"), license: "MIT", version: "large-v3-turbo-q5_0", runtime: "whisper.cpp-metal",
              state: .notInstalled, progress: 0, isActive: false, isSystem: false, isSupportedOnThisDevice: true),
    ]
    private let state: ModelCatalogState
    init(state: ModelCatalogState) { self.state = state }
    func refresh() async {}
    func download(_ id: String) async {
        guard let i = state.entries.firstIndex(where: { $0.id == id }) else { return }
        state.entries[i].state = .downloading
        for p in 1...10 { try? await Task.sleep(for: .milliseconds(100)); state.entries[i].progress = Double(p) / 10 }
        state.entries[i].state = .installed
    }
    func cancelDownload(_ id: String) {
        if let i = state.entries.firstIndex(where: { $0.id == id }) { state.entries[i].state = .notInstalled; state.entries[i].progress = 0 }
    }
    func delete(_ id: String) async throws { cancelDownload(id) }
    func activate(_ id: String) async {
        for i in state.entries.indices { state.entries[i].isActive = state.entries[i].id == id }
        state.activeASRModelID = id
    }
}

// MARK: - Intelligence, rewrite, export

nonisolated struct PreviewIntelligence: MeetingIntelligence {
    func analyze(recordingID: UUID, template: MeetingTemplate) async throws -> ArtifactRecord { SampleContent.artifact }
    func ask(_ q: String, recordingID: UUID) async throws -> GroundedAnswer {
        GroundedAnswer(text: "The team decided to use the shared inference core, gated by device benchmarks.", sourceIDs: ["s5"], isSupported: true)
    }
    func isModelAvailable(language: String?) async -> Bool { false }
}

nonisolated struct PreviewRewrite: RewriteService {
    func clean(_ text: String, language: String?) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    func rewrite(_ text: String, style: RewriteStyle, instruction: String?, language: String?) async throws -> String {
        "[\(style.title)] " + text
    }
    func isAvailable() async -> Bool { true }
}

nonisolated struct PreviewExport: ExportService {
    func export(recordingID: UUID, format: ExportFormat, options: ExportOptions) async throws -> URL {
        let url = FileLocations.exportsDirectory.appendingPathComponent("Sample.\(format.fileExtension)")
        try "Sample export".write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    func cleanUp(_ url: URL) { try? FileManager.default.removeItem(at: url) }
}

// MARK: - Store & diagnostics

@MainActor final class PreviewEntitlements: EntitlementService {
    private let state: EntitlementState
    init(state: EntitlementState) {
        self.state = state
        state.products = [
            .init(id: "com.ivy.whisperer.pro", displayName: "Whisperer Pro", displayPrice: "$14.99",
                  detail: String(localized: "One-time purchase. Unlocks iPhone, iPad and Mac."), isSubscription: false, introOffer: nil),
        ]
    }
    func start() async {}
    func purchase(_ id: String) async { state.purchaseStatus = .purchasing; try? await Task.sleep(for: .milliseconds(300)); state.isPro = true; state.purchaseStatus = .succeeded }
    func restore() async {}
    func canTranscribe(seconds: TimeInterval) -> Bool { state.isPro || state.freeSecondsRemaining >= seconds }
    func recordTranscribed(seconds: TimeInterval) { if !state.isPro { state.freeSecondsRemaining = max(0, state.freeSecondsRemaining - seconds) } }
}

nonisolated struct PreviewDiagnostics: DiagnosticsService {
    func supportBundle() async -> String { "app=1.0 (preview)\ndevice=iPhone\nmodels=apple-speech\nerrors=none" }
}

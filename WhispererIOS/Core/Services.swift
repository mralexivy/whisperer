//
//  Services.swift
//  WhispererIOS
//
//  Contracts between layers. Each protocol has exactly one owner folder that
//  implements it (named in the doc comment). The UI talks only to these protocols
//  and to the observable state objects in AppState.swift, so features can be
//  built and previewed against `AppServices.preview()` before the engines exist.
//

import Foundation

// MARK: - Persistence  (owner: Persistence/)

nonisolated enum LibraryChange: Sendable, Equatable {
    case recording(UUID)
    case deleted(UUID)
    case all
}

/// Durable store: SQLite (WAL, FTS5) + files. All writes are transactional; status
/// transitions are atomic (spec §7). Implementations are actors.
nonisolated protocol LibraryStore: Sendable {
    // Recordings
    func recordings(filter: LibraryFilter, limit: Int?) async throws -> [Recording]
    func recording(_ id: UUID) async throws -> Recording?
    func upsert(_ recording: Recording) async throws
    func setStatus(_ id: UUID, _ status: RecordingStatus, errorCode: String?) async throws
    /// Narrow field updates. UI code must use these instead of `upsert`ing a whole `Recording`
    /// read earlier: a stale copy would overwrite `status`, `modelID` and `duration` that a
    /// running job changed in the meantime.
    func setTitle(_ id: UUID, _ title: String) async throws
    func setFavorite(_ id: UUID, _ isFavorite: Bool) async throws
    func setTemplate(_ id: UUID, _ template: MeetingTemplate) async throws
    func setLanguage(_ id: UUID, _ language: LanguageChoice) async throws
    /// Permanent delete: rows, FTS entries, audio files, exports. Retries via tombstones.
    func delete(_ id: UUID) async throws
    func findByContentHash(_ hash: String) async throws -> Recording?

    // Transcript
    func createRevision(_ revision: TranscriptRevision, segments: [TranscriptSegment]) async throws
    /// Appends segments to an in-progress revision (checkpointed transcription).
    func appendSegments(_ segments: [TranscriptSegment]) async throws
    func revision(_ id: UUID) async throws -> TranscriptRevision?
    func segments(revisionID: UUID) async throws -> [TranscriptSegment]
    func updateSegmentText(_ segmentID: UUID, editedText: String?) async throws
    /// Replaces the segment list of a revision (merge/split); keeps keys stable where possible.
    func replaceSegments(revisionID: UUID, with segments: [TranscriptSegment]) async throws

    // Bookmarks & speakers
    func bookmarks(recordingID: UUID) async throws -> [Bookmark]
    func addBookmark(_ bookmark: Bookmark) async throws
    func speakerLabels(recordingID: UUID) async throws -> [SpeakerLabel]
    func setSpeakerLabel(_ label: SpeakerLabel) async throws

    // Artifacts & rewrites
    func latestArtifact(recordingID: UUID) async throws -> ArtifactRecord?
    func saveArtifact(_ record: ArtifactRecord) async throws
    func rewrites(recordingID: UUID) async throws -> [RewriteVersion]
    func saveRewrite(_ version: RewriteVersion) async throws

    // Jobs
    func jobs(recordingID: UUID) async throws -> [ProcessingJob]
    func pendingJobs() async throws -> [ProcessingJob]
    func upsertJob(_ job: ProcessingJob) async throws

    // Models
    func modelInstalls() async throws -> [ModelInstall]
    func upsertModelInstall(_ install: ModelInstall) async throws

    // Search (FTS5 over title, transcript, summary, actions; he/ru normalized)
    func search(_ query: String, filter: LibraryFilter) async throws -> [SearchHit]
    /// Retrieval for Ask Meeting: best-matching segment keys within one recording.
    func searchSegments(_ query: String, recordingID: UUID, limit: Int) async throws -> [TranscriptSegment]

    // Storage accounting (spec S15)
    func storageUsage() async throws -> StorageUsage
    /// Deletes every recording, artifact, export and index. Models are kept.
    func deleteAllUserData() async throws

    /// Fires after every committed write.
    func changes() -> AsyncStream<LibraryChange>
}

nonisolated struct StorageUsage: Sendable, Equatable {
    var audioBytes: Int64
    var transcriptBytes: Int64
    var modelBytes: Int64
    var exportBytes: Int64
}

/// Launch-time repair (spec §7): orphan audio → interrupted recordings, half-done
/// job stages roll back to their checkpoint, tombstones retried.  (owner: Persistence/)
nonisolated protocol LaunchReconciler: Sendable {
    func reconcile() async -> ReconcileReport
}

nonisolated struct ReconcileReport: Sendable, Equatable {
    var recoveredRecordings: [UUID] = []
    var requeuedJobs: Int = 0
    var removedOrphans: Int = 0
}

// MARK: - Capture  (owner: Capture/)

nonisolated struct CaptureRequest: Sendable {
    var kind: RecordingKind          // .meeting or .dictation
    var title: String
    var language: LanguageChoice
    var template: MeetingTemplate
    var quality: RecordingQuality
    /// Live provisional transcript via SpeechAnalyzer while recording.
    var livePreview: Bool
}

/// One microphone session per device; dictation and meetings share it (spec §3).
/// Publishes progress into `AppState.capture`. Implementation is @MainActor.
@MainActor protocol CaptureService: AnyObject {
    /// Requests mic permission if needed (only when the user initiated recording).
    func start(_ request: CaptureRequest) async throws -> UUID
    func pause() async
    func resume() async throws
    /// Finalizes audio (closes the current part) and marks the recording `.finalized`.
    func stop() async throws -> UUID
    /// Destructive: deletes the audio. UI must confirm first.
    func discard() async
    func addBookmark(note: String?) async
}

/// Imports external audio/video (spec S07).  (owner: Capture/)
nonisolated protocol ImportService: Sendable {
    /// Copies security-scoped files into managed storage, extracts audio, dedups by hash.
    /// `allowDuplicate` re-imports a file whose hash already exists.
    func importFiles(_ urls: [URL], language: LanguageChoice, allowDuplicate: Bool) async -> [ImportOutcome]
    /// Drains the share-extension inbox in the App Group container.
    func drainShareInbox() async -> [ImportOutcome]
}

nonisolated enum ImportOutcome: Sendable, Equatable {
    case imported(UUID, fileName: String)
    case duplicate(existing: UUID, fileName: String)
    case failed(fileName: String, WhispererErrorCode)
}

// MARK: - Processing  (owner: Processing/)

/// spec §5. Interface for each speech backend; implementations wrap the shared bridges.
nonisolated protocol ASREngine: Sendable {
    var id: String { get }
    func prepare() async throws
    func transcribe(_ input: ASRInput, options: ASROptions) -> AsyncThrowingStream<ASREvent, Error>
    func unload() async
}

nonisolated struct ASRInput: Sendable {
    /// 16 kHz mono float PCM file (CAF) or any AVAudioFile-readable file.
    var audioURLs: [URL]
    /// Resume point (spec: checkpoints).
    var startAt: TimeInterval
}

nonisolated struct ASROptions: Sendable {
    var language: LanguageChoice
    var chunkSeconds: Double = 30
}

nonisolated enum ASREvent: Sendable {
    case segment(start: TimeInterval, end: TimeInterval, text: String, language: String?, confidence: Float?)
    case progress(processedSeconds: TimeInterval, totalSeconds: TimeInterval?)
    case languageDetected(String)
}

/// Owns the job journal and scheduling. Publishes into `AppState.processing`.
@MainActor protocol ProcessingService: AnyObject {
    func enqueue(_ recordingID: UUID) async
    func cancel(_ recordingID: UUID) async
    func retry(_ recordingID: UUID) async
    /// Re-transcribe with a manual language override (new revision).
    func reprocess(_ recordingID: UUID, language: LanguageChoice) async
    /// Called at launch and on foreground: resume queued work.
    func resumePending() async
}

/// Model catalog and downloads (spec S15). Never downloads without an explicit call
/// from a button that names the size (Guideline 4.2.3(ii)).  (owner: Processing/)
@MainActor protocol ModelManaging: AnyObject {
    func refresh() async
    func download(_ modelID: String) async
    func cancelDownload(_ modelID: String)
    func delete(_ modelID: String) async throws
    func activate(_ modelID: String) async
}

// MARK: - Intelligence  (owner: Intelligence/)

nonisolated struct GroundedAnswer: Sendable, Equatable {
    var text: String
    /// Empty + `isSupported == false` means "the transcript does not say".
    var sourceIDs: [SegmentKey]
    var isSupported: Bool
}

nonisolated protocol MeetingIntelligence: Sendable {
    /// Chunk → extract → merge → validate → summarize (spec §6). Preserves user edits.
    func analyze(recordingID: UUID, template: MeetingTemplate) async throws -> ArtifactRecord
    func ask(_ question: String, recordingID: UUID) async throws -> GroundedAnswer
    /// True when on-device Apple Intelligence can run for this language.
    func isModelAvailable(language: String?) async -> Bool
}

nonisolated protocol RewriteService: Sendable {
    /// Deterministic cleanup (fillers, spacing, capitalization). Always available.
    func clean(_ text: String, language: String?) -> String
    /// Model rewrite. Throws `.notesUnavailable` when no local model — never uploads.
    func rewrite(_ text: String, style: RewriteStyle, instruction: String?, language: String?) async throws -> String
    func isAvailable() async -> Bool
}

// MARK: - Export  (owner: Intelligence/Export)

nonisolated enum ExportFormat: String, Sendable, CaseIterable, Identifiable {
    case plainText, markdown, pdf, srt, vtt, json, audio
    var id: String { rawValue }
    var title: String {
        switch self {
        case .plainText: String(localized: "Plain text")
        case .markdown: "Markdown"
        case .pdf: "PDF"
        case .srt: String(localized: "SRT subtitles")
        case .vtt: "WebVTT"
        case .json: "JSON"
        case .audio: String(localized: "Original audio")
        }
    }
    var fileExtension: String {
        switch self {
        case .plainText: "txt"
        case .markdown: "md"
        case .pdf: "pdf"
        case .srt: "srt"
        case .vtt: "vtt"
        case .json: "json"
        case .audio: "m4a"
        }
    }
}

nonisolated struct ExportOptions: Sendable, Equatable {
    var includeTimestamps = true
    var includeSpeakers = true
    var includeSummary = true
    var includeActions = true
    var includeSourceReferences = false
}

nonisolated protocol ExportService: Sendable {
    /// Writes a temp file (removed by `cleanUp`) and returns its URL. Local only.
    func export(recordingID: UUID, format: ExportFormat, options: ExportOptions) async throws -> URL
    func cleanUp(_ url: URL)
}

// MARK: - Store  (owner: Store/)

@MainActor protocol EntitlementService: AnyObject {
    func start() async
    func purchase(_ productID: String) async
    func restore() async
    /// Free tier gate, checked before compute (spec §9). Records usage when allowed.
    func canTranscribe(seconds: TimeInterval) -> Bool
    func recordTranscribed(seconds: TimeInterval)
}

// MARK: - Diagnostics  (owner: Store/ — small, lives with settings plumbing)

nonisolated protocol DiagnosticsService: Sendable {
    /// Sanitized: app version, device class, model versions, stage timings, error codes.
    /// Never transcript or audio. Returned text is shown to the user before sharing.
    func supportBundle() async -> String
}

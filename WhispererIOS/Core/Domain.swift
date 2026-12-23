//
//  Domain.swift
//  WhispererIOS
//
//  Canonical domain types shared by every iOS layer (spec §7). Value types only,
//  nonisolated + Sendable because the project default isolation is MainActor and
//  these cross into actors (capture, jobs, persistence).
//
//  Backend-specific tokens never appear here: engines map their output into
//  `TranscriptSegment` before anything is stored.
//

import Foundation

// MARK: - Recording

nonisolated enum RecordingKind: String, Codable, Sendable, CaseIterable {
    case meeting, dictation, imported
}

/// Lifecycle (spec §7). `interrupted`, `paused`, `failed` and `canceled` are recoverable.
nonisolated enum RecordingStatus: String, Codable, Sendable, CaseIterable {
    case created, recording, paused, interrupted, finalized, queued
    case transcribing, enriching, ready, failed, canceled

    var isTerminalSuccess: Bool { self == .ready }
    var isProcessing: Bool { [.queued, .transcribing, .enriching].contains(self) }
    var isRecoverable: Bool { [.interrupted, .paused, .failed, .canceled].contains(self) }
}

nonisolated enum MeetingTemplate: String, Codable, Sendable, CaseIterable, Identifiable {
    case general, oneOnOne, engineering, interview, lecture
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .oneOnOne: "1:1"
        case .engineering: String(localized: "Engineering")
        case .interview: String(localized: "Interview")
        case .lecture: String(localized: "Lecture")
        }
    }
}

nonisolated enum RecordingQuality: String, Codable, Sendable, CaseIterable {
    /// 16 kHz mono PCM in CAF parts (~115 MB/hour). Crash-tolerant; compacted after finalize.
    case standard
    /// Native hardware rate mono PCM (~330 MB/hour at 48 kHz).
    case high
}

/// One "Auto" plus BCP-47-ish codes the engines understand ("en", "he", "ru", …).
nonisolated struct LanguageChoice: RawRepresentable, Codable, Sendable, Hashable {
    var rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }
    static let auto = LanguageChoice(rawValue: "auto")
    var isAuto: Bool { rawValue == "auto" }
}

nonisolated struct Recording: Codable, Sendable, Identifiable, Hashable {
    var id: UUID
    var kind: RecordingKind
    var title: String
    var createdAt: Date
    var duration: TimeInterval
    var status: RecordingStatus
    var language: LanguageChoice
    /// Languages actually detected in the transcript, e.g. ["en", "he"].
    var detectedLanguages: [String]
    var template: MeetingTemplate
    var quality: RecordingQuality
    /// Audio part files, relative to `FileLocations.recordingsDirectory/<id>/`.
    var audioParts: [String]
    /// SHA-256 of the imported source (dedup), nil for recordings.
    var contentHash: String?
    var sourceFileName: String?
    var isFavorite: Bool
    /// Engine that produced the current transcript ("apple-speech", "whisper-v3", …).
    var modelID: String?
    var currentRevisionID: UUID?
    var errorCode: String?
    var updatedAt: Date

    init(id: UUID = UUID(), kind: RecordingKind, title: String, createdAt: Date = Date(),
         duration: TimeInterval = 0, status: RecordingStatus = .created,
         language: LanguageChoice = .auto, detectedLanguages: [String] = [],
         template: MeetingTemplate = .general, quality: RecordingQuality = .standard,
         audioParts: [String] = [], contentHash: String? = nil, sourceFileName: String? = nil,
         isFavorite: Bool = false, modelID: String? = nil, currentRevisionID: UUID? = nil,
         errorCode: String? = nil, updatedAt: Date = Date()) {
        self.id = id; self.kind = kind; self.title = title; self.createdAt = createdAt
        self.duration = duration; self.status = status; self.language = language
        self.detectedLanguages = detectedLanguages; self.template = template; self.quality = quality
        self.audioParts = audioParts; self.contentHash = contentHash; self.sourceFileName = sourceFileName
        self.isFavorite = isFavorite; self.modelID = modelID; self.currentRevisionID = currentRevisionID
        self.errorCode = errorCode; self.updatedAt = updatedAt
    }
}

// MARK: - Transcript

/// A stable, user-visible id like "s42", used as evidence `source_ids` (spec §6).
typealias SegmentKey = String

nonisolated struct TranscriptSegment: Codable, Sendable, Identifiable, Hashable {
    var id: UUID
    var recordingID: UUID
    var revisionID: UUID
    /// "s0", "s1", … in time order; stable within a revision.
    var key: SegmentKey
    var start: TimeInterval
    var end: TimeInterval
    /// Immutable ASR output.
    var rawText: String
    /// User edit; nil when unedited. Display text = editedText ?? rawText.
    var editedText: String?
    var language: String?
    /// nil when diarization is unavailable. Never invented.
    var speakerID: String?
    var confidence: Float?
    /// nil for a segment exactly as speech recognition produced it. Set by merge / split in the
    /// transcript editor: it keeps the untouched ASR segments this line was built from, and the
    /// keys it absorbed, so the original text, the source timestamps and evidence links survive
    /// any structural edit (spec S10). When set, `start`/`end` are the displayed span; the ASR
    /// timestamps are in `lineage.sources`.
    var lineage: SegmentLineage?

    var text: String { editedText ?? rawText }

    init(id: UUID = UUID(), recordingID: UUID, revisionID: UUID, key: SegmentKey,
         start: TimeInterval, end: TimeInterval, rawText: String, editedText: String? = nil,
         language: String? = nil, speakerID: String? = nil, confidence: Float? = nil,
         lineage: SegmentLineage? = nil) {
        self.id = id; self.recordingID = recordingID; self.revisionID = revisionID; self.key = key
        self.start = start; self.end = end; self.rawText = rawText; self.editedText = editedText
        self.language = language; self.speakerID = speakerID; self.confidence = confidence
        self.lineage = lineage
    }
}

/// One untouched speech-recognition segment, kept verbatim inside the line(s) built from it.
nonisolated struct SegmentSource: Codable, Sendable, Hashable {
    var id: UUID
    var key: SegmentKey
    var start: TimeInterval
    var end: TimeInterval
    var rawText: String
    var language: String?
    var speakerID: String?
    var confidence: Float?
}

/// Provenance of a merged or split transcript line (additive, spec S10).
nonisolated struct SegmentLineage: Codable, Sendable, Hashable {
    /// Keys that now resolve to this line: segments merged into it, in order.
    /// Evidence that cited one of them still finds this line.
    var aliases: [SegmentKey]
    /// The original ASR segments this line derives from, in time order. After a split both halves
    /// carry the same source, so the full original is recoverable from either.
    var sources: [SegmentSource]
}

nonisolated struct TranscriptRevision: Codable, Sendable, Identifiable, Hashable {
    var id: UUID
    var recordingID: UUID
    var parentID: UUID?
    var modelID: String
    var modelVersion: String
    var createdAt: Date
    /// True once the user edited text in this revision (artifacts built earlier become stale).
    var hasUserEdits: Bool
}

nonisolated struct Bookmark: Codable, Sendable, Identifiable, Hashable {
    var id: UUID
    var recordingID: UUID
    var time: TimeInterval
    var note: String?
    var createdAt: Date
}

/// Speaker display names, per recording. Renaming applies to every segment with that id.
nonisolated struct SpeakerLabel: Codable, Sendable, Hashable {
    var recordingID: UUID
    var speakerID: String
    var displayName: String
}

// MARK: - Meeting artifact (spec §6 JSON)

nonisolated struct EvidenceItem: Codable, Sendable, Identifiable, Hashable {
    var id: UUID = UUID()
    var text: String
    var sourceIDs: [SegmentKey]
}

nonisolated struct ActionItem: Codable, Sendable, Identifiable, Hashable {
    var id: UUID = UUID()
    var task: String
    /// nil = not stated in the source. Never fabricated.
    var owner: String?
    /// ISO-8601 date or the literal phrase from the transcript; nil when not stated.
    var dueDate: String?
    var sourceIDs: [SegmentKey]
    var isDone: Bool = false
    /// Set when the user changed this item; regeneration must keep it.
    var isUserEdited: Bool = false
}

nonisolated struct MeetingArtifact: Codable, Sendable, Hashable {
    var summary: String
    var topics: [EvidenceItem]
    var decisions: [EvidenceItem]
    var actions: [ActionItem]
    var openQuestions: [EvidenceItem]
    var highlights: [EvidenceItem]

    static let empty = MeetingArtifact(summary: "", topics: [], decisions: [], actions: [],
                                       openQuestions: [], highlights: [])
}

nonisolated enum ArtifactProvider: String, Codable, Sendable {
    /// Apple Foundation Models on device.
    case appleIntelligence
    /// Deterministic extractive notes; labeled "basic notes" in the UI.
    case extractive
}

nonisolated struct ArtifactRecord: Codable, Sendable, Identifiable, Hashable {
    var id: UUID
    var recordingID: UUID
    var revisionID: UUID
    var template: MeetingTemplate
    var artifact: MeetingArtifact
    var provider: ArtifactProvider
    var promptVersion: String
    var createdAt: Date
    var hasUserEdits: Bool
}

// MARK: - Dictation rewrite (spec S06)

nonisolated enum RewriteStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case clean, email, message, shorter, professional, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .clean: String(localized: "Clean")
        case .email: String(localized: "Email")
        case .message: String(localized: "Message")
        case .shorter: String(localized: "Shorter")
        case .professional: String(localized: "Professional")
        case .custom: String(localized: "Custom")
        }
    }
}

nonisolated struct RewriteVersion: Codable, Sendable, Identifiable, Hashable {
    var id: UUID
    var recordingID: UUID
    var style: RewriteStyle
    var customInstruction: String?
    var text: String
    var provider: ArtifactProvider
    var createdAt: Date
}

// MARK: - Jobs (spec §7)

nonisolated enum JobStage: String, Codable, Sendable, CaseIterable {
    case transcribe, clean, enrich
}

nonisolated enum JobState: String, Codable, Sendable {
    case pending, running, paused, done, failed, canceled
}

nonisolated struct ProcessingJob: Codable, Sendable, Identifiable, Hashable {
    var id: UUID
    var recordingID: UUID
    var stage: JobStage
    var state: JobState
    /// Idempotency key: recording / revision / model / config.
    var idempotencyKey: String
    /// Audio seconds fully committed for `.transcribe`; chunk index for `.enrich`.
    var checkpoint: Double
    /// Denominator for measured progress (audio seconds); nil when unknown.
    var total: Double?
    var attempts: Int
    var errorCode: String?
    var updatedAt: Date

    var progress: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, checkpoint / total)
    }
}

// MARK: - Models (spec S15)

nonisolated enum ModelInstallState: String, Codable, Sendable {
    case notInstalled, downloading, verifying, installed, failed
}

nonisolated struct ModelInstall: Codable, Sendable, Identifiable, Hashable {
    var id: String              // "whisper-v3-q5"
    var version: String
    var checksum: String
    var sizeBytes: Int64
    var runtime: String         // "whisper.cpp-metal", "apple-speech"
    var license: String
    var state: ModelInstallState
    var bytesDownloaded: Int64
    var isActive: Bool
}

// MARK: - Search

nonisolated enum LibraryFilter: String, Codable, Sendable, CaseIterable, Identifiable {
    case all, meetings, dictation, imports
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .meetings: String(localized: "Meetings")
        case .dictation: String(localized: "Dictation")
        case .imports: String(localized: "Imports")
        }
    }
    var kind: RecordingKind? {
        switch self {
        case .all: nil
        case .meetings: .meeting
        case .dictation: .dictation
        case .imports: .imported
        }
    }
}

nonisolated struct SearchHit: Sendable, Identifiable, Hashable {
    var id: String { "\(recordingID)-\(segmentKey ?? "title")" }
    var recordingID: UUID
    var segmentKey: SegmentKey?
    /// Snippet with the match; plain text.
    var snippet: String
    var time: TimeInterval?
}

// MARK: - Errors

/// Sanitized, content-free error codes (safe for diagnostics, spec S16).
nonisolated enum WhispererErrorCode: String, Codable, Sendable, Error {
    case microphoneDenied, audioSessionFailed, storageFull, writeFailed
    case importUnsupported, importProtected, importCorrupt, importDuplicate
    case modelMissing, modelChecksum, modelDownloadFailed
    case asrFailed, asrUnsupportedLanguage, thermalPaused, canceled
    case notesMalformed, notesUnavailable, entitlementRequired, databaseFailed
}

//
//  MeetingDetailModel.swift
//  WhispererIOS
//
//  Loads and mutates everything Meeting Detail shows. All writes go through
//  `LibraryStore`; the view re-queries on `services.libraryVersion`.
//

import Foundation
import Observation

@MainActor @Observable
final class MeetingDetailModel {
    enum Phase: Equatable { case loading, loaded, missing, failed }

    private(set) var phase: Phase = .loading
    private(set) var recording: Recording?
    private(set) var revision: TranscriptRevision?
    private(set) var segments: [TranscriptSegment] = []
    private(set) var artifact: ArtifactRecord?
    private(set) var labels: [SpeakerLabel] = []
    private(set) var isRegenerating = false
    var lastError: String?

    var segmentsByKey: [SegmentKey: TranscriptSegment] {
        Dictionary(segments.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }
    var speakerOrder: [String] { SpeakerNames.order(of: segments) }

    func speakerName(_ segment: TranscriptSegment) -> String? {
        SpeakerNames.name(for: segment.speakerID, labels: labels, order: speakerOrder)
    }

    var isStale: Bool {
        guard let artifact, let recording else { return false }
        return TranscriptEditStamp.isStale(artifact: artifact, revision: revision, recording: recording)
    }

    /// Notes failed or are unavailable for a finished recording.
    var notesFailed: Bool {
        guard artifact == nil, let recording else { return false }
        if let code = recording.errorCode,
           [WhispererErrorCode.notesMalformed.rawValue, WhispererErrorCode.notesUnavailable.rawValue].contains(code) { return true }
        return recording.status == .ready && recording.kind == .meeting && !segments.isEmpty
    }

    func load(_ id: UUID, library: any LibraryStore) async {
        do {
            guard let rec = try await library.recording(id) else {
                phase = .missing
                return
            }
            recording = rec
            if let revID = rec.currentRevisionID {
                revision = try await library.revision(revID)
                segments = try await library.segments(revisionID: revID).sorted { $0.start < $1.start }
            } else {
                revision = nil
                segments = []
            }
            artifact = try await library.latestArtifact(recordingID: id)
            labels = try await library.speakerLabels(recordingID: id)
            phase = .loaded
        } catch {
            if recording == nil { phase = .failed }
            Logger.error("Detail load failed: \(type(of: error))", subsystem: .ui)
        }
    }

    // MARK: Recording edits

    func rename(_ title: String, library: any LibraryStore) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var rec = recording, !trimmed.isEmpty, trimmed != rec.title else { return }
        rec.title = trimmed
        rec.updatedAt = Date()
        let id = rec.id
        await write { try await library.setTitle(id, trimmed) }
        recording?.title = trimmed
        recording?.updatedAt = rec.updatedAt
    }

    func setTemplate(_ template: MeetingTemplate, library: any LibraryStore) async {
        guard var rec = recording, rec.template != template else { return }
        rec.template = template
        rec.updatedAt = Date()
        let id = rec.id
        await write { try await library.setTemplate(id, template) }
        recording?.template = template
        recording?.updatedAt = rec.updatedAt
    }

    func delete(library: any LibraryStore) async -> Bool {
        guard let rec = recording else { return false }
        do {
            try await library.delete(rec.id)
            Logger.info("Recording deleted from detail", subsystem: .ui)
            return true
        } catch {
            lastError = String(localized: "The recording couldn't be deleted. Please try again.")
            Logger.error("Delete failed: \(type(of: error))", subsystem: .ui)
            return false
        }
    }

    // MARK: Notes

    /// Regenerates notes for the current template. User-edited action items win.
    func regenerate(services: AppServices) async {
        guard let rec = recording, !isRegenerating else { return }
        isRegenerating = true
        defer { isRegenerating = false }
        do {
            var fresh = try await services.intelligence.analyze(recordingID: rec.id, template: rec.template)
            if let old = artifact {
                fresh.artifact.actions = Self.mergeActions(old: old.artifact.actions, fresh: fresh.artifact.actions)
                fresh.hasUserEdits = fresh.hasUserEdits || old.artifact.actions.contains(where: \.isUserEdited)
            }
            try await services.library.saveArtifact(fresh)
            artifact = fresh
            if rec.errorCode != nil { try? await services.library.setStatus(rec.id, rec.status, errorCode: nil) }
            Logger.info("Notes regenerated (provider=\(fresh.provider.rawValue))", subsystem: .ui)
        } catch {
            lastError = String(localized: "Notes couldn't be written this time. Your transcript is unchanged.")
            DiagnosticsLog.record(code: (error as? WhispererErrorCode)?.rawValue ?? "notesFailed", stage: "enrich")
            Logger.warning("Regenerate failed: \(type(of: error))", subsystem: .ui)
        }
    }

    /// Keeps every user-edited action; adds fresh ones that don't cite the same sources.
    nonisolated static func mergeActions(old: [ActionItem], fresh: [ActionItem]) -> [ActionItem] {
        let kept = old.filter(\.isUserEdited)
        let keptSources = Set(kept.flatMap(\.sourceIDs))
        let keptTasks = Set(kept.map { $0.task.lowercased() })
        let added = fresh.filter { item in
            !keptTasks.contains(item.task.lowercased()) && (item.sourceIDs.isEmpty || keptSources.isDisjoint(with: item.sourceIDs))
        }
        return kept + added
    }

    func updateAction(_ item: ActionItem, library: any LibraryStore) async {
        guard var record = artifact, let index = record.artifact.actions.firstIndex(where: { $0.id == item.id }) else { return }
        var edited = item
        edited.isUserEdited = true
        record.artifact.actions[index] = edited
        record.hasUserEdits = true
        artifact = record
        await write { try await library.saveArtifact(record) }
    }

    private func write(_ body: () async throws -> Void) async {
        do { try await body() } catch {
            lastError = String(localized: "That change couldn't be saved. Please try again.")
            Logger.error("Detail write failed: \(type(of: error))", subsystem: .ui)
        }
    }
}

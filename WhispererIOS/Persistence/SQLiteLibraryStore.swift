//
//  SQLiteLibraryStore.swift
//  WhispererIOS
//
//  The durable `LibraryStore`: SQLite (WAL + FTS5) for rows, the file system for
//  audio. Every mutating method is one transaction; `changes()` fires only after
//  the commit. The FTS index is updated inside the same transaction as the rows
//  it mirrors, so search never sees a half-written state.
//
//  Paths are injectable so tests never touch the real app directories.
//

import Foundation

actor SQLiteLibraryStore: LibraryStore {
    nonisolated let db: SQLiteDatabase
    nonisolated let recordingsDirectory: URL
    nonisolated let modelsDirectory: URL
    nonisolated let exportsDirectory: URL
    private nonisolated let broadcaster = ChangeBroadcaster()

    init(databaseURL: URL = FileLocations.databaseURL,
         recordingsDirectory: URL = FileLocations.recordingsDirectory,
         modelsDirectory: URL = FileLocations.modelsDirectory,
         exportsDirectory: URL = FileLocations.exportsDirectory) throws {
        let db = try SQLiteDatabase(url: databaseURL)
        try db.migrate(LibrarySchema.migrations)
        self.db = db
        self.recordingsDirectory = recordingsDirectory
        self.modelsDirectory = modelsDirectory
        self.exportsDirectory = exportsDirectory
    }

    nonisolated func recordingDirectory(_ id: UUID) -> URL {
        recordingsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    nonisolated func changes() -> AsyncStream<LibraryChange> { broadcaster.stream() }

    private func emit(_ change: LibraryChange) { broadcaster.send(change) }

    // MARK: - Recordings

    private static let recordingColumns = """
        id, kind, title, created_at, duration, status, language, detected_languages, template, quality,
        audio_parts, content_hash, source_file_name, is_favorite, model_id, current_revision_id, error_code, updated_at
        """

    private static func recording(_ r: SQLRow) -> Recording? {
        guard let id = r.uuid(0) else { return nil }
        return Recording(
            id: id,
            kind: RecordingKind(rawValue: r.string(1)) ?? .meeting,
            title: r.string(2),
            createdAt: r.date(3),
            duration: r.double(4),
            status: RecordingStatus(rawValue: r.string(5)) ?? .failed,
            language: LanguageChoice(rawValue: r.string(6)),
            detectedLanguages: decodeStrings(r.string(7)),
            template: MeetingTemplate(rawValue: r.string(8)) ?? .general,
            quality: RecordingQuality(rawValue: r.string(9)) ?? .standard,
            audioParts: decodeStrings(r.string(10)),
            contentHash: r.optionalString(11),
            sourceFileName: r.optionalString(12),
            isFavorite: r.bool(13),
            modelID: r.optionalString(14),
            currentRevisionID: r.uuid(15),
            errorCode: r.optionalString(16),
            updatedAt: r.date(17))
    }

    func recordings(filter: LibraryFilter, limit: Int?) async throws -> [Recording] {
        let kind = filter.kind?.rawValue
        let rows = try db.query("""
            SELECT \(Self.recordingColumns) FROM recording
            WHERE (?1 IS NULL OR kind = ?1) ORDER BY created_at DESC LIMIT ?2
            """, [kind, limit ?? -1], Self.recording)
        return rows.compactMap { $0 }
    }

    func recording(_ id: UUID) async throws -> Recording? {
        try fetchRecording(id)
    }

    private func fetchRecording(_ id: UUID) throws -> Recording? {
        try db.queryFirst("SELECT \(Self.recordingColumns) FROM recording WHERE id = ?", [id], Self.recording) ?? nil
    }

    /// Recordings currently in any of `statuses` (used by the launch reconciler).
    func recordings(withStatus statuses: [RecordingStatus]) throws -> [Recording] {
        guard !statuses.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: statuses.count).joined(separator: ",")
        return try db.query("SELECT \(Self.recordingColumns) FROM recording WHERE status IN (\(marks))",
                            statuses.map(\.rawValue), Self.recording).compactMap { $0 }
    }

    func allRecordingIDs() throws -> Set<UUID> {
        Set(try db.query("SELECT id FROM recording") { $0.uuid(0) }.compactMap { $0 })
    }

    func upsert(_ recording: Recording) async throws {
        try db.write {
            let old = try db.queryFirst("SELECT seq, title, current_revision_id FROM recording WHERE id = ?", [recording.id]) {
                (seq: $0.int64(0), title: $0.string(1), revision: $0.uuid(2))
            }
            // current_revision_id is only ever moved forward here: a stale in-memory copy
            // with nil must not detach the transcript that createRevision attached.
            let seq = try db.queryFirst("""
                INSERT INTO recording (\(Self.recordingColumns))
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET
                    kind = excluded.kind, title = excluded.title, created_at = excluded.created_at,
                    duration = excluded.duration, status = excluded.status, language = excluded.language,
                    detected_languages = excluded.detected_languages, template = excluded.template,
                    quality = excluded.quality, audio_parts = excluded.audio_parts,
                    content_hash = excluded.content_hash, source_file_name = excluded.source_file_name,
                    is_favorite = excluded.is_favorite, model_id = excluded.model_id,
                    current_revision_id = COALESCE(excluded.current_revision_id, recording.current_revision_id),
                    error_code = excluded.error_code, updated_at = excluded.updated_at
                RETURNING seq
                """, Self.recordingArgs(recording)) { $0.int64(0) }
            guard let seq else { throw WhispererErrorCode.databaseFailed }
            if old == nil || old?.title != recording.title {
                try indexTitle(recordingSeq: seq, recordingID: recording.id, title: recording.title)
            }
            if let newRevision = recording.currentRevisionID, newRevision != old?.revision {
                if let oldRevision = old?.revision { try unindexSegments(revisionID: oldRevision) }
                try indexSegments(revisionID: newRevision)
            }
        }
        emit(.recording(recording.id))
    }

    private static func recordingArgs(_ r: Recording) -> [any SQLBindable] {
        [r.id, r.kind.rawValue, r.title, r.createdAt, r.duration, r.status.rawValue, r.language.rawValue,
         encodeStrings(r.detectedLanguages), r.template.rawValue, r.quality.rawValue, encodeStrings(r.audioParts),
         r.contentHash, r.sourceFileName, r.isFavorite, r.modelID, r.currentRevisionID, r.errorCode, r.updatedAt]
    }

    func setStatus(_ id: UUID, _ status: RecordingStatus, errorCode: String?) async throws {
        let changed = try db.write {
            try db.execute("UPDATE recording SET status = ?, error_code = ?, updated_at = ? WHERE id = ?",
                           [status.rawValue, errorCode, Date(), id])
        }
        guard changed > 0 else {
            Logger.warning("setStatus: no recording \(id)", subsystem: .app)
            return
        }
        emit(.recording(id))
    }

    func setTitle(_ id: UUID, _ title: String) async throws {
        try db.write {
            guard let seq = try db.queryFirst("SELECT seq FROM recording WHERE id = ?", [id], { $0.int64(0) }) else { return }
            try db.execute("UPDATE recording SET title = ?, updated_at = ? WHERE id = ?", [title, Date(), id])
            try indexTitle(recordingSeq: seq, recordingID: id, title: title)
        }
        emit(.recording(id))
    }

    func setFavorite(_ id: UUID, _ isFavorite: Bool) async throws {
        try db.write { try db.execute("UPDATE recording SET is_favorite = ?, updated_at = ? WHERE id = ?", [isFavorite, Date(), id]) }
        emit(.recording(id))
    }

    func setTemplate(_ id: UUID, _ template: MeetingTemplate) async throws {
        try db.write { try db.execute("UPDATE recording SET template = ?, updated_at = ? WHERE id = ?", [template.rawValue, Date(), id]) }
        emit(.recording(id))
    }

    func setAudio(_ id: UUID, parts: [String], duration: TimeInterval) async throws {
        let changed = try db.write {
            try db.execute("UPDATE recording SET audio_parts = ?, duration = ?, updated_at = ? WHERE id = ?",
                           [Self.encodeStrings(parts), duration, Date(), id])
        }
        if changed > 0 { emit(.recording(id)) }
    }

    func setLanguage(_ id: UUID, _ language: LanguageChoice) async throws {
        try db.write { try db.execute("UPDATE recording SET language = ?, updated_at = ? WHERE id = ?", [language.rawValue, Date(), id]) }
        emit(.recording(id))
    }

    func delete(_ id: UUID) async throws {
        let dir = recordingDirectory(id)
        // The tombstone is written in the same transaction as the row delete: whatever happens after the
        // commit (kill, I/O error), the directory is known to be pending deletion and is never "recovered".
        try db.write {
            if let seq = try recordingSeq(id) {
                try unindexRecording(recordingSeq: seq, recordingID: id)
            }
            try db.execute("DELETE FROM recording WHERE id = ?", [id])
            try insertTombstone(dir, recordingID: id)
        }
        try testAfterDeleteCommit?()
        purge(dir, recordingID: id)
        // Share exports are temporary copies of this recording's content: remove them with it.
        try? FileManager.default.removeItem(at: exportsDirectory.appendingPathComponent(id.uuidString, isDirectory: true))
        emit(.deleted(id))
    }

    /// Test hook: runs between the delete transaction and the file removal (simulates a kill there).
    nonisolated(unsafe) var testAfterDeleteCommit: (() throws -> Void)?

    func findByContentHash(_ hash: String) async throws -> Recording? {
        try db.queryFirst("SELECT \(Self.recordingColumns) FROM recording WHERE content_hash = ? ORDER BY created_at LIMIT 1",
                          [hash], Self.recording) ?? nil
    }

    // MARK: - Transcript

    private static let segmentColumns = """
        id, recording_id, revision_id, key, start, "end", raw_text, edited_text, language, speaker_id, confidence, lineage
        """

    private static func segment(_ r: SQLRow) -> TranscriptSegment? {
        guard let id = r.uuid(0), let rec = r.uuid(1), let rev = r.uuid(2) else { return nil }
        return TranscriptSegment(id: id, recordingID: rec, revisionID: rev, key: r.string(3),
                                 start: r.double(4), end: r.double(5), rawText: r.string(6),
                                 editedText: r.optionalString(7), language: r.optionalString(8),
                                 speakerID: r.optionalString(9), confidence: r.optionalDouble(10).map { Float($0) },
                                 lineage: decodeLineage(r.optionalString(11)))
    }

    private static func encodeLineage(_ lineage: SegmentLineage?) -> String? {
        guard let lineage, let data = try? JSONEncoder().encode(lineage) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeLineage(_ text: String?) -> SegmentLineage? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SegmentLineage.self, from: data)
    }

    func createRevision(_ revision: TranscriptRevision, segments: [TranscriptSegment]) async throws {
        try db.write {
            guard let current = try db.queryFirst("SELECT current_revision_id FROM recording WHERE id = ?",
                                                  [revision.recordingID], { $0.uuid(0) }) else {
                throw WhispererErrorCode.databaseFailed
            }
            if let current { try unindexSegments(revisionID: current) }
            if current != revision.id { try unindexSegments(revisionID: revision.id) }
            try db.execute("DELETE FROM segment WHERE revision_id = ?", [revision.id])
            try db.execute("""
                INSERT INTO transcript_revision (id, recording_id, parent_id, model_id, model_version, created_at, has_user_edits)
                VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET recording_id = excluded.recording_id, parent_id = excluded.parent_id,
                    model_id = excluded.model_id, model_version = excluded.model_version,
                    created_at = excluded.created_at, has_user_edits = excluded.has_user_edits
                """, [revision.id, revision.recordingID, revision.parentID, revision.modelID, revision.modelVersion,
                      revision.createdAt, revision.hasUserEdits])
            for s in segments { try insertSegment(s, index: true) }
            try db.execute("UPDATE recording SET current_revision_id = ?, updated_at = ? WHERE id = ?",
                           [revision.id, Date(), revision.recordingID])
        }
        emit(.recording(revision.recordingID))
    }

    func appendSegments(_ segments: [TranscriptSegment]) async throws {
        guard !segments.isEmpty else { return }
        let recordings = try db.write { () -> Set<UUID> in
            var currentByRevision: [UUID: Bool] = [:]
            var touched = Set<UUID>()
            for s in segments {
                let isCurrent: Bool
                if let known = currentByRevision[s.revisionID] {
                    isCurrent = known
                } else {
                    isCurrent = try isCurrentRevision(s.revisionID)
                    currentByRevision[s.revisionID] = isCurrent
                }
                try insertSegment(s, index: isCurrent)
                touched.insert(s.recordingID)
            }
            return touched
        }
        recordings.forEach { emit(.recording($0)) }
    }

    func revision(_ id: UUID) async throws -> TranscriptRevision? {
        try db.queryFirst("""
            SELECT id, recording_id, parent_id, model_id, model_version, created_at, has_user_edits
            FROM transcript_revision WHERE id = ?
            """, [id]) { r -> TranscriptRevision? in
            guard let id = r.uuid(0), let rec = r.uuid(1) else { return nil }
            return TranscriptRevision(id: id, recordingID: rec, parentID: r.uuid(2), modelID: r.string(3),
                                      modelVersion: r.string(4), createdAt: r.date(5), hasUserEdits: r.bool(6))
        } ?? nil
    }

    func segments(revisionID: UUID) async throws -> [TranscriptSegment] {
        try db.query("SELECT \(Self.segmentColumns) FROM segment WHERE revision_id = ? ORDER BY start, seq",
                     [revisionID], Self.segment).compactMap { $0 }
    }

    func updateSegmentText(_ segmentID: UUID, editedText: String?) async throws {
        let recordingID = try db.write { () -> UUID? in
            guard let row = try db.queryFirst("SELECT seq, recording_id, revision_id FROM segment WHERE id = ?",
                                              [segmentID], { (seq: $0.int64(0), rec: $0.uuid(1), rev: $0.uuid(2)) }),
                  let rec = row.rec, let rev = row.rev else { return nil }
            try db.execute("UPDATE segment SET edited_text = ? WHERE seq = ?", [editedText, row.seq])
            try db.execute("UPDATE transcript_revision SET has_user_edits = 1 WHERE id = ?", [rev])
            if try isCurrentRevision(rev),
               let s = try db.queryFirst("SELECT \(Self.segmentColumns) FROM segment WHERE seq = ?", [row.seq], Self.segment) ?? nil {
                try indexSegment(seq: row.seq, s)
            }
            return rec
        }
        if let recordingID { emit(.recording(recordingID)) }
    }

    func replaceSegments(revisionID: UUID, with segments: [TranscriptSegment]) async throws {
        let recordingID = try db.write { () -> UUID? in
            guard let rec = try db.queryFirst("SELECT recording_id FROM transcript_revision WHERE id = ?",
                                              [revisionID], { $0.uuid(0) }) ?? nil else {
                throw WhispererErrorCode.databaseFailed
            }
            let isCurrent = try isCurrentRevision(revisionID)
            try unindexSegments(revisionID: revisionID)
            try db.execute("DELETE FROM segment WHERE revision_id = ?", [revisionID])
            for var s in segments {
                s.revisionID = revisionID
                s.recordingID = rec
                try insertSegment(s, index: isCurrent)
            }
            try db.execute("UPDATE transcript_revision SET has_user_edits = 1 WHERE id = ?", [revisionID])
            return rec
        }
        if let recordingID { emit(.recording(recordingID)) }
    }

    private func insertSegment(_ s: TranscriptSegment, index: Bool) throws {
        guard let seq = try db.queryFirst("""
            INSERT INTO segment (\(Self.segmentColumns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET recording_id = excluded.recording_id, revision_id = excluded.revision_id,
                key = excluded.key, start = excluded.start, "end" = excluded."end", raw_text = excluded.raw_text,
                edited_text = excluded.edited_text, language = excluded.language,
                speaker_id = excluded.speaker_id, confidence = excluded.confidence, lineage = excluded.lineage
            RETURNING seq
            """, [s.id, s.recordingID, s.revisionID, s.key, s.start, s.end, s.rawText, s.editedText,
                  s.language, s.speakerID, s.confidence, Self.encodeLineage(s.lineage)], { $0.int64(0) }) else {
            throw WhispererErrorCode.databaseFailed
        }
        if index { try indexSegment(seq: seq, s) }
    }

    private func isCurrentRevision(_ revisionID: UUID) throws -> Bool {
        try db.scalarInt("SELECT 1 FROM recording WHERE current_revision_id = ? LIMIT 1", [revisionID]) != nil
    }

    // MARK: - Bookmarks & speakers

    func bookmarks(recordingID: UUID) async throws -> [Bookmark] {
        try db.query("SELECT id, recording_id, time, note, created_at FROM bookmark WHERE recording_id = ? ORDER BY time",
                     [recordingID]) { r -> Bookmark? in
            guard let id = r.uuid(0), let rec = r.uuid(1) else { return nil }
            return Bookmark(id: id, recordingID: rec, time: r.double(2), note: r.optionalString(3), createdAt: r.date(4))
        }.compactMap { $0 }
    }

    func addBookmark(_ bookmark: Bookmark) async throws {
        try db.write {
            try db.execute("""
                INSERT INTO bookmark (id, recording_id, time, note, created_at) VALUES (?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET time = excluded.time, note = excluded.note
                """, [bookmark.id, bookmark.recordingID, bookmark.time, bookmark.note, bookmark.createdAt])
        }
        emit(.recording(bookmark.recordingID))
    }

    func speakerLabels(recordingID: UUID) async throws -> [SpeakerLabel] {
        try db.query("SELECT recording_id, speaker_id, display_name FROM speaker_label WHERE recording_id = ? ORDER BY speaker_id",
                     [recordingID]) { r -> SpeakerLabel? in
            guard let rec = r.uuid(0) else { return nil }
            return SpeakerLabel(recordingID: rec, speakerID: r.string(1), displayName: r.string(2))
        }.compactMap { $0 }
    }

    func setSpeakerLabel(_ label: SpeakerLabel) async throws {
        try db.write {
            try db.execute("""
                INSERT INTO speaker_label (recording_id, speaker_id, display_name) VALUES (?,?,?)
                ON CONFLICT(recording_id, speaker_id) DO UPDATE SET display_name = excluded.display_name
                """, [label.recordingID, label.speakerID, label.displayName])
        }
        emit(.recording(label.recordingID))
    }

    // MARK: - Artifacts & rewrites

    func latestArtifact(recordingID: UUID) async throws -> ArtifactRecord? {
        try fetchLatestArtifact(recordingID)
    }

    private func fetchLatestArtifact(_ recordingID: UUID) throws -> ArtifactRecord? {
        try db.queryFirst("""
            SELECT id, recording_id, revision_id, template, provider, prompt_version, created_at, has_user_edits, json
            FROM artifact WHERE recording_id = ? ORDER BY created_at DESC, rowid DESC LIMIT 1
            """, [recordingID]) { r -> ArtifactRecord? in
            guard let id = r.uuid(0), let rec = r.uuid(1), let rev = r.uuid(2),
                  let json = r.optionalString(8)?.data(using: .utf8) else { return nil }
            let artifact: MeetingArtifact
            do {
                artifact = try JSONDecoder().decode(MeetingArtifact.self, from: json)
            } catch {
                Logger.error("Artifact JSON decode failed: \(error.localizedDescription)", subsystem: .app)
                return nil
            }
            return ArtifactRecord(id: id, recordingID: rec, revisionID: rev,
                                  template: MeetingTemplate(rawValue: r.string(3)) ?? .general,
                                  artifact: artifact,
                                  provider: ArtifactProvider(rawValue: r.string(4)) ?? .extractive,
                                  promptVersion: r.string(5), createdAt: r.date(6), hasUserEdits: r.bool(7))
        } ?? nil
    }

    func saveArtifact(_ record: ArtifactRecord) async throws {
        let json = try JSONEncoder().encode(record.artifact)
        let jsonText = String(decoding: json, as: UTF8.self)
        try db.write {
            try db.execute("""
                INSERT INTO artifact (id, recording_id, revision_id, template, provider, prompt_version, created_at, has_user_edits, json)
                VALUES (?,?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET revision_id = excluded.revision_id, template = excluded.template,
                    provider = excluded.provider, prompt_version = excluded.prompt_version,
                    created_at = excluded.created_at, has_user_edits = excluded.has_user_edits, json = excluded.json
                """, [record.id, record.recordingID, record.revisionID, record.template.rawValue, record.provider.rawValue,
                      record.promptVersion, record.createdAt, record.hasUserEdits, jsonText])
            if let seq = try recordingSeq(record.recordingID),
               let latest = try fetchLatestArtifact(record.recordingID), latest.id == record.id {
                try indexArtifact(recordingSeq: seq, record)
            }
        }
        emit(.recording(record.recordingID))
    }

    func rewrites(recordingID: UUID) async throws -> [RewriteVersion] {
        try db.query("""
            SELECT id, recording_id, style, custom_instruction, text, provider, created_at
            FROM rewrite WHERE recording_id = ? ORDER BY created_at, rowid
            """, [recordingID]) { r -> RewriteVersion? in
            guard let id = r.uuid(0), let rec = r.uuid(1) else { return nil }
            return RewriteVersion(id: id, recordingID: rec, style: RewriteStyle(rawValue: r.string(2)) ?? .clean,
                                  customInstruction: r.optionalString(3), text: r.string(4),
                                  provider: ArtifactProvider(rawValue: r.string(5)) ?? .extractive, createdAt: r.date(6))
        }.compactMap { $0 }
    }

    func saveRewrite(_ version: RewriteVersion) async throws {
        try db.write {
            try db.execute("""
                INSERT INTO rewrite (id, recording_id, style, custom_instruction, text, provider, created_at)
                VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET style = excluded.style, custom_instruction = excluded.custom_instruction,
                    text = excluded.text, provider = excluded.provider, created_at = excluded.created_at
                """, [version.id, version.recordingID, version.style.rawValue, version.customInstruction, version.text,
                      version.provider.rawValue, version.createdAt])
        }
        emit(.recording(version.recordingID))
    }

    // MARK: - Jobs

    private static let jobColumns = "id, recording_id, stage, state, idempotency_key, checkpoint, total, attempts, error_code, updated_at"

    private static func job(_ r: SQLRow) -> ProcessingJob? {
        guard let id = r.uuid(0), let rec = r.uuid(1) else { return nil }
        return ProcessingJob(id: id, recordingID: rec, stage: JobStage(rawValue: r.string(2)) ?? .transcribe,
                             state: JobState(rawValue: r.string(3)) ?? .failed, idempotencyKey: r.string(4),
                             checkpoint: r.double(5), total: r.optionalDouble(6), attempts: r.int(7),
                             errorCode: r.optionalString(8), updatedAt: r.date(9))
    }

    func jobs(recordingID: UUID) async throws -> [ProcessingJob] {
        try db.query("SELECT \(Self.jobColumns) FROM job WHERE recording_id = ? ORDER BY updated_at",
                     [recordingID], Self.job).compactMap { $0 }
    }

    func pendingJobs() async throws -> [ProcessingJob] {
        try db.query("SELECT \(Self.jobColumns) FROM job WHERE state IN ('pending','running','paused') ORDER BY updated_at",
                     [], Self.job).compactMap { $0 }
    }

    /// Idempotent on `idempotencyKey`: when a job with the same key but a different id
    /// already exists, that row is updated in place (its id is kept), so enqueuing the
    /// same work twice never creates a second job.
    func upsertJob(_ job: ProcessingJob) async throws {
        try db.write {
            let existing = try db.queryFirst("SELECT id FROM job WHERE idempotency_key = ? AND id != ?",
                                             [job.idempotencyKey, job.id]) { $0.string(0) }
            let fields: [any SQLBindable] = [job.recordingID, job.stage.rawValue, job.state.rawValue, job.checkpoint,
                                             job.total, job.attempts, job.errorCode, job.updatedAt]
            if let existing {
                try db.execute("""
                    UPDATE job SET recording_id = ?, stage = ?, state = ?, checkpoint = ?, total = ?, attempts = ?,
                        error_code = ?, updated_at = ? WHERE id = ?
                    """, fields + [existing])
            } else {
                try db.execute("""
                    INSERT INTO job (\(Self.jobColumns)) VALUES (?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET recording_id = excluded.recording_id, stage = excluded.stage,
                        state = excluded.state, idempotency_key = excluded.idempotency_key,
                        checkpoint = excluded.checkpoint, total = excluded.total, attempts = excluded.attempts,
                        error_code = excluded.error_code, updated_at = excluded.updated_at
                    """, [job.id, job.recordingID, job.stage.rawValue, job.state.rawValue, job.idempotencyKey,
                          job.checkpoint, job.total, job.attempts, job.errorCode, job.updatedAt])
            }
        }
        emit(.recording(job.recordingID))
    }

    /// Launch repair: jobs left `running` by a killed process go back to `pending`
    /// and resume from their checkpoint. Returns how many were requeued.
    func requeueRunningJobs() throws -> Int {
        try db.write {
            try db.execute("UPDATE job SET state = 'pending', updated_at = ? WHERE state = 'running'", [Date()])
        }
    }

    // MARK: - Models
    // Model rows are not library content, so they do not fire `changes()`.

    func modelInstalls() async throws -> [ModelInstall] {
        try db.query("""
            SELECT id, version, checksum, size_bytes, runtime, license, state, bytes_downloaded, is_active
            FROM model_install ORDER BY id
            """) { r in
            ModelInstall(id: r.string(0), version: r.string(1), checksum: r.string(2), sizeBytes: r.int64(3),
                         runtime: r.string(4), license: r.string(5),
                         state: ModelInstallState(rawValue: r.string(6)) ?? .notInstalled,
                         bytesDownloaded: r.int64(7), isActive: r.bool(8))
        }
    }

    func upsertModelInstall(_ install: ModelInstall) async throws {
        try db.write {
            try db.execute("""
                INSERT INTO model_install (id, version, checksum, size_bytes, runtime, license, state, bytes_downloaded, is_active)
                VALUES (?,?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET version = excluded.version, checksum = excluded.checksum,
                    size_bytes = excluded.size_bytes, runtime = excluded.runtime, license = excluded.license,
                    state = excluded.state, bytes_downloaded = excluded.bytes_downloaded, is_active = excluded.is_active
                """, [install.id, install.version, install.checksum, install.sizeBytes, install.runtime, install.license,
                      install.state.rawValue, install.bytesDownloaded, install.isActive])
        }
    }

    // MARK: - Search

    func search(_ query: String, filter: LibraryFilter) async throws -> [SearchHit] {
        guard let match = SearchText.matchAll(query) else { return [] }
        let kind = filter.kind?.rawValue
        let rows = try db.query("""
            SELECT search_index.recording_id, search_index.segment_key, search_index.start,
                   snippet(search_index, 4, '', '', '\(SearchText.ellipsis)', 12), search_index.display
            FROM search_index JOIN recording ON recording.id = search_index.recording_id
            WHERE search_index MATCH ?1 AND (?2 IS NULL OR recording.kind = ?2)
            ORDER BY bm25(search_index), recording.created_at DESC
            LIMIT 300
            """, [match, kind]) { r -> SearchHit? in
            guard let rec = r.uuid(0) else { return nil }
            return SearchHit(recordingID: rec, segmentKey: r.optionalString(1),
                             snippet: SearchText.denormalize(snippet: r.string(3), original: r.string(4)),
                             time: r.optionalDouble(2))
        }
        var seen = Set<String>()
        return rows.compactMap { $0 }.filter { seen.insert($0.id).inserted }
    }

    func searchSegments(_ query: String, recordingID: UUID, limit: Int) async throws -> [TranscriptSegment] {
        guard limit > 0, let match = SearchText.matchAny(query) else { return [] }
        let seqs = try db.query("""
            SELECT rowid FROM search_index
            WHERE search_index MATCH ? AND recording_id = ? AND kind = 'segment'
            ORDER BY bm25(search_index) LIMIT ?
            """, [match, recordingID.uuidString, limit]) { $0.int64(0) }
        return try seqs.compactMap { seq in
            try db.queryFirst("SELECT \(Self.segmentColumns) FROM segment WHERE seq = ?", [seq], Self.segment) ?? nil
        }
    }

    // MARK: - FTS maintenance (call inside a write)

    private func recordingSeq(_ id: UUID) throws -> Int64? {
        try db.queryFirst("SELECT seq FROM recording WHERE id = ?", [id]) { $0.int64(0) }
    }

    private func titleRowID(_ recordingSeq: Int64) -> Int64 { -(recordingSeq * LibrarySchema.titleRowStride) }

    private func indexTitle(recordingSeq: Int64, recordingID: UUID, title: String) throws {
        let rowid = titleRowID(recordingSeq)
        try db.execute("DELETE FROM search_index WHERE rowid = ?", [rowid])
        try insertIndexRow(rowid: rowid, recordingID: recordingID, key: nil, kind: .title, start: nil, text: title)
    }

    private func indexSegment(seq: Int64, _ s: TranscriptSegment) throws {
        try db.execute("DELETE FROM search_index WHERE rowid = ?", [seq])
        try insertIndexRow(rowid: seq, recordingID: s.recordingID, key: s.key, kind: .segment, start: s.start, text: s.text)
    }

    private func indexSegments(revisionID: UUID) throws {
        let rows = try db.query("""
            SELECT seq, recording_id, key, start, COALESCE(edited_text, raw_text) FROM segment WHERE revision_id = ?
            """, [revisionID]) { r in
            (seq: r.int64(0), recording: r.uuid(1), key: r.string(2), start: r.double(3), text: r.string(4))
        }
        for row in rows {
            guard let rec = row.recording else { continue }
            try db.execute("DELETE FROM search_index WHERE rowid = ?", [row.seq])
            try insertIndexRow(rowid: row.seq, recordingID: rec, key: row.key, kind: .segment, start: row.start, text: row.text)
        }
    }

    private func unindexSegments(revisionID: UUID) throws {
        try db.execute("DELETE FROM search_index WHERE rowid IN (SELECT seq FROM segment WHERE revision_id = ?)", [revisionID])
    }

    private func indexArtifact(recordingSeq: Int64, _ record: ArtifactRecord) throws {
        let base = titleRowID(recordingSeq)
        try db.execute("DELETE FROM search_index WHERE rowid BETWEEN ? AND ?",
                       [base - (LibrarySchema.titleRowStride - 1), base - 1])
        var items: [(SearchKind, String, SegmentKey?)] = []
        let a = record.artifact
        if !a.summary.isEmpty { items.append((.summary, a.summary, nil)) }
        items += a.topics.map { (.topic, $0.text, $0.sourceIDs.first) }
        items += a.decisions.map { (.decision, $0.text, $0.sourceIDs.first) }
        items += a.actions.map { (.action, $0.task, $0.sourceIDs.first) }
        items += a.openQuestions.map { (.question, $0.text, $0.sourceIDs.first) }
        items += a.highlights.map { (.highlight, $0.text, $0.sourceIDs.first) }
        for (i, item) in items.prefix(Int(LibrarySchema.titleRowStride - 1)).enumerated() where !item.1.isEmpty {
            try insertIndexRow(rowid: base - Int64(i + 1), recordingID: record.recordingID, key: item.2,
                               kind: item.0, start: nil, text: item.1)
        }
    }

    private func unindexRecording(recordingSeq: Int64, recordingID: UUID) throws {
        try db.execute("DELETE FROM search_index WHERE rowid IN (SELECT seq FROM segment WHERE recording_id = ?)", [recordingID])
        let base = titleRowID(recordingSeq)
        try db.execute("DELETE FROM search_index WHERE rowid BETWEEN ? AND ?",
                       [base - (LibrarySchema.titleRowStride - 1), base])
    }

    private func insertIndexRow(rowid: Int64, recordingID: UUID, key: SegmentKey?, kind: SearchKind,
                                start: TimeInterval?, text: String) throws {
        try db.execute("""
            INSERT INTO search_index (rowid, recording_id, segment_key, kind, start, body, display)
            VALUES (?,?,?,?,?,?,?)
            """, [rowid, recordingID, key, kind.rawValue, start, SearchText.normalize(text), text])
    }

    // MARK: - Storage

    func storageUsage() async throws -> StorageUsage {
        let dbBytes = ["", "-wal", "-shm"].reduce(Int64(0)) { sum, suffix in
            sum + Self.fileSize(URL(fileURLWithPath: db.url.path + suffix))
        }
        return StorageUsage(audioBytes: Self.directorySize(recordingsDirectory),
                            transcriptBytes: dbBytes,
                            modelBytes: Self.directorySize(modelsDirectory),
                            exportBytes: Self.directorySize(exportsDirectory))
    }

    func deleteAllUserData() async throws {
        let fm = FileManager.default
        var targets: [(url: URL, recordingID: UUID?)] = []
        for dir in [recordingsDirectory, exportsDirectory] {
            let children = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            targets += children.map { ($0, dir == recordingsDirectory ? UUID(uuidString: $0.lastPathComponent) : nil) }
        }
        // Rows go and a tombstone for every file in the same transaction (existing tombstones stay), so a kill
        // before the files are gone cannot turn the old audio into "Recovered recordings".
        try db.write {
            for table in ["search_index", "segment", "transcript_revision", "bookmark", "speaker_label",
                          "artifact", "rewrite", "job", "recording"] {
                try db.execute("DELETE FROM \(table)")
            }
            for t in targets { try insertTombstone(t.url, recordingID: t.recordingID) }
        }
        try testAfterDeleteCommit?()
        for t in targets { purge(t.url, recordingID: t.recordingID) }
        Logger.info("Deleted all user data (models kept)", subsystem: .app)
        emit(.all)
    }

    // MARK: - Tombstones

    /// How a path is stored in the tombstone table: relative to the recordings or exports directory, so a
    /// restore onto a new container (whose absolute path differs) still resolves. Anything else stays absolute.
    nonisolated func storedTombstonePath(_ url: URL) -> String {
        let p = url.standardizedFileURL.path
        for (prefix, dir) in [("recordings/", recordingsDirectory), ("exports/", exportsDirectory)] {
            let base = dir.standardizedFileURL.path
            if p.hasPrefix(base + "/") { return prefix + String(p.dropFirst(base.count + 1)) }
        }
        return p
    }

    nonisolated func resolveTombstonePath(_ stored: String) -> URL {
        for (prefix, dir) in [("recordings/", recordingsDirectory), ("exports/", exportsDirectory)] where stored.hasPrefix(prefix) {
            return dir.appendingPathComponent(String(stored.dropFirst(prefix.count)))
        }
        return URL(fileURLWithPath: stored)
    }

    private func insertTombstone(_ url: URL, recordingID: UUID?) throws {
        try db.execute("""
            INSERT INTO tombstone (recording_id, path, attempts, created_at) VALUES (?,?,0,?)
            ON CONFLICT(path) DO NOTHING
            """, [recordingID, storedTombstonePath(url), Date()])
    }

    /// Removes a file or directory that already has a tombstone, then clears the tombstone. On failure the
    /// tombstone stays (with the error) and the removal is retried at next launch.
    private func purge(_ url: URL, recordingID: UUID?) {
        let stored = storedTombstonePath(url)
        do {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try db.write { try db.execute("DELETE FROM tombstone WHERE path = ?", [stored]) }
        } catch {
            Logger.warning("Delete failed, tombstoned: \(error.localizedDescription)", subsystem: .app)
            do {
                try db.write {
                    try db.execute("""
                        INSERT INTO tombstone (recording_id, path, attempts, created_at, last_error) VALUES (?,?,1,?,?)
                        ON CONFLICT(path) DO UPDATE SET attempts = attempts + 1, last_error = excluded.last_error
                        """, [recordingID, stored, Date(), error.localizedDescription])
                }
            } catch {
                Logger.error("Tombstone write failed: \(error)", subsystem: .app)
            }
        }
    }

    /// Absolute paths still waiting for deletion.
    func tombstonePaths() throws -> [String] {
        try db.query("SELECT path FROM tombstone ORDER BY id") { resolveTombstonePath($0.string(0)).path }
    }

    /// Recordings whose files are still waiting for deletion; the reconciler never recovers these.
    func tombstonedRecordingIDs() throws -> Set<UUID> {
        Set(try db.query("SELECT recording_id FROM tombstone WHERE recording_id IS NOT NULL") { $0.uuid(0) }.compactMap { $0 })
    }

    /// Records a path that must be deleted later (used when a delete failed outside the store).
    func addTombstone(path: String, recordingID: UUID?) throws {
        try db.write { try insertTombstone(URL(fileURLWithPath: path), recordingID: recordingID) }
    }

    /// Retries every tombstone. Returns how many paths are now gone.
    @discardableResult
    func retryTombstones() throws -> Int {
        let stones = try db.query("SELECT id, path FROM tombstone") { (id: $0.int64(0), path: $0.string(1)) }
        var cleared = 0
        let fm = FileManager.default
        for stone in stones {
            let url = resolveTombstonePath(stone.path)
            do {
                if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
                try db.write { try db.execute("DELETE FROM tombstone WHERE id = ?", [stone.id]) }
                cleared += 1
            } catch {
                try db.write {
                    try db.execute("UPDATE tombstone SET attempts = attempts + 1, last_error = ? WHERE id = ?",
                                   [error.localizedDescription, stone.id])
                }
            }
        }
        return cleared
    }

    // MARK: - Helpers

    private static func encodeStrings(_ values: [String]) -> String {
        guard let data = try? JSONEncoder().encode(values) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeStrings(_ text: String) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? []
    }

    nonisolated static func fileSize(_ url: URL) -> Int64 {
        guard let v = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]) else { return 0 }
        return Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
    }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in e {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            total += fileSize(file)
        }
        return total
    }
}

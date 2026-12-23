//
//  MeetingAnalyzer.swift
//  WhispererIOS
//
//  Spec §6: freeze → chunk → extract → merge → validate → summarize, on device only.
//
//    1. Freeze: the current revision's segments are read once; every later step works on
//       that copy, so an edit made while analysis runs cannot shift the ids.
//    2. Chunk: `TranscriptChunker`, sized to the model's window, with overlap.
//    3. Extract: one guided-generation call per chunk (`IOSChunkFacts`), validated against
//       that chunk's own ids. A malformed reply is retried once; a second failure throws
//       `notesMalformed`.
//    4. Merge + validate: dedupe across chunks (ids unioned), then `EvidenceValidator`
//       against the whole revision.
//    5. Summarize from the validated facts only.
//
//  No model, or a language it does not support → `ExtractiveNotes` (provider `.extractive`).
//  User edits survive regeneration (see `mergeUserEdits`). Logs carry counts only — never
//  transcript text, questions or answers.
//

import Foundation

nonisolated struct MeetingAnalyzer: MeetingIntelligence {
    let store: LibraryStore
    let model: NotesLanguageModel

    init(store: LibraryStore) {
        self.init(store: store, model: OnDeviceNotesModel())
    }

    init(store: LibraryStore, model: NotesLanguageModel) {
        self.store = store
        self.model = model
    }

    static let notSaid = "The transcript doesn't say."

    // MARK: - Analyze

    func analyze(recordingID: UUID, template: MeetingTemplate) async throws -> ArtifactRecord {
        guard let recording = try await store.recording(recordingID) else { throw WhispererErrorCode.databaseFailed }
        guard let revisionID = recording.currentRevisionID else { throw WhispererErrorCode.notesUnavailable }

        // 1. Freeze.
        let segments = try await store.segments(revisionID: revisionID).sorted { $0.start < $1.start }
        let speakerNames = try await speakerNames(recordingID)
        let language = Self.dominantLanguage(recording: recording, segments: segments)
        let started = Date()

        var provider = ArtifactProvider.extractive
        var artifact: MeetingArtifact
        if !segments.isEmpty, model.isAvailable(language: language) {
            do {
                artifact = try await modelNotes(segments: segments, template: template, language: language,
                                                speakerNames: speakerNames)
                provider = .appleIntelligence
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Any model failure (unavailable, unsupported language, malformed, guardrail, ...)
                // still yields grounded basic notes; only cancellation propagates.
                Logger.info("Notes: on-device model failed (\(type(of: error))); using basic notes", subsystem: .transcription)
                artifact = Self.extractive(segments, speakerNames: speakerNames)
            }
        } else {
            artifact = Self.extractive(segments, speakerNames: speakerNames)
        }

        let previous = try await store.latestArtifact(recordingID: recordingID)
        let validKeys = Set(segments.map(\.key))
        let (merged, keptEdits) = Self.mergeUserEdits(new: artifact, previous: previous, validKeys: validKeys)

        let record = ArtifactRecord(id: UUID(), recordingID: recordingID, revisionID: revisionID, template: template,
                                    artifact: merged, provider: provider, promptVersion: NotesPrompts.promptVersion,
                                    createdAt: Date(), hasUserEdits: keptEdits)
        try await store.saveArtifact(record)
        Logger.info("Notes: \(provider.rawValue) segments=\(segments.count) decisions=\(merged.decisions.count) actions=\(merged.actions.count) questions=\(merged.openQuestions.count) userEdits=\(keptEdits) in \(String(format: "%.1f", Date().timeIntervalSince(started)))s",
                    subsystem: .transcription)
        return record
    }

    private func modelNotes(segments: [TranscriptSegment], template: MeetingTemplate, language: String?,
                            speakerNames: [String: String]) async throws -> MeetingArtifact {
        let chunks = TranscriptChunker.chunks(segments, maxChars: model.chunkCharBudget, speakerNames: speakerNames)
        var parts: [ExtractedFacts] = []
        for (n, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let text = TranscriptChunker.render(chunk.segments, speakerNames: speakerNames)
            parts.append(try await extractWithRetry(text: text, chunk: chunk, index: n, template: template,
                                                    language: language, speakerNames: speakerNames))
        }
        let (facts, report) = EvidenceValidator.validate(ExtractedFacts.merge(parts), segments: segments, speakerNames: speakerNames)
        if report != .init() {
            Logger.info("Notes: validator dropped=\(report.droppedItems) owners=\(report.clearedOwners) dates=\(report.clearedDates)",
                        subsystem: .transcription)
        }
        let summary: String
        if facts.isEmpty {
            summary = ExtractiveNotes.notes(for: segments).summary
        } else {
            summary = try await retryOnce("summary") {
                try await model.summarize(facts: NotesPrompts.factList(facts), template: template, language: language)
            }
        }
        return facts.artifact(summary: summary)
    }

    private func extractWithRetry(text: String, chunk: TranscriptChunk, index: Int, template: MeetingTemplate,
                                  language: String?, speakerNames: [String: String]) async throws -> ExtractedFacts {
        try await retryOnce("chunk \(index)") {
            let raw = try await model.extractFacts(transcript: text, template: template, language: language)
            let (valid, report) = EvidenceValidator.validate(raw, segments: chunk.segments, speakerNames: speakerNames)
            // Every item citing ids that do not exist means the model ignored the id format.
            if !raw.isEmpty, valid.isEmpty, report.droppedItems > 0 { throw NotesModelError.malformed }
            return valid
        }
    }

    /// One retry for a malformed reply; the second failure is `notesMalformed`.
    /// Unavailable / unsupported language propagate so the caller can fall back.
    private func retryOnce<T>(_ label: String, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch NotesModelError.malformed {
            Logger.warning("Notes: malformed reply (\(label)); retrying once", subsystem: .transcription)
            do {
                return try await body()
            } catch NotesModelError.malformed {
                Logger.error("Notes: malformed reply twice (\(label))", subsystem: .transcription)
                throw WhispererErrorCode.notesMalformed
            }
        }
    }

    static func extractive(_ segments: [TranscriptSegment], speakerNames: [String: String] = [:]) -> MeetingArtifact {
        let (raw, summary) = ExtractiveNotes.notes(for: segments, speakerNames: speakerNames)
        let (facts, _) = EvidenceValidator.validate(raw, segments: segments, speakerNames: speakerNames)
        return facts.artifact(summary: summary)
    }

    // MARK: - User edits

    /// - Actions the user edited (`isUserEdited`) survive as they are; a regenerated action
    ///   with the same task keeps the user's `isDone`.
    /// - When the previous record `hasUserEdits`, its summary and any evidence item the new
    ///   pass did not produce are kept (user-added items have no or still-valid ids).
    /// - Ids that no longer exist in the current revision are removed from kept items.
    static func mergeUserEdits(new: MeetingArtifact, previous: ArtifactRecord?, validKeys: Set<SegmentKey>) -> (MeetingArtifact, Bool) {
        guard let previous else { return (new, false) }
        let old = previous.artifact
        var out = new
        func prune(_ ids: [SegmentKey]) -> [SegmentKey] { ids.filter(validKeys.contains) }

        let doneTasks = Set(old.actions.filter(\.isDone).map { TextNormalizer.fold($0.task) })
        for i in out.actions.indices where doneTasks.contains(TextNormalizer.fold(out.actions[i].task)) {
            out.actions[i].isDone = true
        }
        let edited = old.actions.filter(\.isUserEdited)
        let editedKeys = Set(edited.map { TextNormalizer.fold($0.task) })
        out.actions.removeAll { editedKeys.contains(TextNormalizer.fold($0.task)) }
        out.actions = edited.map { var a = $0; a.sourceIDs = prune(a.sourceIDs); return a } + out.actions

        var kept = !edited.isEmpty
        if previous.hasUserEdits {
            kept = true
            if !old.summary.isEmpty { out.summary = old.summary }
            func keep(_ newList: [EvidenceItem], _ oldList: [EvidenceItem]) -> [EvidenceItem] {
                let present = Set(newList.map { TextNormalizer.fold($0.text) })
                let carried = oldList.filter { !present.contains(TextNormalizer.fold($0.text)) }.compactMap { item -> EvidenceItem? in
                    var item = item
                    let hadIDs = !item.sourceIDs.isEmpty
                    item.sourceIDs = prune(item.sourceIDs)
                    // A model item whose evidence vanished is stale; a user-added one has no ids.
                    return hadIDs && item.sourceIDs.isEmpty ? nil : item
                }
                return newList + carried
            }
            out.topics = keep(out.topics, old.topics)
            out.decisions = keep(out.decisions, old.decisions)
            out.openQuestions = keep(out.openQuestions, old.openQuestions)
            out.highlights = keep(out.highlights, old.highlights)
        }
        return (out, kept)
    }

    // MARK: - Ask (S11)

    func ask(_ question: String, recordingID: UUID) async throws -> GroundedAnswer {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let recording = try await store.recording(recordingID) else {
            return GroundedAnswer(text: Self.notSaid, sourceIDs: [], isSupported: false)
        }
        let evidence = try await retrieve(trimmed, recordingID: recordingID)
        guard !evidence.isEmpty else {
            Logger.info("Ask: no matching segments", subsystem: .transcription)
            return GroundedAnswer(text: Self.notSaid, sourceIDs: [], isSupported: false)
        }
        let language = Self.dominantLanguage(recording: recording, segments: evidence)
        if model.isAvailable(language: language) {
            let names = try await speakerNames(recordingID)
            do {
                let reply = try await model.answer(question: trimmed,
                                                   evidence: TranscriptChunker.render(evidence, speakerNames: names),
                                                   language: language)
                let allowed = Set(evidence.map(\.key))
                var seen = Set<SegmentKey>()
                let ids = reply.sourceIDs.map(TextNormalizer.segmentKey).filter { allowed.contains($0) && seen.insert($0).inserted }
                let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !reply.found || text.isEmpty {
                    return GroundedAnswer(text: Self.notSaid, sourceIDs: [], isSupported: false)
                }
                if !ids.isEmpty {
                    Logger.info("Ask: model answer, cited=\(ids.count)", subsystem: .transcription)
                    return GroundedAnswer(text: text, sourceIDs: ids, isSupported: true)
                }
                Logger.info("Ask: model answer had no valid citations; using excerpts", subsystem: .transcription)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Logger.info("Ask: model failed; using excerpts", subsystem: .transcription)
            }
        }
        return Self.extractiveAnswer(evidence)
    }

    static func extractiveAnswer(_ evidence: [TranscriptSegment]) -> GroundedAnswer {
        let top = Array(evidence.prefix(3))
        let text = top.map { "“\($0.text)”" }.joined(separator: "\n")
        return GroundedAnswer(text: text, sourceIDs: top.map(\.key), isSupported: true)
    }

    /// Store retrieval for the question plus each content word and its expansions, ranked by
    /// how many distinct terms a segment matches. Segments matching no content word are dropped.
    func retrieve(_ question: String, recordingID: UUID, limit: Int = 8) async throws -> [TranscriptSegment] {
        let terms = Self.expandedTerms(question)
        guard !terms.isEmpty else { return [] }
        var found: [UUID: TranscriptSegment] = [:]
        for query in [terms.joined(separator: " ")] + terms {
            for s in try await store.searchSegments(query, recordingID: recordingID, limit: limit * 2) { found[s.id] = s }
        }
        let scored = found.values.compactMap { s -> (TranscriptSegment, Int)? in
            let words = Set(TextNormalizer.wordsOnly(TextNormalizer.fold(s.text)).split(separator: " ").map(String.init))
            let score = terms.filter { t in words.contains(t) || words.contains { $0.hasPrefix(t) && t.count >= 4 } }.count
            return score > 0 ? (s, score) : nil
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.start < $1.0.start }.prefix(limit).map(\.0)
    }

    static let expansions: [String: [String]] = [
        "decide": ["decided", "agreed", "decision"], "decision": ["decided", "agreed"], "decided": ["agreed"],
        "agree": ["agreed"], "deadline": ["friday", "week", "tomorrow"], "due": ["friday", "week", "tomorrow"],
        "owner": ["owns", "i'll", "will"], "owns": ["owner"], "task": ["i'll", "action"], "todo": ["i'll", "action"],
        "question": ["who", "what"], "memory": ["megabytes", "ram"], "speed": ["latency", "fast", "slow"],
        "latency": ["slow", "speed"], "benchmark": ["benchmarks"], "benchmarks": ["benchmark"],
        "החלטה": ["הוחלט", "החלטנו", "סגרנו"], "решение": ["решили", "договорились"],
    ]

    static func expandedTerms(_ question: String) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for word in TextNormalizer.contentWords(question) {
            var variants = [word] + (expansions[word] ?? [])
            // Crude English stemming so "benchmarking" finds "benchmark".
            for suffix in ["ing", "ed", "es", "s"] where word.hasSuffix(suffix) && word.count - suffix.count >= 4 {
                variants.append(String(word.dropLast(suffix.count))); break
            }
            for v in variants where seen.insert(v).inserted { out.append(v) }
        }
        return out
    }

    // MARK: - Availability

    func isModelAvailable(language: String?) async -> Bool {
        model.isAvailable(language: language)
    }

    // MARK: - Helpers

    private func speakerNames(_ recordingID: UUID) async throws -> [String: String] {
        let labels = try await store.speakerLabels(recordingID: recordingID)
        return Dictionary(labels.map { ($0.speakerID, $0.displayName) }, uniquingKeysWith: { _, b in b })
    }

    static func dominantLanguage(recording: Recording, segments: [TranscriptSegment]) -> String? {
        var counts: [String: Int] = [:]
        for s in segments { if let l = s.language, !l.isEmpty { counts[l, default: 0] += s.text.count } }
        if let top = counts.max(by: { $0.value < $1.value })?.key { return top }
        if let detected = recording.detectedLanguages.first { return detected }
        return recording.language.isAuto ? nil : recording.language.rawValue
    }
}

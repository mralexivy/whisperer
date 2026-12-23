//
//  EvidenceValidator.swift
//  WhispererIOS
//
//  Spec §6 step 4. Everything a model (or the extractive pass) claims is checked against
//  the frozen segments it was given:
//    - every source id must name a segment of the revision; items left with none are dropped;
//    - an owner survives only when the name literally appears in a cited segment (or is the
//      user-assigned name of a cited segment's speaker; an opaque id such as "S1" never counts); otherwise nil;
//    - a due date survives only when a date phrase appears in a cited segment. A model's
//      paraphrase ("2026-11-27" for "Friday") is cleared, never replaced by another date.
//

import Foundation

nonisolated enum EvidenceValidator {
    nonisolated struct Report: Sendable, Equatable {
        var droppedItems = 0
        var clearedOwners = 0
        var clearedDates = 0
    }

    /// - Parameter speakerNames: speakerID → display name, for owner checks.
    static func validate(_ facts: ExtractedFacts, segments: [TranscriptSegment],
                         speakerNames: [String: String] = [:]) -> (ExtractedFacts, Report) {
        var report = Report()
        let byKey = Dictionary(segments.map { ($0.key.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })

        func resolve(_ ids: [SegmentKey]) -> [SegmentKey] {
            var seen = Set<SegmentKey>()
            return ids.map(TextNormalizer.segmentKey).filter { byKey[$0] != nil && seen.insert($0).inserted }
        }
        func items(_ list: [ExtractedFacts.Item]) -> [ExtractedFacts.Item] {
            list.compactMap { item in
                let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let ids = resolve(item.sourceIDs)
                guard !text.isEmpty, !ids.isEmpty else { report.droppedItems += 1; return nil }
                return .init(text: text, sourceIDs: ids)
            }
        }

        var out = ExtractedFacts()
        out.topics = items(facts.topics)
        out.decisions = items(facts.decisions)
        out.openQuestions = items(facts.openQuestions)
        out.highlights = items(facts.highlights)
        out.actions = facts.actions.compactMap { action in
            let task = action.task.trimmingCharacters(in: .whitespacesAndNewlines)
            let ids = resolve(action.sourceIDs)
            guard !task.isEmpty, !ids.isEmpty else { report.droppedItems += 1; return nil }
            let cited = ids.compactMap { byKey[$0] }

            var owner = action.owner?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let o = owner, !o.isEmpty {
                if !ownerIsGrounded(o, in: cited, speakerNames: speakerNames) { owner = nil; report.clearedOwners += 1 }
            } else { owner = nil }

            var due = action.dueDate?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let d = due, !d.isEmpty {
                let grounded = groundedDate(d, in: cited)
                if grounded == nil { report.clearedDates += 1 }
                due = grounded
            } else { due = nil }

            return .init(task: task, owner: owner, dueDate: due, sourceIDs: ids)
        }
        return (out, report)
    }

    private static let placeholderOwners: Set<String> = ["unknown", "n/a", "none", "tbd", "unassigned", "-", "someone", "team", "everyone"]

    static func ownerIsGrounded(_ owner: String, in cited: [TranscriptSegment], speakerNames: [String: String]) -> Bool {
        guard !placeholderOwners.contains(owner.lowercased()) else { return false }
        for segment in cited {
            if TextNormalizer.containsPhrase(segment.text, owner) { return true }
            if let speaker = segment.speakerID {
                if let name = speakerNames[speaker], TextNormalizer.fold(name) == TextNormalizer.fold(owner) { return true }
            }
        }
        return false
    }

    /// `due` (or its date phrase) when it literally appears in a cited segment, else nil.
    /// Never substitutes a different date found elsewhere in the segment.
    static func groundedDate(_ due: String, in cited: [TranscriptSegment]) -> String? {
        let candidates = [due, DatePhrase.first(in: due)].compactMap { $0 }
        for candidate in candidates where DatePhrase.first(in: candidate) != nil {
            for segment in cited where TextNormalizer.containsPhrase(segment.text, candidate) {
                // The literal match must itself be a date phrase in the segment.
                if DatePhrase.first(in: segment.text) != nil { return candidate }
            }
        }
        return nil
    }
}

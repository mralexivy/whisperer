//
//  SpeakerNaming.swift
//  Whisperer
//
//  Shared helpers for speaker name uniqueness validation and index-keyed mutation.
//  All callers (MeetingManager, MeetingDetailViewModel, MeetingSession, UI) route
//  through here so the comparison rule and array mutation cannot drift apart.
//
//

import Foundation

// MARK: - SpeakerNaming

enum SpeakerNaming {

    /// Trimmed, case- and diacritic-insensitive fold used for all duplicate checks.
    static func normalized(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// Returns the *display* name of the speaker already using `candidate` if one exists,
    /// or nil when the name is free.
    ///
    /// - Parameters:
    ///   - candidate: The proposed new name (trimmed before comparison).
    ///   - roster:    All (speakerIndex, speakerName) pairs for the meeting.
    ///   - excluding: The speakerIndex being renamed — its own current name is never a conflict.
    static func conflictingName(for candidate: String,
                                in roster: [(index: Int, name: String)],
                                excluding index: Int) -> String? {
        let fold = normalized(candidate)
        guard !fold.isEmpty else { return nil }
        return roster.first { $0.index != index && normalized($0.name) == fold }?.name
    }

    /// Indices of speakers that share a normalized name with at least one other speaker.
    /// Used to flag legacy data that already contains duplicates.
    static func duplicateIndices(in roster: [(index: Int, name: String)]) -> Set<Int> {
        var seen: [String: Int] = [:]   // normalized name → first speakerIndex
        var dupes: Set<Int> = []
        for (idx, name) in roster {
            let key = normalized(name)
            if let prior = seen[key] {
                dupes.insert(prior)
                dupes.insert(idx)
            } else {
                seen[key] = idx
            }
        }
        return dupes
    }
}

// MARK: - Merge

/// Which voice a card belongs to — what a merge changes and its undo puts back.
nonisolated struct SpeakerLabel: Equatable, Sendable {
    let index: Int
    let name: String
}

/// Two labels that are one person: everything `source` said becomes `target`'s.
nonisolated struct SpeakerMerge: Equatable, Sendable {
    let source: String
    let target: String
}

// MARK: - Array<MeetingSegment> helpers

extension Array where Element == MeetingSegment {

    /// Speakers renumbered by first appearance: whoever speaks first is index 0 / "Speaker 1",
    /// the next new voice index 1 / "Speaker 2", and so on.
    ///
    /// Meetings recorded before `MeetingSpeakerCoordinator` mapped diarizer slots to display
    /// order stored the raw slot, so they can open on "Speaker 2". Applied wherever a stored
    /// transcript is read or rewritten, so reads and renames (keyed by index) always agree.
    /// Custom names are kept; only the default "Speaker N" names follow the new number.
    /// Idempotent, and a no-op for meetings already in order.
    func normalizedSpeakerOrder() -> [MeetingSegment] {
        var ordinal: [Int: Int] = [:]
        for segment in sorted(by: { $0.timestamp < $1.timestamp }) where ordinal[segment.speakerIndex] == nil {
            ordinal[segment.speakerIndex] = ordinal.count
        }
        guard ordinal.contains(where: { $0.key != $0.value }) else { return self }
        return map { segment in
            var copy = segment
            let shown = ordinal[segment.speakerIndex] ?? segment.speakerIndex
            copy.speakerIndex = shown
            if Self.isDefaultSpeakerName(segment.speakerName) {
                copy.speakerName = "Speaker \(shown + 1)"
            }
            return copy
        }
    }

    /// Every voice in the transcript with the name it carries, in order of first appearance.
    var speakerRoster: [(index: Int, name: String)] {
        var seen = Set<Int>()
        return compactMap { seen.insert($0.speakerIndex).inserted ? ($0.speakerIndex, $0.speakerName) : nil }
    }

    /// "Speaker 3" — the generated label, as opposed to a name the user typed.
    static func isDefaultSpeakerName(_ name: String) -> Bool {
        guard name.hasPrefix("Speaker ") else { return false }
        return Int(name.dropFirst("Speaker ".count)) != nil
    }

    var speakerLabels: [UUID: SpeakerLabel] {
        Dictionary(map { ($0.id, SpeakerLabel(index: $0.speakerIndex, name: $0.speakerName)) }, uniquingKeysWith: { first, _ in first })
    }

    /// Applied in order. Matched by name, because two names can sit on one voice number.
    mutating func merge(_ merges: [SpeakerMerge]) {
        for merge in merges where merge.source != merge.target {
            guard let index = first(where: { $0.speakerName == merge.target })?.speakerIndex else { continue }
            for i in indices where self[i].speakerName == merge.source {
                self[i].speakerIndex = index
                self[i].speakerName = merge.target
            }
        }
    }

    mutating func restore(_ labels: [UUID: SpeakerLabel]) {
        for i in indices {
            guard let label = labels[self[i].id] else { continue }
            self[i].speakerIndex = label.index
            self[i].speakerName = label.name
        }
    }

    /// Renames every segment belonging to `speakerIndex` to `name`.
    mutating func renameSpeaker(index speakerIndex: Int, to name: String) {
        for i in self.indices where self[i].speakerIndex == speakerIndex {
            self[i].speakerName = name
        }
    }
}

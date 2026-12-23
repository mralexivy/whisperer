//
//  TranscriptEditorModel.swift
//  WhispererIOS
//
//  Edit operations for S10. Raw ASR text is never overwritten: edits live in
//  `editedText`. Every operation registers its inverse with an UndoManager.
//  Pure helpers (merge / split / replace / copy formatting) are static so they
//  can be unit tested.
//

import Foundation
import Observation

@MainActor @Observable
final class TranscriptEditorModel {
    private(set) var recordingID: UUID?
    private(set) var revisionID: UUID?
    private(set) var segments: [TranscriptSegment] = []
    private(set) var labels: [SpeakerLabel] = []
    private(set) var isLoaded = false
    /// Bumped after every change so toolbar undo/redo state refreshes.
    private(set) var undoVersion = 0
    var lastError: String?

    @ObservationIgnored let undoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 100
        return manager
    }()
    @ObservationIgnored private var library: (any LibraryStore)?

    var canUndo: Bool { _ = undoVersion; return undoManager.canUndo }
    var canRedo: Bool { _ = undoVersion; return undoManager.canRedo }
    var speakerOrder: [String] { SpeakerNames.order(of: segments) }

    func speakerName(_ id: String?) -> String? { SpeakerNames.name(for: id, labels: labels, order: speakerOrder) }

    func load(_ recordingID: UUID, library: any LibraryStore) async {
        self.library = library
        self.recordingID = recordingID
        do {
            guard let rec = try await library.recording(recordingID), let rev = rec.currentRevisionID else {
                isLoaded = true
                return
            }
            revisionID = rev
            segments = try await library.segments(revisionID: rev).sorted { $0.start < $1.start }
            labels = try await library.speakerLabels(recordingID: recordingID)
        } catch {
            lastError = String(localized: "The transcript couldn't be loaded.")
            Logger.error("Editor load failed: \(type(of: error))", subsystem: .ui)
        }
        isLoaded = true
    }

    // MARK: Text

    func commitText(_ segmentID: UUID, text: String) {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        let old = segments[index].editedText
        let new: String? = text == segments[index].rawText ? nil : text
        guard old != new else { return }
        setEditedText(segmentID, new, undoTo: old, name: "Edit")
    }

    func revertToOriginal(_ segmentID: UUID) {
        guard let segment = segments.first(where: { $0.id == segmentID }), segment.editedText != nil else { return }
        setEditedText(segmentID, nil, undoTo: segment.editedText, name: String(localized: "Revert"))
    }

    private func setEditedText(_ id: UUID, _ value: String?, undoTo old: String?, name: String) {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].editedText = value
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.setEditedText(id, old, undoTo: value, name: name) }
        }
        undoManager.setActionName(name)
        markChanged()
        let library = library
        Task { [weak self] in
            do { try await library?.updateSegmentText(id, editedText: value) } catch { self?.saveFailed(error) }
        }
    }

    // MARK: Structure

    func merge(withNext segmentID: UUID) {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        guard let merged = Self.merged(segments, at: index) else { return }
        applySnapshot(merged, name: String(localized: "Merge"))
    }

    func split(_ segmentID: UUID, at offset: Int) {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }),
              let result = Self.split(segments, at: index, offset: offset) else { return }
        applySnapshot(result, name: String(localized: "Split"))
    }

    func replaceAll(_ find: String, with replacement: String) {
        let result = Self.replacingAll(segments, find: find, with: replacement)
        guard result != segments else { return }
        applySnapshot(result, name: String(localized: "Replace All"))
    }

    private func applySnapshot(_ new: [TranscriptSegment], name: String) {
        let old = segments
        segments = new
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.applySnapshot(old, name: name) }
        }
        undoManager.setActionName(name)
        markChanged()
        guard let revisionID else { return }
        let library = library
        Task { [weak self] in
            do { try await library?.replaceSegments(revisionID: revisionID, with: new) } catch { self?.saveFailed(error) }
        }
    }

    // MARK: Speakers

    func renameSpeaker(_ speakerID: String, to name: String) {
        guard let recordingID else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = labels.first(where: { $0.speakerID == speakerID })?.displayName ?? ""
        guard trimmed != previous else { return }
        setLabel(SpeakerLabel(recordingID: recordingID, speakerID: speakerID, displayName: trimmed), previous: previous)
    }

    private func setLabel(_ label: SpeakerLabel, previous: String) {
        labels.removeAll { $0.speakerID == label.speakerID }
        labels.append(label)
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                var old = label
                old.displayName = previous
                target.setLabel(old, previous: label.displayName)
            }
        }
        undoManager.setActionName(String(localized: "Rename Speaker"))
        undoVersion &+= 1
        let library = library
        Task { [weak self] in
            do { try await library?.setSpeakerLabel(label) } catch { self?.saveFailed(error) }
        }
    }

    func undo() { undoManager.undo(); undoVersion &+= 1 }
    func redo() { undoManager.redo(); undoVersion &+= 1 }

    private func markChanged() {
        undoVersion &+= 1
        if let recordingID { TranscriptEditStamp.markEdited(recordingID) }
    }

    private func saveFailed(_ error: Error) {
        lastError = String(localized: "Your last change couldn't be saved. Please try again.")
        Logger.error("Editor save failed: \(type(of: error))", subsystem: .ui)
    }

    // MARK: Copy

    func copyText(_ ids: Set<UUID>?, timestamps: Bool) -> String {
        let chosen = ids.map { set in segments.filter { set.contains($0.id) } } ?? segments
        return Self.format(chosen, timestamps: timestamps, speaker: { self.speakerName($0) })
    }

    // MARK: Pure helpers

    nonisolated static func merged(_ segments: [TranscriptSegment], at index: Int) -> [TranscriptSegment]? {
        guard segments.indices.contains(index), segments.indices.contains(index + 1) else { return nil }
        var list = segments
        let a = list[index], b = list[index + 1]
        var joined = a
        joined.end = max(a.end, b.end)
        joined.rawText = join(a.rawText, b.rawText)
        joined.editedText = (a.editedText != nil || b.editedText != nil) ? join(a.text, b.text) : nil
        joined.confidence = a.confidence.flatMap { ca in b.confidence.map { min(ca, $0) } }
        list[index] = joined
        list.remove(at: index + 1)
        return list
    }

    /// Splits display text at `offset` (characters). The first half keeps the id and key;
    /// the second gets a derived key ("s4" → "s4.1"). Times are split proportionally.
    nonisolated static func split(_ segments: [TranscriptSegment], at index: Int, offset: Int) -> [TranscriptSegment]? {
        guard segments.indices.contains(index) else { return nil }
        let s = segments[index]
        let text = s.text
        guard offset > 0, offset < text.count else { return nil }
        let cut = text.index(text.startIndex, offsetBy: offset)
        let head = String(text[..<cut]).trimmingCharacters(in: .whitespaces)
        let tail = String(text[cut...]).trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty, !tail.isEmpty else { return nil }
        let fraction = Double(offset) / Double(text.count)
        let mid = s.start + (s.end - s.start) * fraction

        var first = s
        var second = s
        first.end = mid
        second.id = UUID()
        second.start = mid
        second.key = uniqueKey(base: s.key, existing: Set(segments.map(\.key)))
        if s.editedText == nil {
            // Unedited: split the raw text itself, nothing is lost.
            first.rawText = head
            second.rawText = tail
        } else {
            // Edited: the first half keeps the whole original for "Show original".
            first.editedText = head
            second.rawText = ""
            second.editedText = tail
        }
        var list = segments
        list[index] = first
        list.insert(second, at: index + 1)
        return list
    }

    nonisolated static func uniqueKey(base: SegmentKey, existing: Set<SegmentKey>) -> SegmentKey {
        var n = 1
        while existing.contains("\(base).\(n)") { n += 1 }
        return "\(base).\(n)"
    }

    nonisolated static func matchCount(_ segments: [TranscriptSegment], find: String) -> (matches: Int, segments: Int) {
        guard !find.isEmpty else { return (0, 0) }
        var total = 0, touched = 0
        for s in segments {
            let n = occurrences(of: find, in: s.text)
            total += n
            if n > 0 { touched += 1 }
        }
        return (total, touched)
    }

    nonisolated static func replacingAll(_ segments: [TranscriptSegment], find: String, with replacement: String) -> [TranscriptSegment] {
        guard !find.isEmpty else { return segments }
        return segments.map { s in
            guard occurrences(of: find, in: s.text) > 0 else { return s }
            var copy = s
            let replaced = s.text.replacingOccurrences(of: find, with: replacement, options: [.caseInsensitive])
            copy.editedText = replaced == s.rawText ? nil : replaced
            return copy
        }
    }

    nonisolated static func occurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var range = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, options: [.caseInsensitive], range: range) {
            count += 1
            range = found.upperBound..<haystack.endIndex
        }
        return count
    }

    nonisolated static func format(_ segments: [TranscriptSegment], timestamps: Bool,
                                   speaker: (String?) -> String?) -> String {
        segments.map { s in
            var prefix = ""
            if timestamps { prefix += "[\(stamp(s.start))] " }
            if let name = speaker(s.speakerID) { prefix += "\(name): " }
            return prefix + s.text
        }.joined(separator: timestamps ? "\n" : "\n\n")
    }

    nonisolated static func stamp(_ seconds: TimeInterval) -> String {
        let t = Int(seconds.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%02d:%02d", t / 60, t % 60)
    }

    private nonisolated static func join(_ a: String, _ b: String) -> String {
        [a, b].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

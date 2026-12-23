//
//  DetailSupport.swift
//  WhispererIOS
//
//  Small pieces shared by Meeting Detail, Ask Meeting, Transcript Editor, Library
//  and Export: the "focus this segment" hand-off, the edit timestamp used for the
//  stale-notes indicator, evidence chips and a UIActivityViewController wrapper
//  with a completion callback (so temp export files are removed after sharing).
//

import SwiftUI
import UIKit

// MARK: - Focus hand-off

/// One-shot request "open recording X at segment Y" (from search hits and Ask
/// Meeting evidence). The detail screen consumes it on appear / change.
@MainActor @Observable
final class DetailFocusCenter {
    static let shared = DetailFocusCenter()
    struct Request: Equatable {
        var recordingID: UUID
        var segmentKey: SegmentKey
        var token = UUID()
    }
    var request: Request?

    func focus(_ recordingID: UUID, segment key: SegmentKey) {
        request = Request(recordingID: recordingID, segmentKey: key)
    }

    func consume(for recordingID: UUID) -> SegmentKey? {
        guard let request, request.recordingID == recordingID else { return nil }
        self.request = nil
        return request.segmentKey
    }
}

extension Router {
    /// The path of the tab currently on screen.
    var currentPath: [Destination] {
        switch tab {
        case .home: homePath
        case .library: libraryPath
        case .settings: settingsPath
        }
    }

    /// Shows recording `id` at `key`: pops back to it when the detail is directly
    /// below the current screen, otherwise pushes it.
    func showRecording(_ id: UUID, at key: SegmentKey?, popIfBelow dismiss: (() -> Void)? = nil) {
        if let key { DetailFocusCenter.shared.focus(id, segment: key) }
        let path = currentPath
        if let dismiss, path.count >= 2, path[path.count - 2] == .recording(id) {
            dismiss()
        } else {
            open(.recording(id))
        }
    }
}

// MARK: - Stale notes

/// Remembers when the user last edited a transcript, so notes generated before
/// that moment can be flagged "may be out of date". Content-free (dates only).
nonisolated enum TranscriptEditStamp {
    private static func key(_ id: UUID) -> String { "ios.transcriptEditedAt.\(id.uuidString)" }
    static func markEdited(_ recordingID: UUID, at date: Date = Date(), defaults: UserDefaults = .standard) {
        defaults.set(date.timeIntervalSince1970, forKey: key(recordingID))
    }
    static func lastEdit(_ recordingID: UUID, defaults: UserDefaults = .standard) -> Date? {
        let value = defaults.double(forKey: key(recordingID))
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }
    /// Notes are stale when they were built on another revision, or the revision has
    /// user edits newer than the notes (unknown edit time counts as newer).
    static func isStale(artifact: ArtifactRecord, revision: TranscriptRevision?, recording: Recording,
                        defaults: UserDefaults = .standard) -> Bool {
        if let current = recording.currentRevisionID, current != artifact.revisionID { return true }
        guard let revision, revision.hasUserEdits else { return false }
        guard let edited = lastEdit(recording.id, defaults: defaults) else { return true }
        return edited > artifact.createdAt
    }
}

// MARK: - Speaker names

enum SpeakerNames {
    /// User label, else "Speaker N" (N = order of first appearance). nil when
    /// diarization produced no speaker — never invented.
    static func name(for speakerID: String?, labels: [SpeakerLabel], order: [String]) -> String? {
        guard let speakerID else { return nil }
        if let label = labels.first(where: { $0.speakerID == speakerID }), !label.displayName.isEmpty {
            return label.displayName
        }
        if let index = order.firstIndex(of: speakerID) { return String(localized: "Speaker \(index + 1)") }
        return String(localized: "Speaker")
    }

    static func order(of segments: [TranscriptSegment]) -> [String] {
        var seen: [String] = []
        for case let id? in segments.map(\.speakerID) where !seen.contains(id) { seen.append(id) }
        return seen
    }
}

// MARK: - Evidence chip

struct EvidenceChips: View {
    let sourceIDs: [SegmentKey]
    let segmentsByKey: [SegmentKey: TranscriptSegment]
    let onTap: (SegmentKey) -> Void

    var body: some View {
        if let key = sourceIDs.first(where: { segmentsByKey[$0] != nil }), let segment = segmentsByKey[key] {
            HStack(spacing: Space.xs) {
                Button { onTap(key) } label: {
                    Label(Formatters.duration(segment.start), systemImage: "quote.bubble")
                        .font(TypeRole.metadata.monospacedDigit())
                        .padding(.horizontal, Space.xs)
                        .padding(.vertical, Space.xxs)
                        .frame(minHeight: 32)
                        .background(Palette.accent.opacity(0.12), in: Capsule())
                        .foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain)
                .contentShape(Capsule())
                .accessibilityLabel("Evidence at \(Formatters.duration(segment.start))")
                .accessibilityHint("Plays the recording from here and shows it in the transcript")
                if sourceIDs.count > 1 {
                    Text("+\(sourceIDs.count - 1)")
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.textSecondary)
                        .accessibilityLabel("\(sourceIDs.count - 1) more sources")
                }
            }
        } else if !sourceIDs.isEmpty {
            Label("Source not found", systemImage: "questionmark.circle")
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.textSecondary)
        }
    }
}

// MARK: - Share sheet

/// Presents `UIActivityViewController` and reports when it finished (shared or
/// canceled), so callers can delete temp files.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onComplete() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Identifiable wrapper so a URL can drive `.sheet(item:)`.
struct SharedFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

// MARK: - Notes as text

enum NotesText {
    /// Plain-text notes for "Share notes" (no source references).
    static func render(_ record: ArtifactRecord, title: String) -> String {
        let a = record.artifact
        var out = "\(title)\n"
        if record.provider == .extractive { out += String(localized: "Basic notes") + "\n" }
        if !a.summary.isEmpty { out += "\n" + String(localized: "Summary") + "\n\(a.summary)\n" }
        func section(_ name: String, _ items: [EvidenceItem]) {
            guard !items.isEmpty else { return }
            out += "\n\(name)\n" + items.map { "• \($0.text)" }.joined(separator: "\n") + "\n"
        }
        section(String(localized: "Topics"), a.topics)
        section(String(localized: "Decisions"), a.decisions)
        if !a.actions.isEmpty {
            out += "\n" + String(localized: "Action items") + "\n"
            out += a.actions.map { item in
                var line = "\(item.isDone ? "☑" : "☐") \(item.task)"
                if let owner = item.owner { line += " — \(owner)" }
                if let due = item.dueDate { line += " (" + String(localized: "due \(due)") + ")" }
                return line
            }.joined(separator: "\n") + "\n"
        }
        section(String(localized: "Open questions"), a.openQuestions)
        section(String(localized: "Highlights"), a.highlights)
        return out
    }
}

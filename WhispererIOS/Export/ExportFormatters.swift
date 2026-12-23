//
//  ExportFormatters.swift
//  WhispererIOS
//
//  Pure text renderers for every text export format (spec S13). Kept free of I/O so the
//  timestamp, numbering and JSON-shape rules are unit-testable.
//

import Foundation

/// Everything an export needs, loaded once from the store.
nonisolated struct ExportDocument: Sendable {
    var recording: Recording
    var segments: [TranscriptSegment]
    var speakerNames: [String: String]
    var artifact: ArtifactRecord?

    func speaker(_ segment: TranscriptSegment) -> String? {
        guard let id = segment.speakerID else { return nil }
        let name = (speakerNames[id] ?? id).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

nonisolated enum ExportFormatters {

    // MARK: Timestamps

    /// `HH:MM:SS,mmm` (SRT) or `HH:MM:SS.mmm` (WebVTT). Negative times clamp to zero.
    static func subtitleTime(_ t: TimeInterval, separator: Character) -> String {
        let totalMS = Int((max(0, t) * 1000).rounded())
        let h = totalMS / 3_600_000, m = (totalMS / 60_000) % 60, s = (totalMS / 1000) % 60, ms = totalMS % 1000
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, String(separator), ms)
    }

    /// `[MM:SS]` under an hour, `[H:MM:SS]` after.
    static func clock(_ t: TimeInterval) -> String {
        let total = Int(max(0, t))
        let h = total / 3600, m = (total / 60) % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    private static func cues(_ doc: ExportDocument) -> [TranscriptSegment] {
        doc.segments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// A cue ends where it ends, or at least 0.5 s after it starts (zero-length cues are
    /// dropped by some players).
    private static func cueEnd(_ s: TranscriptSegment) -> TimeInterval { max(s.end, s.start + 0.5) }

    // MARK: Subtitles

    static func srt(_ doc: ExportDocument, options: ExportOptions) -> String {
        cues(doc).enumerated().map { i, s in
            let prefix = options.includeSpeakers ? doc.speaker(s).map { "\($0): " } ?? "" : ""
            return "\(i + 1)\n\(subtitleTime(s.start, separator: ",")) --> \(subtitleTime(cueEnd(s), separator: ","))\n\(prefix)\(singleLine(s.text))\n"
        }.joined(separator: "\n")
    }

    static func vtt(_ doc: ExportDocument, options: ExportOptions) -> String {
        let body = cues(doc).enumerated().map { i, s in
            let text = vttEscape(singleLine(s.text))
            let line = options.includeSpeakers ? doc.speaker(s).map { "<v \(vttEscape($0))>\(text)" } ?? text : text
            return "\(i + 1)\n\(subtitleTime(s.start, separator: ".")) --> \(subtitleTime(cueEnd(s), separator: "."))\n\(line)\n"
        }.joined(separator: "\n")
        return "WEBVTT\n\n" + body
    }

    private static func singleLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "-->", with: "->")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func vttEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: Plain text / Markdown

    static func refs(_ ids: [SegmentKey], _ options: ExportOptions) -> String {
        options.includeSourceReferences && !ids.isEmpty ? " [" + ids.joined(separator: ", ") + "]" : ""
    }

    private static func header(_ doc: ExportDocument) -> (title: String, meta: String) {
        let date = doc.recording.createdAt.formatted(date: .abbreviated, time: .shortened)
        return (doc.recording.title, "\(date) · \(clock(doc.recording.duration))")
    }

    static func plainText(_ doc: ExportDocument, options: ExportOptions) -> String {
        var out: [String] = []
        let (title, meta) = header(doc)
        out += [title, meta, ""]
        if let a = doc.artifact?.artifact {
            for section in notesSections(a, options) {
                switch section.body {
                case .paragraph(let text): out += [section.title, text, ""]
                case .bullets(let lines): out += [section.title] + lines.map { "- \($0)" } + [""]
                }
            }
        }
        out.append(String(localized: "Transcript"))
        out += transcriptLines(doc, options: options, bold: false)
        return out.joined(separator: "\n") + "\n"
    }

    static func markdown(_ doc: ExportDocument, options: ExportOptions) -> String {
        var out: [String] = []
        let (title, meta) = header(doc)
        out += ["# \(mdEscapeLine(title))", "", "_\(meta)_", ""]
        if let a = doc.artifact?.artifact {
            for section in notesSections(a, options) {
                switch section.body {
                case .paragraph(let text): out += ["## " + section.title, "", text, ""]
                case .bullets(let lines): out += ["## " + section.title, ""] + lines.map { "- \($0)" } + [""]
                }
            }
        }
        out += ["## " + String(localized: "Transcript"), ""]
        out += transcriptLines(doc, options: options, bold: true).flatMap { [$0, ""] }
        return out.joined(separator: "\n")
    }

    nonisolated struct NotesSection {
        enum Body { case paragraph(String), bullets([String]) }
        var title: String
        var body: Body
    }

    /// The notes sections every text format shares. `includeSummary` gates the whole notes
    /// block (summary, topics, decisions, open questions, highlights); `includeActions` gates
    /// the action items. Empty sections are omitted; the order is the notes' own.
    static func notesSections(_ a: MeetingArtifact, _ options: ExportOptions) -> [NotesSection] {
        func bullets(_ list: [EvidenceItem]) -> [String] { list.map { "\($0.text)\(refs($0.sourceIDs, options))" } }
        var out: [NotesSection] = []
        if options.includeSummary {
            if !a.summary.isEmpty { out.append(.init(title: String(localized: "Summary"), body: .paragraph(a.summary))) }
            if !a.topics.isEmpty { out.append(.init(title: String(localized: "Topics"), body: .bullets(bullets(a.topics)))) }
            if !a.decisions.isEmpty { out.append(.init(title: String(localized: "Decisions"), body: .bullets(bullets(a.decisions)))) }
        }
        if options.includeActions, !a.actions.isEmpty {
            out.append(.init(title: String(localized: "Action items"), body: .bullets(a.actions.map {
                "[\($0.isDone ? "x" : " ")] \(actionLine($0))\(refs($0.sourceIDs, options))"
            })))
        }
        if options.includeSummary {
            if !a.openQuestions.isEmpty { out.append(.init(title: String(localized: "Open questions"), body: .bullets(bullets(a.openQuestions)))) }
            if !a.highlights.isEmpty { out.append(.init(title: String(localized: "Highlights"), body: .bullets(bullets(a.highlights)))) }
        }
        return out
    }

    private static func mdEscapeLine(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: " ") }

    static func actionLine(_ a: ActionItem) -> String {
        var parts = [a.task]
        if let owner = a.owner { parts.append("— \(owner)") }
        if let due = a.dueDate { parts.append("(" + String(localized: "due \(due)") + ")") }
        return parts.joined(separator: " ")
    }

    static func transcriptLines(_ doc: ExportDocument, options: ExportOptions, bold: Bool) -> [String] {
        cues(doc).map { s in
            var prefix = ""
            if options.includeTimestamps { prefix += "[\(clock(s.start))] " }
            if options.includeSpeakers, let name = doc.speaker(s) { prefix += bold ? "**\(name):** " : "\(name): " }
            if options.includeSourceReferences { prefix += "(\(s.key)) " }
            return prefix + s.text
        }
    }

    // MARK: JSON (spec §6 shape + segments)

    nonisolated struct JSONExport: Codable, Equatable {
        nonisolated struct Item: Codable, Equatable { var text: String; var source_ids: [String] }
        nonisolated struct Action: Codable, Equatable {
            var task: String; var owner: String?; var due_date: String?; var done: Bool; var source_ids: [String]

            /// Unknown owner / date are explicit nulls, never missing keys (spec §6).
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(task, forKey: .task)
                try c.encode(owner, forKey: .owner)
                try c.encode(due_date, forKey: .due_date)
                try c.encode(done, forKey: .done)
                try c.encode(source_ids, forKey: .source_ids)
            }
        }
        nonisolated struct Notes: Codable, Equatable {
            var summary: String
            var topics: [Item]; var decisions: [Item]; var actions: [Action]
            var open_questions: [Item]; var highlights: [Item]
            var provider: String; var prompt_version: String; var revision_id: String
        }
        nonisolated struct Segment: Codable, Equatable {
            var id: String; var start: Double; var end: Double; var speaker: String?; var language: String?; var text: String
        }
        var format: String
        var recording_id: String
        var title: String
        var created_at: String
        var duration: Double
        var languages: [String]
        var notes: Notes?
        var segments: [Segment]
    }

    static func json(_ doc: ExportDocument, options: ExportOptions) throws -> Data {
        let iso = ISO8601DateFormatter()
        var notes: JSONExport.Notes?
        if let record = doc.artifact, options.includeSummary || options.includeActions {
            let a = record.artifact
            func items(_ list: [EvidenceItem]) -> [JSONExport.Item] { list.map { .init(text: $0.text, source_ids: $0.sourceIDs) } }
            notes = .init(summary: options.includeSummary ? a.summary : "",
                          topics: options.includeSummary ? items(a.topics) : [],
                          decisions: options.includeSummary ? items(a.decisions) : [],
                          actions: options.includeActions ? a.actions.map {
                              .init(task: $0.task, owner: $0.owner, due_date: $0.dueDate, done: $0.isDone, source_ids: $0.sourceIDs)
                          } : [],
                          open_questions: options.includeSummary ? items(a.openQuestions) : [],
                          highlights: options.includeSummary ? items(a.highlights) : [],
                          provider: record.provider.rawValue, prompt_version: record.promptVersion,
                          revision_id: record.revisionID.uuidString)
        }
        let export = JSONExport(
            format: "whisperer-ios-1", recording_id: doc.recording.id.uuidString, title: doc.recording.title,
            created_at: iso.string(from: doc.recording.createdAt), duration: doc.recording.duration,
            languages: doc.recording.detectedLanguages, notes: notes,
            segments: cues(doc).map {
                .init(id: $0.key, start: rounded($0.start), end: rounded($0.end),
                      speaker: options.includeSpeakers ? doc.speaker($0) : nil, language: $0.language, text: $0.text)
            })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(export)
    }

    private static func rounded(_ t: Double) -> Double { (t * 1000).rounded() / 1000 }

    // MARK: File names

    /// Safe on every file system: no path separators, reserved or control characters,
    /// no leading dot, at most 80 characters. Unicode letters (Hebrew, Cyrillic) are kept.
    static func sanitizedFileName(_ title: String) -> String {
        let banned = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters).union(.newlines)
        var name = String(String.UnicodeScalarView(title.unicodeScalars.map { banned.contains($0) ? " " : $0 }))
        name = name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        while name.hasPrefix(".") { name.removeFirst() }
        name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        return name.isEmpty ? "Recording" : name
    }
}

//
//  QuickSearchIndex.swift
//  Whisperer
//
//  Search across both stores for the Quick Search panel. Every word of the query must appear somewhere in a
//  recording (title, text or notes), in any order.
//

import CoreData
import Foundation

nonisolated enum QuickKind: String, CaseIterable, Sendable {
    case meeting, dictation, file, action

    var sectionTitle: String {
        switch self {
        case .meeting: return "MEETINGS"
        case .dictation: return "DICTATIONS"
        case .file: return "FILES"
        case .action: return "ACTIONS"
        }
    }
}

nonisolated enum QuickAction: String, CaseIterable, Sendable {
    case startMeeting, transcribeFile, openDictionary, openWorkspace, openSettings

    var title: String {
        switch self {
        case .startMeeting: return "Start a meeting recording"
        case .transcribeFile: return "Transcribe a file"
        case .openDictionary: return "Open Dictionary"
        case .openWorkspace: return "Open Workspace"
        case .openSettings: return "Open Settings"
        }
    }

    var detail: String {
        switch self {
        case .startMeeting: return "Record your microphone and the call audio."
        case .transcribeFile: return "Pick an audio or video file to transcribe."
        case .openDictionary: return "Edit words Whisperer should spell your way."
        case .openWorkspace: return "Your recordings, meetings and files."
        case .openSettings: return "Shortcuts, languages and storage."
        }
    }
}

nonisolated struct QuickHit: Identifiable, Equatable, Sendable {
    let id: String
    var kind: QuickKind
    var title: String
    var snippet: String
    var recording: RecordingID?
    var date: Date?
    var duration: Double = 0
    /// Seconds into the recording where the match is, for meetings.
    var time: Double?
    /// What Copy and Paste take: the whole dictation or file text, or a meeting's matched passage.
    var text: String = ""
    var action: QuickAction?
    var titleMatches = false

    static func action(_ action: QuickAction) -> QuickHit {
        QuickHit(id: "action:\(action.rawValue)", kind: .action, title: action.title, snippet: action.detail, action: action)
    }
}

nonisolated enum QuickSearchIndex {
    static let limitPerKind = 40
    static let recentPerKind = 5

    static func terms(_ query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func actions(matching query: String) -> [QuickHit] {
        let words = terms(query)
        return QuickAction.allCases
            .filter { action in words.allSatisfy { RecordingSnippet.contains(action.title + " " + action.detail, $0) } }
            .map(QuickHit.action)
    }

    /// Meetings, then dictations, then files, each with title matches first and then newest first. An empty
    /// query gives the most recent few of each.
    static func search(_ query: String, database: HistoryDatabase = .shared) async -> [QuickHit] {
        let words = terms(query)
        let meetings = await searchMeetings(words, database: database)
        let dictations = await searchHistory(words, kind: .dictation, database: database)
        let files = await searchHistory(words, kind: .files, database: database)
        return meetings + dictations + files + actions(matching: query)
    }

    private static func ranked(_ hits: [QuickHit]) -> [QuickHit] {
        hits.sorted {
            if $0.titleMatches != $1.titleMatches { return $0.titleMatches }
            return ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
        }
    }

    // MARK: Dictations and files

    private static func searchHistory(_ words: [String], kind: HistoryKindScope, database: HistoryDatabase) async -> [QuickHit] {
        let context = database.newBackgroundContext()
        return await context.perform {
            let request = TranscriptionEntity.fetchRequest()
            var predicates = [HistoryManager.predicate(filter: .all, kind: kind, query: nil, range: nil)]
            predicates += words.map { HistoryManager.predicate(filter: .all, kind: .any, query: $0, range: nil) }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
            request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
            request.fetchLimit = words.isEmpty ? recentPerKind : limitPerKind
            let hits = ((try? context.fetch(request)) ?? []).map { entity -> QuickHit in
                let text = entity.editedTranscription ?? entity.aiEnhancedText ?? entity.transcription
                let title = entity.title ?? TranscriptDocument.derivedTitle(from: text)
                let matched = words.first { RecordingSnippet.contains(text, $0) }
                let snippet = matched.map { RecordingSnippet.around($0, in: text) }
                    ?? String(text.prefix(140)).replacingOccurrences(of: "\n", with: " ")
                return QuickHit(
                    id: RecordingID.dictation(entity.id).key, kind: kind == .files ? .file : .dictation,
                    title: title, snippet: snippet, recording: .dictation(entity.id), date: entity.timestamp,
                    duration: entity.duration, text: text,
                    titleMatches: !words.isEmpty && words.allSatisfy { RecordingSnippet.contains(title, $0) })
            }
            return ranked(hits)
        }
    }

    // MARK: Meetings

    private static func searchMeetings(_ words: [String], database: HistoryDatabase) async -> [QuickHit] {
        let context = database.newBackgroundContext()
        return await context.perform {
            let request = MeetingEntity.fetchRequest()
            request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]
            // The text lives in JSON, so the store only narrows; the decoded text is checked below (a raw
            // match also hits JSON field names such as "speakerName").
            if !words.isEmpty {
                request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: words.map { word in
                    var any = [NSPredicate(format: "title CONTAINS[cd] %@", word)]
                    for spelling in RecordingSnippet.jsonSpellings(of: word) {
                        any.append(NSPredicate(format: "segmentsJSON CONTAINS[cd] %@", spelling))
                        any.append(NSPredicate(format: "notesJSON CONTAINS[cd] %@", spelling))
                    }
                    return NSCompoundPredicate(orPredicateWithSubpredicates: any)
                })
            } else {
                request.fetchLimit = recentPerKind
            }
            request.fetchBatchSize = 20
            let decoder = JSONDecoder()
            var hits: [QuickHit] = []
            for entity in (try? context.fetch(request)) ?? [] {
                guard hits.count < limitPerKind else { break }
                let segments = entity.segmentsJSON?.data(using: .utf8)
                    .flatMap { try? decoder.decode([MeetingSegment].self, from: $0) } ?? []
                let notes = entity.notesJSON?.data(using: .utf8)
                    .flatMap { try? decoder.decode([MeetingNote].self, from: $0) } ?? []
                let title = entity.title
                let everything = [title] + segments.map(\.text) + notes.map(\.text)
                guard words.allSatisfy({ word in everything.contains { RecordingSnippet.contains($0, word) } }) else { continue }

                // Prefer the segment holding the most of the query.
                let best = words.isEmpty ? nil : segments
                    .map { segment in (segment, words.filter { RecordingSnippet.contains(segment.text, $0) }.count) }
                    .filter { $0.1 > 0 }
                    .max { $0.1 < $1.1 }?.0
                let note = notes.first { note in words.contains { RecordingSnippet.contains(note.text, $0) } }
                let matched = best?.text ?? note?.text
                let snippet: String
                if let matched, let word = words.first(where: { RecordingSnippet.contains(matched, $0) }) {
                    snippet = RecordingSnippet.around(word, in: matched)
                } else {
                    snippet = String((segments.first?.text ?? "").prefix(140))
                }
                hits.append(QuickHit(
                    id: RecordingID.meeting(entity.id).key, kind: .meeting, title: title, snippet: snippet,
                    recording: .meeting(entity.id), date: entity.createdAt, duration: entity.duration,
                    time: best?.timestamp, text: matched ?? segments.prefix(20).map(\.text).joined(separator: " "),
                    titleMatches: !words.isEmpty && words.allSatisfy { RecordingSnippet.contains(title, $0) }))
            }
            return ranked(hits)
        }
    }
}

//
//  TranscriptChunker.swift
//  WhispererIOS
//
//  Spec §6 step 2. Cuts a frozen revision into chunks that fit the on-device model's
//  window. A chunk closes at the character budget; once it is 70% full it also closes
//  early at a long pause (a likely topic change). Consecutive chunks share `overlap`
//  segments so a decision spanning the cut is seen whole at least once; the merge step
//  dedupes the repeats.
//

import Foundation

nonisolated struct TranscriptChunk: Sendable, Equatable {
    var segments: [TranscriptSegment]
    var keys: Set<SegmentKey> { Set(segments.map(\.key)) }
}

nonisolated enum TranscriptChunker {
    static let pauseSeconds: TimeInterval = 20

    static func chunks(_ segments: [TranscriptSegment], maxChars: Int, overlap: Int = 2,
                       speakerNames: [String: String] = [:]) -> [TranscriptChunk] {
        let ordered = segments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !ordered.isEmpty else { return [] }
        var out: [TranscriptChunk] = []
        var current: [TranscriptSegment] = []
        var size = 0
        var i = 0
        while i < ordered.count {
            let seg = ordered[i]
            let len = line(for: seg, speakerNames: speakerNames).count + 1
            let pause = current.last.map { seg.start - $0.end } ?? 0
            let full = !current.isEmpty && size + len > maxChars
            let topicCut = current.count > overlap && size >= maxChars * 7 / 10 && pause >= pauseSeconds
            if full || topicCut {
                out.append(TranscriptChunk(segments: current))
                let carry = current.count > overlap ? Array(current.suffix(overlap)) : []
                current = carry
                size = carry.reduce(0) { $0 + line(for: $1, speakerNames: speakerNames).count + 1 }
                // A carried tail that alone fills the window would loop forever.
                if size + len > maxChars { current = []; size = 0 }
                continue
            }
            current.append(seg)
            size += len
            i += 1
        }
        // Skip a final chunk that is only the carried overlap.
        if !current.isEmpty, out.last.map({ !Set(current.map(\.key)).isSubset(of: $0.keys) }) ?? true {
            out.append(TranscriptChunk(segments: current))
        }
        return out
    }

    /// `[s12] [03:05] Speaker: text` — the id the model must cite, the time, the speaker.
    /// The text is untrusted data; delimiters inside it are neutralized.
    static func line(for segment: TranscriptSegment, speakerNames: [String: String]) -> String {
        let minutes = Int(segment.start) / 60, seconds = Int(segment.start) % 60
        let speaker = segment.speakerID.map { (speakerNames[$0] ?? $0) + ": " } ?? ""
        let text = TextNormalizer.neutralizeDelimiters(segment.text.replacingOccurrences(of: "\n", with: " "))
        return "[\(segment.key)] [\(String(format: "%02d:%02d", minutes, seconds))] \(speaker)\(text)"
    }

    static func render(_ segments: [TranscriptSegment], speakerNames: [String: String]) -> String {
        segments.map { line(for: $0, speakerNames: speakerNames) }.joined(separator: "\n")
    }
}

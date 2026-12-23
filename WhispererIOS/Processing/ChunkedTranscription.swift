//
//  ChunkedTranscription.swift
//  WhispererIOS
//
//  The engine-independent part of the chunked final pass: where the windows go, how the seam
//  between two overlapping windows is de-duplicated, and when an auto-detected language is pinned.
//  Pure value types, so the tests can drive them without whisper.cpp or audio files.
//
//  Event contract every ASREngine on iOS follows (the JobScheduler relies on it):
//  - `.segment` times are absolute seconds from the start of the recording (all parts end to end).
//  - `.progress(processedSeconds: t, …)` means every segment that ends at or before `t` has been
//    emitted. Resuming with `ASRInput.startAt = t` therefore emits no segment ending before `t`,
//    so a checkpoint can be committed at each progress event without duplicates or gaps.
//

import Foundation

// MARK: - Language ratchet

/// Same rule as the macOS eager stream: language is pinned once two consecutive decoded chunks
/// report the same code. A silent chunk (no code) neither confirms nor breaks the run.
/// `.auto` costs two encodes per chunk on whisper.cpp, so pinning early halves the cost.
nonisolated struct LanguageRatchet: Equatable, Sendable {
    static let agreeingChunks = 2

    private(set) var pinned: String?
    private(set) var candidate: String?
    private(set) var run = 0

    init(pinned: String? = nil) { self.pinned = pinned }

    /// Feeds one chunk's detected language. Returns the language when this observation pins it.
    @discardableResult
    mutating func observe(_ code: String?) -> String? {
        guard pinned == nil, let code, !code.isEmpty else { return nil }
        if code == candidate { run += 1 } else { candidate = code; run = 1 }
        guard run >= Self.agreeingChunks else { return nil }
        pinned = code
        return code
    }
}

// MARK: - Windows

nonisolated struct ChunkWindow: Equatable, Sendable {
    /// Index of the audio part this window reads from (windows never cross a part boundary:
    /// a part boundary is a pause or an interruption, so it is a natural cut).
    var part: Int
    /// Absolute seconds (recording timeline).
    var decodeStart: TimeInterval
    var decodeEnd: TimeInterval
    /// Segments ending at or before this are already committed (seam floor).
    var commitFloor: TimeInterval
}

nonisolated struct AudioPartSpan: Equatable, Sendable {
    var offset: TimeInterval
    var duration: TimeInterval
    /// True when the part could not be read: `duration` is estimated from the file size and the span is a gap
    /// (silence) so later parts keep their real timestamps.
    var isGap: Bool = false
    var end: TimeInterval { offset + duration }
}

nonisolated enum ChunkPlanner {
    /// Windows of `chunkSeconds` (including `overlap` of already-committed audio for context),
    /// starting at `startAt`. Bounded: the caller reads one window at a time.
    static func windows(parts: [AudioPartSpan], startAt: TimeInterval,
                        chunkSeconds: Double, overlap: Double) -> [ChunkWindow] {
        let chunk = max(2, chunkSeconds)
        let lap = min(max(0, overlap), chunk / 4)
        var out: [ChunkWindow] = []
        for (index, part) in parts.enumerated() where part.end > startAt && part.duration > 0 {
            var floor = max(part.offset, startAt)
            while floor < part.end - 0.01 {
                let decodeStart = max(part.offset, floor - lap)
                let decodeEnd = min(part.end, decodeStart + chunk)
                out.append(ChunkWindow(part: index, decodeStart: decodeStart, decodeEnd: decodeEnd, commitFloor: floor))
                floor = decodeEnd
            }
        }
        return out
    }
}

// MARK: - Seam de-duplication

nonisolated struct TimedText: Equatable, Sendable {
    var start: TimeInterval
    var end: TimeInterval
    var text: String
}

nonisolated enum SeamDeduplicator {
    /// Keeps the segments of a freshly decoded window that are new relative to `floor` (the end of
    /// committed audio) and to the last committed text. Times are absolute.
    ///
    /// - A segment ending at or before the floor was already committed: dropped.
    /// - A segment straddling the floor is kept only if most of it is new; its start is clamped to
    ///   the floor so timestamps stay monotonic.
    /// - A segment whose normalized text repeats the last committed text inside the overlap is
    ///   dropped (whisper re-reads the overlap and sometimes re-emits the same sentence).
    static func newSegments(_ decoded: [TimedText], floor: TimeInterval, lastCommittedText: String?) -> [TimedText] {
        let tolerance = 0.05
        var out: [TimedText] = []
        var cursor = floor
        for seg in decoded.sorted(by: { $0.start < $1.start }) {
            let text = normalize(seg.text)
            guard !text.isEmpty else { continue }
            guard seg.end > cursor + tolerance else { continue }
            var kept = seg
            kept.text = text
            if seg.start < cursor {
                let duration = max(0.001, seg.end - seg.start)
                let newShare = (seg.end - cursor) / duration
                guard newShare > 0.5 else { continue }
                if let last = lastCommittedText, out.isEmpty, normalize(last).lowercased() == text.lowercased() { continue }
                kept.start = cursor
            }
            out.append(kept)
            cursor = max(cursor, kept.end)
        }
        return out
    }

    /// Collapses internal whitespace runs; trims. Text content is otherwise untouched.
    static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

// MARK: - Driver

nonisolated struct ChunkDecodeResult: Sendable {
    /// Times relative to the first decoded sample.
    var segments: [TimedText]
    var detectedLanguage: String?
}

/// Reads one window of 16 kHz mono float audio.
nonisolated protocol ChunkAudioSource: Sendable {
    var parts: [AudioPartSpan] { get }
    func samples(part: Int, from: TimeInterval, to: TimeInterval) throws -> [Float]
}

nonisolated protocol ChunkDecoder: Sendable {
    /// `language` nil = auto-detect.
    func decode(_ samples: [Float], language: String?) async throws -> ChunkDecodeResult
    /// True when the window holds speech worth decoding (VAD / energy gate).
    func hasSpeech(_ samples: [Float]) -> Bool
}

/// Runs windows through a decoder and emits ASREvents per the contract at the top of this file.
nonisolated struct ChunkedTranscriptionDriver: Sendable {
    var chunkSeconds: Double = 30
    var overlap: Double = 1

    func run(source: any ChunkAudioSource, decoder: any ChunkDecoder, startAt: TimeInterval,
             language: LanguageChoice,
             emit: @Sendable (ASREvent) -> Void,
             betweenChunks: @Sendable () async throws -> Void) async throws {
        let parts = source.parts
        let total = parts.last?.end ?? 0
        let windows = ChunkPlanner.windows(parts: parts, startAt: startAt, chunkSeconds: chunkSeconds, overlap: overlap)
        var ratchet = LanguageRatchet(pinned: language.isAuto ? nil : language.rawValue)
        var announced = false
        var lastText: String?

        if !language.isAuto { emit(.languageDetected(language.rawValue)); announced = true }

        for window in windows {
            try Task.checkCancellation()
            try await betweenChunks()
            let samples = try source.samples(part: window.part, from: window.decodeStart, to: window.decodeEnd)
            if !samples.isEmpty, decoder.hasSpeech(samples) {
                let result = try await decoder.decode(samples, language: ratchet.pinned)
                try Task.checkCancellation()
                if ratchet.pinned == nil, let newlyPinned = ratchet.observe(result.detectedLanguage) {
                    Logger.info("Language pinned to \(newlyPinned) after \(LanguageRatchet.agreeingChunks) agreeing chunks", subsystem: .transcription)
                }
                if !announced, let code = ratchet.pinned ?? result.detectedLanguage {
                    emit(.languageDetected(code)); announced = true
                }
                let absolute = result.segments.map {
                    TimedText(start: window.decodeStart + $0.start,
                              end: min(window.decodeEnd, window.decodeStart + $0.end), text: $0.text)
                }
                let fresh = SeamDeduplicator.newSegments(absolute, floor: window.commitFloor, lastCommittedText: lastText)
                let lang = ratchet.pinned ?? result.detectedLanguage
                for seg in fresh {
                    emit(.segment(start: seg.start, end: seg.end, text: seg.text, language: lang, confidence: nil))
                }
                if let last = fresh.last { lastText = last.text }
            }
            emit(.progress(processedSeconds: window.decodeEnd, totalSeconds: total))
        }
        if windows.isEmpty { emit(.progress(processedSeconds: max(startAt, total), totalSeconds: total)) }
    }
}

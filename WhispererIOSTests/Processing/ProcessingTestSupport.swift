//
//  ProcessingTestSupport.swift
//  WhispererIOSTests
//
//  Fakes for the processing pipeline: an ASREngine with scripted segments and failure points,
//  a chunk source/decoder pair for the chunk driver, and fake intelligence.
//

import Foundation
@testable import WhispererIOS

/// Emits a 4 s segment every 5 s over `total` seconds, and a progress checkpoint every 10 s,
/// honoring the engine contract (`startAt` suppresses segments ending before it).
nonisolated final class FakeASREngine: ASREngine, @unchecked Sendable {
    let id: String
    let total: TimeInterval
    private let lock = NSLock()
    private var _failAfterProgress: Int?
    private var _runs = 0
    private var _startPoints: [TimeInterval] = []
    var eventDelay: Duration = .zero

    init(id: String = "apple-speech", total: TimeInterval = 100, failAfterProgress: Int? = nil) {
        self.id = id; self.total = total; self._failAfterProgress = failAfterProgress
    }

    var runs: Int { lock.withLock { _runs } }
    var startPoints: [TimeInterval] { lock.withLock { _startPoints } }

    /// Every segment the engine knows, as (start, text).
    var allSegments: [(start: TimeInterval, end: TimeInterval, text: String)] {
        stride(from: 0.0, to: total, by: 5).map { ($0, min(total, $0 + 4), "word \(Int($0))") }
    }

    func prepare() async throws {}
    func unload() async {}

    func transcribe(_ input: ASRInput, options: ASROptions) -> AsyncThrowingStream<ASREvent, Error> {
        let failAfter: Int? = lock.withLock {
            _runs += 1
            _startPoints.append(input.startAt)
            let f = _failAfterProgress
            _failAfterProgress = nil   // fail only the first run
            return f
        }
        let segments = allSegments
        let total = total
        let delay = eventDelay
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.languageDetected("en"))
                    var progressCount = 0
                    var cursor = 0.0
                    while cursor < total {
                        let next = min(total, cursor + 10)
                        for seg in segments where seg.end > input.startAt && seg.end > cursor && seg.end <= next {
                            if delay != .zero { try await Task.sleep(for: delay) }
                            continuation.yield(.segment(start: seg.start, end: seg.end, text: seg.text, language: "en", confidence: nil))
                        }
                        cursor = next
                        if cursor > input.startAt {
                            continuation.yield(.progress(processedSeconds: cursor, totalSeconds: total))
                            progressCount += 1
                            if let failAfter, progressCount >= failAfter { throw WhispererErrorCode.asrFailed }
                        }
                        try Task.checkCancellation()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

nonisolated struct FakeIntelligence: MeetingIntelligence {
    var fails = false
    func analyze(recordingID: UUID, template: MeetingTemplate) async throws -> ArtifactRecord {
        if fails { throw WhispererErrorCode.notesMalformed }
        return ArtifactRecord(id: UUID(), recordingID: recordingID, revisionID: UUID(), template: template,
                              artifact: .empty, provider: .extractive, promptVersion: "test", createdAt: Date(), hasUserEdits: false)
    }
    func ask(_ question: String, recordingID: UUID) async throws -> GroundedAnswer {
        GroundedAnswer(text: "", sourceIDs: [], isSupported: false)
    }
    func isModelAvailable(language: String?) async -> Bool { false }
}

/// A timeline of parts with no real audio; samples are a constant non-zero tone.
nonisolated struct FakeChunkSource: ChunkAudioSource {
    var parts: [AudioPartSpan]
    func samples(part: Int, from: TimeInterval, to: TimeInterval) throws -> [Float] {
        [Float](repeating: 0.1, count: max(0, Int((to - from) * 16_000)))
    }
}

/// Words every second (word n spans [n, n+0.8]) in absolute time; a decode returns the words
/// inside the window, relative to the window start. Records the languages it was asked for.
nonisolated final class FakeChunkDecoder: ChunkDecoder, @unchecked Sendable {
    private let lock = NSLock()
    private var windowStarts: [TimeInterval] = []
    private var _languages: [String?] = []
    /// Detected language per call index.
    let detections: [String?]
    private var calls = 0
    /// Absolute start of the next decode (set by the driver through `nextWindowStart`).
    var languagesRequested: [String?] { lock.withLock { _languages } }

    init(detections: [String?] = []) { self.detections = detections }

    func hasSpeech(_ samples: [Float]) -> Bool { true }

    func decode(_ samples: [Float], language: String?) async throws -> ChunkDecodeResult {
        let (index, windowStart) = lock.withLock { () -> (Int, TimeInterval) in
            _languages.append(language)
            defer { calls += 1 }
            return (calls, windowStarts.isEmpty ? 0 : windowStarts.removeFirst())
        }
        let duration = Double(samples.count) / 16_000
        var segs: [TimedText] = []
        var n = Int(windowStart.rounded(.down))
        while Double(n) < windowStart + duration {
            let s = Double(n), e = Double(n) + 0.8
            if e > windowStart, s < windowStart + duration {
                segs.append(TimedText(start: max(0, s - windowStart), end: min(duration, e - windowStart), text: "w\(n)"))
            }
            n += 1
        }
        let lang = index < detections.count ? detections[index] : detections.last ?? nil
        return ChunkDecodeResult(segments: segs, detectedLanguage: language ?? lang)
    }

    func expectWindows(_ starts: [TimeInterval]) { lock.withLock { windowStarts = starts } }
}

/// Collects driver events from any thread.
nonisolated final class EventSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [ASREvent] = []
    func add(_ e: ASREvent) { lock.withLock { _events.append(e) } }
    var segments: [(start: TimeInterval, end: TimeInterval, text: String)] {
        lock.withLock {
            _events.compactMap { if case let .segment(s, e, t, _, _) = $0 { return (s, e, t) } else { return nil } }
        }
    }
    var progress: [TimeInterval] {
        lock.withLock { _events.compactMap { if case let .progress(p, _) = $0 { return p } else { return nil } } }
    }
}

/// Keeps main-actor objects alive for the process (see CLAUDE.md test-host note).
@MainActor enum Keep {
    static var objects: [AnyObject] = []
    static func alive<T: AnyObject>(_ o: T) -> T { objects.append(o); return o }
}

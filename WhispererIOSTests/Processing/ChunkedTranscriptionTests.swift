//
//  ChunkedTranscriptionTests.swift
//  WhispererIOSTests
//

import Foundation
import Testing
@testable import WhispererIOS

@Suite("Chunk seams")
struct ChunkSeamTests {

    @Test func windowsCoverEveryPartWithOverlapAndNeverCrossParts() {
        let parts = [AudioPartSpan(offset: 0, duration: 70), AudioPartSpan(offset: 70, duration: 10)]
        let w = ChunkPlanner.windows(parts: parts, startAt: 0, chunkSeconds: 30, overlap: 1)
        #expect(w.map(\.part) == [0, 0, 0, 1])
        #expect(w[0].decodeStart == 0 && w[0].decodeEnd == 30 && w[0].commitFloor == 0)
        #expect(w[1].decodeStart == 29 && w[1].commitFloor == 30 && w[1].decodeEnd == 59)
        #expect(w[2].decodeEnd == 70)
        #expect(w[3].decodeStart == 70 && w[3].decodeEnd == 80)
        // Floors tile the timeline exactly: no gap, no double coverage.
        for i in 1..<w.count where w[i].part == w[i - 1].part { #expect(w[i].commitFloor == w[i - 1].decodeEnd) }
    }

    @Test func windowsStartAtCheckpoint() {
        let w = ChunkPlanner.windows(parts: [AudioPartSpan(offset: 0, duration: 100)], startAt: 45, chunkSeconds: 30, overlap: 1)
        #expect(w.first?.commitFloor == 45)
        #expect(w.first?.decodeStart == 44)
    }

    @Test func segmentsInsideOverlapAreDropped() {
        let decoded = [TimedText(start: 29.0, end: 29.8, text: "old"),
                       TimedText(start: 30.2, end: 31, text: "new")]
        let kept = SeamDeduplicator.newSegments(decoded, floor: 30, lastCommittedText: "old")
        #expect(kept.map(\.text) == ["new"])
    }

    @Test func straddlingSegmentKeptOnlyWhenMostlyNewAndClamped() {
        let mostlyNew = SeamDeduplicator.newSegments([TimedText(start: 29.8, end: 32, text: "hello  there")], floor: 30, lastCommittedText: nil)
        #expect(mostlyNew.count == 1)
        #expect(mostlyNew[0].start == 30)
        #expect(mostlyNew[0].text == "hello there")
        let mostlyOld = SeamDeduplicator.newSegments([TimedText(start: 28, end: 30.5, text: "x")], floor: 30, lastCommittedText: nil)
        #expect(mostlyOld.isEmpty)
    }

    @Test func repeatedSentenceAtSeamIsDropped() {
        let kept = SeamDeduplicator.newSegments([TimedText(start: 29.5, end: 31.5, text: "Same sentence.")],
                                                floor: 30, lastCommittedText: "same sentence.")
        #expect(kept.isEmpty)
    }

    @Test func driverEmitsEveryWordExactlyOnceAcrossSeams() async throws {
        let parts = [AudioPartSpan(offset: 0, duration: 95)]
        let decoder = FakeChunkDecoder(detections: ["en"])
        decoder.expectWindows(ChunkPlanner.windows(parts: parts, startAt: 0, chunkSeconds: 30, overlap: 1).map(\.decodeStart))
        let sink = EventSink()
        try await ChunkedTranscriptionDriver(chunkSeconds: 30, overlap: 1).run(
            source: FakeChunkSource(parts: parts), decoder: decoder, startAt: 0, language: .auto,
            emit: { sink.add($0) }, betweenChunks: {})
        let texts = sink.segments.map(\.text)
        #expect(texts == (0..<95).map { "w\($0)" })
        #expect(Set(texts).count == texts.count)
        #expect(sink.progress.last == 95)
        let starts = sink.segments.map(\.start)
        #expect(starts == starts.sorted())
    }

    @Test func driverResumedAtCheckpointNeitherDuplicatesNorLoses() async throws {
        let parts = [AudioPartSpan(offset: 0, duration: 95)]
        // First run: stop after the second window (checkpoint = its decodeEnd).
        let plan = ChunkPlanner.windows(parts: parts, startAt: 0, chunkSeconds: 30, overlap: 1)
        let checkpoint = plan[1].decodeEnd
        let first = EventSink()
        let d1 = FakeChunkDecoder(detections: ["en"])
        d1.expectWindows(plan.map(\.decodeStart))
        do {
            try await ChunkedTranscriptionDriver().run(
                source: FakeChunkSource(parts: parts), decoder: d1, startAt: 0, language: .auto,
                emit: { first.add($0) },
                betweenChunks: { if first.progress.last == checkpoint { throw CancellationError() } })
        } catch is CancellationError {}
        let committed = first.segments.filter { $0.end <= checkpoint }

        let second = EventSink()
        let d2 = FakeChunkDecoder(detections: ["en"])
        d2.expectWindows(ChunkPlanner.windows(parts: parts, startAt: checkpoint, chunkSeconds: 30, overlap: 1).map(\.decodeStart))
        try await ChunkedTranscriptionDriver().run(
            source: FakeChunkSource(parts: parts), decoder: d2, startAt: checkpoint, language: .auto,
            emit: { second.add($0) }, betweenChunks: {})
        let texts = (committed + second.segments).map(\.text)
        #expect(texts == (0..<95).map { "w\($0)" })
    }
}

@Suite("Language ratchet")
struct LanguageRatchetTests {

    @Test func pinsAfterTwoConsecutiveAgreeingChunks() {
        var r = LanguageRatchet()
        #expect(r.observe("he") == nil)
        #expect(r.observe("en") == nil)
        #expect(r.pinned == nil)
        #expect(r.observe("en") == "en")
        #expect(r.pinned == "en")
        // Once pinned it never moves.
        #expect(r.observe("he") == nil)
        #expect(r.pinned == "en")
    }

    @Test func silentChunkNeitherConfirmsNorBreaks() {
        var r = LanguageRatchet()
        r.observe("ru")
        r.observe(nil)
        #expect(r.pinned == nil)
        #expect(r.observe("ru") == "ru")
    }

    @Test func fixedLanguageIsPinnedFromTheStart() {
        let r = LanguageRatchet(pinned: "he")
        #expect(r.pinned == "he")
    }

    @Test func driverStopsAutoDetectOnceTwoChunksAgree() async throws {
        let parts = [AudioPartSpan(offset: 0, duration: 140)]
        let windows = ChunkPlanner.windows(parts: parts, startAt: 0, chunkSeconds: 30, overlap: 1)
        let decoder = FakeChunkDecoder(detections: ["he", "en", "en", "he", "he"])
        decoder.expectWindows(windows.map(\.decodeStart))
        let sink = EventSink()
        try await ChunkedTranscriptionDriver().run(
            source: FakeChunkSource(parts: parts), decoder: decoder, startAt: 0, language: .auto,
            emit: { sink.add($0) }, betweenChunks: {})
        let asked = decoder.languagesRequested
        #expect(asked.count == windows.count)
        // Chunks 0–2 auto-detect (he, en, en → pinned en), the rest run pinned.
        #expect(Array(asked.prefix(3)) == [nil, nil, nil])
        #expect(asked.dropFirst(3).allSatisfy { $0 == "en" })
    }
}

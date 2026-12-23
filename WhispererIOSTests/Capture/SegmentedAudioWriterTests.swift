//
//  SegmentedAudioWriterTests.swift
//  WhispererIOSTests
//
//  Synthetic buffers through CaptureRingBuffer → SegmentedAudioWriter into a temp directory:
//  part rotation, new part per resume, gap accounting, low storage.
//

import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import WhispererIOS

@Suite("SegmentedAudioWriter")
struct SegmentedAudioWriterTests {
    private let plentyOfSpace: @Sendable (URL) -> Int64? = { _ in 50_000_000_000 }

    @Test func rotatesPartsAndResamplesTo16k() throws {
        let dir = CaptureTestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = CaptureRingBuffer(slotCapacity: 4_800, slotCount: 64)
        let writer = SegmentedAudioWriter(directory: dir, ring: ring, partSeconds: 1, freeBytes: plentyOfSpace)
        let events = EventLog<SegmentedAudioWriter.Event>()
        writer.setEventHandler { events.append($0) }

        let first = try writer.openPart(inputSampleRate: 48_000)
        #expect(first == "part-000.caf")
        // 3.5 s at 48 kHz in 100 ms tap-sized buffers.
        for i in 0..<35 {
            let chunk = CaptureTestSupport.sine(frames: 4_800, rate: 48_000, phase: i * 4_800)
            chunk.withUnsafeBufferPointer { ring.write(mono: $0) }
            writer.drainNow()
        }
        let parts = writer.finish()

        #expect(parts == ["part-000.caf", "part-001.caf", "part-002.caf", "part-003.caf"])
        var total: AVAudioFramePosition = 0
        for name in parts {
            let info = try CaptureTestSupport.frames(of: dir.appendingPathComponent(name))
            #expect(info.rate == 16_000)
            #expect(info.channels == 1)
            total += info.frames
        }
        // Converter latency may hold back a few frames at the very end.
        #expect(abs(Double(total) / 16_000 - 3.5) < 0.02)
        #expect(abs(writer.recordedSeconds - Double(total) / 16_000) < 0.001)
        #expect(writer.recordedGaps.isEmpty)
        let started = events.all.compactMap { if case .partStarted(let name, _) = $0 { name } else { nil } }
        #expect(started == parts)
    }

    @Test func everyOpenStartsANewPartAndEmptyPartsAreDropped() throws {
        let dir = CaptureTestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = CaptureRingBuffer(slotCapacity: 1_600, slotCount: 16)
        let writer = SegmentedAudioWriter(directory: dir, ring: ring, freeBytes: plentyOfSpace)

        try writer.openPart(inputSampleRate: 16_000)
        CaptureTestSupport.sine(frames: 1_600, rate: 16_000).withUnsafeBufferPointer { ring.write(mono: $0) }
        writer.closePart()                       // pause
        try writer.openPart(inputSampleRate: 16_000)
        writer.closePart()                       // resume + immediate pause: no audio
        try writer.openPart(inputSampleRate: 16_000)
        CaptureTestSupport.sine(frames: 3_200, rate: 16_000).withUnsafeBufferPointer { ring.write(mono: $0) }
        let parts = writer.finish()

        #expect(parts == ["part-000.caf", "part-001.caf"])
        #expect(try CaptureTestSupport.frames(of: dir.appendingPathComponent("part-000.caf")).frames == 1_600)
        #expect(try CaptureTestSupport.frames(of: dir.appendingPathComponent("part-001.caf")).frames == 3_200)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("part-002.caf").path))
        #expect(abs(writer.recordedSeconds - 0.3) < 0.0001)
    }

    @Test func overflowIsRecordedAsAGapOfSilence() throws {
        let dir = CaptureTestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = CaptureRingBuffer(slotCapacity: 1_600, slotCount: 4)
        let writer = SegmentedAudioWriter(directory: dir, ring: ring, freeBytes: plentyOfSpace)
        let events = EventLog<SegmentedAudioWriter.Event>()
        writer.setEventHandler { events.append($0) }
        try writer.openPart(inputSampleRate: 16_000)

        let chunk = CaptureTestSupport.sine(frames: 1_600, rate: 16_000)
        // Writer stalls: 6 buffers arrive, 4 fit, 2 (0.2 s) are dropped.
        for _ in 0..<6 { chunk.withUnsafeBufferPointer { ring.write(mono: $0) } }
        #expect(ring.droppedFramesTotal.load(ordering: .relaxed) == 3_200)
        writer.drainNow()
        // The next buffer that gets through carries the gap.
        chunk.withUnsafeBufferPointer { ring.write(mono: $0) }
        let parts = writer.finish()

        #expect(writer.recordedGaps == [SegmentedAudioWriter.Gap(at: 0.4, duration: 0.2)])
        #expect(events.all.contains(.gap(at: 0.4, duration: 0.2)))
        // 4 buffers + 0.2 s of silence + 1 buffer: the audio clock still matches wall time.
        #expect(try CaptureTestSupport.frames(of: dir.appendingPathComponent(parts[0])).frames == 11_200)
        let saved = try JSONDecoder().decode([SegmentedAudioWriter.Gap].self,
                                             from: Data(contentsOf: dir.appendingPathComponent("gaps.json")))
        #expect(saved == writer.recordedGaps)
    }

    @Test func dropAfterTheLastBufferIsCountedWhenTheTapStops() throws {
        let dir = CaptureTestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = CaptureRingBuffer(slotCapacity: 1_600, slotCount: 2)
        let writer = SegmentedAudioWriter(directory: dir, ring: ring, freeBytes: plentyOfSpace)
        try writer.openPart(inputSampleRate: 16_000)
        let chunk = CaptureTestSupport.sine(frames: 1_600, rate: 16_000)
        for _ in 0..<3 { chunk.withUnsafeBufferPointer { ring.write(mono: $0) } }
        writer.drainNow()
        writer.accountTrailingDrop()
        writer.finish()
        #expect(writer.recordedGaps == [SegmentedAudioWriter.Gap(at: 0.2, duration: 0.1)])
        #expect(abs(writer.recordedSeconds - 0.3) < 0.0001)
    }

    @Test func refusesToStartWhenStorageIsLow() {
        let dir = CaptureTestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = SegmentedAudioWriter(directory: dir, ring: CaptureRingBuffer(slotCapacity: 256, slotCount: 2),
                                          freeBytes: { _ in 50 * 1024 * 1024 })
        #expect(throws: WhispererErrorCode.storageFull) { try writer.openPart(inputSampleRate: 48_000) }
        #expect(CAFPartFile.existingParts(in: dir).isEmpty)
    }

    @Test func highQualityKeepsTheHardwareRate() throws {
        let dir = CaptureTestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = CaptureRingBuffer(slotCapacity: 4_800, slotCount: 8)
        let writer = SegmentedAudioWriter(directory: dir, ring: ring, storageRate: nil, freeBytes: plentyOfSpace)
        let previews = EventLog<Int>()
        writer.setPreviewSink { previews.append($0.count) }
        try writer.openPart(inputSampleRate: 48_000)
        for i in 0..<5 {
            CaptureTestSupport.sine(frames: 4_800, rate: 48_000, phase: i * 4_800).withUnsafeBufferPointer { ring.write(mono: $0) }
            writer.drainNow()
        }
        let parts = writer.finish()
        let info = try CaptureTestSupport.frames(of: dir.appendingPathComponent(parts[0]))
        #expect(info.rate == 48_000)
        #expect(info.frames == 24_000)
        // The live transcriber still gets ~16 kHz audio.
        let previewFrames = previews.all.reduce(0, +)
        #expect(abs(previewFrames - 8_000) < 400)  // resampler holds back its filter latency
    }

    @Test func meterReportsAndResetsPeakRMS() {
        let ring = CaptureRingBuffer(slotCapacity: 1_000, slotCount: 2)
        let loud = [Float](repeating: 0.5, count: 1_000)
        loud.withUnsafeBufferPointer { ring.write(mono: $0) }
        #expect(abs(ring.takePeakRMS() - 0.5) < 0.0001)
        #expect(ring.takePeakRMS() == 0)
        #expect(CaptureCoordinator.normalizedLevel(rms: 1) == 1)
        #expect(CaptureCoordinator.normalizedLevel(rms: 0) == 0)
    }
}

@Suite("SegmentedAudioWriter rate change")
struct SegmentedAudioWriterRateChangeTests {
    @Test func openPartDrainsTheRingAtTheOldRateBeforeSwitching() throws {
        let dir = CaptureTestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = CaptureRingBuffer(slotCapacity: 4_800, slotCount: 16)
        let writer = SegmentedAudioWriter(directory: dir, ring: ring, freeBytes: { _ in 50_000_000_000 })

        try writer.openPart(inputSampleRate: 48_000)
        // 100 ms at 48 kHz sits undrained in the ring when the route changes to 44.1 kHz.
        CaptureTestSupport.sine(frames: 4_800, rate: 48_000).withUnsafeBufferPointer { ring.write(mono: $0) }
        let second = try writer.openPart(inputSampleRate: 44_100)
        CaptureTestSupport.sine(frames: 4_410, rate: 44_100).withUnsafeBufferPointer { ring.write(mono: $0) }
        writer.drainNow()
        let parts = writer.finish()

        #expect(second == "part-001.caf")
        #expect(parts == ["part-000.caf", "part-001.caf"])
        let first = try CaptureTestSupport.frames(of: dir.appendingPathComponent("part-000.caf"))
        let next = try CaptureTestSupport.frames(of: dir.appendingPathComponent("part-001.caf"))
        // The old audio is 0.1 s and stays in the first part; the second part holds only its own 0.1 s.
        #expect(abs(Double(first.frames) / 16_000 - 0.1) < 0.03)  // converter latency
        #expect(abs(Double(next.frames) / 16_000 - 0.1) < 0.03)
        #expect(writer.recordedGaps.isEmpty)
    }
}

//
//  AudioExportTests.swift
//  WhispererIOSTests
//
//  "Original audio" export joins the recording's CAF parts into one m4a.
//

import Testing
import AVFoundation
@testable import WhispererIOS

struct AudioExportTests {
    private func writePart(_ url: URL, seconds: Double) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        // A 440 Hz tone so the encoder has real content.
        let samples = buffer.int16ChannelData![0]
        for i in 0..<Int(frames) { samples[i] = Int16(8_000 * sin(2 * .pi * 440 * Double(i) / 16_000)) }
        try file.write(from: buffer)
    }

    @Test func twoPartsExportAsOneM4AOfTheCombinedLength() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("part-000.caf"), b = dir.appendingPathComponent("part-001.caf")
        try writePart(a, seconds: 1.0)
        try writePart(b, seconds: 1.5)
        let out = dir.appendingPathComponent("out.m4a")

        try await AudioExporter.export(parts: [a, b], to: out)

        let duration = try await AVURLAsset(url: out).load(.duration).seconds
        #expect(abs(duration - 2.5) < 0.2, "exported \(duration)s, expected about 2.5s")
        #expect(((try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0) > 1_000)
    }

    @Test func noPartsFailsInsteadOfWritingAnEmptyFile() async {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("none-\(UUID().uuidString).m4a")
        await #expect(throws: WhispererErrorCode.self) {
            try await AudioExporter.export(parts: [], to: out)
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }
}

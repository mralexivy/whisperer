//
//  CAFPartFileTests.swift
//  WhispererIOSTests
//
//  The hand-written CAF parts are readable by AVFoundation, and `repairPart` makes a part a crash
//  left behind readable again.
//

import AVFoundation
import Foundation
import Testing
@testable import WhispererIOS

@Suite("CAFPartFile")
struct CAFPartFileTests {
    private func samples(_ n: Int) -> [Float] { CaptureTestSupport.sine(frames: n, rate: 16_000) }

    @Test func closedPartIsReadableAndNeedsNoRepair() throws {
        let dir = CaptureTestSupport.tempDirectory("CAF")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("part-000.caf")
        let part = try CAFPartFile(creating: url, sampleRate: 16_000)
        try samples(1_000).withUnsafeBufferPointer { try part.appendFloat($0) }
        try part.close()

        let info = try CaptureTestSupport.frames(of: url)
        #expect(info.frames == 1_000)
        #expect(info.rate == 16_000)
        #expect(info.channels == 1)
        #expect(try CAFPartFile.repairPart(url: url) == .init(sampleRate: 16_000, frames: 1_000, wasRepaired: false))
    }

    @Test func partLeftOpenByACrashIsRepaired() throws {
        let dir = CaptureTestSupport.tempDirectory("CAF")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("part-000.caf")
        do {
            // Never closed: the data size stays -1, as after a crash.
            let part = try CAFPartFile(creating: url, sampleRate: 16_000)
            try samples(1_000).withUnsafeBufferPointer { try part.appendFloat($0) }
            part.synchronize()
        }
        // Half a frame written when the process died.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x7F]))
        try handle.close()

        let info = try CAFPartFile.repairPart(url: url)
        #expect(info == .init(sampleRate: 16_000, frames: 1_000, wasRepaired: true))
        #expect(try CaptureTestSupport.frames(of: url).frames == 1_000)
        // Idempotent.
        #expect(try CAFPartFile.repairPart(url: url).wasRepaired == false)
    }

    @Test func truncatedPartIsRepairedToWhatIsOnDisk() throws {
        let dir = CaptureTestSupport.tempDirectory("CAF")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("part-000.caf")
        let part = try CAFPartFile(creating: url, sampleRate: 16_000)
        try samples(1_000).withUnsafeBufferPointer { try part.appendFloat($0) }
        try part.close()
        // The header claims 1 000 frames; only 500 and a half survive.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: CAFPartFile.headerBytes + 1_001)
        try handle.close()

        let info = try CAFPartFile.repairPart(url: url)
        #expect(info == .init(sampleRate: 16_000, frames: 500, wasRepaired: true))
        #expect(try CaptureTestSupport.frames(of: url).frames == 500)
    }

    @Test func headerOnlyPartRepairsToEmpty() throws {
        let dir = CaptureTestSupport.tempDirectory("CAF")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("part-000.caf")
        // Died after the data chunk header, before the edit count.
        try CAFPartFile.header(sampleRate: 16_000, dataSize: -1).prefix(64).write(to: url)
        let info = try CAFPartFile.repairPart(url: url)
        #expect(info.frames == 0)
        #expect(try CaptureTestSupport.frames(of: url).frames == 0)
    }

    @Test func notACAFThrows() throws {
        let dir = CaptureTestSupport.tempDirectory("CAF")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("junk.caf")
        try Data((0..<256).map { UInt8($0 % 251) }).write(to: url)
        #expect(throws: WhispererErrorCode.importCorrupt) { try CAFPartFile.repairPart(url: url) }
    }
}

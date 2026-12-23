//
//  CAFPartFile.swift
//  WhispererIOS
//
//  One crash-tolerant audio part: 16-bit little-endian mono PCM in a Core Audio Format file,
//  written by hand so the header is under our control.
//
//  The data chunk is created with size -1 ("audio runs to end of file", allowed by the CAF spec
//  for the last chunk), so a part is readable even if the app dies mid-write. `close()` patches
//  the real size. `repairPart(url:)` fixes a part a crash left behind: it trims a trailing partial
//  frame and writes an explicit size, or recomputes a size that points past the end of the file.
//
//  Layout written here (all header fields big-endian, samples little-endian):
//    0  'caff' v1 flags 0                      8 bytes
//    8  'desc' size 32                         12 bytes
//   20  desc body (rate, 'lpcm', flags, …)     32 bytes
//   52  'data' size (-1 while open)            12 bytes
//   64  edit count (UInt32 0)                  4 bytes
//   68  samples
//

import Foundation

nonisolated final class CAFPartFile {
    static let bytesPerFrame = 2
    static let headerBytes: UInt64 = 68
    private static let dataSizeFieldOffset: UInt64 = 56

    let url: URL
    let sampleRate: Double
    private(set) var frameCount: Int64 = 0
    private var handle: FileHandle?
    private var scratch: [Int16] = []

    var duration: TimeInterval { Double(frameCount) / sampleRate }

    /// Creates the file (Data Protection `completeUntilFirstUserAuthentication`, so recording
    /// survives the device locking), writes the header and forces it to disk before returning:
    /// once this succeeds the part is durable.
    init(creating url: URL, sampleRate: Double) throws {
        self.url = url
        self.sampleRate = sampleRate
        let header = Self.header(sampleRate: sampleRate, dataSize: -1)
        guard FileManager.default.createFile(
            atPath: url.path, contents: header,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
            throw WhispererErrorCode.writeFailed
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.synchronize()
        self.handle = handle
    }

    deinit { try? handle?.close() }

    /// Appends raw 16-bit little-endian mono PCM.
    func appendPCM16(_ bytes: UnsafeRawBufferPointer) throws {
        guard let handle else { throw WhispererErrorCode.writeFailed }
        let usable = bytes.count - bytes.count % Self.bytesPerFrame
        guard usable > 0, let base = bytes.baseAddress else { return }
        try handle.write(contentsOf: Data(bytes: base, count: usable))
        frameCount += Int64(usable / Self.bytesPerFrame)
    }

    /// Appends float samples in -1…1, clipped and converted to Int16.
    func appendFloat(_ samples: UnsafeBufferPointer<Float>) throws {
        guard !samples.isEmpty else { return }
        if scratch.count < samples.count { scratch = [Int16](repeating: 0, count: samples.count) }
        for i in 0..<samples.count {
            let v = max(-1, min(1, samples[i]))
            scratch[i] = Int16((v * 32767).rounded()).littleEndian
        }
        try scratch.withUnsafeBytes { raw in
            try appendPCM16(UnsafeRawBufferPointer(rebasing: raw[0..<(samples.count * Self.bytesPerFrame)]))
        }
    }

    func appendSilence(frames: Int) throws {
        guard frames > 0 else { return }
        let chunk = 16_384
        let zeros = [Int16](repeating: 0, count: min(frames, chunk))
        var left = frames
        while left > 0 {
            let n = min(left, chunk)
            try zeros.withUnsafeBytes { raw in
                try appendPCM16(UnsafeRawBufferPointer(rebasing: raw[0..<(n * Self.bytesPerFrame)]))
            }
            left -= n
        }
    }

    /// Pushes written audio to stable storage (bounds what a crash or power loss can take).
    func synchronize() {
        try? handle?.synchronize()
    }

    /// Writes the real data size and closes. Safe to call twice.
    func close() throws {
        guard let handle else { return }
        self.handle = nil
        defer { try? handle.close() }
        try handle.seek(toOffset: Self.dataSizeFieldOffset)
        try handle.write(contentsOf: Self.bigEndian(Int64(4) + frameCount * Int64(Self.bytesPerFrame)))
        try handle.synchronize()
    }

    // MARK: - Recovery

    nonisolated struct PartInfo: Equatable, Sendable {
        var sampleRate: Double
        var frames: Int64
        var wasRepaired: Bool
    }

    /// Makes a part readable after a crash and returns what it holds. Throws
    /// `WhispererErrorCode.importCorrupt` when the file is not a 16-bit mono PCM CAF at all.
    @discardableResult
    static func repairPart(url: URL) throws -> PartInfo {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let fileLength = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        guard fileLength >= 8, let fileHeader = try handle.read(upToCount: 8),
              fileHeader.prefix(4) == Data("caff".utf8) else { throw WhispererErrorCode.importCorrupt }

        var offset: UInt64 = 8
        var rate: Double?
        var bytesPerFrame = 0
        while offset + 12 <= fileLength {
            try handle.seek(toOffset: offset)
            guard let chunkHeader = try handle.read(upToCount: 12), chunkHeader.count == 12 else { break }
            let type = String(decoding: chunkHeader.prefix(4), as: UTF8.self)
            let size = readInt64(chunkHeader, at: 4)
            let contentStart = offset + 12
            if type == "desc" {
                guard size >= 32, let body = try handle.read(upToCount: 32), body.count == 32 else {
                    throw WhispererErrorCode.importCorrupt
                }
                rate = Double(bitPattern: UInt64(bitPattern: readInt64(body, at: 0)))
                let formatID = String(decoding: body[body.startIndex + 8 ..< body.startIndex + 12], as: UTF8.self)
                bytesPerFrame = Int(readUInt32(body, at: 16))
                guard formatID == "lpcm", bytesPerFrame > 0 else { throw WhispererErrorCode.importCorrupt }
            }
            if type == "data" {
                guard let rate else { throw WhispererErrorCode.importCorrupt }
                let available = fileLength - contentStart
                let audioBytes = available >= 4 ? (available - 4) - (available - 4) % UInt64(bytesPerFrame) : 0
                let correct = Int64(4 + audioBytes)
                let needsPatch = size == -1 || size < 4 || contentStart + UInt64(size) > fileLength
                if !needsPatch {
                    return PartInfo(sampleRate: rate, frames: (size - 4) / Int64(bytesPerFrame), wasRepaired: false)
                }
                if available < 4 {
                    // Died between the header and the edit count: rebuild the edit count.
                    try handle.seek(toOffset: contentStart)
                    try handle.write(contentsOf: Data(count: Int(4 - available)))
                }
                try handle.truncate(atOffset: contentStart + UInt64(correct))
                try handle.seek(toOffset: offset + 4)
                try handle.write(contentsOf: bigEndian(correct))
                try handle.synchronize()
                return PartInfo(sampleRate: rate, frames: Int64(audioBytes) / Int64(bytesPerFrame), wasRepaired: true)
            }
            guard size >= 0 else { throw WhispererErrorCode.importCorrupt }
            offset = contentStart + UInt64(size)
        }
        throw WhispererErrorCode.importCorrupt
    }

    // MARK: - Header bytes

    static func header(sampleRate: Double, dataSize: Int64) -> Data {
        var d = Data()
        d.append(contentsOf: Array("caff".utf8))
        d.append(bigEndian(UInt16(1)))
        d.append(bigEndian(UInt16(0)))
        d.append(contentsOf: Array("desc".utf8))
        d.append(bigEndian(Int64(32)))
        d.append(bigEndian(sampleRate.bitPattern))
        d.append(contentsOf: Array("lpcm".utf8))
        d.append(bigEndian(UInt32(2)))      // kCAFLinearPCMFormatFlagIsLittleEndian; signed int
        d.append(bigEndian(UInt32(2)))      // bytes per packet
        d.append(bigEndian(UInt32(1)))      // frames per packet
        d.append(bigEndian(UInt32(1)))      // channels
        d.append(bigEndian(UInt32(16)))     // bits per channel
        d.append(contentsOf: Array("data".utf8))
        d.append(bigEndian(dataSize))
        d.append(bigEndian(UInt32(0)))      // edit count
        return d
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func readInt64(_ data: Data, at offset: Int) -> Int64 {
        var v: UInt64 = 0
        for byte in data[data.startIndex + offset ..< data.startIndex + offset + 8] { v = v << 8 | UInt64(byte) }
        return Int64(bitPattern: v)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        var v: UInt32 = 0
        for byte in data[data.startIndex + offset ..< data.startIndex + offset + 4] { v = v << 8 | UInt32(byte) }
        return v
    }

    /// `part-000.caf`, `part-001.caf`, …
    static func partName(_ index: Int) -> String { String(format: "part-%03d.caf", index) }

    /// Existing part files in `directory`, in order.
    static func existingParts(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("part-") && $0.hasSuffix(".caf") }.sorted()
    }
}

//
//  ModelFileInstaller.swift
//  WhispererIOS
//
//  Verify-then-activate for downloaded model files. The SHA-256 is checked on the staged file
//  against the pinned hash (`ModelChecksums`, same table `WhisperBridge.verifyModelIntegrity`
//  enforces at load), *before* anything at the destination is touched. Only then is the previous
//  file moved aside, the new one moved in, and the previous one deleted — on any failure the
//  previous file is put back.
//

import CryptoKit
import Foundation

nonisolated enum ModelFileInstaller {
    static func sha256(of url: URL) throws -> String {
        guard let stream = InputStream(url: url) else { throw WhispererErrorCode.modelChecksum }
        stream.open()
        defer { stream.close() }
        var hasher = SHA256()
        let size = 4 * 1024 * 1024
        var buffer = [UInt8](repeating: 0, count: size)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: size)
            if n < 0 { throw WhispererErrorCode.modelChecksum }
            if n == 0 { break }
            hasher.update(data: Data(buffer[0..<n]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies `staged` and moves it to `destination`. Throws `.modelChecksum` (and deletes the
    /// staged file) on mismatch; the existing destination is left untouched in that case.
    static func verifyAndInstall(staged: URL, destination: URL, expectedSHA256: String) throws {
        let fm = FileManager.default
        let actual: String
        do { actual = try sha256(of: staged) } catch {
            try? fm.removeItem(at: staged)
            throw WhispererErrorCode.modelChecksum
        }
        guard actual == expectedSHA256.lowercased() else {
            Logger.error("Model checksum mismatch for \(destination.lastPathComponent) (got \(actual.prefix(8))…)", subsystem: .model)
            try? fm.removeItem(at: staged)
            throw WhispererErrorCode.modelChecksum
        }

        let previous = destination.appendingPathExtension("previous")
        try? fm.removeItem(at: previous)
        let hadPrevious = fm.fileExists(atPath: destination.path)
        do {
            if hadPrevious { try fm.moveItem(at: destination, to: previous) }
            try fm.moveItem(at: staged, to: destination)
        } catch {
            if hadPrevious, !fm.fileExists(atPath: destination.path) { try? fm.moveItem(at: previous, to: destination) }
            Logger.error("Model install move failed: \(error.localizedDescription)", subsystem: .model)
            throw WhispererErrorCode.writeFailed
        }
        try? fm.removeItem(at: previous)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dest = destination
        try? dest.setResourceValues(values)
    }

    /// Free bytes for "important" usage (what iOS will actually let us fill).
    static func freeBytes(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// The download needs the file plus a staged copy margin.
    static func hasRoom(forDownloadOf bytes: Int64, free: Int64) -> Bool {
        free > bytes + bytes / 5 + 200_000_000
    }
}

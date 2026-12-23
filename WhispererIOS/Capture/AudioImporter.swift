//
//  AudioImporter.swift
//  WhispererIOS
//
//  The live `ImportService` (spec S07). For each file:
//  1. Security-scoped access is held only for the copy into a private staging file.
//  2. SHA-256 of the copy, streamed (CryptoKit), for dedup against `LibraryStore.findByContentHash`.
//  3. AVAssetReader decodes the first audio track — of an audio file or a video, locally — to
//     16 kHz mono 16-bit PCM, streamed buffer by buffer into `part-NNN.caf` (10-minute parts).
//     Nothing is ever held whole in memory.
//  4. A `Recording` (kind `.imported`, status `.queued`) is stored. Audio originals are kept as
//     `original.<ext>` (export "Original audio"); a video's picture is not kept.
//
//  Errors map to content-free codes: protected (DRM) → `.importProtected`, no audio track or not
//  a media type → `.importUnsupported`, unreadable media → `.importCorrupt`, no room → `.storageFull`.
//

import AVFoundation
import CryptoKit
import Foundation
import UniformTypeIdentifiers

nonisolated final class AudioImporter: ImportService, @unchecked Sendable {
    static let sampleRate: Double = 16_000
    static let partSeconds: TimeInterval = 600
    static let minimumFreeBytes: Int64 = 200 * 1024 * 1024

    private let library: any LibraryStore
    private let directoryFor: @Sendable (UUID) -> URL
    private let inbox: @Sendable () -> URL?
    private let stagingDirectory: URL
    private let freeBytes: @Sendable (URL) -> Int64?

    init(library: any LibraryStore,
         directoryFor: @escaping @Sendable (UUID) -> URL = { FileLocations.recordingDirectory($0) },
         inbox: @escaping @Sendable () -> URL? = { FileLocations.shareInbox },
         stagingDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("ImportStaging", isDirectory: true),
         freeBytes: @escaping @Sendable (URL) -> Int64? = SegmentedAudioWriter.volumeFreeBytes) {
        self.library = library
        self.directoryFor = directoryFor
        self.inbox = inbox
        self.stagingDirectory = stagingDirectory
        self.freeBytes = freeBytes
    }

    // MARK: - ImportService

    func importFiles(_ urls: [URL], language: LanguageChoice, allowDuplicate: Bool) async -> [ImportOutcome] {
        // Decoding is synchronous and long; keep it off whatever actor called us.
        await Task.detached(priority: .userInitiated) { [self] in
            var outcomes: [ImportOutcome] = []
            for url in urls {
                outcomes.append(await importOne(url, language: language, allowDuplicate: allowDuplicate))
            }
            return outcomes
        }.value
    }

    /// Attempts before a share that keeps failing is given up on (its failure is still returned each time).
    static let maxInboxAttempts = 3
    /// Hidden (in-progress) items older than this are leftovers of a killed extension.
    static let staleHiddenAge: TimeInterval = 24 * 60 * 60

    func drainShareInbox() async -> [ImportOutcome] {
        guard let inbox = inbox() else { return [] }
        Self.sweepStaleHiddenItems(in: inbox)
        let files = Self.inboxFiles(in: inbox)
        guard !files.isEmpty else { return [] }
        Logger.info("Import: \(files.count) file(s) from the share inbox", subsystem: .audio)
        let outcomes = await importFiles(files, language: .auto, allowDuplicate: false)
        var attempts = Self.loadAttempts(in: inbox)
        for (file, outcome) in zip(files, outcomes) {
            let key = Self.relativePath(of: file, in: inbox)
            switch outcome {
            case .imported, .duplicate:
                attempts[key] = nil
                Self.removeInboxItem(file, in: inbox)
            case .failed(_, let code):
                // The shared copy may be the only one: a transient failure (no space, database busy) keeps it
                // for the next drain. Only after `maxInboxAttempts` is it given up on.
                let count = (attempts[key] ?? 0) + 1
                if count >= Self.maxInboxAttempts {
                    Logger.warning("Import: share failed \(count)× (\(code.rawValue)), giving up on it", subsystem: .audio)
                    attempts[key] = nil
                    Self.removeInboxItem(file, in: inbox)
                } else {
                    attempts[key] = count
                    Logger.warning("Import: share failed (\(code.rawValue)), kept for retry \(count)/\(Self.maxInboxAttempts)", subsystem: .audio)
                }
            }
        }
        Self.saveAttempts(attempts, in: inbox)
        return outcomes
    }

    /// Per-item folders (`Inbox/<uuid>/<name>`) go with their file.
    private static func removeInboxItem(_ file: URL, in inbox: URL) {
        let parent = file.deletingLastPathComponent()
        if parent.standardizedFileURL != inbox.standardizedFileURL {
            try? FileManager.default.removeItem(at: parent)
        } else {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func relativePath(of file: URL, in inbox: URL) -> String {
        let base = inbox.standardizedFileURL.path, p = file.standardizedFileURL.path
        return p.hasPrefix(base + "/") ? String(p.dropFirst(base.count + 1)) : file.lastPathComponent
    }

    private static func attemptsURL(_ inbox: URL) -> URL { inbox.appendingPathComponent(".attempts.json") }

    private static func loadAttempts(in inbox: URL) -> [String: Int] {
        guard let data = try? Data(contentsOf: attemptsURL(inbox)),
              let map = try? JSONDecoder().decode([String: Int].self, from: data) else { return [:] }
        return map
    }

    private static func saveAttempts(_ attempts: [String: Int], in inbox: URL) {
        if attempts.isEmpty { try? FileManager.default.removeItem(at: attemptsURL(inbox)); return }
        if let data = try? JSONEncoder().encode(attempts) { try? data.write(to: attemptsURL(inbox), options: .atomic) }
    }

    /// Removes hidden in-progress items (names starting with ".") older than a day, at the top level and one
    /// folder down, and per-item folders left empty. Nothing else in the inbox is touched.
    static func sweepStaleHiddenItems(in inbox: URL, now: Date = Date()) {
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-staleHiddenAge)
        func isStale(_ url: URL) -> Bool {
            ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture) < cutoff
        }
        let top = (try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey])) ?? []
        for item in top {
            let name = item.lastPathComponent
            if name == ".attempts.json" { continue }
            if name.hasPrefix(".") {
                if isStale(item) { try? fm.removeItem(at: item) }
                continue
            }
            guard (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            var inner = (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for child in inner where child.lastPathComponent.hasPrefix(".") && isStale(child) {
                try? fm.removeItem(at: child)
            }
            inner = (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)) ?? []
            if inner.isEmpty, isStale(item) { try? fm.removeItem(at: item) }
        }
    }

    /// Finished files in the inbox: top-level files and files one folder down. Names starting with
    /// "." are the extension's in-progress writes and are left alone.
    static func inboxFiles(in inbox: URL) -> [URL] {
        let fm = FileManager.default
        let top = (try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var files: [URL] = []
        for item in top.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where !item.lastPathComponent.hasPrefix(".") {
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                let inner = (try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)) ?? []
                files += inner.filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            } else {
                files.append(item)
            }
        }
        return files
    }

    // MARK: - One file

    private func importOne(_ source: URL, language: LanguageChoice, allowDuplicate: Bool) async -> ImportOutcome {
        let fileName = source.lastPathComponent
        let fm = FileManager.default
        try? fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let staged = stagingDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(source.pathExtension)
        defer { try? fm.removeItem(at: staged) }

        // 1. Copy under security scope, released right after.
        do {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            if let free = freeBytes(stagingDirectory), free < size * 2 + Self.minimumFreeBytes {
                return .failed(fileName: fileName, .storageFull)
            }
            try fm.copyItem(at: source, to: staged)
        } catch {
            Logger.warning("Import: could not copy a file (\((error as NSError).domain) \((error as NSError).code))", subsystem: .audio)
            return .failed(fileName: fileName, .importCorrupt)
        }

        // 2. Hash and dedup.
        let hash: String
        do { hash = try Self.sha256(of: staged) } catch {
            return .failed(fileName: fileName, .importCorrupt)
        }
        if !allowDuplicate, let existing = try? await library.findByContentHash(hash) {
            Logger.info("Import: duplicate of an existing recording", subsystem: .audio)
            return .duplicate(existing: existing.id, fileName: fileName)
        }

        // 3. Decode into parts.
        let id = UUID()
        let directory = directoryFor(id)
        let decoded: DecodeResult
        do {
            decoded = try await Self.decode(staged, into: directory, fileName: fileName)
        } catch {
            try? fm.removeItem(at: directory)
            let code = (error as? WhispererErrorCode) ?? .importCorrupt
            Logger.warning("Import: failed — \(code.rawValue)", subsystem: .audio)
            return .failed(fileName: fileName, code)
        }

        // Keep an audio original for "Original audio" export; a video's picture is not kept.
        if !decoded.hadVideo {
            let ext = source.pathExtension.isEmpty ? "audio" : source.pathExtension.lowercased()
            try? fm.moveItem(at: staged, to: directory.appendingPathComponent("original.\(ext)"))
        }

        // 4. Record.
        let title = source.deletingPathExtension().lastPathComponent
        let record = Recording(id: id, kind: .imported, title: title.isEmpty ? String(localized: "Imported audio") : title,
                               duration: decoded.duration, status: .queued, language: language,
                               audioParts: decoded.parts, contentHash: hash, sourceFileName: fileName)
        do {
            try await library.upsert(record)
        } catch {
            try? fm.removeItem(at: directory)
            return .failed(fileName: fileName, .databaseFailed)
        }
        Logger.info(String(format: "Import: %.0fs of audio in %d part(s)%@", decoded.duration, decoded.parts.count,
                           decoded.hadVideo ? " (from video)" : ""), subsystem: .audio)
        return .imported(id, fileName: fileName)
    }

    // MARK: - Hash

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Decode

    struct DecodeResult: Sendable {
        var parts: [String]
        var duration: TimeInterval
        var hadVideo: Bool
    }

    static func decode(_ url: URL, into directory: URL, fileName: String) async throws -> DecodeResult {
        let type = UTType(filenameExtension: url.pathExtension)
        let isMediaType = type?.conforms(to: .audiovisualContent) ?? false
        let asset = AVURLAsset(url: url)

        let audioTracks: [AVAssetTrack]
        let hadVideo: Bool
        do {
            if try await asset.load(.hasProtectedContent) { throw WhispererErrorCode.importProtected }
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
            hadVideo = !(try await asset.loadTracks(withMediaType: .video)).isEmpty
        } catch let code as WhispererErrorCode {
            throw code
        } catch {
            throw isMediaType ? WhispererErrorCode.importCorrupt : WhispererErrorCode.importUnsupported
        }
        guard let track = audioTracks.first else {
            // An audio file with no readable audio is damaged; a silent video or a non-media
            // file is simply not something we can transcribe.
            let isAudioType = type?.conforms(to: .audio) ?? false
            throw isAudioType && !hadVideo ? WhispererErrorCode.importCorrupt : WhispererErrorCode.importUnsupported
        }

        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            throw WhispererErrorCode.importCorrupt
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw WhispererErrorCode.importUnsupported }
        reader.add(output)
        guard reader.startReading() else { throw mapReaderError(reader.error, isMediaType: isMediaType) }

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var parts: [String] = []
        var part: CAFPartFile?
        var totalFrames: Int64 = 0
        var scratch = [UInt8]()
        let framesPerPart = Int64(partSeconds * sampleRate)

        func nextPart() throws {
            try part?.close()
            let name = CAFPartFile.partName(parts.count)
            part = try CAFPartFile(creating: directory.appendingPathComponent(name), sampleRate: sampleRate)
            parts.append(name)
        }

        do {
            try nextPart()
            while let sample = output.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                let length = CMBlockBufferGetDataLength(block)
                guard length > 0 else { continue }
                if scratch.count < length { scratch = [UInt8](repeating: 0, count: length) }
                let status = scratch.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { throw WhispererErrorCode.importCorrupt }
                if let current = part, current.frameCount >= framesPerPart { try nextPart() }
                try scratch.withUnsafeBytes { raw in
                    try part?.appendPCM16(UnsafeRawBufferPointer(rebasing: raw[0..<length]))
                }
                totalFrames += Int64(length / CAFPartFile.bytesPerFrame)
            }
            try part?.close()
        } catch {
            try? part?.close()
            reader.cancelReading()
            throw (error as? WhispererErrorCode) ?? WhispererErrorCode.writeFailed
        }

        if reader.status == .failed { throw mapReaderError(reader.error, isMediaType: isMediaType) }
        guard totalFrames > 0 else { throw WhispererErrorCode.importCorrupt }
        return DecodeResult(parts: parts, duration: Double(totalFrames) / sampleRate, hadVideo: hadVideo)
    }

    private static func mapReaderError(_ error: Error?, isMediaType: Bool) -> WhispererErrorCode {
        guard let error = error as NSError?, error.domain == AVFoundationErrorDomain else { return .importCorrupt }
        switch AVError.Code(rawValue: error.code) {
        case .contentIsProtected, .contentIsNotAuthorized, .applicationIsNotAuthorizedToUseDevice:
            return .importProtected
        case .decoderNotFound, .formatUnsupported:
            return .importUnsupported
        case .fileFormatNotRecognized:
            // A file named as media that AVFoundation cannot parse is damaged.
            return isMediaType ? .importCorrupt : .importUnsupported
        default:
            return .importCorrupt
        }
    }
}

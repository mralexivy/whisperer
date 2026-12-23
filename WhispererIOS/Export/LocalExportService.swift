//
//  LocalExportService.swift
//  WhispererIOS
//
//  Spec S13. Writes one export into `FileLocations.exportsDirectory` (tmp) and returns its
//  URL for the share sheet; `cleanUp` removes it afterwards. Local only — nothing leaves
//  the device unless the user shares the file.
//

import AVFoundation
import Foundation

nonisolated struct LocalExportService: ExportService {
    let store: LibraryStore
    /// Where recordings' audio parts live. A seam for tests.
    var recordingsDirectory: URL = FileLocations.recordingsDirectory
    var exportsDirectory: URL = FileLocations.exportsDirectory

    init(store: LibraryStore) { self.store = store }

    func export(recordingID: UUID, format: ExportFormat, options: ExportOptions) async throws -> URL {
        let doc = try await load(recordingID)
        // An imported recording keeps its untouched `original.<ext>`; "Original audio" exports that file.
        let original = format == .audio ? originalAudioURL(doc.recording) : nil
        let url = uniqueURL(recordingID: recordingID, base: ExportFormatters.sanitizedFileName(doc.recording.title),
                            ext: original.map(\.pathExtension).flatMap { $0.isEmpty ? nil : $0 } ?? format.fileExtension)
        do {
            switch format {
            case .plainText: try write(ExportFormatters.plainText(doc, options: options), to: url)
            case .markdown: try write(ExportFormatters.markdown(doc, options: options), to: url)
            case .srt: try write(ExportFormatters.srt(doc, options: options), to: url)
            case .vtt: try write(ExportFormatters.vtt(doc, options: options), to: url)
            case .json: try ExportFormatters.json(doc, options: options).write(to: url, options: .atomic)
            case .pdf: try PDFExporter.render(doc, options: options, to: url)
            case .audio:
                if let original { try FileManager.default.copyItem(at: original, to: url) }
                else { try await AudioExporter.export(parts: audioURLs(doc.recording), to: url) }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            Logger.error("Export \(format.rawValue) failed: \(String(describing: type(of: error)))", subsystem: .app)
            throw (error as? WhispererErrorCode) ?? .writeFailed
        }
        Logger.info("Export \(format.rawValue): \(doc.segments.count) segments", subsystem: .app)
        return url
    }

    func cleanUp(_ url: URL) {
        // Only ever delete what this service wrote.
        let dir = exportsDirectory.standardizedFileURL.path
        guard url.standardizedFileURL.path.hasPrefix(dir + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Loading

    func load(_ recordingID: UUID) async throws -> ExportDocument {
        guard let recording = try await store.recording(recordingID) else { throw WhispererErrorCode.databaseFailed }
        var segments: [TranscriptSegment] = []
        if let revisionID = recording.currentRevisionID { segments = try await store.segments(revisionID: revisionID) }
        let labels = try await store.speakerLabels(recordingID: recordingID)
        let artifact = try await store.latestArtifact(recordingID: recordingID)
        return ExportDocument(recording: recording,
                              segments: segments.sorted { $0.start < $1.start },
                              speakerNames: Dictionary(labels.map { ($0.speakerID, $0.displayName) }, uniquingKeysWith: { _, b in b }),
                              artifact: artifact)
    }

    private func audioURLs(_ recording: Recording) -> [URL] {
        let dir = recordingsDirectory.appendingPathComponent(recording.id.uuidString, isDirectory: true)
        return recording.audioParts.map { dir.appendingPathComponent($0) }
    }

    /// The stored `original.<ext>` of an imported recording, when it is still on disk.
    func originalAudioURL(_ recording: Recording) -> URL? {
        let dir = recordingsDirectory.appendingPathComponent(recording.id.uuidString, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.sorted().first { $0.hasPrefix("original.") && $0.count > "original.".count }
            .map { dir.appendingPathComponent($0) }
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    /// Exports live in `<exports>/<recordingID>/` so deleting a recording can remove them with it.
    private func uniqueURL(recordingID: UUID, base: String, ext: String) -> URL {
        let dir = exportsDirectory.appendingPathComponent(recordingID.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var url = dir.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }
}

/// Joins the recording's audio parts end to end and exports one AAC `.m4a`.
nonisolated enum AudioExporter {
    static func export(parts: [URL], to url: URL) async throws {
        let existing = parts.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { throw WhispererErrorCode.writeFailed }

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw WhispererErrorCode.writeFailed
        }
        var cursor = CMTime.zero
        for part in existing {
            let asset = AVURLAsset(url: part)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else { continue }
            let duration = try await asset.load(.duration)
            guard duration.isValid, duration > .zero else { continue }
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: cursor)
            cursor = cursor + duration
        }
        guard cursor > .zero else { throw WhispererErrorCode.writeFailed }

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw WhispererErrorCode.writeFailed
        }
        try? FileManager.default.removeItem(at: url)
        try await session.export(to: url, as: .m4a)
    }
}

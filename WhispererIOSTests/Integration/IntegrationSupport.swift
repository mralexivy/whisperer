//
//  IntegrationSupport.swift
//  WhispererIOSTests
//
//  Shared harness for the end-to-end suites: real SQLiteLibraryStore on a temp database, real
//  AudioImporter, real JobScheduler. Only the engine (sometimes) and the entitlement gate are
//  substituted. Nothing here downloads anything.
//

import AVFoundation
import Foundation
import Testing
@testable import WhispererIOS

nonisolated enum TestAudio {
    /// `WhispererTests/TestData`, resolved from this file's path (the data lives outside the target).
    static let directory: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("WhispererTests/TestData", isDirectory: true)

    /// A private copy in `into`, so the originals are only ever read.
    static func copy(_ name: String, into dir: URL) throws -> URL {
        let src = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: src.path) else { throw TestAudioError.missing(name) }
        let dst = dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.copyItem(at: src, to: dst)
        return dst
    }
    enum TestAudioError: Error { case missing(String) }
}

/// An already-installed ggml model on this Mac. Referenced by absolute path, never copied.
nonisolated enum LocalModels {
    static var realHome: String {
        // Inside the simulator NSHomeDirectory() is the app container; the Mac's home is in this variable.
        if let host = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"], !host.isEmpty { return host }
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return String(cString: dir) }
        return NSHomeDirectory()
    }

    static func find(_ file: String) -> URL? {
        let home = realHome
        var candidates = [
            "\(home)/Library/Application Support/Whisperer/\(file)",
            "\(home)/Library/Application Support/Whisperer/Models/\(file)",
            "\(home)/Library/Containers/com.ivy.whisperer/Data/Library/Application Support/Whisperer/\(file)",
            "\(home)/Library/Containers/com.ivy.whisperer/Data/Library/Application Support/Whisperer/Models/\(file)",
            "\(home)/Library/Containers/com.ivy.whisperer.cn/Data/Library/Application Support/Whisperer/\(file)",
        ]
        if let dir = ProcessInfo.processInfo.environment["WHISPERER_TEST_MODEL_DIR"] { candidates.insert("\(dir)/\(file)", at: 0) }
        return candidates.map { URL(fileURLWithPath: $0) }.first {
            ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 1_000_000
        }
    }

    /// A temp "Models" directory whose entries are symlinks to the installed files.
    static func linkedModelsDirectory(in root: URL) -> URL? {
        guard let model = find(WhisperCppEngine.model.rawValue) else { return nil }
        let dir = root.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(model.lastPathComponent), withDestinationURL: model)
        if let vad = find(VADModel.sileroV6.rawValue) {
            try? FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(vad.lastPathComponent), withDestinationURL: vad)
        }
        return dir
    }
}

@MainActor
final class E2E {
    let sandbox: PersistenceSandbox
    let store: SQLiteLibraryStore
    let state = Keep.alive(ProcessingState())
    var scheduler: JobScheduler!
    var activeModel = AppleSpeechEngine.modelID
    private(set) var recorded: TimeInterval = 0

    init() throws {
        sandbox = try PersistenceSandbox()
        store = try sandbox.makeStore()
        _ = Keep.alive(sandbox)
    }

    var recordingsDirectory: URL { sandbox.recordings }

    func importer(for store: (any LibraryStore)? = nil) -> AudioImporter {
        let dir = recordingsDirectory
        return AudioImporter(
            library: store ?? self.store,
            directoryFor: { id in
                let url = dir.appendingPathComponent(id.uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                return url
            },
            inbox: { nil },
            stagingDirectory: sandbox.root.appendingPathComponent("Staging", isDirectory: true),
            freeBytes: { _ in 50_000_000_000 })
    }

    /// A fresh scheduler on `store` (default: this harness's). Calling it again models a relaunch.
    @discardableResult
    func makeScheduler(store: (any LibraryStore)? = nil, engines: [any ASREngine], chunkSeconds: Double = 30,
                       intelligence: (any MeetingIntelligence)? = nil) -> JobScheduler {
        var map: [String: any ASREngine] = [:]
        for e in engines { map[e.id] = e }
        let deps = JobScheduler.Dependencies(
            store: store ?? self.store, state: state, engines: map,
            activeModelID: { [unowned self] in self.activeModel },
            canTranscribe: { _ in true },
            recordTranscribed: { [unowned self] in self.recorded += $0 },
            intelligence: intelligence,
            recordingsDirectory: recordingsDirectory,
            chunkSeconds: chunkSeconds)
        let s = Keep.alive(JobScheduler(deps))
        scheduler = s
        return s
    }

    func importFile(_ name: String, language: LanguageChoice = .auto) async throws -> UUID {
        let src = try TestAudio.copy(name, into: sandbox.root)
        let outcomes = await importer().importFiles([src], language: language, allowDuplicate: false)
        guard case .imported(let id, _)? = outcomes.first else {
            Issue.record("import of \(name) failed: \(outcomes)")
            throw TestAudio.TestAudioError.missing(name)
        }
        return id
    }

    func segments(_ id: UUID) async throws -> [TranscriptSegment] {
        guard let rec = try await store.recording(id), let rev = rec.currentRevisionID else { return [] }
        return try await store.segments(revisionID: rev)
    }
}

extension Array where Element == TranscriptSegment {
    var fullText: String { map(\.rawText).joined(separator: " ") }
}

nonisolated enum Words {
    static func tokens(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }
    /// Longest-common-subsequence ratio over word tokens, 0...1 of the longer side.
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = tokens(a), y = tokens(b)
        guard !x.isEmpty, !y.isEmpty else { return x.isEmpty && y.isEmpty ? 1 : 0 }
        var prev = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            var cur = [Int](repeating: 0, count: y.count + 1)
            for j in 1...y.count { cur[j] = x[i-1] == y[j-1] ? prev[j-1] + 1 : max(prev[j], cur[j-1]) }
            prev = cur
        }
        return Double(prev[y.count]) / Double(max(x.count, y.count))
    }
    /// A run of `n` or more words that repeats immediately (a seam duplicate).
    static func adjacentRepeat(_ text: String, minWords n: Int = 4) -> [String]? {
        let t = tokens(text)
        guard t.count >= 2 * n else { return nil }
        for i in 0...(t.count - 2 * n) where Array(t[i..<i+n]) == Array(t[i+n..<i+2*n]) { return Array(t[i..<i+n]) }
        return nil
    }
}

//
//  AudioImporterTests.swift
//  WhispererIOSTests
//
//  Generated media through the real importer into a temp directory, with the in-memory store.
//

import AVFoundation
import Foundation
import Testing
@testable import WhispererIOS

@Suite("AudioImporter")
struct AudioImporterTests {
    struct Fixture {
        let root: URL
        let store = InMemoryLibraryStore()
        let importer: AudioImporter
        let recordings: URL
        let inbox: URL

        init() {
            root = CaptureTestSupport.tempDirectory("Import")
            let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
            let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
            try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            self.recordings = recordings
            self.inbox = inbox
            importer = AudioImporter(
                library: store,
                directoryFor: { id in
                    let url = recordings.appendingPathComponent(id.uuidString, isDirectory: true)
                    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    return url
                },
                inbox: { inbox },
                stagingDirectory: root.appendingPathComponent("Staging", isDirectory: true),
                freeBytes: { _ in 50_000_000_000 })
        }

        func source(_ name: String) -> URL { root.appendingPathComponent(name) }
        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func importsAStereoWAVAs16kMonoParts() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let wav = f.source("Team sync.wav")
        try CaptureTestSupport.writeTone(to: wav, seconds: 2, rate: 44_100, channels: 2)

        let outcomes = await f.importer.importFiles([wav], language: .auto, allowDuplicate: false)
        guard case .imported(let id, let fileName)? = outcomes.first else {
            Issue.record("expected an import, got \(outcomes)"); return
        }
        #expect(fileName == "Team sync.wav")
        let record = try #require(try await f.store.recording(id))
        #expect(record.kind == .imported)
        #expect(record.status == .queued)
        #expect(record.title == "Team sync")
        #expect(record.sourceFileName == "Team sync.wav")
        #expect(record.contentHash?.count == 64)
        #expect(record.audioParts == ["part-000.caf"])
        #expect(abs(record.duration - 2) < 0.05)

        let dir = f.recordings.appendingPathComponent(id.uuidString)
        let part = try CaptureTestSupport.frames(of: dir.appendingPathComponent("part-000.caf"))
        #expect(part.rate == 16_000)
        #expect(part.channels == 1)
        #expect(abs(Double(part.frames) - 32_000) < 800)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("original.wav").path))
        // The original source is untouched.
        #expect(FileManager.default.fileExists(atPath: wav.path))
    }

    @Test func importsAnAACFileWithNoVideo() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let m4a = f.source("voice memo.m4a")
        try CaptureTestSupport.writeTone(to: m4a, seconds: 1.5, rate: 44_100, channels: 1,
                                         settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 64_000])
        let outcomes = await f.importer.importFiles([m4a], language: LanguageChoice(rawValue: "en"), allowDuplicate: false)
        guard case .imported(let id, _)? = outcomes.first else {
            Issue.record("expected an import, got \(outcomes)"); return
        }
        let record = try #require(try await f.store.recording(id))
        #expect(record.language.rawValue == "en")
        #expect(abs(record.duration - 1.5) < 0.1)
    }

    @Test func duplicateIsDetectedUnlessAllowed() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let wav = f.source("tone.wav")
        try CaptureTestSupport.writeTone(to: wav, seconds: 0.5)

        let first = await f.importer.importFiles([wav], language: .auto, allowDuplicate: false)
        guard case .imported(let firstID, _)? = first.first else { Issue.record("first import failed"); return }

        let second = await f.importer.importFiles([wav], language: .auto, allowDuplicate: false)
        #expect(second == [.duplicate(existing: firstID, fileName: "tone.wav")])

        let forced = await f.importer.importFiles([wav], language: .auto, allowDuplicate: true)
        guard case .imported(let forcedID, _)? = forced.first else { Issue.record("forced import failed"); return }
        #expect(forcedID != firstID)
        #expect(try await f.store.recordings(filter: .imports, limit: nil).count == 2)
    }

    @Test func corruptMediaFails() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let broken = f.source("broken.wav")
        var bytes = [UInt8](repeating: 0, count: 64_000)
        var seed: UInt32 = 12_345
        for i in bytes.indices { seed = seed &* 1_664_525 &+ 1_013_904_223; bytes[i] = UInt8(truncatingIfNeeded: seed >> 24) }
        try Data(bytes).write(to: broken)

        let outcomes = await f.importer.importFiles([broken], language: .auto, allowDuplicate: false)
        #expect(outcomes == [.failed(fileName: "broken.wav", .importCorrupt)])
        #expect(try await f.store.recordings(filter: .all, limit: nil).isEmpty)
        // Nothing half-imported is left behind.
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: f.recordings.path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test func nonMediaFileIsUnsupported() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let text = f.source("notes.txt")
        try "not audio".write(to: text, atomically: true, encoding: .utf8)
        let outcomes = await f.importer.importFiles([text], language: .auto, allowDuplicate: false)
        #expect(outcomes == [.failed(fileName: "notes.txt", .importUnsupported)])
    }

    @Test func drainsTheShareInboxAndSkipsIncompleteItems() async throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let item = f.inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        try CaptureTestSupport.writeTone(to: item.appendingPathComponent("shared.wav"), seconds: 0.5)
        let incoming = f.inbox.appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: incoming.appendingPathComponent("partial.wav"))

        let outcomes = await f.importer.drainShareInbox()
        #expect(outcomes.count == 1)
        guard case .imported(_, let name)? = outcomes.first else { Issue.record("expected import"); return }
        #expect(name == "shared.wav")
        #expect(!FileManager.default.fileExists(atPath: item.path))
        #expect(FileManager.default.fileExists(atPath: incoming.path))
        #expect(await f.importer.drainShareInbox().isEmpty)
    }

    @Test func hashIsStreamedSHA256() throws {
        let dir = CaptureTestSupport.tempDirectory("Hash")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("abc.bin")
        try Data("abc".utf8).write(to: url)
        #expect(try AudioImporter.sha256(of: url) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}

@Suite("AudioImporter share inbox retry")
struct AudioImporterInboxRetryTests {
    private func make(free: @escaping @Sendable (URL) -> Int64?) -> (AudioImporter, URL, URL) {
        let root = CaptureTestSupport.tempDirectory("InboxRetry")
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let importer = AudioImporter(
            library: InMemoryLibraryStore(),
            directoryFor: { id in
                let url = recordings.appendingPathComponent(id.uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                return url
            },
            inbox: { inbox },
            stagingDirectory: root.appendingPathComponent("Staging", isDirectory: true),
            freeBytes: free)
        return (importer, inbox, root)
    }

    @Test func aTransientFailureKeepsTheSharedCopyUntilTheAttemptCap() async throws {
        let (importer, inbox, root) = make(free: { _ in 0 })   // no room: .storageFull
        defer { try? FileManager.default.removeItem(at: root) }
        let item = inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        let file = item.appendingPathComponent("shared.wav")
        try CaptureTestSupport.writeTone(to: file, seconds: 0.5)

        for attempt in 1..<AudioImporter.maxInboxAttempts {
            let outcomes = await importer.drainShareInbox()
            #expect(outcomes == [.failed(fileName: "shared.wav", .storageFull)], "failure is surfaced on attempt \(attempt)")
            #expect(FileManager.default.fileExists(atPath: file.path), "kept for retry after attempt \(attempt)")
        }
        let last = await importer.drainShareInbox()
        #expect(last == [.failed(fileName: "shared.wav", .storageFull)])
        #expect(!FileManager.default.fileExists(atPath: item.path), "given up on after the cap")
    }

    @Test func aRetryThatSucceedsImportsAndClearsTheItem() async throws {
        let space = Atomic64(0)
        let (importer, inbox, root) = make(free: { _ in space.value })
        defer { try? FileManager.default.removeItem(at: root) }
        let item = inbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        try CaptureTestSupport.writeTone(to: item.appendingPathComponent("shared.wav"), seconds: 0.5)

        #expect(await importer.drainShareInbox() == [.failed(fileName: "shared.wav", .storageFull)])
        space.value = 50_000_000_000
        let outcomes = await importer.drainShareInbox()
        guard case .imported? = outcomes.first else { Issue.record("expected import, got \(outcomes)"); return }
        #expect(!FileManager.default.fileExists(atPath: item.path))
    }

    @Test func staleHiddenItemsAreSweptAndFreshOnesKept() throws {
        let root = CaptureTestSupport.tempDirectory("InboxSweep")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let staleItem = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staleItem, withIntermediateDirectories: true)
        let staleHidden = staleItem.appendingPathComponent(".partial.wav")
        try Data([1]).write(to: staleHidden)
        let freshItem = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: freshItem, withIntermediateDirectories: true)
        let freshHidden = freshItem.appendingPathComponent(".partial.wav")
        try Data([1]).write(to: freshHidden)
        let staleTop = root.appendingPathComponent(".incoming-old", isDirectory: true)
        try fm.createDirectory(at: staleTop, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-3 * 86_400)
        for url in [staleHidden, staleTop, staleItem] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }

        AudioImporter.sweepStaleHiddenItems(in: root)

        #expect(!fm.fileExists(atPath: staleHidden.path))
        #expect(!fm.fileExists(atPath: staleItem.path), "emptied stale folder is removed")
        #expect(!fm.fileExists(atPath: staleTop.path))
        #expect(fm.fileExists(atPath: freshHidden.path))
    }
}

final class Atomic64: @unchecked Sendable {
    private let lock = NSLock()
    private var v: Int64
    init(_ v: Int64) { self.v = v }
    var value: Int64 { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}

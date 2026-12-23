//
//  ModelInstallTests.swift
//  WhispererIOSTests
//

import CryptoKit
import Foundation
import Testing
@testable import WhispererIOS

@Suite("Model install")
struct ModelInstallTests {

    func sandbox() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("model-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    @Test func checksumMismatchRejectsAndKeepsPreviousVersion() throws {
        let dir = try sandbox()
        let destination = dir.appendingPathComponent("ggml-test.bin")
        let previous = Data("previous model".utf8)
        try previous.write(to: destination)
        let staged = dir.appendingPathComponent("ggml-test.bin.download")
        try Data("tampered bytes".utf8).write(to: staged)

        #expect(throws: WhispererErrorCode.modelChecksum) {
            try ModelFileInstaller.verifyAndInstall(staged: staged, destination: destination, expectedSHA256: sha(Data("good".utf8)))
        }
        #expect(try Data(contentsOf: destination) == previous)
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    @Test func matchingChecksumReplacesAtomically() throws {
        let dir = try sandbox()
        let destination = dir.appendingPathComponent("ggml-test.bin")
        try Data("old".utf8).write(to: destination)
        let staged = dir.appendingPathComponent("ggml-test.bin.download")
        let good = Data("new model bytes".utf8)
        try good.write(to: staged)

        try ModelFileInstaller.verifyAndInstall(staged: staged, destination: destination, expectedSHA256: sha(good))
        #expect(try Data(contentsOf: destination) == good)
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathExtension("previous").path))
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    @Test func pinnedChecksumExistsForWhispererV3() {
        #expect(ModelChecksums.expectedSHA256(forFilename: WhisperCppEngine.model.rawValue)?.count == 64)
    }

    @Test func freeSpaceGateNeedsMargin() {
        #expect(!ModelFileInstaller.hasRoom(forDownloadOf: 547_000_000, free: 600_000_000))
        #expect(ModelFileInstaller.hasRoom(forDownloadOf: 547_000_000, free: 2_000_000_000))
    }

    @MainActor @Test func smallDevicesAreNotOfferedWhisper() async {
        let state = Keep.alive(ModelCatalogState())
        let settings = Keep.alive(AppSettings(defaults: UserDefaults(suiteName: "models-\(UUID().uuidString)")!))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("models-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manager = Keep.alive(ModelManager(state: state, store: InMemoryLibraryStore(), settings: settings,
                                              modelsDirectory: dir, physicalMemory: 4_000_000_000,
                                              defaults: UserDefaults(suiteName: "models-\(UUID().uuidString)")!))
        await manager.refresh()
        let whisper = state.entries.first { $0.id == ModelManager.whisperID }
        #expect(whisper?.isSupportedOnThisDevice == false)
        #expect(state.entries.contains { $0.id == ModelManager.qwenID } == false)
        #expect(state.activeASRModelID == ModelManager.appleID)
        await manager.download(ModelManager.whisperID)   // refused: unsupported, no network touched
        #expect(state.entries.first { $0.id == ModelManager.whisperID }?.state == .notInstalled)
    }
}

nonisolated final class SlowFakeTransfer: ModelTransferring, @unchecked Sendable {
    let lock = NSLock()
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }
    func run(progress: @escaping @Sendable (Double) -> Void) async -> ModelTransferResult {
        for _ in 0..<40 where !wasCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        return .cancelled(resumeData: nil)
    }
    func cancel() { lock.withLock { cancelled = true } }
}

@Suite("Model download guard")
struct ModelDownloadGuardTests {
    @MainActor @Test func doubleTapStartsOnlyOneTransfer() async {
        let state = Keep.alive(ModelCatalogState())
        let settings = Keep.alive(AppSettings(defaults: UserDefaults(suiteName: "models-\(UUID().uuidString)")!))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("models-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var made: [SlowFakeTransfer] = []
        let manager = Keep.alive(ModelManager(state: state, store: InMemoryLibraryStore(), settings: settings,
                                              modelsDirectory: dir, physicalMemory: 16_000_000_000,
                                              defaults: UserDefaults(suiteName: "models-\(UUID().uuidString)")!,
                                              makeTransfer: { _, _, _ in
            let t = SlowFakeTransfer(); made.append(t); return t
        }))
        await manager.refresh()
        async let first: Void = manager.download(ModelManager.whisperID)
        async let second: Void = manager.download(ModelManager.whisperID)
        _ = await (first, second)
        #expect(made.count == 1)
    }

    @MainActor @Test func cancelWhileStartingStopsTheTransferOnceItExists() async {
        let state = Keep.alive(ModelCatalogState())
        let settings = Keep.alive(AppSettings(defaults: UserDefaults(suiteName: "models-\(UUID().uuidString)")!))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("models-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var made: [SlowFakeTransfer] = []
        let manager = Keep.alive(ModelManager(state: state, store: InMemoryLibraryStore(), settings: settings,
                                              modelsDirectory: dir, physicalMemory: 16_000_000_000,
                                              defaults: UserDefaults(suiteName: "models-\(UUID().uuidString)")!,
                                              makeTransfer: { _, _, _ in
            let t = SlowFakeTransfer(); made.append(t); return t
        }))
        await manager.refresh()
        let run = Task { @MainActor in await manager.download(ModelManager.whisperID) }
        await Task.yield()                                // the download has started, its transfer does not exist yet
        manager.cancelDownload(ModelManager.whisperID)
        await run.value
        #expect(made.count == 1 && made[0].wasCancelled)
    }
}

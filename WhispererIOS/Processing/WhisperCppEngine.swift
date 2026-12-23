//
//  WhisperCppEngine.swift
//  WhispererIOS
//
//  Whisperer V3 (large-v3-turbo q5_0) through the shared `WhisperBridge` (whisper.cpp, Metal,
//  Core ML off). File transcription in bounded 30 s windows with a 1 s overlap de-duplicated at the
//  seam; language auto-detected per chunk until two consecutive chunks agree, then pinned (each
//  `.auto` decode costs a second encoder pass, and abort granularity is one encode).
//

import Foundation

nonisolated final class WhisperCppEngine: ASREngine, @unchecked Sendable {
    static let modelID = "whisper-v3-q5"
    static let model = WhisperModel.largeTurboQ5

    let id = WhisperCppEngine.modelID
    private let modelURL: URL
    private let vadURL: URL?
    private let residency: ModelResidency
    private let onThermalPause: @Sendable (Bool) -> Void
    private let current = BridgeBox()

    /// - Parameters:
    ///   - modelsDirectory: where ModelManager installs the `.bin`.
    ///   - onThermalPause: reported when a thermal pause starts/ends (any thread).
    init(modelsDirectory: URL = FileLocations.modelsDirectory,
         residency: ModelResidency = .shared,
         onThermalPause: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.modelURL = modelsDirectory.appendingPathComponent(Self.model.rawValue)
        let vad = modelsDirectory.appendingPathComponent(VADModel.sileroV6.rawValue)
        self.vadURL = FileManager.default.fileExists(atPath: vad.path) ? vad : nil
        self.residency = residency
        self.onThermalPause = onThermalPause
    }

    var isInstalled: Bool { FileManager.default.fileExists(atPath: modelURL.path) }

    func prepare() async throws {
        guard isInstalled else { throw WhispererErrorCode.modelMissing }
        do {
            _ = try await residency.whisperBridge(modelID: id, path: modelURL)
        } catch WhisperError.modelCorrupted {
            throw WhispererErrorCode.modelChecksum
        } catch {
            throw WhispererErrorCode.asrFailed
        }
    }

    func transcribe(_ input: ASRInput, options: ASROptions) -> AsyncThrowingStream<ASREvent, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: ASREvent.self, throwing: Error.self)
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { continuation.finish(); return }
            await self.residency.beginUse(self.id)
            do {
                try await self.run(input, options: options, continuation: continuation)
                continuation.finish()
            } catch {
                continuation.finish(throwing: Task.isCancelled ? CancellationError() : error)
            }
            await self.residency.endUse(self.id)
        }
        continuation.onTermination = { [weak self] _ in
            task.cancel()
            self?.current.abort()
        }
        return stream
    }

    func unload() async {
        await residency.unload(reason: "engine unload")
    }

    // MARK: - Run

    private func run(_ input: ASRInput, options: ASROptions,
                     continuation: AsyncThrowingStream<ASREvent, Error>.Continuation) async throws {
        guard isInstalled else { throw WhispererErrorCode.modelMissing }
        let source = AVAudioFileChunkSource(urls: input.audioURLs)
        let vad: SileroVAD? = vadURL.flatMap { try? SileroVAD(modelPath: $0) }
        let decoder = WhisperChunkDecoder(engine: self, vad: vad)
        let driver = ChunkedTranscriptionDriver(chunkSeconds: min(30, max(5, options.chunkSeconds)), overlap: 1)
        let pause = onThermalPause
        let residency = residency
        try await driver.run(
            source: source, decoder: decoder, startAt: input.startAt, language: options.language,
            emit: { continuation.yield($0) },
            betweenChunks: { try await residency.waitWhileThermalSerious(onPause: pause) })
    }

    /// One decode on the resident bridge. Leased per chunk so pressure can unload between chunks.
    fileprivate func decode(_ samples: [Float], language: String?) async throws -> ChunkDecodeResult {
        try Task.checkCancellation()
        let bridge = try await residency.whisperBridge(modelID: id, path: modelURL)
        current.set(bridge)
        defer { current.set(nil) }
        bridge.resetAbort()
        let lang = language.flatMap { TranscriptionLanguage(rawValue: $0) } ?? .auto
        let segments: [WhisperTimedSegment]
        do {
            segments = try bridge.transcribeTimestampedChecked(samples: samples, language: lang)
        } catch {
            Logger.error("whisper chunk decode unavailable: \(error.localizedDescription)", subsystem: .transcription)
            throw WhispererErrorCode.asrFailed
        }
        try Task.checkCancellation()
        let detected = lang == .auto ? bridge.lastDetectedLanguage : lang.rawValue
        return ChunkDecodeResult(segments: segments.map { TimedText(start: $0.start, end: $0.end, text: $0.text) },
                                 detectedLanguage: detected)
    }
}

nonisolated private struct WhisperChunkDecoder: ChunkDecoder, @unchecked Sendable {
    let engine: WhisperCppEngine
    let vad: SileroVAD?

    func decode(_ samples: [Float], language: String?) async throws -> ChunkDecodeResult {
        try await engine.decode(samples, language: language)
    }

    func hasSpeech(_ samples: [Float]) -> Bool {
        if let vad { return vad.hasSpeech(samples: samples) }
        return EnergyGate.hasSpeech(samples)
    }
}

/// The bridge decoding right now, so cancellation can call `requestAbort()` from any thread.
nonisolated private final class BridgeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bridge: WhisperBridge?
    func set(_ b: WhisperBridge?) { lock.lock(); bridge = b; lock.unlock() }
    func abort() { lock.lock(); let b = bridge; lock.unlock(); b?.requestAbort() }
}

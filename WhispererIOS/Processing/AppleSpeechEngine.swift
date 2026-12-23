//
//  AppleSpeechEngine.swift
//  WhispererIOS
//
//  Default engine: Apple's on-device SpeechTranscriber (iOS 26). No app download, but the
//  system speech assets for a locale may not be installed. This engine never installs them by
//  itself: it throws `.modelMissing` and the UI offers `AppleSpeechAssets.install` from a button.
//
//  Audio is fed part by part in 2 s buffers with absolute `bufferStartTime`, so result ranges are
//  real recording times. Feeding is paced against finalized results so memory stays bounded on a
//  3-hour file.
//

import AVFoundation
import CoreMedia
import Foundation
import Speech

// MARK: - Assets

nonisolated enum AppleSpeechAssetStatus: Equatable, Sendable {
    case unsupported
    /// Supported but the system assets must be downloaded first (needs the user's OK).
    case needsDownload(localeID: String)
    case installed(localeID: String)
}

nonisolated enum AppleSpeechAssets {
    /// Resolves `language` (auto = the device locale) to a SpeechTranscriber locale.
    static func locale(for language: LanguageChoice) async -> Locale? {
        let wanted = language.isAuto ? Locale.current : Locale(identifier: language.rawValue)
        return await SpeechTranscriber.supportedLocale(equivalentTo: wanted)
    }

    static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                          attributeOptions: [.audioTimeRange])
    }

    /// Never downloads. `AssetInventory.status` is only a hint (it under-reports on some devices,
    /// see DictationAssets.swift), so `installedLocales` also counts as installed.
    static func status(for language: LanguageChoice) async -> AppleSpeechAssetStatus {
        guard SpeechTranscriber.isAvailable, let locale = await locale(for: language) else { return .unsupported }
        let id = locale.identifier(.bcp47)
        let installedIDs = await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) }
        if installedIDs.contains(id) { return .installed(localeID: id) }
        switch await AssetInventory.status(forModules: [makeTranscriber(locale)]) {
        case .installed: return .installed(localeID: id)
        case .unsupported: return .unsupported
        case .supported, .downloading: return .needsDownload(localeID: id)
        @unknown default: return .needsDownload(localeID: id)
        }
    }

    /// The explicit install, called only from a button the user pressed. Reports 0…1.
    static func install(for language: LanguageChoice, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let locale = await locale(for: language) else { throw WhispererErrorCode.asrUnsupportedLanguage }
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [makeTranscriber(locale)]) else {
            progress(1); return
        }
        Logger.info("Apple speech assets: installing \(locale.identifier(.bcp47)) (user request)", subsystem: .model)
        let reporter = Task { [weak request] in
            while let r = request, !r.progress.isFinished, !Task.isCancelled {
                progress(r.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { reporter.cancel() }
        do {
            try await request.downloadAndInstall()
        } catch {
            Logger.warning("Apple speech asset install failed: \(error.localizedDescription)", subsystem: .model)
            throw WhispererErrorCode.modelDownloadFailed
        }
        progress(1)
    }

    /// Allocates an installed locale to this app so the analyzer may use it. Never downloads (App Store 4.2.3(ii)):
    /// `reserve(locale:)` is the pure allocation, unlike `AssetInventory.assetInstallationRequest`, whose
    /// `downloadAndInstall` fetches a newer asset when one is needed, even from a background task. If the locale is
    /// not already installed the work would need a download, so this throws `.modelMissing` and the UI offers `install`.
    static func allocateInstalled(_ locale: Locale) async throws {
        let id = locale.identifier(.bcp47)
        let installed = await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) }.contains(id)
        let status = await AssetInventory.status(forModules: [makeTranscriber(locale)])
        guard installed || status == .installed else { throw WhispererErrorCode.modelMissing }
        if await AssetInventory.reservedLocales.contains(where: { $0.identifier(.bcp47) == id }) { return }
        do {
            _ = try await AssetInventory.reserve(locale: locale)
        } catch {
            Logger.warning("Apple speech locale allocation failed: \(error.localizedDescription)", subsystem: .model)
            throw WhispererErrorCode.modelMissing
        }
    }
}

// MARK: - Engine

nonisolated final class AppleSpeechEngine: ASREngine, @unchecked Sendable {
    static let modelID = "apple-speech"
    let id = AppleSpeechEngine.modelID

    /// Seconds of audio fed ahead of the last finalized result before forcing finalization.
    private let maxLead: Double = 90
    private let bufferSeconds: Double = 2

    init() {}

    func prepare() async throws {
        guard SpeechTranscriber.isAvailable else { throw WhispererErrorCode.asrUnsupportedLanguage }
    }

    func unload() async {}

    func transcribe(_ input: ASRInput, options: ASROptions) -> AsyncThrowingStream<ASREvent, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: ASREvent.self, throwing: Error.self)
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { continuation.finish(); return }
            do {
                try await self.run(input, options: options, continuation: continuation)
                continuation.finish()
            } catch {
                continuation.finish(throwing: Task.isCancelled ? CancellationError() : error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    private func run(_ input: ASRInput, options: ASROptions,
                     continuation: AsyncThrowingStream<ASREvent, Error>.Continuation) async throws {
        let status = await AppleSpeechAssets.status(for: options.language)
        let locale: Locale
        switch status {
        case .unsupported: throw WhispererErrorCode.asrUnsupportedLanguage
        case .needsDownload: throw WhispererErrorCode.modelMissing
        case .installed(let id):
            locale = Locale(identifier: id)
        }
        try await AppleSpeechAssets.allocateInstalled(locale)
        if let code = locale.language.languageCode?.identifier { continuation.yield(.languageDetected(code)) }

        let spans = AudioTimeline.spans(for: input.audioURLs)
        let total = spans.last?.end ?? 0
        for (index, span) in spans.enumerated() where span.end > input.startAt && span.duration > 0 && !span.isGap {
            try Task.checkCancellation()
            try await transcribePart(url: input.audioURLs[index], span: span, startAt: input.startAt,
                                     locale: locale, total: total, continuation: continuation)
            continuation.yield(.progress(processedSeconds: span.end, totalSeconds: total))
        }
        if spans.allSatisfy({ $0.end <= input.startAt }) {
            continuation.yield(.progress(processedSeconds: max(input.startAt, total), totalSeconds: total))
        }
    }

    private func transcribePart(url: URL, span: AudioPartSpan, startAt: TimeInterval, locale: Locale,
                                total: TimeInterval,
                                continuation: AsyncThrowingStream<ASREvent, Error>.Continuation) async throws {
        let transcriber = AppleSpeechAssets.makeTranscriber(locale)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw WhispererErrorCode.asrFailed
        }
        let file = try AVAudioFile(forReading: url)
        let fileRate = file.processingFormat.sampleRate
        let localStart = max(0, startAt - span.offset)
        file.framePosition = AVAudioFramePosition(localStart * fileRate)

        let finalized = FinalizedClock(localStart)
        let (inputs, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let offset = span.offset
        let floor = startAt
        let langCode = locale.language.languageCode?.identifier

        let results = Task {
            for try await result in transcriber.results where result.isFinal {
                let text = SeamDeduplicator.normalize(String(result.text.characters))
                let start = offset + result.range.start.seconds
                let end = offset + CMTimeRangeGetEnd(result.range).seconds
                finalized.advance(to: max(end - offset, result.resultsFinalizationTime.seconds))
                guard !text.isEmpty, end > floor + 0.05 else { continue }
                continuation.yield(.segment(start: max(start, floor), end: end, text: text, language: langCode, confidence: nil))
                continuation.yield(.progress(processedSeconds: end, totalSeconds: total))
            }
        }

        do {
            try await analyzer.start(inputSequence: inputs)
            guard let converter = AVAudioConverter(from: file.processingFormat, to: format) else { throw WhispererErrorCode.asrFailed }
            var localTime = localStart
            let framesPerBuffer = AVAudioFrameCount(bufferSeconds * fileRate)
            while file.framePosition < file.length {
                try Task.checkCancellation()
                let remaining = AVAudioFrameCount(file.length - file.framePosition)
                let count = min(framesPerBuffer, remaining)
                guard let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else { break }
                try file.read(into: raw, frameCount: count)
                guard raw.frameLength > 0 else { break }
                let converted = try Self.convert(raw, with: converter, to: format)
                feed.yield(AnalyzerInput(buffer: converted, bufferStartTime: CMTime(seconds: localTime, preferredTimescale: 48_000)))
                localTime += Double(raw.frameLength) / fileRate
                if localTime - finalized.value > maxLead {
                    // Bound memory: force results out for audio well behind the feed head.
                    try await analyzer.finalize(through: CMTime(seconds: localTime - maxLead / 3, preferredTimescale: 48_000))
                }
            }
            feed.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            try await results.value
        } catch {
            feed.finish()
            results.cancel()
            await analyzer.cancelAndFinishNow()
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if let code = error as? WhispererErrorCode { throw code }
            Logger.error("SpeechAnalyzer file pass failed: \(error.localizedDescription)", subsystem: .transcription)
            throw WhispererErrorCode.asrFailed
        }
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter,
                                to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if buffer.format == format { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw WhispererErrorCode.asrFailed }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, statusPtr in
            if supplied { statusPtr.pointee = .noDataNow; return nil }
            supplied = true
            statusPtr.pointee = .haveData
            return buffer
        }
        if status == .error { throw WhispererErrorCode.asrFailed }
        return out
    }
}

/// Part-local seconds finalized so far, written by the results task and read by the feeder.
nonisolated private final class FinalizedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: Double
    init(_ start: Double) { seconds = start }
    var value: Double { lock.lock(); defer { lock.unlock() }; return seconds }
    func advance(to s: Double) { lock.lock(); if s.isFinite, s > seconds { seconds = s }; lock.unlock() }
}

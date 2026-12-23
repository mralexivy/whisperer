//
//  CaptureLivePreview.swift
//  WhispererIOS
//
//  Provisional live text while recording, from the shared `SystemLivePreviewBridge` (Apple's
//  on-device `DictationTranscriber`). The writer hands it 16 kHz mono floats on its queue; they go
//  through an ordered, bounded stream to the bridge actor. Preview audio may be dropped under
//  load — the stored parts are the source of truth and the final pass re-decodes them.
//
//  Assets: this never starts a download. Live text runs only for languages whose dictation assets
//  are already installed (checked with `DictationTranscriber.installedLocales` and
//  `AssetInventory.status`); otherwise `start` returns nil and the UI shows no live text. The
//  bridge is built with only installed languages as candidates, so its own readiness check is the
//  allocation step for an installed locale, not a download.
//

import Foundation
import Speech

@MainActor
final class CaptureLivePreview {
    nonisolated struct Update: Sendable, Equatable {
        var committed: String
        var volatile: String
        var language: String?
    }

    private let bridge: SystemLivePreviewBridge
    private let continuation: AsyncStream<[Float]>.Continuation
    private var feedTask: Task<Void, Never>?
    private var committed = ""
    private var full = ""
    private var language: String?
    private var isStopped = false
    private let onUpdate: (Update) -> Void

    /// Feeds 16 kHz mono floats; safe from any thread. Drops the oldest audio past ~5 s backlog.
    nonisolated let sink: @Sendable ([Float]) -> Void

    private init(bridge: SystemLivePreviewBridge, onUpdate: @escaping (Update) -> Void) {
        self.bridge = bridge
        self.onUpdate = onUpdate
        let (stream, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(50))
        self.continuation = continuation
        sink = { samples in continuation.yield(samples) }
        feedTask = Task.detached(priority: .userInitiated) { [bridge] in
            for await samples in stream { await bridge.feed(samples: samples) }
        }
    }

    /// Starts a live session, or returns nil when no installed Apple dictation language fits.
    static func start(language choice: LanguageChoice, preferredLanguages: [String],
                      onUpdate: @escaping (Update) -> Void) async -> CaptureLivePreview? {
        let installed = await installedLanguages(for: choice, preferred: preferredLanguages)
        guard !installed.isEmpty else {
            Logger.info("Capture: live text unavailable — no installed dictation language for \(choice.rawValue)", subsystem: .transcription)
            return nil
        }
        let bridge = SystemLivePreviewBridge(preferredLanguages: installed)
        let session = CaptureLivePreview(bridge: bridge, onUpdate: onUpdate)
        await session.begin(language: choice.isAuto ? .auto : installed[0])
        guard await bridge.isStreaming() else {
            session.stop()
            Logger.info("Capture: live text did not start", subsystem: .transcription)
            return nil
        }
        session.language = await bridge.streamingLanguage()?.rawValue
        session.publish()
        return session
    }

    private func begin(language: TranscriptionLanguage) async {
        let fullHandler: @Sendable (String) -> Void = { [weak self] text in
            Task { @MainActor in self?.receive(full: text) }
        }
        let stableHandler: @Sendable (String) -> Void = { [weak self] text in
            Task { @MainActor in self?.receive(committed: text) }
        }
        await bridge.setPreviewCallback(fullHandler)
        await bridge.setStableTextCallback(stableHandler)
        await bridge.beginSession(language: language)
    }

    /// Ends the session in the background; ordinary stop never waits for Apple's finalize.
    func stop() {
        guard !isStopped else { return }
        isStopped = true
        continuation.finish()
        let bridge = bridge
        let feed = feedTask
        feedTask = nil
        Task.detached(priority: .utility) {
            await feed?.value
            _ = await bridge.endSession()
        }
    }

    private func receive(full text: String) {
        guard !isStopped else { return }
        full = text
        publish()
    }

    private func receive(committed text: String) {
        guard !isStopped else { return }
        committed = text
        publish()
        Task { [weak self, bridge] in
            let language = await bridge.streamingLanguage()?.rawValue
            guard let self, !self.isStopped, language != self.language else { return }
            self.language = language
            self.publish()
        }
    }

    private func publish() {
        let committedWords = committed.split(separator: " ", omittingEmptySubsequences: true).count
        let fullWords = full.split(separator: " ", omittingEmptySubsequences: true)
        let volatile = fullWords.count > committedWords ? fullWords[committedWords...].joined(separator: " ") : ""
        onUpdate(Update(committed: committed, volatile: volatile, language: language))
    }

    // MARK: - Installed languages

    /// Languages Apple dictation can stream right now without downloading anything.
    nonisolated static func installedLanguages(for choice: LanguageChoice, preferred: [String]) async -> [TranscriptionLanguage] {
        let candidates: [TranscriptionLanguage]
        if choice.isAuto {
            var list = preferred.compactMap { TranscriptionLanguage.from(languageTag: $0) }.filter { $0 != .auto }
            list += Locale.preferredLanguages.compactMap { TranscriptionLanguage.from(languageTag: $0) }
            var seen = Set<TranscriptionLanguage>()
            candidates = list.filter { seen.insert($0).inserted }
        } else {
            candidates = TranscriptionLanguage.from(languageTag: choice.rawValue).map { [$0] } ?? []
        }
        guard !candidates.isEmpty else { return [] }

        let installedIDs = Set(await DictationTranscriber.installedLocales.map { $0.identifier(.bcp47) })
        var ready: [TranscriptionLanguage] = []
        for language in candidates {
            guard let base = language.locale,
                  let locale = await DictationTranscriber.supportedLocale(equivalentTo: base) else { continue }
            // Both signals must agree: a locale in `installedLocales` whose assets Apple reports as anything but
            // installed may still need a newer asset, and starting the bridge would download it silently.
            // Then live text is simply off (App Store 4.2.3(ii)).
            let module = DictationTranscriber(locale: locale, preset: SystemLivePreviewBridge.preset)
            if installedIDs.contains(locale.identifier(.bcp47)),
               await AssetInventory.status(forModules: [module]) == .installed {
                ready.append(language)
            }
        }
        return ready
    }
}

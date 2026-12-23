//
//  CaptureCoordinator.swift
//  WhispererIOS
//
//  The live `CaptureService`: AVAudioEngine input tap → `CaptureRingBuffer` → `SegmentedAudioWriter`
//  (own queue) → `part-NNN.caf`, with state published into `CaptureState`.
//
//  Rules it enforces (spec S04, S05, §5):
//  - One mic session per device: a second `start` while active throws.
//  - Capture begins only after the audio session is active AND the first part exists on disk.
//  - The tap only copies into the ring buffer; resampling, I/O and inference happen elsewhere.
//  - A system pause (call, Siri, route loss, media reset, low storage) is never auto-resumed —
//    the user taps Resume. Each resume starts a new part.
//  - Stop is immediate (live text finalizes in the background); discard is the only delete.
//

import AVFAudio
import Foundation

@MainActor
final class CaptureCoordinator: CaptureService {
    private let state: CaptureState
    private let library: any LibraryStore
    private let session: AudioSessionController
    private let directoryFor: (UUID) -> URL
    private let preferredLanguages: () -> [String]

    private var engine: AVAudioEngine?
    private var engineObserver: NSObjectProtocol?
    private var tapInstalled = false
    private var needsEngineRebuild = false
    private var ring: CaptureRingBuffer?
    private var writer: SegmentedAudioWriter?
    private var recording: Recording?
    private var livePreview: CaptureLivePreview?
    private var liveTask: Task<Void, Never>?
    private var meterTask: Task<Void, Never>?
    /// Recorded seconds before the current run (pauses excluded).
    private var accumulated: TimeInterval = 0
    private var runningSince: Date?
    /// Bumped per recording so late events from an earlier one are ignored.
    private var generation = 0

    init(state: CaptureState, library: any LibraryStore,
         session: AudioSessionController? = nil,
         directoryFor: @escaping (UUID) -> URL = FileLocations.recordingDirectory,
         preferredLanguages: @escaping () -> [String] = { Locale.preferredLanguages }) {
        self.state = state
        self.library = library
        self.session = session ?? AudioSessionController()
        self.directoryFor = directoryFor
        self.preferredLanguages = preferredLanguages
        wireSession()
    }

    // MARK: - CaptureService

    func start(_ request: CaptureRequest) async throws -> UUID {
        guard !state.isActive else {
            Logger.warning("Capture: start ignored — a recording is already active", subsystem: .audio)
            throw WhispererErrorCode.audioSessionFailed
        }
        generation &+= 1
        resetState(for: request)
        state.phase = .starting

        var createdID: UUID?
        var createdDirectory: URL?
        var createdWriter: SegmentedAudioWriter?
        do {
            try await session.ensureMicrophonePermission()
            try session.activate()

            let engine = makeEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                Logger.error("Capture: no usable input (rate \(format.sampleRate), channels \(format.channelCount))", subsystem: .audio)
                throw WhispererErrorCode.audioSessionFailed
            }

            let id = UUID()
            let directory = directoryFor(id)
            createdDirectory = directory
            let ring = CaptureRingBuffer()
            let writer = SegmentedAudioWriter(directory: directory, ring: ring,
                                              storageRate: request.quality == .high ? nil : SegmentedAudioWriter.standardSampleRate)
            createdWriter = writer
            writer.setEventHandler(makeEventHandler(generation: generation))
            // Durable file first: nothing is captured that has nowhere to go.
            let firstPart = try writer.openPart(inputSampleRate: format.sampleRate)
            self.ring = ring
            self.writer = writer

            let record = Recording(id: id, kind: request.kind, title: Self.title(for: request), status: .recording,
                                   language: request.language, template: request.template,
                                   quality: request.quality, audioParts: [firstPart])
            do {
                try await library.upsert(record)
            } catch {
                throw WhispererErrorCode.databaseFailed
            }
            createdID = id
            recording = record

            try installTapAndStart(engine: engine, format: format, ring: ring)

            state.recordingID = id
            state.title = record.title
            state.inputName = session.currentInputName
            state.phase = .recording
            runningSince = Date()
            startMeter()
            if request.livePreview { startLivePreview(language: request.language) }
            Haptics.recordingStarted()
            Logger.info("Capture: started \(request.kind.rawValue) (\(request.quality.rawValue), input \(Int(format.sampleRate)) Hz × \(format.channelCount))", subsystem: .audio)
            return id
        } catch {
            let code = (error as? WhispererErrorCode) ?? .audioSessionFailed
            Logger.error("Capture: start failed — \(code.rawValue)", subsystem: .audio)
            removeTap()
            engine?.stop()
            createdWriter?.cancel()
            if let createdID { try? await library.delete(createdID) }
            if let createdDirectory { try? FileManager.default.removeItem(at: createdDirectory) }
            teardown()
            state.lastError = code
            throw code
        }
    }

    func pause() async {
        await pause(reason: .user)
    }

    func resume() async throws {
        guard case .paused = state.phase, let writer, let ring, var record = recording else { return }
        state.lastError = nil
        do {
            if !session.isActive { try session.activate() }
            if needsEngineRebuild || engine == nil {
                needsEngineRebuild = false
                _ = makeEngine()
            }
            guard let engine else { throw WhispererErrorCode.audioSessionFailed }
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw WhispererErrorCode.audioSessionFailed }
            ring.reset()
            try writer.openPart(inputSampleRate: format.sampleRate)
            try installTapAndStart(engine: engine, format: format, ring: ring)
        } catch {
            let code = (error as? WhispererErrorCode) ?? .audioSessionFailed
            Logger.warning("Capture: resume failed — \(code.rawValue)", subsystem: .audio)
            removeTap()
            writer.closePart()
            state.lastError = code
            throw code
        }
        record.status = .recording
        record.audioParts = writer.parts
        record.duration = writer.recordedSeconds
        record.updatedAt = Date()
        recording = record
        try? await library.upsert(record)
        state.inputName = session.currentInputName
        state.phase = .recording
        runningSince = Date()
        Logger.info("Capture: resumed", subsystem: .audio)
    }

    func stop() async throws -> UUID {
        guard state.isActive, let writer, var record = recording else {
            throw WhispererErrorCode.writeFailed
        }
        state.phase = .finishing
        removeTap()
        engine?.stop()
        writer.accountTrailingDrop()
        let parts = writer.finish()
        livePreview?.stop()
        livePreview = nil

        record.status = .finalized
        record.audioParts = parts
        record.duration = writer.recordedSeconds
        record.updatedAt = Date()
        recording = record
        var saveError: Error?
        do { try await library.upsert(record) } catch { saveError = error }

        state.elapsed = record.duration
        teardown()
        Haptics.recordingStopped()
        Logger.info(String(format: "Capture: stopped — %.1fs in %d part(s), %d gap(s)", record.duration, parts.count, state.gapCount), subsystem: .audio)
        if saveError != nil { throw WhispererErrorCode.databaseFailed }
        return record.id
    }

    func discard() async {
        guard state.isActive else { return }
        removeTap()
        engine?.stop()
        writer?.cancel()
        livePreview?.stop()
        livePreview = nil
        if let id = recording?.id { try? await library.delete(id) }
        if let dir = writer?.directory { try? FileManager.default.removeItem(at: dir) }
        teardown()
        state.recordingID = nil
        state.elapsed = 0
        Logger.info("Capture: recording discarded", subsystem: .audio)
    }

    func addBookmark(note: String?) async {
        guard state.isActive, let id = recording?.id else { return }
        let mark = Bookmark(id: UUID(), recordingID: id, time: currentElapsed(), note: note, createdAt: Date())
        do { try await library.addBookmark(mark) } catch {
            Logger.warning("Capture: bookmark not saved", subsystem: .audio)
        }
    }

    // MARK: - Pause

    private func pause(reason: CaptureState.PauseReason) async {
        guard state.phase == .recording || (state.phase == .starting && reason != .user),
              let writer, var record = recording else { return }
        removeTap()
        if !needsEngineRebuild { engine?.stop() }
        writer.accountTrailingDrop()
        writer.closePart()
        if let runningSince { accumulated += Date().timeIntervalSince(runningSince) }
        runningSince = nil
        state.elapsed = accumulated
        state.phase = .paused(reason: reason)
        if reason != .user { Haptics.warning() }

        record.status = .paused
        record.audioParts = writer.parts
        record.duration = writer.recordedSeconds
        record.updatedAt = Date()
        recording = record
        try? await library.upsert(record)
        Logger.info("Capture: paused (\(String(describing: reason)))", subsystem: .audio)
    }

    // MARK: - Engine

    private func makeEngine() -> AVAudioEngine {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        let engine = AVAudioEngine()
        self.engine = engine
        tapInstalled = false
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engineConfigurationChanged() }
        }
        return engine
    }

    private func installTapAndStart(engine: AVAudioEngine, format: AVAudioFormat, ring: CaptureRingBuffer) throws {
        removeTap()
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format, block: Self.tapBlock(ring))
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            Logger.error("Capture: engine start failed — \((error as NSError).code)", subsystem: .audio)
            throw WhispererErrorCode.audioSessionFailed
        }
    }

    /// Built outside the main actor so the block carries no actor isolation: it runs on the
    /// audio thread and only copies into the ring buffer.
    nonisolated private static func tapBlock(_ ring: CaptureRingBuffer) -> AVAudioNodeTapBlock {
        { buffer, _ in ring.write(buffer) }
    }

    private func removeTap() {
        guard tapInstalled, let engine, !needsEngineRebuild else { tapInstalled = false; return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    /// The hardware format changed under a running engine (new headset, sample-rate switch). The
    /// engine has stopped; restart it with the new format in a new part, or pause if that fails.
    private func engineConfigurationChanged() {
        guard state.phase == .recording, let engine, let writer, let ring else { return }
        Logger.info("Capture: audio configuration changed — continuing in a new part", subsystem: .audio)
        removeTap()
        writer.accountTrailingDrop()
        let format = engine.inputNode.outputFormat(forBus: 0)
        do {
            guard format.sampleRate > 0, format.channelCount > 0 else { throw WhispererErrorCode.audioSessionFailed }
            try writer.openPart(inputSampleRate: format.sampleRate)
            try installTapAndStart(engine: engine, format: format, ring: ring)
            state.inputName = session.currentInputName
        } catch {
            Task { await self.pause(reason: .routeLost) }
        }
    }

    // MARK: - Session events

    private func wireSession() {
        session.onInterruption = { [weak self] in
            guard let self else { return }
            Task { await self.pause(reason: .interruption) }
        }
        session.onInterruptionEnded = { _ in
            // Spec S04: stay paused even when the system suggests resuming; the user taps Resume.
        }
        session.onRouteLost = { [weak self] in
            guard let self else { return }
            Task { await self.pause(reason: .routeLost) }
        }
        session.onRouteChanged = { [weak self] in
            guard let self, self.state.isActive else { return }
            self.state.inputName = self.session.currentInputName
        }
        session.onMediaServicesReset = { [weak self] in
            guard let self, self.state.isActive else { return }
            // Every audio object is invalid now: drop the engine without touching it.
            self.needsEngineRebuild = true
            self.tapInstalled = false
            if let observer = self.engineObserver { NotificationCenter.default.removeObserver(observer) }
            self.engineObserver = nil
            self.engine = nil
            Task { await self.pause(reason: .mediaServicesReset) }
        }
    }

    // MARK: - Writer events

    private func makeEventHandler(generation: Int) -> @Sendable (SegmentedAudioWriter.Event) -> Void {
        { [weak self] event in
            Task { @MainActor in self?.handle(event, generation: generation) }
        }
    }

    private func handle(_ event: SegmentedAudioWriter.Event, generation: Int) {
        guard generation == self.generation, state.isActive else { return }
        switch event {
        case .partStarted(let name, _):
            guard var record = recording, !record.audioParts.contains(name) else { return }
            record.audioParts.append(name)
            record.duration = writer?.recordedSeconds ?? record.duration
            record.updatedAt = Date()
            recording = record
            // A narrow update: a whole-row upsert from this detached task could land after `pause` or `stop` wrote
            // their status and revert it. In-memory stores (previews) fall back to the old upsert.
            let library = library
            let parts = record.audioParts, duration = record.duration
            if let narrow = library as? any RecordingAudioUpdating {
                Task { try? await narrow.setAudio(record.id, parts: parts, duration: duration) }
            } else {
                Task { try? await library.upsert(record) }
            }
        case .partClosed:
            break
        case .gap:
            state.gapCount += 1
        case .storageLow:
            state.lastError = .storageFull
            Task { await self.pause(reason: .storageLow) }
        case .writeFailed:
            state.lastError = .writeFailed
            Task { await self.pause(reason: .storageLow) }
        }
    }

    // MARK: - Meter, elapsed, live text

    private func currentElapsed() -> TimeInterval {
        accumulated + (runningSince.map { Date().timeIntervalSince($0) } ?? 0)
    }

    private func startMeter() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }   // released: end the loop instead of spinning forever
                guard self.state.phase == .recording, let ring = self.ring else { continue }
                self.state.elapsed = self.currentElapsed()
                self.state.levels.append(Self.normalizedLevel(rms: ring.takePeakRMS()))
                if self.state.levels.count > 120 { self.state.levels.removeFirst(self.state.levels.count - 120) }
            }
        }
    }

    /// Linear RMS → 0…1 on a -50…0 dBFS scale.
    nonisolated static func normalizedLevel(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        return max(0, min(1, (db + 50) / 50))
    }

    private func startLivePreview(language: LanguageChoice) {
        state.isLivePreviewAvailable = false
        let generation = generation
        let preferred = preferredLanguages()
        liveTask = Task { [weak self] in
            let preview = await CaptureLivePreview.start(language: language, preferredLanguages: preferred) { update in
                guard let self, self.generation == generation, self.state.isActive else { return }
                self.state.liveCommittedText = update.committed
                self.state.liveVolatileText = update.volatile
                if let lang = update.language { self.state.liveLanguage = lang }
            }
            guard let self, self.generation == generation, self.state.isActive else {
                preview?.stop()
                return
            }
            self.livePreview = preview
            self.state.isLivePreviewAvailable = preview != nil
            self.writer?.setPreviewSink(preview?.sink)
        }
    }

    // MARK: - State

    private func resetState(for request: CaptureRequest) {
        state.kind = request.kind
        state.title = Self.title(for: request)
        state.recordingID = nil
        state.elapsed = 0
        state.levels = []
        state.liveCommittedText = ""
        state.liveVolatileText = ""
        state.liveLanguage = request.language.isAuto ? nil : request.language.rawValue
        state.isLivePreviewAvailable = false
        state.gapCount = 0
        state.lastError = nil
        state.inputName = nil
        accumulated = 0
        runningSince = nil
    }

    private func teardown() {
        meterTask?.cancel()
        meterTask = nil
        liveTask?.cancel()
        liveTask = nil
        livePreview?.stop()
        livePreview = nil
        removeTap()
        if !needsEngineRebuild { engine?.stop() }
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        engine = nil
        needsEngineRebuild = false
        writer = nil
        ring = nil
        recording = nil
        runningSince = nil
        session.deactivate()
        state.phase = .idle
    }

    private static func title(for request: CaptureRequest) -> String {
        let trimmed = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let date = Date().formatted(date: .abbreviated, time: .shortened)
        switch request.kind {
        case .dictation: return String(localized: "Dictation \(date)")
        default: return String(localized: "Meeting \(date)")
        }
    }
}

//
//  ModelManager.swift
//  WhispererIOS
//
//  ModelManaging: the catalog (Apple speech + Whisperer V3, Qwen behind the flag), downloads and
//  activation. Guideline 4.2.3(ii): `download` is only ever called from a button that names the
//  size (ModelConsentSheet); it records consent with the shared `ModelDownloadConsent` and nothing
//  here downloads on its own.
//
//  Download: URLSession download task, resumable (resume data kept on disk across cancel/failure),
//  staged, SHA-256 verified against `ModelChecksums`, then atomically moved into
//  `FileLocations.modelsDirectory` (see ModelFileInstaller). A model a running job uses is never
//  deleted.
//

import Foundation

@MainActor
final class ModelManager: ModelManaging {
    static let appleID = AppleSpeechEngine.modelID
    static let whisperID = WhisperCppEngine.modelID
    static let qwenID = "qwen3-asr"
    /// Devices below this RAM are not offered Whisperer V3 (model + Metal buffers + app).
    static let minimumWhisperRAM: UInt64 = 6 * 1_000_000_000

    private let state: ModelCatalogState
    private let store: any LibraryStore
    private let settings: AppSettings
    private let residency: ModelResidency
    private let modelsDirectory: URL
    private let physicalMemory: UInt64
    private let defaults: UserDefaults
    private var transfer: (any ModelTransferring)?
    /// Set synchronously when a download starts, before the first suspension: a second tap during the awaits that
    /// precede the transfer cannot start a second transfer racing on the same staging file.
    private var downloadInFlight = false
    private var cancelRequested = false
    private let makeTransfer: @MainActor (URL, Data?, Int64) -> any ModelTransferring
    private static let activeKey = "ios.activeASRModel"

    init(state: ModelCatalogState, store: any LibraryStore, settings: AppSettings,
         residency: ModelResidency = .shared, modelsDirectory: URL = FileLocations.modelsDirectory,
         physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory, defaults: UserDefaults = .standard,
         makeTransfer: @escaping @MainActor (URL, Data?, Int64) -> any ModelTransferring = {
             ModelTransfer(url: $0, resumeData: $1, expectedBytes: $2)
         }) {
        self.makeTransfer = makeTransfer
        self.state = state; self.store = store; self.settings = settings; self.residency = residency
        self.modelsDirectory = modelsDirectory; self.physicalMemory = physicalMemory; self.defaults = defaults
        state.activeASRModelID = defaults.string(forKey: Self.activeKey) ?? Self.appleID
    }

    var whisperFileURL: URL { modelsDirectory.appendingPathComponent(WhisperCppEngine.model.rawValue) }
    var whisperSizeBytes: Int64 { Int64(WhisperCppEngine.model.approximateDownloadBytes) }
    var whisperSupported: Bool { physicalMemory >= Self.minimumWhisperRAM }
    private var resumeDataURL: URL { modelsDirectory.appendingPathComponent(".\(Self.whisperID).resume") }
    private var stagedURL: URL { modelsDirectory.appendingPathComponent(WhisperCppEngine.model.rawValue + ".download") }

    // MARK: - ModelManaging

    func refresh() async {
        let installs = (try? await store.modelInstalls()) ?? []
        let whisperInstalled = FileManager.default.fileExists(atPath: whisperFileURL.path)
        var active = state.activeASRModelID
        if active == Self.whisperID && (!whisperInstalled || !whisperSupported) { active = Self.appleID }
        state.activeASRModelID = active

        let whisperRecord = installs.first { $0.id == Self.whisperID }
        let downloading = transfer != nil || downloadInFlight
        var whisperState: ModelInstallState = whisperInstalled ? .installed : .notInstalled
        if downloading { whisperState = existingEntry(Self.whisperID)?.state ?? .downloading }
        else if !whisperInstalled, whisperRecord?.state == .failed { whisperState = .failed }

        var entries: [ModelCatalogState.Entry] = [
            .init(id: Self.appleID, displayName: String(localized: "Apple on-device speech"),
                  summary: String(localized: "Built into iOS. No app download. Fast, good for most languages."),
                  sizeBytes: 0, languages: String(localized: "Depends on iOS"), license: "Apple", version: "system", runtime: "apple-speech",
                  state: .installed, progress: 1, isActive: active == Self.appleID, isSystem: true, isSupportedOnThisDevice: true),
            .init(id: Self.whisperID, displayName: WhisperCppEngine.model.displayName,
                  summary: whisperSupported
                    ? String(localized: "Highest accuracy, 99 languages including Hebrew and Russian. Runs on this device.")
                    : String(localized: "Needs an iPhone or iPad with at least 6 GB of memory."),
                  sizeBytes: whisperSizeBytes, languages: String(localized: "99 languages"), license: "MIT",
                  version: "large-v3-turbo-q5_0", runtime: "whisper.cpp-metal",
                  state: whisperState, progress: whisperInstalled ? 1 : (existingEntry(Self.whisperID)?.progress ?? 0),
                  isActive: active == Self.whisperID, isSystem: false, isSupportedOnThisDevice: whisperSupported),
        ]
        if settings.qwenExperimentEnabled {
            entries.append(.init(id: Self.qwenID, displayName: String(localized: "Qwen3-ASR (experimental)"),
                                 summary: String(localized: "Not available on iPhone yet."), sizeBytes: 2_500_000_000,
                                 languages: String(localized: "31 languages"), license: "Apache-2.0", version: "1.7B-8bit", runtime: "mlx",
                                 state: .notInstalled, progress: 0, isActive: false, isSystem: false,
                                 isSupportedOnThisDevice: false))
        }
        state.entries = entries
        state.freeDiskBytes = ModelFileInstaller.freeBytes(at: modelsDirectory)

        // Reconcile the persisted record with what is on disk.
        if whisperInstalled, whisperRecord?.state != .installed {
            await persist(state: .installed, bytes: whisperSizeBytes)
        } else if !whisperInstalled, !downloading, whisperRecord?.state == .installed {
            await persist(state: .notInstalled, bytes: 0)
        }
    }

    /// Only from a button that names the size. Records consent, then downloads.
    func download(_ modelID: String) async {
        guard modelID == Self.whisperID, !downloadInFlight, transfer == nil else { return }
        guard whisperSupported else { return }
        if FileManager.default.fileExists(atPath: whisperFileURL.path) { await refresh(); return }
        downloadInFlight = true
        cancelRequested = false
        defer { downloadInFlight = false; cancelRequested = false }
        // Visible state first (synchronously), so the UI shows "downloading" and the button is disabled at once.
        setEntry(Self.whisperID) { $0.state = .downloading; $0.progress = 0 }
        let free = ModelFileInstaller.freeBytes(at: modelsDirectory)
        state.freeDiskBytes = free
        guard ModelFileInstaller.hasRoom(forDownloadOf: whisperSizeBytes, free: free) else {
            Logger.warning("Model download refused: not enough free space", subsystem: .model)
            setEntry(Self.whisperID) { $0.state = .failed }
            await persist(state: .failed, bytes: 0)
            return
        }
        ModelDownloadConsent.grant(.whisper(WhisperCppEngine.model))

        setEntry(Self.whisperID) { $0.state = .downloading; $0.progress = 0 }
        await persist(state: .downloading, bytes: 0)
        let resume = try? Data(contentsOf: resumeDataURL)
        let transfer = makeTransfer(WhisperCppEngine.model.downloadURL, resume, whisperSizeBytes)
        self.transfer = transfer
        if cancelRequested { transfer.cancel() }   // the user cancelled while the download was still starting
        Logger.info("Model download started (\(resume == nil ? "fresh" : "resuming"))", subsystem: .model)

        let result = await transfer.run { [weak self] fraction in
            Task { @MainActor [weak self] in self?.setEntry(Self.whisperID) { $0.progress = fraction } }
        }
        self.transfer = nil

        switch result {
        case .cancelled(let resumeData), .failed(let resumeData):
            if let resumeData { try? resumeData.write(to: resumeDataURL, options: .atomic) }
            let failed: Bool = { if case .failed = result { return true } else { return false } }()
            setEntry(Self.whisperID) { $0.state = failed ? .failed : .notInstalled }
            await persist(state: failed ? .failed : .notInstalled, bytes: 0)
            if failed { Logger.warning("Model download failed (resumable: \(resumeData != nil))", subsystem: .model) }
        case .finished(let tempURL):
            try? FileManager.default.removeItem(at: resumeDataURL)
            setEntry(Self.whisperID) { $0.state = .verifying; $0.progress = 1 }
            await persist(state: .verifying, bytes: whisperSizeBytes)
            let staged = stagedURL
            let destination = whisperFileURL
            let expected = ModelChecksums.expectedSHA256(forFilename: WhisperCppEngine.model.rawValue) ?? ""
            let installed: Bool = await Task.detached(priority: .utility) {
                do {
                    try? FileManager.default.removeItem(at: staged)
                    try FileManager.default.moveItem(at: tempURL, to: staged)
                    try ModelFileInstaller.verifyAndInstall(staged: staged, destination: destination, expectedSHA256: expected)
                    return true
                } catch {
                    return false
                }
            }.value
            setEntry(Self.whisperID) { $0.state = installed ? .installed : .failed; $0.progress = installed ? 1 : 0 }
            await persist(state: installed ? .installed : .failed, bytes: installed ? whisperSizeBytes : 0)
            Logger.info("Model install \(installed ? "verified" : "rejected (checksum)")", subsystem: .model)
        }
        await refresh()
    }

    func cancelDownload(_ modelID: String) {
        guard modelID == Self.whisperID else { return }
        if let transfer { transfer.cancel() } else if downloadInFlight { cancelRequested = true }
    }

    func delete(_ modelID: String) async throws {
        guard modelID == Self.whisperID else { return }
        if await residency.isInUse(modelID) { throw ModelManagerError.modelInUse }
        await residency.unload(reason: "model deleted")
        let fm = FileManager.default
        try? fm.removeItem(at: whisperFileURL)
        try? fm.removeItem(at: resumeDataURL)
        try? fm.removeItem(at: stagedURL)
        if state.activeASRModelID == modelID { await activate(Self.appleID) }
        await persist(state: .notInstalled, bytes: 0)
        await refresh()
    }

    func activate(_ modelID: String) async {
        switch modelID {
        case Self.appleID: break
        case Self.whisperID:
            guard whisperSupported, FileManager.default.fileExists(atPath: whisperFileURL.path) else { return }
        default: return
        }
        state.activeASRModelID = modelID
        defaults.set(modelID, forKey: Self.activeKey)
        for i in state.entries.indices { state.entries[i].isActive = state.entries[i].id == modelID }
        if modelID == Self.appleID { await residency.unload(reason: "Apple speech activated") }
        await persist(state: nil, bytes: nil)
    }

    // MARK: - Apple speech assets (explicit, user-initiated)

    /// Installs Apple's speech assets for `language`. Call only from a button the user pressed.
    func installAppleSpeechAssets(language: LanguageChoice, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await AppleSpeechAssets.install(for: language, progress: progress)
    }

    func appleSpeechStatus(language: LanguageChoice) async -> AppleSpeechAssetStatus {
        await AppleSpeechAssets.status(for: language)
    }

    // MARK: - Helpers

    private func existingEntry(_ id: String) -> ModelCatalogState.Entry? { state.entries.first { $0.id == id } }

    private func setEntry(_ id: String, _ change: (inout ModelCatalogState.Entry) -> Void) {
        guard let i = state.entries.firstIndex(where: { $0.id == id }) else { return }
        change(&state.entries[i])
    }

    /// Persists the whisper install record. `state`/`bytes` nil keeps the stored values.
    private func persist(state newState: ModelInstallState?, bytes: Int64?) async {
        let existing = (try? await store.modelInstalls())?.first { $0.id == Self.whisperID }
        let install = ModelInstall(
            id: Self.whisperID, version: "large-v3-turbo-q5_0",
            checksum: ModelChecksums.expectedSHA256(forFilename: WhisperCppEngine.model.rawValue) ?? "",
            sizeBytes: whisperSizeBytes, runtime: "whisper.cpp-metal", license: "MIT",
            state: newState ?? existing?.state ?? .notInstalled,
            bytesDownloaded: bytes ?? existing?.bytesDownloaded ?? 0,
            isActive: state.activeASRModelID == Self.whisperID)
        try? await store.upsertModelInstall(install)
    }
}

nonisolated enum ModelManagerError: Error, Equatable {
    /// A running job uses this model; delete after it finishes or is canceled.
    case modelInUse
}

// MARK: - Transfer

nonisolated enum ModelTransferResult: Sendable {
    case finished(URL)
    case cancelled(resumeData: Data?)
    case failed(resumeData: Data?)
}

/// A running download; the live one is `ModelTransfer`, tests substitute a fake.
nonisolated protocol ModelTransferring: AnyObject, Sendable {
    func run(progress: @escaping @Sendable (Double) -> Void) async -> ModelTransferResult
    func cancel()
}

/// One resumable URLSession download with progress. `run` returns once it ends.
nonisolated final class ModelTransfer: NSObject, URLSessionDownloadDelegate, ModelTransferring, @unchecked Sendable {
    private let url: URL
    private let resumeData: Data?
    private let expectedBytes: Int64
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var continuation: CheckedContinuation<ModelTransferResult, Never>?
    private var onProgress: (@Sendable (Double) -> Void)?
    private var cancelled = false

    init(url: URL, resumeData: Data?, expectedBytes: Int64) {
        self.url = url; self.resumeData = resumeData; self.expectedBytes = expectedBytes
    }

    func run(progress: @escaping @Sendable (Double) -> Void) async -> ModelTransferResult {
        await withCheckedContinuation { cont in
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = true
            config.timeoutIntervalForResource = 60 * 60 * 3
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            let task = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
            lock.lock()
            self.continuation = cont; self.onProgress = progress; self.session = session; self.task = task
            let alreadyCancelled = cancelled
            lock.unlock()
            if alreadyCancelled { finish(.cancelled(resumeData: resumeData)); return }
            task.resume()
        }
    }

    func cancel() {
        lock.lock(); cancelled = true; let task = self.task; lock.unlock()
        task?.cancel { [weak self] data in self?.finish(.cancelled(resumeData: data)) }
    }

    private func finish(_ result: ModelTransferResult) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let session = self.session
        lock.unlock()
        session?.finishTasksAndInvalidate()
        cont?.resume(returning: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            Logger.warning("Model download HTTP \(http.statusCode)", subsystem: .model)
            finish(.failed(resumeData: nil))
            return
        }
        // The system deletes `location` when this returns: move it somewhere we own first.
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent("model-\(UUID().uuidString).bin")
        do {
            try FileManager.default.moveItem(at: location, to: keep)
            finish(.finished(keep))
        } catch {
            finish(.failed(resumeData: nil))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        finish(wasCancelled ? .cancelled(resumeData: data) : .failed(resumeData: data))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        guard expected > 0 else { return }
        lock.lock(); let cb = onProgress; lock.unlock()
        cb?(min(1, Double(totalBytesWritten) / Double(expected)))
    }
}

//
//  AppState.swift
//  WhispererIOS
//
//  Observable state the UI reads. Services write into these objects on the main
//  actor; views never poll services. One `AppServices` instance is injected into
//  the SwiftUI environment at the root (`.environment(services)`).
//

import Foundation
import Observation

// MARK: - Capture state (written by Capture/)

@MainActor @Observable
final class CaptureState {
    enum Phase: Equatable {
        case idle
        case starting
        case recording
        case paused(reason: PauseReason)
        case finishing
    }
    enum PauseReason: Equatable {
        case user
        /// Phone call, Siri, another app took audio. Never auto-resumed (spec S04).
        case interruption
        /// Headphones/Bluetooth removed.
        case routeLost
        case mediaServicesReset
        case storageLow
    }

    var phase: Phase = .idle
    var recordingID: UUID?
    var kind: RecordingKind = .meeting
    var title: String = ""
    /// Wall-clock recorded seconds, excluding pauses.
    var elapsed: TimeInterval = 0
    /// Last ~120 RMS levels in 0…1, newest last, downsampled for the waveform.
    var levels: [Float] = []
    /// Provisional live transcript; committed text never rewritten.
    var liveCommittedText: String = ""
    var liveVolatileText: String = ""
    var liveLanguage: String?
    var isLivePreviewAvailable = false
    /// Set when the audio writer dropped buffers; UI must alert (spec §5).
    var gapCount = 0
    var lastError: WhispererErrorCode?
    var inputName: String?

    var isActive: Bool { phase != .idle }
}

// MARK: - Processing state (written by Processing/)

@MainActor @Observable
final class ProcessingState {
    struct Item: Equatable {
        var recordingID: UUID
        var stage: JobStage
        /// nil = indeterminate.
        var progress: Double?
        var partialText: String
        var isPausedForThermal: Bool
        var errorCode: WhispererErrorCode?
    }
    var items: [UUID: Item] = [:]
    func item(_ id: UUID) -> Item? { items[id] }
}

// MARK: - Models (written by Processing/ModelManager)

@MainActor @Observable
final class ModelCatalogState {
    struct Entry: Identifiable, Equatable {
        var id: String
        var displayName: String
        var summary: String
        var sizeBytes: Int64
        var languages: String
        var license: String
        var version: String
        var runtime: String
        var state: ModelInstallState
        var progress: Double
        var isActive: Bool
        /// Bundled with the OS (Apple speech): no download button.
        var isSystem: Bool
        var isSupportedOnThisDevice: Bool

        var sizeLabel: String { ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file) }
    }
    var entries: [Entry] = []
    var activeASRModelID: String = "apple-speech"
    var freeDiskBytes: Int64 = 0
}

// MARK: - Entitlements (written by Store/)

@MainActor @Observable
final class EntitlementState {
    struct Product: Identifiable, Equatable {
        var id: String
        var displayName: String
        /// StoreKit-localized; never hardcoded.
        var displayPrice: String
        var detail: String
        var isSubscription: Bool
        var introOffer: String?
    }
    enum PurchaseStatus: Equatable { case idle, purchasing, pending, failed(String), succeeded }

    var isPro = false
    var products: [Product] = []
    /// True when the last product load failed (offline, or products not yet available). The paywall
    /// shows a Retry instead of an endless spinner.
    var productsFailed = false
    /// True once a product load has completed (successfully or not).
    var productsLoaded = false
    var purchaseStatus: PurchaseStatus = .idle
    /// 30 free minutes of local transcription total.
    var freeSecondsRemaining: TimeInterval = 30 * 60
    var lastVerified: Date?
}

// MARK: - Navigation

@MainActor @Observable
final class Router {
    enum Tab: Hashable { case home, library, settings }
    enum Sheet: Identifiable, Equatable {
        case newMeeting
        case dictation
        case importPicker
        case paywall(reason: String)
        case export(UUID)
        case modelConsent(String)
        var id: String {
            switch self {
            case .newMeeting: "newMeeting"
            case .dictation: "dictation"
            case .importPicker: "import"
            case .paywall: "paywall"
            case .export(let id): "export-\(id)"
            case .modelConsent(let m): "consent-\(m)"
            }
        }
    }
    enum Destination: Hashable {
        case recording(UUID)
        case processing(UUID)
        case dictationResult(UUID)
        case askMeeting(UUID)
        case transcriptEditor(UUID)
        case recovery
        case storage
        case models
        case diagnostics
    }

    var tab: Tab = .home
    var sheet: Sheet?
    var homePath: [Destination] = []
    var libraryPath: [Destination] = []
    var settingsPath: [Destination] = []
    /// Full-screen active capture (meeting or dictation).
    var isCaptureCoverPresented = false
    /// Bumped by the ⌘F command; the Library screen focuses its search field when it changes.
    var searchFocusRequest = 0

    func open(_ destination: Destination) {
        switch tab {
        case .home: homePath.append(destination)
        case .library: libraryPath.append(destination)
        case .settings: settingsPath.append(destination)
        }
    }
}

// MARK: - Container

@MainActor @Observable
final class AppServices {
    let library: any LibraryStore
    let reconciler: any LaunchReconciler
    let capture: any CaptureService
    let importer: any ImportService
    let processing: any ProcessingService
    let models: any ModelManaging
    let intelligence: any MeetingIntelligence
    let rewrite: any RewriteService
    let export: any ExportService
    let entitlements: any EntitlementService
    let diagnostics: any DiagnosticsService

    let captureState: CaptureState
    let processingState: ProcessingState
    let modelState: ModelCatalogState
    let entitlementState: EntitlementState
    let router: Router
    let settings: AppSettings

    /// Set when the library database could not be opened. The app shows a blocking message instead of
    /// letting the user record into a throwaway in-memory store (those recordings would have audio
    /// on disk but no rows).
    var startupError: String?

    /// Bumped on every `LibraryStore.changes()` event so lists can re-query.
    var libraryVersion = 0

    init(library: any LibraryStore, reconciler: any LaunchReconciler, capture: any CaptureService,
         importer: any ImportService, processing: any ProcessingService, models: any ModelManaging,
         intelligence: any MeetingIntelligence, rewrite: any RewriteService, export: any ExportService,
         entitlements: any EntitlementService, diagnostics: any DiagnosticsService,
         captureState: CaptureState, processingState: ProcessingState, modelState: ModelCatalogState,
         entitlementState: EntitlementState, router: Router? = nil, settings: AppSettings? = nil) {
        self.library = library; self.reconciler = reconciler; self.capture = capture
        self.importer = importer; self.processing = processing; self.models = models
        self.intelligence = intelligence; self.rewrite = rewrite; self.export = export
        self.entitlements = entitlements; self.diagnostics = diagnostics
        self.captureState = captureState; self.processingState = processingState
        self.modelState = modelState; self.entitlementState = entitlementState
        self.router = router ?? Router(); self.settings = settings ?? AppSettings()
    }

    @ObservationIgnored private var changeTask: Task<Void, Never>?

    /// Starts forwarding store changes into `libraryVersion`.
    func observeLibrary() {
        guard changeTask == nil else { return }
        let stream = library.changes()
        changeTask = Task { [weak self] in
            for await _ in stream { self?.libraryVersion &+= 1 }
        }
    }
}

// MARK: - Settings (UserDefaults-backed)

@MainActor @Observable
final class AppSettings {
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        onboardingCompleted = defaults.bool(forKey: Keys.onboarding)
        preferredLanguages = defaults.stringArray(forKey: Keys.languages) ?? ["auto"]
        livePreviewEnabled = defaults.object(forKey: Keys.livePreview) as? Bool ?? true
        recordingQuality = RecordingQuality(rawValue: defaults.string(forKey: Keys.quality) ?? "") ?? .standard
        consentReminderAcknowledged = defaults.bool(forKey: Keys.consent)
        hapticsEnabled = defaults.object(forKey: Keys.haptics) as? Bool ?? true
        qwenExperimentEnabled = defaults.bool(forKey: Keys.qwen)
    }
    private enum Keys {
        static let onboarding = "ios.onboardingCompleted"
        static let languages = "ios.preferredLanguages"
        static let livePreview = "ios.livePreview"
        static let quality = "ios.recordingQuality"
        static let consent = "ios.consentReminderAcknowledged"
        static let haptics = "ios.haptics"
        static let qwen = "ios.flags.qwen3asr"
    }
    var onboardingCompleted: Bool { didSet { defaults.set(onboardingCompleted, forKey: Keys.onboarding) } }
    var preferredLanguages: [String] { didSet { defaults.set(preferredLanguages, forKey: Keys.languages) } }
    var livePreviewEnabled: Bool { didSet { defaults.set(livePreviewEnabled, forKey: Keys.livePreview) } }
    var recordingQuality: RecordingQuality { didSet { defaults.set(recordingQuality.rawValue, forKey: Keys.quality) } }
    var consentReminderAcknowledged: Bool { didSet { defaults.set(consentReminderAcknowledged, forKey: Keys.consent) } }
    var hapticsEnabled: Bool { didSet { defaults.set(hapticsEnabled, forKey: Keys.haptics) } }
    /// Feature flag: Qwen3-ASR engine (off until device benchmarks pass, spec §6).
    var qwenExperimentEnabled: Bool { didSet { defaults.set(qwenExperimentEnabled, forKey: Keys.qwen) } }
}

// MARK: - File locations

nonisolated enum FileLocations {
    static let appGroupID = "group.com.ivy.whisperer"

    static var applicationSupport: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Whisperer", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// `<id>/part-000.caf`, … Data Protection: completeUntilFirstUserAuthentication.
    static var recordingsDirectory: URL { dir("Recordings") }
    /// Re-downloadable; excluded from backup.
    static var modelsDirectory: URL {
        var url = dir("Models")
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }
    static var databaseURL: URL { applicationSupport.appendingPathComponent("library.sqlite") }
    static var exportsDirectory: URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// Share-extension drop box.
    static var shareInbox: URL? {
        guard let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) else { return nil }
        let url = base.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static func recordingDirectory(_ id: UUID) -> URL {
        let url = recordingsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return url
    }
    private static func dir(_ name: String) -> URL {
        let url = applicationSupport.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return url
    }
}

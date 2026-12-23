//
//  WhispererIOSApp.swift
//  WhispererIOS
//

import SwiftUI

@main
struct WhispererIOSApp: App {
    @State private var services: AppServices

    init() {
        let services = AppComposition.makeServices()
        _services = State(initialValue: services)
        // BGTaskScheduler registration must happen before launch finishes.
        AppComposition.backgroundProcessing?.registerBackgroundTasks()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(services)
        }
        .commands {
            // Hardware-keyboard shortcuts (iPad / iPhone with keyboard): ⌘N, ⌘F, ⌘, work from any screen
            // and appear in the iPad shortcut overlay (hold ⌘).
            CommandGroup(replacing: .newItem) {
                Button("New meeting") { services.router.sheet = .newMeeting }
                    .keyboardShortcut("n", modifiers: .command)
                Button("Search") {
                    services.router.sheet = nil
                    services.router.tab = .library
                    services.router.searchFocusRequest += 1
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings") {
                    services.router.sheet = nil
                    services.router.tab = .settings
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

/// Builds the live service graph. The one place every layer is connected.
@MainActor enum AppComposition {
    /// Kept so `registerBackgroundTasks()` can run from the App initializer.
    private(set) static var backgroundProcessing: BackgroundProcessing?

    static func makeServices() -> AppServices {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-uiTestingPreviewServices") {
            // UI tests drive the real screens against deterministic in-memory fakes.
            let services = AppServices.preview(seed: !arguments.contains("-uiTestingEmptyLibrary"))
            if arguments.contains("-uiTestingSkipOnboarding") { services.settings.onboardingCompleted = true }
            return services
        }

        let store: any LibraryStore
        let reconciler: any LaunchReconciler
        var startupError: String?
        do {
            let sqlite = try SQLiteLibraryStore()
            store = sqlite
            reconciler = FileStoreReconciler(store: sqlite)
        } catch {
            // Do NOT fall back silently: recordings made now would have audio on disk but no
            // library rows. The in-memory store only keeps the UI alive for the blocking message.
            Logger.error("Library database failed to open: \(error)", subsystem: .app)
            store = InMemoryLibraryStore()
            reconciler = PreviewReconciler()
            startupError = String(localized: "Whisperer couldn't open your library. Your recordings are safe on this device. Quit and reopen the app. If this keeps happening, restart your iPhone.")
        }

        let settings = AppSettings()
        Haptics.enabled = settings.hapticsEnabled
        let captureState = CaptureState()
        let processingState = ProcessingState()
        let modelState = ModelCatalogState()
        let entitlementState = EntitlementState()

        let entitlements = StoreKitEntitlements(state: entitlementState)
        let intelligence = MeetingAnalyzer(store: store)
        let graph = ProcessingGraph.make(store: store, processingState: processingState, modelState: modelState,
                                         settings: settings, entitlements: entitlements, intelligence: intelligence)
        backgroundProcessing = graph.background

        let services = AppServices(
            library: store, reconciler: reconciler,
            capture: CaptureCoordinator(state: captureState, library: store),
            importer: AudioImporter(library: store),
            processing: graph.scheduler, models: graph.models,
            intelligence: intelligence, rewrite: LocalRewriteService(),
            export: LocalExportService(store: store), entitlements: entitlements,
            diagnostics: LocalDiagnostics(library: store),
            captureState: captureState, processingState: processingState,
            modelState: modelState, entitlementState: entitlementState, settings: settings)
        services.startupError = startupError
        return services
    }
}

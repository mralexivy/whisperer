//
//  RootView.swift
//  WhispererIOS
//
//  App shell. iPhone (compact width): TabView Home / Library / Settings, each with a
//  NavigationStack bound to the router's path for that tab. iPad (regular width):
//  NavigationSplitView with a sidebar (sections + recent recordings) and a detail
//  NavigationStack bound to the same per-tab path, so `router.open(_:)` works on both.
//
//  Also owns: launch work (reconcile, resume jobs, entitlements, share inbox), the
//  onboarding cover, the active-meeting cover, every router sheet, the persistent
//  recording bar, and "Open in Whisperer" for audio files.
//

import SwiftUI

struct RootView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    /// "Try a sample meeting" hides onboarding for this session only (it stays resumable).
    @State private var onboardingDeferred = false
    /// Remembers which sheet was showing so its dismissal can present the capture cover.
    @State private var lastSheet: Router.Sheet?
    @State private var didLaunch = false
    /// Single-flight guard: a second drain (scene becoming active mid-import) would re-import the same files.
    @State private var isDraining = false

    var body: some View {
        @Bindable var router = services.router

        content
            .tint(Palette.accent)
            .task { await launch() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    // Opportunistic catch-up for queued work; the system decides if and when it runs.
                    AppComposition.backgroundProcessing?.scheduleOpportunistic()
                }
                guard phase == .active, didLaunch else { return }
                Task { await drainShareInbox() }
            }
            .onChange(of: services.settings.hapticsEnabled, initial: true) { _, enabled in
                Haptics.enabled = enabled
            }
            .onChange(of: router.sheet) { _, sheet in
                if let sheet { lastSheet = sheet }
            }
            .onOpenURL { url in
                Task { await openExternalFile(url) }
            }
            .sheet(item: $router.sheet, onDismiss: sheetDismissed) { sheet in
                SheetView(sheet: sheet)
                    .environment(services)
                    .tint(Palette.accent)
            }
            .fullScreenCover(isPresented: $router.isCaptureCoverPresented) {
                ActiveMeetingView()
                    .environment(services)
                    .tint(Palette.accent)
            }
            .fullScreenCover(isPresented: onboardingBinding) {
                OnboardingView(onTrySample: openSampleFromOnboarding)
                    .environment(services)
                    .tint(Palette.accent)
            }
    }

    @ViewBuilder
    private var content: some View {
        if let message = services.startupError {
            StartupErrorView(message: message)
        } else if horizontalSizeClass == .regular {
            SplitShell()
        } else {
            TabShell()
        }
    }

    private var onboardingBinding: Binding<Bool> {
        Binding(
            get: { !services.settings.onboardingCompleted && !onboardingDeferred },
            set: { presented in if !presented { onboardingDeferred = true } }
        )
    }

    // MARK: - Actions

    private func openSampleFromOnboarding() {
        onboardingDeferred = true
        services.router.tab = .home
        services.router.homePath = [.recording(SampleContent.recordingID)]
        Logger.info("Onboarding: opened sample meeting", subsystem: .ui)
    }

    /// A meeting started from the setup sheet presents the full-screen cover only once
    /// the sheet is gone; presenting both at once is dropped by UIKit.
    private func sheetDismissed() {
        defer { lastSheet = nil }
        let capture = services.captureState
        if lastSheet == .newMeeting, capture.isActive, capture.kind == .meeting {
            services.router.isCaptureCoverPresented = true
        }
    }

    private func launch() async {
        guard !didLaunch else { return }
        didLaunch = true
        services.observeLibrary()
        let services = services
        // Entitlements may listen for transaction updates indefinitely; keep it independent.
        Task { await services.entitlements.start() }
        // Reconcile first and finish it before anything else touches the library: it flips
        // half-written recordings to "interrupted" and requeues running jobs, which would
        // otherwise race with the share-inbox import and with a recording the user starts.
        let report = await services.reconciler.reconcile()
        Logger.info("Launch reconcile: recovered=\(report.recoveredRecordings.count) requeued=\(report.requeuedJobs)", subsystem: .ui)
        await services.processing.resumePending()
        await drainShareInbox()
    }

    private func drainShareInbox() async {
        guard !isDraining else { return }
        isDraining = true
        defer { isDraining = false }
        let outcomes = await services.importer.drainShareInbox()
        guard !outcomes.isEmpty else { return }
        Logger.info("Share inbox drained: \(outcomes.count) file(s)", subsystem: .ui)
        enqueueImported(outcomes)
    }

    private func openExternalFile(_ url: URL) async {
        guard url.isFileURL else { return }
        let outcomes = await services.importer.importFiles([url], language: .auto, allowDuplicate: false)
        // "Open in" copies the file into this app's own container (documents are not opened in
        // place). Once imported, that copy is redundant private audio with no protection class.
        if url.path.hasPrefix(NSHomeDirectory()), outcomes.allSatisfy({ if case .failed = $0 { return false } else { return true } }) {
            try? FileManager.default.removeItem(at: url)
        }
        enqueueImported(outcomes)
        guard let first = outcomes.first else { return }
        switch first {
        case .imported(let id, _):
            services.router.open(.processing(id))
        case .duplicate(let existing, _):
            services.router.open(.recording(existing))
        case .failed(_, let code):
            Logger.warning("Open-in import failed: \(code.rawValue)", subsystem: .ui)
            services.router.sheet = .importPicker
        }
    }

    private func enqueueImported(_ outcomes: [ImportOutcome]) {
        for outcome in outcomes {
            if case .imported(let id, _) = outcome {
                let processing = services.processing
                Task { await processing.enqueue(id) }
            }
        }
    }
}

// MARK: - iPhone: tabs

private struct TabShell: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        @Bindable var router = services.router
        TabView(selection: $router.tab) {
            Tab("Home", systemImage: "house", value: Router.Tab.home) {
                NavigationStack(path: $router.homePath) {
                    HomeView().withDestinations()
                }
                .recordingBarInset()
            }
            Tab("Library", systemImage: "books.vertical", value: Router.Tab.library) {
                NavigationStack(path: $router.libraryPath) {
                    LibraryView().withDestinations()
                }
                .recordingBarInset()
            }
            Tab("Settings", systemImage: "gearshape", value: Router.Tab.settings) {
                NavigationStack(path: $router.settingsPath) {
                    SettingsView().withDestinations()
                }
                .recordingBarInset()
            }
        }
    }
}

// MARK: - iPad: split view

private enum SidebarItem: Hashable {
    case tab(Router.Tab)
    case recording(UUID)
}

private struct SplitShell: View {
    @Environment(AppServices.self) private var services
    @State private var recents: [Recording] = []
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic

    var body: some View {
        @Bindable var router = services.router
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: selection) {
                Section {
                    Label("Home", systemImage: "house").tag(SidebarItem.tab(.home)).accessibilityIdentifier("sidebar.home")
                    Label("Library", systemImage: "books.vertical").tag(SidebarItem.tab(.library)).accessibilityIdentifier("sidebar.library")
                    Label("Settings", systemImage: "gearshape").tag(SidebarItem.tab(.settings)).accessibilityIdentifier("sidebar.settings")
                }
                if !recents.isEmpty {
                    Section("Recent") {
                        ForEach(recents) { recording in
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(recording.title).lineLimit(2)
                                    Text(Formatters.shortDuration(recording.duration))
                                        .font(TypeRole.metadata)
                                        .foregroundStyle(Palette.textSecondary)
                                }
                            } icon: {
                                Image(systemName: RecordingRow.symbol(for: recording.kind))
                            }
                            .tag(SidebarItem.recording(recording.id))
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
            .navigationTitle("Whisperer")
            .task(id: services.libraryVersion) {
                recents = (try? await services.library.recordings(filter: .all, limit: 8)) ?? []
            }
        } detail: {
            NavigationStack(path: currentPath) {
                tabRoot.withDestinations()
            }
            .recordingBarInset()
        }
    }

    @ViewBuilder
    private var tabRoot: some View {
        switch services.router.tab {
        case .home: HomeView()
        case .library: LibraryView()
        case .settings: SettingsView()
        }
    }

    private var selection: Binding<SidebarItem?> {
        let router = services.router
        return Binding(
            // Always the tab: highlighting a Recent row while the Library tab is "selected" made the
            // sidebar fight the detail stack (a Library row tap did not navigate on iPad).
            get: { .tab(router.tab) },
            set: { item in
                switch item {
                case .tab(let tab)?:
                    router.tab = tab
                case .recording(let id)?:
                    router.tab = .library
                    router.libraryPath = [.recording(id)]
                case nil:
                    break
                }
            }
        )
    }

    private var currentPath: Binding<[Router.Destination]> {
        let router = services.router
        return Binding(
            get: {
                switch router.tab {
                case .home: router.homePath
                case .library: router.libraryPath
                case .settings: router.settingsPath
                }
            },
            set: { path in
                switch router.tab {
                case .home: router.homePath = path
                case .library: router.libraryPath = path
                case .settings: router.settingsPath = path
                }
            }
        )
    }
}

// MARK: - Persistent recording bar

private extension View {
    func withDestinations() -> some View {
        navigationDestination(for: Router.Destination.self) { destination in
            DestinationView(destination: destination)
        }
    }

    func recordingBarInset() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { RecordingControlBar() }
    }
}

/// Compact bar shown above the tab bar while capture runs and its full-screen view is
/// dismissed. Tapping it reopens capture; Stop/Resume act in place.
struct RecordingControlBar: View {
    @Environment(AppServices.self) private var services
    @State private var isWorking = false

    var body: some View {
        let capture = services.captureState
        if capture.isActive && !services.router.isCaptureCoverPresented && services.router.sheet != .dictation {
            HStack(spacing: Space.sm) {
                Button(action: reopen) {
                    HStack(spacing: Space.xs) {
                        Circle()
                            .fill(isPaused ? Palette.warning : Palette.recording)
                            .frame(width: 10, height: 10)
                        Image(systemName: isPaused ? "pause.fill" : "record.circle")
                            .foregroundStyle(isPaused ? Palette.warning : Palette.recording)
                            .imageScale(.small)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(isPaused ? "Paused" : (capture.kind == .dictation ? "Dictating" : "Recording"))
                                .font(TypeRole.metadata)
                                .foregroundStyle(Palette.textSecondary)
                            Text(Formatters.duration(capture.elapsed))
                                .font(TypeRole.bodyEmphasis.monospacedDigit())
                                .foregroundStyle(Palette.textPrimary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: minTouchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(isPaused ? "Recording paused" : "Recording in progress")
                .accessibilityValue(CaptureTimeText.spoken(capture.elapsed))
                .accessibilityHint("Opens the recording screen")
                // `.ignore` children strips the button trait; VoiceOver must still announce a button.
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("recordingBar.open")

                if isPaused {
                    Button("Resume", systemImage: "play.fill") { Task { await resume() } }
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.bordered)
                        .frame(minHeight: minTouchTarget)
                        .accessibilityIdentifier("recordingBar.resume")
                }
                Button("Stop", systemImage: "stop.fill") { Task { await stop() } }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderedProminent)
                    .tint(Palette.recording)
                    .frame(minHeight: minTouchTarget)
                    .disabled(isWorking)
                    .accessibilityLabel("Stop recording")
                    .accessibilityIdentifier("recordingBar.stop")
            }
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.xs)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
            .transition(.opacity)
        }
    }

    private var isPaused: Bool {
        if case .paused = services.captureState.phase { return true }
        return false
    }

    private func reopen() {
        if services.captureState.kind == .dictation {
            services.router.sheet = .dictation
        } else {
            services.router.isCaptureCoverPresented = true
        }
    }

    private func resume() async {
        do { try await services.capture.resume() } catch {
            Logger.warning("Resume from bar failed", subsystem: .ui)
        }
    }

    private func stop() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        let kind = services.captureState.kind
        do {
            let id = try await services.capture.stop()
            Haptics.recordingStopped()
            let processing = services.processing
            Task { await processing.enqueue(id) }
            services.router.open(kind == .dictation ? .dictationResult(id) : .processing(id))
        } catch {
            Logger.error("Stop from bar failed", subsystem: .ui)
        }
    }
}

#Preview("iPhone") {
    let services = AppServices.preview()
    services.settings.onboardingCompleted = true
    return RootView().environment(services)
}

#Preview("Recording bar") {
    let services = AppServices.preview()
    services.settings.onboardingCompleted = true
    services.captureState.phase = .recording
    services.captureState.elapsed = 754
    return RootView().environment(services)
}

/// Blocking screen when the library can't be opened. Recording is deliberately unavailable.
struct StartupErrorView: View {
    let message: String
    var body: some View {
        VStack(spacing: Space.md) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(Palette.warning)
                .accessibilityHidden(true)
            Text("Can't open your library")
                .font(TypeRole.section)
                .multilineTextAlignment(.center)
            Text(message)
                .font(TypeRole.body)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(Space.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .canvasBackground()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("startup.error")
    }
}

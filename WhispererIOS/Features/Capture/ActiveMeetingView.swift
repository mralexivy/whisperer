//
//  ActiveMeetingView.swift
//  WhispererIOS
//
//  S04 Active meeting (full-screen cover). Title, on-device indicator, timer,
//  real-level waveform, provisional live transcript, paused banner (never auto-resumes),
//  gap warning, Bookmark / Pause-Resume / Stop. Discard lives in a menu behind a
//  confirmation. Minimize returns to the app while recording continues.
//

import SwiftUI

struct ActiveMeetingView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var isStopping = false
    @State private var showBookmarkPrompt = false
    @State private var bookmarkNote = ""
    @State private var confirmDiscard = false
    @State private var stopError: String?
    @State private var bookmarkConfirmation = false

    var body: some View {
        let capture = services.captureState
        NavigationStack {
            layout(capture)
            .motionAware(value: capture.phase)
            .readableContentWidth()
            .canvasBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .alert("Add bookmark", isPresented: $showBookmarkPrompt) {
                TextField("Note (optional)", text: $bookmarkNote)
                Button("Add") { Task { await addBookmark() } }
                Button("Cancel", role: .cancel) { bookmarkNote = "" }
            } message: {
                Text("Marks this moment at \(Formatters.duration(capture.elapsed)).")
            }
            .confirmationDialog("Discard this recording?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard recording", role: .destructive) { Task { await discard() } }
                Button("Keep recording", role: .cancel) {}
            } message: {
                Text("The audio is deleted from this device. This can't be undone.")
            }
            .overlay(alignment: .top) {
                if bookmarkConfirmation {
                    Label("Bookmark added", systemImage: "bookmark.fill")
                        .font(TypeRole.metadata)
                        .padding(.horizontal, Space.md).padding(.vertical, Space.xs)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, Space.xs)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .onChange(of: capture.phase) { old, new in
                if case .paused(let reason) = new, reason != .user, old == .recording {
                    Haptics.warning()
                    AccessibilityNotification.Announcement(String(localized: "Recording paused. \(PausedBanner.text(for: reason))")).post()
                }
                // Capture ended elsewhere (e.g. from the recording bar): close the cover.
                if new == .idle && !isStopping {
                    services.router.isCaptureCoverPresented = false
                }
            }
        }
    }

    // MARK: - Layout

    /// At accessibility text sizes and in landscape there is not enough height for header, a flexible
    /// transcript and controls at once, so the content scrolls and the controls stay pinned below it.
    private var scrollsContent: Bool { dynamicTypeSize.isAccessibilitySize || verticalSizeClass == .compact }

    @ViewBuilder
    private func layout(_ capture: CaptureState) -> some View {
        if scrollsContent {
            ScrollView {
                VStack(spacing: Space.md) { mainContent(capture, flexible: false) }
                    .padding(.horizontal, Space.md)
                    .padding(.bottom, Space.sm)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                controls(capture)
                    .padding(.horizontal, Space.md)
                    .padding(.vertical, Space.sm)
                    .readableContentWidth()
                    .background(.bar)
            }
        } else {
            VStack(spacing: Space.md) {
                mainContent(capture, flexible: true)
                controls(capture)
            }
            .padding(.horizontal, Space.md)
            .padding(.bottom, Space.sm)
        }
    }

    @ViewBuilder
    private func mainContent(_ capture: CaptureState, flexible: Bool) -> some View {
        header(capture)

        if case .paused(let reason) = capture.phase {
            PausedBanner(reason: reason) { Task { await resume() } }
                .transition(.opacity)
        }
        if capture.gapCount > 0 {
            GapWarning(gapCount: capture.gapCount)
        }

        LiveTranscriptView(committed: capture.liveCommittedText,
                           volatile: capture.liveVolatileText,
                           isAvailable: capture.isLivePreviewAvailable)
            .frame(minHeight: flexible ? 0 : 220, maxHeight: flexible ? .infinity : 360)

        if let stopError {
            Label(stopError, systemImage: "exclamationmark.triangle")
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.warning)
        }
    }

    // MARK: - Sections

    private func header(_ capture: CaptureState) -> some View {
        VStack(spacing: Space.xs) {
            Text(capture.title.isEmpty ? "New meeting" : capture.title)
                .font(TypeRole.section)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.sm) {
                    statusLabel(capture)
                    OnDeviceIndicator()
                }
                VStack(spacing: Space.xxs) {
                    statusLabel(capture)
                    OnDeviceIndicator()
                }
            }
            CaptureTimeText(elapsed: capture.elapsed)
                .padding(.top, Space.xs)
                .accessibilityIdentifier("capture.timer")
            LevelWaveform(levels: capture.levels, tint: isPaused(capture) ? Palette.textSecondary : Palette.recording)
                .frame(height: 56)
                .frame(maxWidth: .infinity)
        }
        .padding(.top, Space.xs)
    }

    @ViewBuilder
    private func statusLabel(_ capture: CaptureState) -> some View {
        switch capture.phase {
        case .recording:
            Label("Recording", systemImage: "record.circle").foregroundStyle(Palette.recording).font(TypeRole.metadata)
        case .paused:
            Label("Paused", systemImage: "pause.circle").foregroundStyle(Palette.warning).font(TypeRole.metadata)
        case .starting:
            Label("Starting", systemImage: "hourglass").foregroundStyle(Palette.textSecondary).font(TypeRole.metadata)
        case .finishing:
            Label("Saving", systemImage: "tray.and.arrow.down").foregroundStyle(Palette.textSecondary).font(TypeRole.metadata)
        case .idle:
            EmptyView()
        }
    }

    private func controls(_ capture: CaptureState) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: Space.sm) { controlButtons(capture) }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.sm) { controlButtons(capture) }
                    VStack(spacing: Space.sm) { controlButtons(capture) }
                }
            }
        }
        .labelStyle(.titleAndIcon)
    }

    @ViewBuilder
    private func controlButtons(_ capture: CaptureState) -> some View {
        Group {
            Button {
                bookmarkNote = ""
                showBookmarkPrompt = true
            } label: {
                Label("Bookmark", systemImage: "bookmark")
            }
            .buttonStyle(SecondaryButtonStyle())
            .accessibilityLabel("Bookmark")
            .accessibilityHint("Marks this moment in the recording")
            .accessibilityIdentifier("capture.bookmark")

            if isPaused(capture) {
                Button { Task { await resume() } } label: { Label("Resume", systemImage: "play.fill") }
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityLabel("Resume recording")
                    .accessibilityIdentifier("capture.resumeControl")
            } else {
                Button { Task { await services.capture.pause() } } label: { Label("Pause", systemImage: "pause.fill") }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(capture.phase != .recording)
                    .accessibilityLabel("Pause recording")
                    .accessibilityIdentifier("capture.pause")
            }

            Button { Task { await stop() } } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(PrimaryButtonStyle(tint: Palette.recording))
            .disabled(isStopping)
            .accessibilityLabel("Stop recording")
            .accessibilityHint("Saves the recording and starts transcribing")
            .accessibilityIdentifier("capture.stop")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                services.router.isCaptureCoverPresented = false
            } label: {
                Label("Minimize", systemImage: "chevron.down")
            }
            .accessibilityHint("Returns to the app. Recording continues.")
            .accessibilityIdentifier("capture.minimize")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("Discard recording…", systemImage: "trash", role: .destructive) { confirmDiscard = true }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .accessibilityIdentifier("capture.menu")
        }
    }

    // MARK: - Actions

    private func isPaused(_ capture: CaptureState) -> Bool {
        if case .paused = capture.phase { return true }
        return false
    }

    private func resume() async {
        do { try await services.capture.resume() } catch {
            stopError = String(localized: "Couldn't resume. Check the microphone and try again.")
            Logger.warning("Resume failed", subsystem: .ui)
        }
    }

    private func addBookmark() async {
        let note = bookmarkNote.trimmingCharacters(in: .whitespacesAndNewlines)
        await services.capture.addBookmark(note: note.isEmpty ? nil : note)
        bookmarkNote = ""
        bookmarkConfirmation = true
        AccessibilityNotification.Announcement(String(localized: "Bookmark added")).post()
        try? await Task.sleep(for: .seconds(1.5))
        bookmarkConfirmation = false
    }

    private func stop() async {
        guard !isStopping else { return }
        isStopping = true
        stopError = nil
        do {
            let id = try await services.capture.stop()
            Haptics.recordingStopped()
            Logger.info("Meeting capture stopped", subsystem: .ui)
            let processing = services.processing
            Task { await processing.enqueue(id) }
            services.router.isCaptureCoverPresented = false
            services.router.open(.processing(id))
        } catch {
            Logger.error("Stop failed", subsystem: .ui)
            stopError = String(localized: "Couldn't finish saving. Your audio so far is kept. Try Stop again.")
        }
        isStopping = false
    }

    private func discard() async {
        await services.capture.discard()
        Logger.info("Meeting capture discarded", subsystem: .ui)
        services.router.isCaptureCoverPresented = false
    }
}

#Preview {
    let services = AppServices.preview()
    services.captureState.phase = .recording
    services.captureState.title = "Weekly sync"
    services.captureState.elapsed = 1234
    services.captureState.levels = (0..<120).map { _ in Float.random(in: 0.05...0.8) }
    services.captureState.liveCommittedText = "Thanks everyone. Let's start with the release plan."
    services.captureState.liveVolatileText = "The build is"
    services.captureState.isLivePreviewAvailable = true
    return ActiveMeetingView().environment(services)
}

#Preview("Paused by call") {
    let services = AppServices.preview()
    services.captureState.phase = .paused(reason: .interruption)
    services.captureState.elapsed = 300
    services.captureState.gapCount = 1
    return ActiveMeetingView().environment(services)
}

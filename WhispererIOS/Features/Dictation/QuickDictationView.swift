//
//  QuickDictationView.swift
//  WhispererIOS
//
//  S05 Quick dictation (sheet, large detent). Starts on open (the user just asked for
//  it), shows timer, waveform and live text. Stop → enqueue → Dictation result.
//  Cancel confirms the discard when more than 5 s were recorded.
//

import SwiftUI

struct QuickDictationView: View {
    @Environment(AppServices.self) private var services

    @State private var error: WhispererErrorCode?
    @State private var isStopping = false
    @State private var confirmCancel = false
    @State private var didAttemptStart = false

    var body: some View {
        let capture = services.captureState
        NavigationStack {
            VStack(spacing: Space.md) {
                if error == .microphoneDenied {
                    Spacer(minLength: 0)
                    MicrophoneDeniedView { services.router.sheet = .importPicker }
                    Spacer(minLength: 0)
                } else if capture.isActive && capture.kind == .meeting {
                    ContentUnavailableView {
                        Label("A meeting is recording", systemImage: "record.circle")
                    } description: {
                        Text("Stop the meeting before starting a dictation. Only one recording can use the microphone.")
                    } actions: {
                        Button("Return to meeting") {
                            services.router.sheet = nil
                            services.router.isCaptureCoverPresented = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    recordingBody(capture)
                }
            }
            .padding(.horizontal, Space.md)
            .padding(.bottom, Space.sm)
            .canvasBackground()
            .navigationTitle("Dictation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancelTapped)
                        .accessibilityIdentifier("dictation.cancel")
                }
            }
            .confirmationDialog("Discard this dictation?", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { Task { await discardAndClose() } }
                Button("Keep recording", role: .cancel) {}
            } message: {
                Text("The audio is deleted from this device.")
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(capture.isActive && capture.kind == .dictation)
        .task { await startIfNeeded() }
    }

    @ViewBuilder
    private func recordingBody(_ capture: CaptureState) -> some View {
        VStack(spacing: Space.xs) {
            CaptureTimeText(elapsed: capture.elapsed)
                .accessibilityIdentifier("dictation.timer")
            LevelWaveform(levels: capture.levels, tint: Palette.accent)
                .frame(height: 48)
            OnDeviceIndicator()
        }
        .padding(.top, Space.sm)

        if case .paused(let reason) = capture.phase {
            PausedBanner(reason: reason) {
                Task { try? await services.capture.resume() }
            }
        }
        if let error, error != .microphoneDenied {
            Label(CaptureFlowCopy.message(for: error), systemImage: "exclamationmark.triangle")
                .foregroundStyle(Palette.warning)
                .font(TypeRole.metadata)
        }

        LiveTranscriptView(committed: capture.liveCommittedText, volatile: capture.liveVolatileText,
                           isAvailable: capture.isLivePreviewAvailable)
            .frame(maxHeight: .infinity)

        Button {
            Task { await stop() }
        } label: {
            if isStopping || capture.phase == .starting { ProgressView() } else { Label("Stop", systemImage: "stop.fill") }
        }
        .buttonStyle(PrimaryButtonStyle(tint: Palette.recording))
        .disabled(isStopping || !(capture.isActive && capture.kind == .dictation))
        .accessibilityLabel("Stop dictation")
        .accessibilityHint("Saves and transcribes what you said")
        .accessibilityIdentifier("dictation.stop")
    }

    // MARK: - Actions

    private func startIfNeeded() async {
        guard !didAttemptStart else { return }
        didAttemptStart = true
        guard !services.captureState.isActive else { return }   // resuming an existing dictation, or a meeting runs
        let settings = services.settings
        let preferred = settings.preferredLanguages.filter { $0 != "auto" }
        let language: LanguageChoice = preferred.count == 1 ? LanguageChoice(rawValue: preferred[0]) : .auto
        let request = CaptureRequest(kind: .dictation, title: String(localized: "Dictation"), language: language,
                                     template: .general, quality: settings.recordingQuality,
                                     livePreview: settings.livePreviewEnabled)
        do {
            _ = try await services.capture.start(request)
            Haptics.recordingStarted()
            Logger.info("Dictation started", subsystem: .ui)
        } catch let code as WhispererErrorCode {
            Haptics.warning()
            Logger.warning("Dictation failed to start: \(code.rawValue)", subsystem: .ui)
            error = code
        } catch {
            Logger.warning("Dictation failed to start", subsystem: .ui)
            self.error = .audioSessionFailed
        }
    }

    private func stop() async {
        guard !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        do {
            let id = try await services.capture.stop()
            Haptics.recordingStopped()
            let processing = services.processing
            Task { await processing.enqueue(id) }
            services.router.sheet = nil
            services.router.open(.dictationResult(id))
        } catch {
            Logger.error("Dictation stop failed", subsystem: .ui)
            self.error = .writeFailed
        }
    }

    private func cancelTapped() {
        let capture = services.captureState
        guard capture.isActive, capture.kind == .dictation else {
            services.router.sheet = nil
            return
        }
        if capture.elapsed > 5 {
            confirmCancel = true
        } else {
            Task { await discardAndClose() }
        }
    }

    private func discardAndClose() async {
        await services.capture.discard()
        Logger.info("Dictation discarded", subsystem: .ui)
        services.router.sheet = nil
    }
}

#Preview {
    Color.clear.sheet(isPresented: .constant(true)) { QuickDictationView() }
        .environment(AppServices.preview())
}

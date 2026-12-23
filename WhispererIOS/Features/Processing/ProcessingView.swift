//
//  ProcessingView.swift
//  WhispererIOS
//
//  S08 Processing. "Your meeting is saved" first (the audio is safe before any compute),
//  then a measured checklist, partial transcript, thermal note, cancel (keeps the
//  recording) and retry. When ready, offers "Open notes".
//

import SwiftUI

struct ProcessingView: View {
    let recordingID: UUID

    @Environment(AppServices.self) private var services
    @State private var recording: Recording?
    @State private var confirmCancel = false

    private enum StepState { case done, active, pending }

    var body: some View {
        let item = services.processingState.item(recordingID)
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Label(savedTitle, systemImage: "checkmark.seal.fill")
                        .font(TypeRole.section)
                        .foregroundStyle(Palette.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("processing.title")
                    if let recording {
                        Text("\(recording.title) · \(Formatters.shortDuration(recording.duration))")
                            .font(TypeRole.metadata)
                            .foregroundStyle(Palette.textSecondary)
                    }
                    Text("You can leave this screen. Processing happens on this \(CaptureFlowCopy.deviceName()) and continues in the background.")
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.textSecondary)
                }

                checklist(item)

                if item?.isPausedForThermal == true {
                    Label("Paused while the device cools down. It continues automatically.", systemImage: "thermometer.medium")
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.warning)
                }

                if let errorCode = errorCode(item) {
                    errorCard(errorCode)
                } else if recording?.status == .canceled {
                    canceledCard
                }

                if let partial = item?.partialText, !partial.isEmpty {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text("Transcript so far").font(TypeRole.bodyEmphasis).accessibilityAddTraits(.isHeader)
                        Text(partial)
                            .font(TypeRole.body)
                            .foregroundStyle(Palette.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(Space.md)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
                }

                buttons(item)
            }
            .padding(Space.md)
        }
        .readableContentWidth()
        .canvasBackground()
        .navigationTitle("Processing")
        .navigationBarTitleDisplayMode(.inline)
        .motionAware(value: recording?.status)
        .task(id: services.libraryVersion) {
            recording = try? await services.library.recording(recordingID)
        }
        .confirmationDialog("Cancel processing?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Cancel processing", role: .destructive) {
                Task { await services.processing.cancel(recordingID) }
            }
            Button("Keep processing", role: .cancel) {}
        } message: {
            Text("Transcription stops. Your recording is kept and you can process it later.")
        }
    }

    // MARK: - Checklist

    private var isReady: Bool { recording?.status == .ready }
    private var isDictation: Bool { recording?.kind == .dictation }
    private var savedTitle: String {
        switch recording?.kind {
        case .dictation: String(localized: "Your dictation is saved")
        case .imported: String(localized: "Your file is saved")
        default: String(localized: "Your meeting is saved")
        }
    }

    private func checklist(_ item: ProcessingState.Item?) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            stepRow("Audio secured", state: .done, detail: nil)
            stepRow(transcribeTitle(item), state: state(for: .transcribe, item), detail: nil)
            if state(for: .transcribe, item) == .active {
                if let progress = item?.progress {
                    ProgressView(value: progress)
                        .accessibilityLabel("Transcription progress")
                        .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
                } else {
                    ProgressView().accessibilityLabel("Transcribing")
                }
            }
            stepRow("Cleaning", state: state(for: .clean, item), detail: nil)
            if !isDictation {
                stepRow("Generating notes", state: state(for: .enrich, item), detail: nil)
            }
        }
        .padding(Space.md)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
    }

    private func transcribeTitle(_ item: ProcessingState.Item?) -> LocalizedStringKey {
        if item?.stage == .transcribe, let p = item?.progress {
            return "Transcribing \(Int((p * 100).rounded()))%"
        }
        return "Transcribing"
    }

    private func state(for stage: JobStage, _ item: ProcessingState.Item?) -> StepState {
        if isReady { return .done }
        guard let item else {
            // No live job: infer from the stored status.
            switch recording?.status {
            case .enriching: return stage == .enrich ? .active : .done
            case .transcribing: return stage == .transcribe ? .active : .pending
            default: return .pending
            }
        }
        let order: [JobStage] = [.transcribe, .clean, .enrich]
        let current = order.firstIndex(of: item.stage) ?? 0
        let mine = order.firstIndex(of: stage) ?? 0
        if mine < current { return .done }
        return mine == current ? .active : .pending
    }

    private func stepRow(_ title: LocalizedStringKey, state: StepState, detail: String?) -> some View {
        HStack(spacing: Space.sm) {
            switch state {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.accent)
            case .active: Image(systemName: "circle.inset.filled").foregroundStyle(Palette.accent)
            case .pending: Image(systemName: "circle").foregroundStyle(Palette.textSecondary)
            }
            Text(title)
                .font(state == .active ? TypeRole.bodyEmphasis : TypeRole.body)
                .foregroundStyle(state == .pending ? Palette.textSecondary : Palette.textPrimary)
            Spacer(minLength: 0)
        }
        .frame(minHeight: minTouchTarget)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(state == .done ? "Done" : state == .active ? "In progress" : "Waiting")
    }

    // MARK: - Error / canceled

    private func errorCode(_ item: ProcessingState.Item?) -> WhispererErrorCode? {
        if let code = item?.errorCode { return code }
        guard recording?.status == .failed else { return nil }
        return recording?.errorCode.flatMap(WhispererErrorCode.init(rawValue:)) ?? .asrFailed
    }

    private func errorCard(_ code: WhispererErrorCode) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Label("Processing stopped", systemImage: "exclamationmark.triangle.fill")
                .font(TypeRole.bodyEmphasis)
                .foregroundStyle(Palette.warning)
            Text(CaptureFlowCopy.message(for: code))
                .font(TypeRole.body)
                .fixedSize(horizontal: false, vertical: true)
            Text("Your recording is safe.").font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            if code == .entitlementRequired {
                Button("See Whisperer Pro") { services.router.sheet = .paywall(reason: "processing") }
                    .buttonStyle(PrimaryButtonStyle())
            } else {
                Button("Retry") { Task { await services.processing.retry(recordingID) } }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityIdentifier("processing.retry")
            }
        }
        .padding(Space.md)
        .background(Palette.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
    }

    private var canceledCard: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Label("Processing canceled", systemImage: "xmark.circle")
                .font(TypeRole.bodyEmphasis)
            Text("Your recording is kept. Process it whenever you're ready.")
                .font(TypeRole.body).foregroundStyle(Palette.textSecondary)
            Button("Process now") { Task { await services.processing.retry(recordingID) } }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("processing.retry")
        }
        .padding(Space.md)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
    }

    // MARK: - Buttons

    @ViewBuilder
    private func buttons(_ item: ProcessingState.Item?) -> some View {
        VStack(spacing: Space.sm) {
            if isReady {
                Button(isDictation ? "Open text" : "Open notes") { openResult() }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityIdentifier("processing.openNotes")
            }
            Button("Continue in library") {
                services.router.tab = .library
            }
            .buttonStyle(SecondaryButtonStyle())
            .accessibilityIdentifier("processing.continueInLibrary")

            if !isReady, item != nil || recording?.status.isProcessing == true, errorCode(item) == nil {
                Button("Cancel processing", role: .destructive) { confirmCancel = true }
                    .frame(minHeight: minTouchTarget)
                    .accessibilityIdentifier("processing.cancel")
            }
        }
    }

    private func openResult() {
        let next: Router.Destination = isDictation ? .dictationResult(recordingID) : .recording(recordingID)
        services.router.replaceTop(.processing(recordingID), with: next)
    }
}

extension Router {
    /// Replaces `old` at the top of the current tab's stack with `new`, or pushes `new`.
    func replaceTop(_ old: Destination, with new: Destination) {
        func swap(_ path: inout [Destination]) {
            if path.last == old { path[path.count - 1] = new } else { path.append(new) }
        }
        switch tab {
        case .home: swap(&homePath)
        case .library: swap(&libraryPath)
        case .settings: swap(&settingsPath)
        }
    }
}

#Preview("Transcribing") {
    let services = AppServices.preview()
    let id = SampleContent.recordingID
    services.processingState.items[id] = .init(recordingID: id, stage: .transcribe, progress: 0.42,
                                               partialText: "Thanks everyone. The goal today is to decide…",
                                               isPausedForThermal: true, errorCode: nil)
    return NavigationStack { ProcessingView(recordingID: id) }.environment(services)
}

#Preview("Ready") {
    NavigationStack { ProcessingView(recordingID: SampleContent.recordingID) }
        .environment(AppServices.preview())
}

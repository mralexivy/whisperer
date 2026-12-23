//
//  CaptureComponents.swift
//  WhispererIOS
//
//  Pieces shared by the active meeting (S04) and quick dictation (S05) screens:
//  waveform from real levels, timer, live transcript, paused banner, gap warning,
//  microphone-denied explanation. Also user-facing copy for error codes.
//

import SwiftUI
import UIKit

// MARK: - Waveform

/// Draws `CaptureState.levels` (0…1, newest last). No synthetic motion: when no audio
/// arrives the bars stay where they are.
struct LevelWaveform: View {
    let levels: [Float]
    var tint: Color = Palette.accent
    var barCount = 60

    var body: some View {
        Canvas { context, size in
            let samples = Array(levels.suffix(barCount))
            let slot = size.width / CGFloat(barCount)
            let barWidth = max(2, slot * 0.55)
            // Right-align so the newest sample sits at the trailing edge.
            let offset = CGFloat(barCount - samples.count) * slot
            for (i, level) in samples.enumerated() {
                let h = max(2, CGFloat(min(max(level, 0), 1)) * size.height)
                let x = offset + CGFloat(i) * slot + (slot - barWidth) / 2
                let rect = CGRect(x: x, y: (size.height - h) / 2, width: barWidth, height: h)
                context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(tint))
            }
        }
        // Time flows left to right in every language (newest sample at the right edge), exactly like
        // the playback scrubber, so the meter is never mirrored in Hebrew.
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement()
        .accessibilityLabel("Audio level")
        .accessibilityValue(Self.spokenLevel(levels.last))
    }

    static func spokenLevel(_ level: Float?) -> String {
        guard let level else { return String(localized: "No audio yet") }
        switch level {
        case ..<0.08: return String(localized: "Silent")
        case ..<0.35: return String(localized: "Quiet")
        case ..<0.7: return String(localized: "Speaking")
        default: return String(localized: "Loud")
        }
    }
}

// MARK: - Timer

struct CaptureTimeText: View {
    let elapsed: TimeInterval
    var font: Font = TypeRole.timer

    var body: some View {
        Text(Formatters.duration(elapsed))
            .font(font)
            .foregroundStyle(Palette.textPrimary)
            .contentTransition(.identity)
            .accessibilityLabel("Recording time")
            .accessibilityValue(Self.spoken(elapsed))
            .accessibilityAddTraits(.updatesFrequently)
    }

    static func spoken(_ seconds: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute, .second] : [.minute, .second]
        f.zeroFormattingBehavior = .dropLeading
        return f.string(from: seconds.rounded()) ?? Formatters.duration(seconds)
    }
}

// MARK: - Live transcript

/// Committed text in primary color, volatile text after it in secondary color.
/// Fills the space it is given (no layout jump as text grows); keeps the newest words in
/// view unless the user has scrolled up to read.
struct LiveTranscriptView: View {
    let committed: String
    let volatile: String
    let isAvailable: Bool

    @State private var followsBottom = true
    private let bottomID = "live.bottom"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if committed.isEmpty && volatile.isEmpty {
                        Text(isAvailable ? "Live preview will appear as you speak." : "Live preview is off. The full transcript is made after you stop.")
                            .font(TypeRole.body)
                            .foregroundStyle(Palette.textSecondary)
                    } else {
                        let separator = committed.isEmpty || volatile.isEmpty ? "" : " "
                        Text("\(Text(committed).foregroundStyle(Palette.textPrimary))\(separator)\(Text(volatile).foregroundStyle(Palette.textSecondary))")
                            .font(TypeRole.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .naturalTextDirection(committed + volatile)
                            .textSelection(.enabled)
                    }
                    Color.clear.frame(height: 1).id(bottomID)
                }
                .padding(Space.md)
            }
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 24
            } action: { _, atBottom in
                followsBottom = atBottom
            }
            .onChange(of: committed.count + volatile.count) {
                guard followsBottom else { return }
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Live transcript, provisional")
            .accessibilityValue(committed + (volatile.isEmpty ? "" : " " + volatile))
        }
    }
}

// MARK: - Banners

struct PausedBanner: View {
    let reason: CaptureState.PauseReason
    let onResume: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.sm) { message; Spacer(minLength: 0); resume }
            VStack(alignment: .leading, spacing: Space.sm) { message; resume }
        }
        .padding(Space.md)
        .background(Palette.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var message: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text("Recording paused").font(TypeRole.bodyEmphasis)
                Text(Self.text(for: reason)).font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            }
        } icon: {
            Image(systemName: "pause.circle.fill").foregroundStyle(Palette.warning)
        }
    }

    private var resume: some View {
        Button("Resume", systemImage: "play.fill", action: onResume)
            .buttonStyle(.borderedProminent)
            .frame(minHeight: minTouchTarget)
            .accessibilityHint("Continues recording into a new part")
            .accessibilityIdentifier("capture.resume")
    }

    static func text(for reason: CaptureState.PauseReason) -> String {
        switch reason {
        case .user: String(localized: "You paused the recording.")
        case .interruption: String(localized: "Another app or a call took the microphone. Resume when you're ready.")
        case .routeLost: String(localized: "Your microphone was disconnected.")
        case .mediaServicesReset: String(localized: "Audio restarted on this device. Resume to continue.")
        case .storageLow: String(localized: "Storage is almost full. Free up space, then resume.")
        }
    }
}

struct GapWarning: View {
    let gapCount: Int
    var body: some View {
        Label {
            Text("\(gapCount) short gaps in the audio were detected.")
                .font(TypeRole.metadata)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .foregroundStyle(Palette.warning)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.sm)
        .background(Palette.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
    }
}

struct OnDeviceIndicator: View {
    var body: some View {
        Label("On device", systemImage: "lock.shield")
            .font(TypeRole.metadata)
            .foregroundStyle(Palette.textSecondary)
            .accessibilityLabel("Processed on device. Nothing is uploaded.")
    }
}

/// Shown when the microphone is denied: explanation, Settings link, import fallback.
struct MicrophoneDeniedView: View {
    let onImport: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Label("Microphone access is off", systemImage: "mic.slash")
                .font(TypeRole.bodyEmphasis)
            Text("Whisperer needs the microphone to record. Audio stays on this device. You can turn access on in Settings, or import a recording instead.")
                .font(TypeRole.body)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .accessibilityIdentifier("capture.openSettings")
            Button("Import audio instead", action: onImport)
                .buttonStyle(SecondaryButtonStyle())
                .accessibilityIdentifier("capture.importInstead")
        }
        .padding(Space.md)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
    }
}

// MARK: - Error copy

enum CaptureFlowCopy {
    /// Actionable, content-free message for an error code.
    static func message(for code: WhispererErrorCode) -> String {
        switch code {
        case .microphoneDenied: String(localized: "Microphone access is off. Turn it on in Settings.")
        case .audioSessionFailed: String(localized: "The microphone couldn't start. Close other recording apps and try again.")
        case .storageFull: String(localized: "Not enough storage. Free up space and try again.")
        case .writeFailed: String(localized: "The file couldn't be saved. Check free storage and try again.")
        case .importUnsupported: String(localized: "This file type isn't supported. Try an audio or video file such as M4A, MP3, WAV or MOV.")
        case .importProtected: String(localized: "This file is copy-protected and can't be imported.")
        case .importCorrupt: String(localized: "This file looks damaged. Try exporting it again from the source app.")
        case .importDuplicate: String(localized: "Already in your library.")
        case .modelMissing: String(localized: "The speech model isn't installed. Download it in Models, or switch to Apple speech.")
        case .modelChecksum: String(localized: "The model download was damaged. Delete it and download again.")
        case .modelDownloadFailed: String(localized: "The model download failed. Check your connection and try again.")
        case .asrFailed: String(localized: "Transcription failed. Try again.")
        case .asrUnsupportedLanguage: String(localized: "This language isn't supported by the current model. Choose another language or model.")
        case .thermalPaused: String(localized: "Paused to let the device cool down. It continues automatically.")
        case .canceled: String(localized: "Processing was canceled. Your recording is kept.")
        case .notesMalformed: String(localized: "Notes couldn't be generated. Try again.")
        case .notesUnavailable: String(localized: "Notes need Apple Intelligence on this device.")
        case .entitlementRequired: String(localized: "You've used your free transcription minutes. Upgrade to continue.")
        case .databaseFailed: String(localized: "Your library couldn't be updated. Restart the app and try again.")
        }
    }

    static func deviceName() -> String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }
}

#Preview("Components") {
    VStack(spacing: Space.md) {
        CaptureTimeText(elapsed: 754)
        LevelWaveform(levels: (0..<80).map { _ in Float.random(in: 0.05...0.9) }).frame(height: 64)
        LiveTranscriptView(committed: "Thanks everyone for joining.", volatile: "The goal today is", isAvailable: true)
            .frame(height: 160)
        PausedBanner(reason: .interruption) {}
        GapWarning(gapCount: 2)
        MicrophoneDeniedView {}
    }
    .padding()
    .canvasBackground()
    .environment(AppServices.preview())
}

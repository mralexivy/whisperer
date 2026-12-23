//
//  OnboardingView.swift
//  WhispererIOS
//
//  S01 Onboarding. Resumable (step index in AppStorage). Welcome → Languages →
//  Processing → Model → Done. No microphone permission and no paywall here. The only
//  download starts from a button that names its size (Guideline 4.2.3(ii)).
//

import SwiftUI

struct OnboardingView: View {
    /// "Try a sample meeting": RootView hides onboarding for this session and opens it.
    var onTrySample: () -> Void

    @Environment(AppServices.self) private var services
    @AppStorage("ios.onboardingStep") private var stepIndex = 0

    enum Step: Int, CaseIterable { case welcome, languages, processing, model, done }

    private var step: Step { Step(rawValue: stepIndex) ?? .welcome }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    Group {
                        switch step {
                        case .welcome: WelcomeStep()
                        case .languages: LanguagesStep()
                        case .processing: ProcessingStep()
                        case .model: ModelStep()
                        case .done: DoneStep()
                        }
                    }
                    .padding(Space.lg)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                    .id(step)
                    .transition(.opacity)
                }
                .scrollBounceBehavior(.basedOnSize)

                footer
                    .padding(.horizontal, Space.lg)
                    .padding(.vertical, Space.md)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
            }
            .motionAware(value: stepIndex)
            .canvasBackground()
            .toolbar {
                if step != .welcome && step != .done {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back") { stepIndex = max(0, stepIndex - 1) }
                            .accessibilityIdentifier("onboarding.back")
                    }
                }
                if step != .done {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Skip") { finish() }
                            .accessibilityHint("Skips setup. You can change these in Settings.")
                            .accessibilityIdentifier("onboarding.skip")
                    }
                }
            }
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder
    private var footer: some View {
        VStack(spacing: Space.sm) {
            switch step {
            case .welcome:
                Button("Get started") { stepIndex = Step.languages.rawValue }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityIdentifier("onboarding.getStarted")
                Button("Try a sample meeting") {
                    Logger.info("Onboarding: try sample", subsystem: .ui)
                    onTrySample()
                }
                .buttonStyle(SecondaryButtonStyle())
                .accessibilityHint("Explore finished notes. No microphone needed.")
                .accessibilityIdentifier("onboarding.trySample")
            case .done:
                Button("Start using Whisperer") { finish() }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityIdentifier("onboarding.done")
            case .model:
                Button("Continue") { stepIndex += 1 }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityIdentifier("onboarding.continue")
            default:
                Button("Continue") { stepIndex += 1 }
                    .buttonStyle(PrimaryButtonStyle())
                    .accessibilityIdentifier("onboarding.continue")
            }
        }
    }

    private func finish() {
        Logger.info("Onboarding finished at step \(stepIndex)", subsystem: .ui)
        stepIndex = 0
        services.settings.onboardingCompleted = true
    }
}

// MARK: - Welcome

private struct WelcomeStep: View {
    var body: some View {
        VStack(spacing: Space.lg) {
            WaveToTextIllustration()
                .frame(height: 140)
                .padding(.top, Space.xl)
            VStack(spacing: Space.sm) {
                Text("Your voice. Ready for work.")
                    .font(TypeRole.largeTitle)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text("Private by default · Multilingual")
                    .font(TypeRole.body)
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
    }
}

/// Bars on the leading side turn into text lines on the trailing side. Animated only
/// when Reduce Motion is off; purely decorative.
private struct WaveToTextIllustration: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                frame(at: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                    frame(at: context.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func frame(at t: TimeInterval) -> some View {
        HStack(spacing: Space.lg) {
            HStack(alignment: .center, spacing: 5) {
                ForEach(0..<9, id: \.self) { i in
                    let phase = t * 2.4 + Double(i) * 0.7
                    let base = [0.35, 0.6, 0.9, 0.55, 1.0, 0.7, 0.45, 0.8, 0.4][i]
                    let h = reduceMotion ? base : base * (0.55 + 0.45 * abs(sin(phase)))
                    Capsule()
                        .fill(Palette.accent)
                        .frame(width: 6, height: 90 * h)
                }
            }
            .frame(height: 100)
            Image(systemName: "arrow.forward")
                .font(.title2)
                .foregroundStyle(Palette.textSecondary)
            VStack(alignment: .leading, spacing: 10) {
                ForEach([1.0, 0.8, 0.95, 0.55], id: \.self) { w in
                    Capsule()
                        .fill(Palette.textSecondary.opacity(0.45))
                        .frame(width: 96 * w, height: 8)
                }
            }
            .frame(width: 96, alignment: .leading)
        }
    }
}

// MARK: - Languages

private struct LanguagesStep: View {
    @Environment(AppServices.self) private var services

    private static let featured = ["auto", "en", "he", "ru"]
    private static let others = ["es", "fr", "de", "it", "pt", "ar", "uk", "zh", "ja", "ko", "hi", "tr", "nl", "pl"]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            StepHeader(title: "Which languages do you speak?",
                       subtitle: "Whisperer detects the language automatically. Choosing yours helps with mixed-language meetings.")
            VStack(spacing: 0) {
                ForEach(Self.featured, id: \.self) { row($0) }
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
            DisclosureGroup("More languages") {
                VStack(spacing: 0) {
                    ForEach(Self.others, id: \.self) { row($0) }
                }
            }
            .accessibilityIdentifier("onboarding.moreLanguages")
        }
    }

    private func row(_ code: String) -> some View {
        let selected = services.settings.preferredLanguages.contains(code)
        return Button {
            toggle(code)
        } label: {
            HStack {
                Text(LanguageNames.name(for: code)).foregroundStyle(Palette.textPrimary)
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Palette.accent : Palette.textSecondary)
            }
            .padding(.horizontal, Space.md)
            .frame(minHeight: minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LanguageNames.name(for: code))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("onboarding.language.\(code)")
    }

    private func toggle(_ code: String) {
        var langs = services.settings.preferredLanguages
        if let i = langs.firstIndex(of: code) { langs.remove(at: i) } else { langs.append(code) }
        services.settings.preferredLanguages = langs.isEmpty ? ["auto"] : langs
    }
}

// MARK: - Processing

private struct ProcessingStep: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            StepHeader(title: "Everything stays on your \(CaptureFlowCopy.deviceName())",
                       subtitle: "Recording, transcription and notes run on this device.")
            point("lock.shield", "Local by default", "Audio and transcripts are stored on this device.")
            point("icloud.slash", "Nothing is uploaded", "Whisperer doesn't send your recordings anywhere.")
            point("arrow.down.circle", "Optional model", "Apple speech works now. A larger, more accurate model is available if you want it.")
        }
    }

    private func point(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: Space.md) {
            Image(systemName: symbol).font(.title2).foregroundStyle(Palette.accent).frame(minWidth: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(title).font(TypeRole.bodyEmphasis)
                Text(detail).font(TypeRole.body).foregroundStyle(Palette.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Model

private struct ModelStep: View {
    @Environment(AppServices.self) private var services

    var body: some View {
        let entries = services.modelState.entries
        VStack(alignment: .leading, spacing: Space.md) {
            StepHeader(title: "Speech model",
                       subtitle: "You can start right away. Add the larger model now or later in Settings.")
            ForEach(entries.filter(\.isSystem)) { entry in
                modelCard(entry) {
                    Label("Ready, no download", systemImage: "checkmark.circle.fill")
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.accent)
                }
            }
            ForEach(entries.filter { !$0.isSystem && $0.isSupportedOnThisDevice }) { entry in
                modelCard(entry) { downloadControls(entry) }
            }
        }
        .task { await services.models.refresh() }
    }

    private func modelCard<Footer: View>(_ entry: ModelCatalogState.Entry, @ViewBuilder footer: () -> Footer) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Text(entry.displayName).font(TypeRole.bodyEmphasis)
                if !entry.isSystem {
                    Text("Optional").font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
                }
            }
            Text(entry.summary).font(TypeRole.body).foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            footer()
        }
        .padding(Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
    }

    @ViewBuilder
    private func downloadControls(_ entry: ModelCatalogState.Entry) -> some View {
        let free = services.modelState.freeDiskBytes
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(detailLine(entry, free: free))
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.textSecondary)
            switch entry.state {
            case .installed:
                Label("Installed", systemImage: "checkmark.circle.fill")
                    .font(TypeRole.metadata).foregroundStyle(Palette.accent)
            case .downloading, .verifying:
                ProgressView(value: entry.progress) {
                    Text(entry.state == .verifying ? "Verifying" : "Downloading")
                } currentValueLabel: {
                    Text(entry.progress, format: .percent.precision(.fractionLength(0)))
                }
                Button("Cancel download") { services.models.cancelDownload(entry.id) }
                    .frame(minHeight: minTouchTarget)
                Text("You can continue; the download keeps going.")
                    .font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            case .notInstalled, .failed:
                if entry.state == .failed {
                    Label("Download failed. Try again.", systemImage: "exclamationmark.triangle")
                        .font(TypeRole.metadata).foregroundStyle(Palette.warning)
                }
                let notEnough = free > 0 && free < entry.sizeBytes
                Button("Download (\(entry.sizeLabel))") {
                    Logger.info("Onboarding: model download tapped (\(entry.id))", subsystem: .ui)
                    let models = services.models
                    Task { await models.download(entry.id) }
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(notEnough)
                .accessibilityIdentifier("onboarding.downloadModel")
                if notEnough {
                    Text("Not enough free space.").font(TypeRole.metadata).foregroundStyle(Palette.warning)
                }
                Text("Skip for now — Apple speech works without it.")
                    .font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            }
        }
    }

    private func detailLine(_ entry: ModelCatalogState.Entry, free: Int64) -> String {
        var parts = [entry.sizeLabel, entry.languages]
        if free > 0 { parts.append(String(localized: "\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free")) }
        parts.append(String(localized: "Wi-Fi recommended"))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Done

private struct DoneStep: View {
    var body: some View {
        VStack(spacing: Space.md) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(Palette.accent)
                .padding(.top, Space.xl)
                .accessibilityHidden(true)
            Text("You're ready")
                .font(TypeRole.largeTitle)
                .accessibilityAddTraits(.isHeader)
            Text("Start a meeting, dictate a note, or import a recording. The microphone is requested the first time you record.")
                .font(TypeRole.body)
                .foregroundStyle(Palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct StepHeader: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).font(TypeRole.section).accessibilityAddTraits(.isHeader)
            Text(subtitle).font(TypeRole.body).foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, Space.md)
    }
}

#Preview {
    OnboardingView(onTrySample: {})
        .environment(AppServices.preview())
}

//
//  DictationResultView.swift
//  WhispererIOS
//
//  S06 Dictation result. Original (immutable, joined segments) | Polished (deterministic
//  clean immediately; model rewrites on demand, each saved as a RewriteVersion).
//  Versions with undo, "Show changes" word diff, Regenerate, Copy, Share. Nothing is
//  sent anywhere automatically; rewrites run on device or not at all.
//

import SwiftUI
import UIKit

struct DictationResultView: View {
    let recordingID: UUID

    @Environment(AppServices.self) private var services

    private enum Mode: String, CaseIterable, Identifiable { case original, polished; var id: String { rawValue } }

    @State private var recording: Recording?
    @State private var original = ""
    @State private var cleaned = ""
    @State private var versions: [RewriteVersion] = []
    /// nil = the deterministic clean text; otherwise an index into `versions`.
    @State private var selectedVersion: Int?
    @State private var mode: Mode = .polished
    @State private var rewriteAvailable: Bool?
    @State private var showChanges = false
    @State private var customInstruction = ""
    @State private var showCustomField = false
    @State private var lastStyle: RewriteStyle?
    @State private var isRewriting = false
    @State private var rewriteError: String?
    @State private var showCopied = false
    @State private var didLoad = false

    var body: some View {
        Group {
            if let recording, recording.status == .ready || !original.isEmpty {
                content
            } else {
                pending
            }
        }
        .readableContentWidth()
        .canvasBackground()
        .navigationTitle(recording?.title ?? "Dictation")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !displayedText.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: displayedText) { Label("Share", systemImage: "square.and.arrow.up") }
                        .accessibilityIdentifier("dictation.share")
                }
            }
        }
        .overlay(alignment: .bottom) {
            if showCopied {
                Label("Copied", systemImage: "checkmark")
                    .font(TypeRole.bodyEmphasis)
                    .padding(.horizontal, Space.md).padding(.vertical, Space.xs)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, Space.lg)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .motionAware(value: showCopied)
        .task(id: services.libraryVersion) { await load() }
        .task { rewriteAvailable = await services.rewrite.isAvailable() }
    }

    // MARK: - Pending (still transcribing)

    private var pending: some View {
        let item = services.processingState.item(recordingID)
        return VStack(spacing: Space.md) {
            if let progress = item?.progress {
                ProgressView(value: progress) { Text("Transcribing") } currentValueLabel: {
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                }
            } else {
                ProgressView("Transcribing")
            }
            if let partial = item?.partialText, !partial.isEmpty {
                Text(partial).font(TypeRole.body).foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if recording?.status == .failed || item?.errorCode != nil {
                Text(CaptureFlowCopy.message(for: item?.errorCode ?? .asrFailed))
                    .foregroundStyle(Palette.warning)
                Button("Retry") { Task { await services.processing.retry(recordingID) } }
                    .buttonStyle(PrimaryButtonStyle())
            }
            Spacer()
        }
        .padding(Space.md)
    }

    // MARK: - Result

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.md) {
                Picker("Version", selection: $mode) {
                    Text("Original").tag(Mode.original)
                    Text("Polished").tag(Mode.polished)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("dictation.mode")

                textCard

                if mode == .polished {
                    polishedTools
                }

                actions
            }
            .padding(Space.md)
        }
    }

    private var textCard: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if mode == .polished && showChanges {
                let ops = WordDiff.diff(original, displayedText)
                Text(WordDiff.attributed(ops))
                    .font(TypeRole.body)
                    .accessibilityLabel("Changes")
                    .accessibilityValue(WordDiff.spoken(ops))
                Text("Struck-through words were removed; underlined words were added.")
                    .font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            } else {
                Text(displayedText.isEmpty ? String(localized: "No speech was detected.") : displayedText)
                    .font(TypeRole.body)
                    .foregroundStyle(displayedText.isEmpty ? Palette.textSecondary : Palette.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .naturalTextDirection(displayedText)
            }
            if mode == .polished, let label = versionLabel {
                Text(label).font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.md)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
        .accessibilityIdentifier("dictation.text")
    }

    @ViewBuilder
    private var polishedTools: some View {
        if rewriteAvailable == false {
            Label("Rewriting needs Apple Intelligence on this device. The polished text above is a basic cleanup.", systemImage: "info.circle")
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.textSecondary)
        } else {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text("Rewrite as").font(TypeRole.bodyEmphasis).accessibilityAddTraits(.isHeader)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.xs) {
                        ForEach(RewriteStyle.allCases) { style in
                            Button(style.title) {
                                if style == .custom { showCustomField.toggle() } else { Task { await rewrite(style) } }
                            }
                            .buttonStyle(.bordered)
                            .frame(minHeight: minTouchTarget)
                            .disabled(isRewriting || original.isEmpty)
                            .accessibilityIdentifier("dictation.style.\(style.rawValue)")
                        }
                    }
                }
                .scrollClipDisabled()
                if showCustomField {
                    HStack {
                        TextField("How should it be rewritten?", text: $customInstruction, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("dictation.customInstruction")
                        Button("Apply") { Task { await rewrite(.custom) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(customInstruction.trimmingCharacters(in: .whitespaces).isEmpty || isRewriting)
                    }
                }
                if isRewriting { ProgressView("Rewriting on device…") }
                if let rewriteError {
                    Label(rewriteError, systemImage: "exclamationmark.triangle")
                        .font(TypeRole.metadata).foregroundStyle(Palette.warning)
                }
            }
        }

        if !versions.isEmpty {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Versions").font(TypeRole.bodyEmphasis).accessibilityAddTraits(.isHeader)
                versionRow(title: String(localized: "Clean"), subtitle: String(localized: "Basic cleanup"), index: nil)
                ForEach(versions.indices, id: \.self) { i in
                    versionRow(title: versions[i].style.title,
                               subtitle: versions[i].createdAt.formatted(date: .omitted, time: .shortened),
                               index: i)
                }
            }
        }

        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.xs) { undoButton; changesButton; regenerateButton }
            VStack(alignment: .leading, spacing: Space.xs) { undoButton; changesButton; regenerateButton }
        }
    }

    private func versionRow(title: String, subtitle: String, index: Int?) -> some View {
        Button {
            selectedVersion = index
        } label: {
            HStack {
                Image(systemName: selectedVersion == index ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selectedVersion == index ? Palette.accent : Palette.textSecondary)
                VStack(alignment: .leading) {
                    Text(title).foregroundStyle(Palette.textPrimary)
                    Text(subtitle).font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
                }
                Spacer()
            }
            .frame(minHeight: minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(subtitle)")
        .accessibilityAddTraits(selectedVersion == index ? [.isButton, .isSelected] : .isButton)
    }

    private var undoButton: some View {
        Button("Undo", systemImage: "arrow.uturn.backward") {
            guard let current = selectedVersion else { return }
            selectedVersion = current == 0 ? nil : current - 1
        }
        .buttonStyle(.bordered)
        .frame(minHeight: minTouchTarget)
        .disabled(selectedVersion == nil)
        .accessibilityHint("Shows the previous version")
        .accessibilityIdentifier("dictation.undo")
    }

    private var changesButton: some View {
        Toggle(isOn: $showChanges) { Label("Show changes", systemImage: "text.badge.plus") }
            .toggleStyle(.button)
            .buttonStyle(.bordered)
            .frame(minHeight: minTouchTarget)
            .accessibilityIdentifier("dictation.showChanges")
    }

    private var regenerateButton: some View {
        Button("Regenerate", systemImage: "arrow.clockwise") {
            if let lastStyle { Task { await rewrite(lastStyle) } }
        }
        .buttonStyle(.bordered)
        .frame(minHeight: minTouchTarget)
        .disabled(lastStyle == nil || isRewriting || rewriteAvailable == false)
        .accessibilityIdentifier("dictation.regenerate")
    }

    private var actions: some View {
        HStack(spacing: Space.sm) {
            Button {
                UIPasteboard.general.string = displayedText
                Haptics.copied()
                AccessibilityNotification.Announcement(String(localized: "Copied")).post()
                showCopied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    showCopied = false
                }
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(displayedText.isEmpty)
            .accessibilityIdentifier("dictation.copy")

            ShareLink(item: displayedText) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(SecondaryButtonStyle())
            .disabled(displayedText.isEmpty)
        }
    }

    // MARK: - Data

    private var displayedText: String {
        switch mode {
        case .original: return original
        case .polished:
            if let i = selectedVersion, versions.indices.contains(i) { return versions[i].text }
            return cleaned
        }
    }

    private var versionLabel: String? {
        guard let i = selectedVersion, versions.indices.contains(i) else { return String(localized: "Basic cleanup") }
        let v = versions[i]
        return v.provider == .appleIntelligence ? String(localized: "\(v.style.title) · rewritten on device") : String(localized: "\(v.style.title)")
    }

    private func load() async {
        do {
            guard let rec = try await services.library.recording(recordingID) else { return }
            recording = rec
            if let rev = rec.currentRevisionID {
                let segments = try await services.library.segments(revisionID: rev)
                let joined = segments.sorted { $0.start < $1.start }.map(\.text).joined(separator: " ")
                if joined != original {
                    original = joined
                    let language = rec.detectedLanguages.first ?? (rec.language.isAuto ? nil : rec.language.rawValue)
                    cleaned = services.rewrite.clean(joined, language: language)
                }
            }
            let saved = try await services.library.rewrites(recordingID: recordingID).sorted { $0.createdAt < $1.createdAt }
            if saved != versions {
                versions = saved
                if !didLoad, !saved.isEmpty { selectedVersion = saved.count - 1 }
            }
            didLoad = true
        } catch {
            Logger.warning("Dictation result load failed", subsystem: .ui)
        }
    }

    private func rewrite(_ style: RewriteStyle) async {
        guard !isRewriting, !original.isEmpty else { return }
        isRewriting = true
        rewriteError = nil
        lastStyle = style
        defer { isRewriting = false }
        let instruction = style == .custom ? customInstruction.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let language = recording?.detectedLanguages.first
        do {
            let text = try await services.rewrite.rewrite(cleaned.isEmpty ? original : cleaned, style: style,
                                                          instruction: instruction, language: language)
            let version = RewriteVersion(id: UUID(), recordingID: recordingID, style: style,
                                         customInstruction: instruction, text: text,
                                         provider: .appleIntelligence, createdAt: Date())
            try await services.library.saveRewrite(version)
            let saved = (try? await services.library.rewrites(recordingID: recordingID)) ?? []
            versions = saved.contains(version) ? saved.sorted { $0.createdAt < $1.createdAt } : versions + [version]
            selectedVersion = versions.firstIndex(of: version)
            Logger.info("Dictation rewrite saved (style=\(style.rawValue))", subsystem: .ui)
        } catch WhispererErrorCode.notesUnavailable {
            rewriteAvailable = false
        } catch {
            rewriteError = String(localized: "Couldn't rewrite this time. Your text is unchanged. Try again.")
            Logger.warning("Dictation rewrite failed (style=\(style.rawValue))", subsystem: .ui)
        }
    }
}

#Preview {
    let services = AppServices.preview()
    return NavigationStack {
        DictationResultView(recordingID: SampleContent.recordingID)
    }
    .environment(services)
}

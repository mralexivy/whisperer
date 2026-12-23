//
//  MeetingDetailView.swift
//  WhispererIOS
//
//  S09 Meeting Detail: header, audio player, Overview | Transcript | Actions.
//  Evidence chips seek playback and scroll the transcript to the cited segment.
//

import SwiftUI

struct MeetingDetailView: View {
    let recordingID: UUID

    enum Pane: String, CaseIterable, Identifiable {
        case overview, transcript, actions
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .overview: "Overview"
            case .transcript: "Transcript"
            case .actions: "Actions"
            }
        }
    }

    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var model = MeetingDetailModel()
    @State private var player = RecordingPlayer()
    @State private var section: Pane = .overview
    @State private var scrollRequest: TranscriptScrollRequest?
    @State private var isRenaming = false
    @State private var renameText = ""
    @State private var isConfirmingDelete = false
    @State private var isShowingModelDetails = false

    var body: some View {
        Group {
            switch model.phase {
            case .loading:
                ProgressView("Loading…").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .missing:
                ContentUnavailableView("Recording not found", systemImage: "questionmark.folder",
                                       description: Text("It may have been deleted."))
            case .failed:
                ContentUnavailableView {
                    Label("Couldn't open this recording", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("Your audio and transcript are still saved.")
                } actions: {
                    Button("Try again") { Task { await reload() } }
                }
            case .loaded:
                loadedContent
            }
        }
        .canvasBackground()
        .navigationTitle(model.recording?.title ?? "Recording")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .task(id: services.libraryVersion) { await reload() }
        .onChange(of: DetailFocusCenter.shared.request) { consumeFocusRequest() }
        .onDisappear {
            if !services.router.currentPath.contains(.recording(recordingID)) { player.tearDown() }
        }
        .alert("Rename", isPresented: $isRenaming) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) {}
            Button("Save") { Task { await model.rename(renameText, library: services.library) } }
        }
        .confirmationDialog("Delete this recording?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete permanently", role: .destructive) {
                Task {
                    player.tearDown()
                    if await model.delete(library: services.library) { dismiss() }
                }
            }
        } message: {
            Text("The audio, transcript and notes are removed from this device. This can't be undone.")
        }
        .sheet(isPresented: $isShowingModelDetails) { modelDetails }
        .alert("Something went wrong", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
    }

    // MARK: Loaded

    private var loadedContent: some View {
        VStack(spacing: 0) {
            header
            Picker("View", selection: $section) {
                ForEach(Pane.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("detail.pane")
            .padding(.horizontal, Space.md)
            .padding(.bottom, Space.xs)
            .readableContentWidth()

            switch section {
            case .overview:
                DetailOverviewTab(model: model, onEvidence: focus, onRegenerate: regenerate,
                                  onShowTranscript: { section = .transcript })
            case .transcript:
                DetailTranscriptTab(model: model, player: player, scrollRequest: $scrollRequest,
                                    captureActive: services.captureState.isActive,
                                    onEdit: { services.router.open(.transcriptEditor(recordingID)) })
                    .readableContentWidth()
            case .actions:
                DetailActionsTab(model: model, onEvidence: focus)
                    .readableContentWidth()
            }
        }
        .motionAware(value: section)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PlayerBar(player: player, captureActive: services.captureState.isActive)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let rec = model.recording {
                HStack(spacing: Space.xs) {
                    if rec.id == SampleContent.recordingID {
                        Text("Sample")
                            .font(TypeRole.metadata.weight(.semibold))
                            .padding(.horizontal, Space.xs).padding(.vertical, 2)
                            .background(Palette.accent.opacity(0.12), in: Capsule())
                            .foregroundStyle(Palette.accent)
                    }
                    if rec.status != .ready { StatusBadge(status: rec.status) }
                }
                Text(metadataLine(rec))
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                // At accessibility sizes the two buttons would fill the screen above a non-scrolling
                // picker, so they move into the More menu (see `toolbarContent`).
                if !dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: Space.sm) {
                    if let artifact = model.artifact {
                        ShareLink(item: NotesText.render(artifact, title: rec.title)) {
                            Label("Share notes", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(SecondaryButtonStyle())
                    }
                    Button {
                        services.router.open(.askMeeting(recordingID))
                    } label: {
                        Label("Ask meeting", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(model.segments.isEmpty)
                    .accessibilityIdentifier("detail.ask")
                }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.xs)
        .readableContentWidth()
    }

    private func metadataLine(_ rec: Recording) -> String {
        var parts = [rec.createdAt.formatted(date: .abbreviated, time: .shortened), Formatters.shortDuration(rec.duration)]
        let languages = rec.detectedLanguages.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
        if !languages.isEmpty { parts.append(languages.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if dynamicTypeSize.isAccessibilitySize {
                    if let rec = model.recording, let artifact = model.artifact {
                        ShareLink(item: NotesText.render(artifact, title: rec.title)) {
                            Label("Share notes", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button { services.router.open(.askMeeting(recordingID)) } label: {
                        Label("Ask meeting", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    .disabled(model.segments.isEmpty)
                    Divider()
                }
                Button { renameText = model.recording?.title ?? ""; isRenaming = true } label: {
                    Label("Rename", systemImage: "pencil")
                }
                Menu {
                    Picker("Template", selection: Binding(
                        get: { model.recording?.template ?? .general },
                        set: { template in Task { await model.setTemplate(template, library: services.library) } })) {
                        ForEach(MeetingTemplate.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    Label("Template", systemImage: "doc.text")
                }
                Button(action: regenerate) {
                    Label("Regenerate notes", systemImage: "arrow.clockwise")
                }
                .disabled(model.segments.isEmpty || model.isRegenerating)
                Button { services.router.sheet = .export(recordingID) } label: {
                    Label("Export", systemImage: "square.and.arrow.up.on.square")
                }
                Button { isShowingModelDetails = true } label: {
                    Label("Model details", systemImage: "info.circle")
                }
                Divider()
                Button(role: .destructive) { isConfirmingDelete = true } label: {
                    Label("Delete", systemImage: "trash")
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .disabled(model.recording == nil)
        }
    }

    private var modelDetails: some View {
        NavigationStack {
            List {
                if let rec = model.recording {
                    LabeledContent(String(localized: "Transcript engine"), value: rec.modelID ?? String(localized: "Not transcribed yet"))
                    if let revision = model.revision {
                        LabeledContent("Engine version", value: revision.modelVersion)
                        LabeledContent("Transcribed", value: revision.createdAt.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent(String(localized: "Edited by you"), value: revision.hasUserEdits ? String(localized: "Yes") : String(localized: "No"))
                    }
                    LabeledContent("Template", value: rec.template.title)
                }
                if let artifact = model.artifact {
                    Section("Notes") {
                        LabeledContent(String(localized: "Written by"), value: artifact.provider == .appleIntelligence ? String(localized: "Apple Intelligence (on device)") : String(localized: "Basic notes (no AI model)"))
                        LabeledContent("Prompt version", value: artifact.promptVersion)
                        LabeledContent("Created", value: artifact.createdAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                Section {
                    Text("Everything was processed on this device. Nothing was uploaded.")
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            .navigationTitle("Model details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { isShowingModelDetails = false } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Actions

    private func reload() async {
        await model.load(recordingID, library: services.library)
        if let rec = model.recording { await player.load(rec) }
        consumeFocusRequest()
    }

    private func consumeFocusRequest() {
        guard model.phase == .loaded, let key = DetailFocusCenter.shared.consume(for: recordingID) else { return }
        focus(key)
    }

    private func focus(_ key: SegmentKey) {
        guard let segment = model.segmentsByKey[key] else { return }
        player.seek(to: segment.start)
        section = .transcript
        scrollRequest = TranscriptScrollRequest(key: key)
    }

    private func regenerate() {
        Task { await model.regenerate(services: services) }
    }
}

struct TranscriptScrollRequest: Equatable {
    var key: SegmentKey
    var token = UUID()
}

#Preview("Sample meeting") {
    NavigationStack {
        MeetingDetailView(recordingID: SampleContent.recordingID)
    }
    .environment(AppServices.preview())
}

#Preview("Missing") {
    NavigationStack {
        MeetingDetailView(recordingID: UUID())
    }
    .environment(AppServices.preview())
}

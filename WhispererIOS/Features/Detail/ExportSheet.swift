//
//  ExportSheet.swift
//  WhispererIOS
//
//  S13 Export: pick a format and what to include, preview the first lines, then
//  hand the temp file to the share sheet. Temp files are removed after sharing
//  (or when the sheet closes).
//

import SwiftUI

struct ExportSheet: View {
    let recordingID: UUID

    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @State private var format: ExportFormat = .markdown
    @State private var options = ExportOptions()
    @State private var preview: String?
    @State private var previewURL: URL?
    @State private var isExporting = false
    @State private var shared: SharedFile?
    @State private var errorText: String?
    @State private var recording: Recording?

    private var isTextFormat: Bool { ![.pdf, .audio].contains(format) }
    private var availableFormats: [ExportFormat] {
        ExportFormat.allCases.filter { $0 != .audio || !(recording?.audioParts.isEmpty ?? true) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Format") {
                    Picker("Format", selection: $format) {
                        ForEach(availableFormats) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.navigationLink)
                }
                if format != .audio {
                    Section("Include") {
                        Toggle("Timestamps", isOn: $options.includeTimestamps)
                        Toggle("Speaker names", isOn: $options.includeSpeakers)
                        if ![.srt, .vtt].contains(format) {
                            Toggle("Summary", isOn: $options.includeSummary)
                            Toggle("Action items", isOn: $options.includeActions)
                            Toggle("Source references", isOn: $options.includeSourceReferences)
                        }
                    }
                }
                Section("Preview") { previewBody }
                Section {
                    Label("Sharing sends this file outside Whisperer.", systemImage: "hand.raised")
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.textSecondary)
                    Button {
                        Task { await exportAndShare() }
                    } label: {
                        if isExporting { ProgressView() } else { Text("Export \(format.title)") }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(isExporting)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .task { recording = try? await services.library.recording(recordingID) }
            .task(id: PreviewKey(format: format, options: options)) { await refreshPreview() }
            .sheet(item: $shared) { file in
                ActivityShareSheet(items: [file.url]) {
                    services.export.cleanUp(file.url)
                    shared = nil
                }
                .presentationDetents([.medium, .large])
            }
            .alert("Export failed", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorText ?? "") }
            .onDisappear {
                if let previewURL { services.export.cleanUp(previewURL) }
                if let url = shared?.url { services.export.cleanUp(url) }
            }
        }
    }

    @ViewBuilder private var previewBody: some View {
        if !isTextFormat {
            Text(format == .pdf ? "A formatted PDF document with the options above." : "The original recording as an audio file.")
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.textSecondary)
        } else if let preview {
            Text(preview.isEmpty ? String(localized: "Empty") : preview)
                .font(.footnote.monospaced())
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Preview of the first lines")
        } else {
            ProgressView()
        }
    }

    private struct PreviewKey: Equatable {
        var format: ExportFormat
        var options: ExportOptions
    }

    private func refreshPreview() async {
        if let previewURL { services.export.cleanUp(previewURL); self.previewURL = nil }
        guard isTextFormat else { preview = nil; return }
        preview = nil
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        do {
            let url = try await services.export.export(recordingID: recordingID, format: format, options: options)
            previewURL = url
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            preview = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(12).joined(separator: "\n")
        } catch {
            preview = String(localized: "Preview unavailable.")
        }
    }

    private func exportAndShare() async {
        isExporting = true
        defer { isExporting = false }
        do {
            let url = try await services.export.export(recordingID: recordingID, format: format, options: options)
            Logger.info("Export ready (format=\(format.rawValue))", subsystem: .ui)
            if url == previewURL { previewURL = nil }
            shared = SharedFile(url: url)
        } catch {
            errorText = String(localized: "The file couldn't be created. Please try again.")
            Logger.warning("Export failed: \(type(of: error))", subsystem: .ui)
        }
    }
}

#Preview {
    Color.clear.sheet(isPresented: .constant(true)) {
        ExportSheet(recordingID: SampleContent.recordingID)
    }
    .environment(AppServices.preview())
}

//
//  ImportView.swift
//  WhispererIOS
//
//  S07 Import. Opens the system file picker (audio + video, multiple), hands the
//  files to `ImportService`, and lists one result per file: imported (queued for
//  processing), duplicate ("Open" / "Import again"), or an actionable failure.
//

import SwiftUI
import UniformTypeIdentifiers

struct ImportView: View {
    @Environment(AppServices.self) private var services

    private struct Row: Identifiable {
        let id = UUID()
        var outcome: ImportOutcome
        var sourceURL: URL?
    }

    @State private var showPicker = false
    @State private var rows: [Row] = []
    @State private var isImporting = false
    @State private var pickerError: String?
    @State private var didAutoOpen = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showPicker = true
                    } label: {
                        Label("Choose files", systemImage: "folder")
                    }
                    .frame(minHeight: minTouchTarget)
                    .disabled(isImporting)
                    .accessibilityIdentifier("import.choose")
                } footer: {
                    Text("Audio and video files are copied into Whisperer and processed on this \(CaptureFlowCopy.deviceName()). Nothing is uploaded.")
                }

                if isImporting {
                    Section { ProgressView("Importing…") }
                }

                if let pickerError {
                    Section { Label(pickerError, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.warning) }
                }

                if !rows.isEmpty {
                    Section("Results") {
                        ForEach(rows) { row in resultRow(row) }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .readableContentWidth()
            .canvasBackground()
            .navigationTitle("Import audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { services.router.sheet = nil }
                        .accessibilityIdentifier("import.done")
                }
            }
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.audio, .movie],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    Task { await importFiles(urls, allowDuplicate: false) }
                case .failure:
                    pickerError = String(localized: "The files couldn't be opened. Try again.")
                    Logger.warning("File importer failed", subsystem: .ui)
                }
            }
            .onAppear {
                guard !didAutoOpen else { return }
                didAutoOpen = true
                showPicker = true
            }
        }
    }

    @ViewBuilder
    private func resultRow(_ row: Row) -> some View {
        switch row.outcome {
        case .imported(let id, let name):
            Button {
                services.router.sheet = nil
                services.router.open(.processing(id))
            } label: {
                HStack {
                    Label {
                        VStack(alignment: .leading) {
                            Text(name).foregroundStyle(Palette.textPrimary)
                            Text("Imported · processing").font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
                        }
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.accent)
                    }
                    Spacer()
                    Image(systemName: "chevron.forward").foregroundStyle(Palette.textSecondary).imageScale(.small)
                }
                .frame(minHeight: minTouchTarget)
            }
            .accessibilityHint("Shows processing progress")

        case .duplicate(let existing, let name):
            VStack(alignment: .leading, spacing: Space.xs) {
                Label {
                    VStack(alignment: .leading) {
                        Text(name)
                        Text("Already in your library").font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
                    }
                } icon: {
                    Image(systemName: "doc.on.doc").foregroundStyle(Palette.textSecondary)
                }
                HStack {
                    Button("Open") {
                        services.router.sheet = nil
                        services.router.open(.recording(existing))
                    }
                    .buttonStyle(.bordered)
                    Button("Import again") {
                        if let url = row.sourceURL {
                            rows.removeAll { $0.id == row.id }
                            Task { await importFiles([url], allowDuplicate: true) }
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(row.sourceURL == nil)
                }
                .frame(minHeight: minTouchTarget)
            }

        case .failed(let name, let code):
            Label {
                VStack(alignment: .leading) {
                    Text(name)
                    Text(CaptureFlowCopy.message(for: code))
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.warning)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func importFiles(_ urls: [URL], allowDuplicate: Bool) async {
        guard !urls.isEmpty else { return }
        isImporting = true
        pickerError = nil
        defer { isImporting = false }
        let outcomes = await services.importer.importFiles(urls, language: .auto, allowDuplicate: allowDuplicate)
        Logger.info("Import finished: \(outcomes.count) file(s)", subsystem: .ui)
        let byName = Dictionary(urls.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { a, _ in a })
        for outcome in outcomes {
            let name: String
            switch outcome {
            case .imported(let id, let n):
                name = n
                let processing = services.processing
                Task { await processing.enqueue(id) }
            case .duplicate(_, let n): name = n
            case .failed(let n, _): name = n
            }
            rows.append(Row(outcome: outcome, sourceURL: byName[name]))
        }
        let imported = outcomes.filter { if case .imported = $0 { true } else { false } }.count
        AccessibilityNotification.Announcement(String(localized: "\(imported) of \(outcomes.count) files imported")).post()
    }
}

#Preview {
    Color.clear.sheet(isPresented: .constant(true)) { ImportView() }
        .environment(AppServices.preview())
}

//
//  ModelsView.swift
//  WhispererIOS
//
//  Speech models (S15). A download starts only from a button that names its size
//  (Guideline 4.2.3(ii)); nothing is fetched automatically.
//

import SwiftUI

struct ModelsView: View {
    @Environment(AppServices.self) private var services
    @State private var pendingDelete: ModelCatalogState.Entry?
    @State private var errorText: String?

    var body: some View {
        let state = services.modelState
        List {
            Section {
                ForEach(state.entries) { entry in row(entry) }
            } footer: {
                Text("Free space on this device: \(ByteCountFormatter.string(fromByteCount: state.freeDiskBytes, countStyle: .file)). Models are not included in iCloud backups and can be downloaded again.")
            }
        }
        .scrollContentBackground(.hidden)
        .readableContentWidth()
        .canvasBackground()
        .navigationTitle("Models")
        .task { await services.models.refresh() }
        .confirmationDialog("Delete \(pendingDelete?.displayName ?? String(localized: "model"))?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible, presenting: pendingDelete) { entry in
            Button("Delete (frees \(entry.sizeLabel))", role: .destructive) {
                Task {
                    do { try await services.models.delete(entry.id) } catch {
                        errorText = String(localized: "The model couldn't be deleted. Please try again.")
                        Logger.warning("Model delete failed: \(type(of: error))", subsystem: .ui)
                    }
                }
            }
        } message: { entry in
            Text(entry.isActive ? "Whisperer will switch back to Apple on-device speech." : "You can download it again later.")
        }
        .alert("Models", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorText ?? "") }
    }

    private func row(_ entry: ModelCatalogState.Entry) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.displayName).font(TypeRole.bodyEmphasis)
                Spacer()
                if entry.isActive {
                    Label("In use", systemImage: "checkmark.circle.fill")
                        .font(TypeRole.metadata.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                }
            }
            Text(entry.summary).font(TypeRole.body).foregroundStyle(Palette.textSecondary)
            Text(details(entry)).font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            actions(entry)
        }
        .padding(.vertical, Space.xxs)
        .listRowBackground(Palette.surface)
        .accessibilityElement(children: .contain)
    }

    private func details(_ entry: ModelCatalogState.Entry) -> String {
        var parts = [entry.languages, String(localized: "Version \(entry.version)"), String(localized: "License: \(entry.license)")]
        parts.insert(entry.isSystem ? String(localized: "Built into iOS") : entry.sizeLabel, at: 0)
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func actions(_ entry: ModelCatalogState.Entry) -> some View {
        if !entry.isSupportedOnThisDevice {
            Label("Not supported on this device", systemImage: "exclamationmark.triangle")
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.warning)
        } else {
            switch entry.state {
            case .notInstalled, .failed:
                if entry.state == .failed {
                    Label("Download failed. Your recordings are not affected.", systemImage: "exclamationmark.triangle")
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.warning)
                }
                let fits = services.modelState.freeDiskBytes == 0 || services.modelState.freeDiskBytes > entry.sizeBytes
                Button("Download (\(entry.sizeLabel))") {
                    Task { await services.models.download(entry.id) }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!fits)
                if !fits {
                    Text("Not enough free space. Free up \(entry.sizeLabel) to download.")
                        .font(TypeRole.metadata)
                        .foregroundStyle(Palette.warning)
                }
            case .downloading, .verifying:
                VStack(alignment: .leading, spacing: Space.xxs) {
                    ProgressView(value: entry.progress) {
                        Text(entry.state == .verifying ? "Checking the download…" : "Downloading… \(Int(entry.progress * 100))%")
                            .font(TypeRole.metadata)
                    }
                    if entry.state == .downloading {
                        Button("Cancel download", role: .cancel) { services.models.cancelDownload(entry.id) }
                            .frame(minHeight: minTouchTarget)
                    }
                }
            case .installed:
                HStack(spacing: Space.sm) {
                    if !entry.isActive {
                        Button("Use this model") { Task { await services.models.activate(entry.id) } }
                            .buttonStyle(PrimaryButtonStyle())
                    }
                    if !entry.isSystem {
                        Button("Delete", role: .destructive) { pendingDelete = entry }
                            .buttonStyle(SecondaryButtonStyle())
                    }
                }
            }
        }
    }
}

#Preview {
    NavigationStack { ModelsView() }
        .environment(AppServices.preview())
}

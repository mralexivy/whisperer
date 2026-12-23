//
//  StorageView.swift
//  WhispererIOS
//
//  Storage use by category, and "Delete all data" behind a typed confirmation.
//  Downloaded models are kept (they are re-downloadable and not user data).
//

import SwiftUI

struct StorageView: View {
    static let confirmationWord = String(localized: "DELETE")

    @Environment(AppServices.self) private var services
    @State private var usage: StorageUsage?
    @State private var loadFailed = false
    @State private var isConfirming = false
    @State private var typed = ""
    @State private var isDeleting = false
    @State private var resultText: String?

    var body: some View {
        List {
            Section {
                if let usage {
                    row("Audio", usage.audioBytes, "waveform")
                    row("Transcripts and notes", usage.transcriptBytes, "text.alignleft")
                    row("Models", usage.modelBytes, "cpu")
                    row("Exports waiting to be removed", usage.exportBytes, "square.and.arrow.up")
                    LabeledContent("Total") {
                        Text(bytes(usage.audioBytes + usage.transcriptBytes + usage.modelBytes + usage.exportBytes))
                            .font(TypeRole.bodyEmphasis)
                    }
                } else if loadFailed {
                    Text("Storage use couldn't be measured.").foregroundStyle(Palette.textSecondary)
                } else {
                    ProgressView()
                }
            } footer: {
                Text("Everything is stored only on this device. Models aren't backed up to iCloud.")
            }

            Section {
                NavigationLink(value: Router.Destination.models) { Text("Manage models") }
            }

            Section {
                Button("Delete all recordings and notes…", role: .destructive) {
                    typed = ""
                    isConfirming = true
                }
                .disabled(isDeleting)
            } footer: {
                Text("Removes every recording, transcript, note and export from this device. Downloaded models are kept.")
            }
        }
        .scrollContentBackground(.hidden)
        .readableContentWidth()
        .canvasBackground()
        .navigationTitle("Storage")
        .task(id: services.libraryVersion) { await load() }
        .alert("Delete all data?", isPresented: $isConfirming) {
            TextField("Type \(Self.confirmationWord)", text: $typed)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Delete everything", role: .destructive) { Task { await deleteAll() } }
                .disabled(typed.trimmingCharacters(in: .whitespaces).localizedCaseInsensitiveCompare(Self.confirmationWord) != .orderedSame)
        } message: {
            Text("This can't be undone. Type \(Self.confirmationWord) to confirm.")
        }
        .alert("Storage", isPresented: Binding(get: { resultText != nil }, set: { if !$0 { resultText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(resultText ?? "") }
    }

    private func row(_ title: LocalizedStringKey, _ value: Int64, _ icon: String) -> some View {
        LabeledContent { Text(bytes(value)) } label: { Label(title, systemImage: icon) }
    }

    private func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }

    private func load() async {
        do {
            usage = try await services.library.storageUsage()
        } catch {
            loadFailed = true
            Logger.warning("Storage usage failed: \(type(of: error))", subsystem: .ui)
        }
    }

    private func deleteAll() async {
        guard typed.trimmingCharacters(in: .whitespaces).localizedCaseInsensitiveCompare(Self.confirmationWord) == .orderedSame else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            try await services.library.deleteAllUserData()
            Logger.info("All user data deleted", subsystem: .ui)
            resultText = String(localized: "All recordings and notes were deleted.")
            await load()
        } catch {
            resultText = String(localized: "Some data couldn't be deleted. Whisperer will finish removing it next time it opens.")
            Logger.error("Delete all failed: \(type(of: error))", subsystem: .ui)
        }
    }
}

#Preview {
    NavigationStack { StorageView() }
        .environment(AppServices.preview())
}

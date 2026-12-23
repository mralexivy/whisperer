//
//  RecoveryView.swift
//  WhispererIOS
//
//  S16 Recovery: recordings that were interrupted, paused, failed or canceled,
//  and queued work. The audio is safe; the user can resume, export the audio, or
//  delete. Never shows the paywall.
//

import SwiftUI

struct RecoveryView: View {
    @Environment(AppServices.self) private var services
    @State private var recordings: [Recording] = []
    @State private var jobsByRecording: [UUID: [ProcessingJob]] = [:]
    @State private var isLoaded = false
    @State private var pendingDelete: Recording?
    @State private var shared: SharedFile?
    @State private var errorText: String?
    @State private var busy: Set<UUID> = []

    var body: some View {
        Group {
            if !isLoaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if recordings.isEmpty {
                ContentUnavailableView("Nothing to recover", systemImage: "checkmark.shield",
                                       description: Text("Recordings that are interrupted or need attention appear here."))
            } else {
                List {
                    Section {
                        ForEach(recordings) { rec in row(rec) }
                    } footer: {
                        Text("Audio is saved as you record, so an interruption or a crash keeps everything up to the last moment.")
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .readableContentWidth()
        .canvasBackground()
        .navigationTitle("Recovery")
        .task(id: services.libraryVersion) { await load() }
        .confirmationDialog("Delete “\(pendingDelete?.title ?? "")”?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible, presenting: pendingDelete) { rec in
            Button("Delete audio permanently", role: .destructive) {
                Task {
                    do { try await services.library.delete(rec.id) } catch {
                        errorText = String(localized: "The recording couldn't be deleted. Please try again.")
                        Logger.error("Recovery delete failed: \(type(of: error))", subsystem: .ui)
                    }
                }
            }
        } message: { _ in
            Text("This recording's audio will be removed from this device. This can't be undone.")
        }
        .sheet(item: $shared) { file in
            ActivityShareSheet(items: [file.url]) {
                services.export.cleanUp(file.url)
                shared = nil
            }
        }
        .alert("Recovery", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorText ?? "") }
    }

    private func row(_ rec: Recording) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Text(rec.title).font(TypeRole.bodyEmphasis)
                Spacer()
                StatusBadge(status: rec.status)
            }
            Text("\(rec.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(Formatters.duration(rec.duration))")
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.textSecondary)
            Label(explanation(rec), systemImage: "lock.shield")
                .font(TypeRole.metadata)
                .foregroundStyle(Palette.textSecondary)
            if let jobs = jobsByRecording[rec.id], !jobs.isEmpty {
                Text(jobs.map { "\($0.stage.rawValue): \($0.state.rawValue)" }.joined(separator: " · "))
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
            }
            HStack(spacing: Space.sm) {
                if rec.status != .recording {
                    Button(busy.contains(rec.id) ? "Resuming…" : "Resume processing") {
                        busy.insert(rec.id)
                        Task {
                            await services.processing.retry(rec.id)
                            busy.remove(rec.id)
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(busy.contains(rec.id))
                }
                Menu {
                    Button { Task { await exportAudio(rec) } } label: { Label("Export audio", systemImage: "square.and.arrow.up") }
                        .disabled(rec.audioParts.isEmpty)
                    Button(role: .destructive) { pendingDelete = rec } label: { Label("Delete…", systemImage: "trash") }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                        .frame(minWidth: minTouchTarget, minHeight: minTouchTarget)
                }
            }
        }
        .padding(.vertical, Space.xxs)
        .listRowBackground(Palette.surface)
    }

    private func explanation(_ rec: Recording) -> String {
        switch rec.status {
        case .interrupted: String(localized: "Recording stopped unexpectedly. The audio up to that moment is safe.")
        case .paused: String(localized: "Recording was paused and not finished. The audio is safe.")
        case .failed: String(localized: "Processing didn't finish. The audio is safe and can be processed again.")
        case .canceled: String(localized: "Processing was canceled. The audio is safe.")
        default: String(localized: "Waiting to be processed. The audio is safe.")
        }
    }

    private func load() async {
        do {
            let all = try await services.library.recordings(filter: .all, limit: nil)
            let jobs = try await services.library.pendingJobs()
            let queuedIDs = Set(jobs.map(\.recordingID))
            recordings = all.filter { $0.status.isRecoverable || (queuedIDs.contains($0.id) && $0.status != .ready) }
            jobsByRecording = Dictionary(grouping: jobs, by: \.recordingID)
        } catch {
            Logger.error("Recovery load failed: \(type(of: error))", subsystem: .ui)
        }
        isLoaded = true
    }

    private func exportAudio(_ rec: Recording) async {
        do {
            let url = try await services.export.export(recordingID: rec.id, format: .audio, options: ExportOptions())
            shared = SharedFile(url: url)
        } catch {
            errorText = String(localized: "The audio couldn't be exported. Please try again.")
            Logger.warning("Recovery export failed: \(type(of: error))", subsystem: .ui)
        }
    }
}

#Preview {
    let services = AppServices.preview()
    return NavigationStack { RecoveryView() }
        .environment(services)
        .task {
            try? await services.library.upsert(Recording(kind: .meeting, title: "Team sync", duration: 1260,
                                                         status: .interrupted, audioParts: ["part-000.caf"]))
        }
}

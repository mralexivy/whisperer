//
//  HomeView.swift
//  WhispererIOS
//
//  S02 Home. Large title, greeting, primary "New meeting" card (becomes "Return to
//  recording" while capture runs), Quick dictation / Import audio, five most recent
//  recordings with "See all". Empty library shows the sample meeting card.
//

import SwiftUI

struct HomeView: View {
    @Environment(AppServices.self) private var services
    @State private var recents: [Recording] = []
    @State private var didLoad = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                Text(greeting)
                    .font(TypeRole.body)
                    .foregroundStyle(Palette.textSecondary)

                primaryCard

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.sm) { dictationButton; importButton }
                    VStack(spacing: Space.sm) { dictationButton; importButton }
                }

                recentSection
            }
            .padding(Space.md)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .canvasBackground()
        .navigationTitle("Whisperer")
        .navigationBarTitleDisplayMode(.large)
        .task(id: services.libraryVersion) { await loadRecents() }
    }

    // MARK: - Pieces

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return String(localized: "Good morning")
        case 12..<18: return String(localized: "Good afternoon")
        default: return String(localized: "Good evening")
        }
    }

    @ViewBuilder
    private var primaryCard: some View {
        let capture = services.captureState
        if capture.isActive {
            Button {
                if capture.kind == .dictation { services.router.sheet = .dictation }
                else { services.router.isCaptureCoverPresented = true }
            } label: {
                card(title: "Return to recording",
                     subtitle: "\(capture.title.isEmpty ? String(localized: "Recording") : capture.title) · \(Formatters.duration(capture.elapsed))",
                     symbol: "record.circle", tint: Palette.recording)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Return to recording")
            .accessibilityValue(CaptureTimeText.spoken(capture.elapsed))
            .accessibilityIdentifier("home.returnToRecording")
        } else {
            Button {
                services.router.sheet = .newMeeting
            } label: {
                card(title: "New meeting", subtitle: "Record, summarize, find actions",
                     symbol: "waveform.badge.mic", tint: Palette.accent)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("home.newMeeting")
        }
    }

    private func card(title: LocalizedStringKey, subtitle: LocalizedStringKey, symbol: String, tint: Color) -> some View {
        let icon = Image(systemName: symbol)
            .font(.title)
            .foregroundStyle(tint)
            .accessibilityHidden(true)
        let chevron = Image(systemName: "chevron.forward")
            .foregroundStyle(Palette.textSecondary)
            .accessibilityHidden(true)
        let texts = VStack(alignment: .leading, spacing: Space.xxs) {
            Text(title).font(TypeRole.section).foregroundStyle(Palette.textPrimary)
            Text(subtitle).font(TypeRole.body).foregroundStyle(Palette.textSecondary)
        }
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                // Icon and chevron on their own row so the words get the full card width instead of a
                // narrow column that breaks them mid-word.
                VStack(alignment: .leading, spacing: Space.sm) {
                    HStack { icon; Spacer(minLength: 0); chevron }
                    texts
                }
            } else {
                HStack(alignment: .top, spacing: Space.md) {
                    icon
                    texts
                    Spacer(minLength: 0)
                    chevron
                }
            }
        }
        .padding(Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.large, style: .continuous).strokeBorder(Palette.separator))
        .contentShape(RoundedRectangle(cornerRadius: Radius.large, style: .continuous))
    }

    private var dictationButton: some View {
        Button {
            if services.captureState.isActive && services.captureState.kind == .meeting {
                services.router.isCaptureCoverPresented = true
            } else {
                services.router.sheet = .dictation
            }
        } label: {
            Label("Quick dictation", systemImage: "mic")
        }
        .buttonStyle(SecondaryButtonStyle())
        .accessibilityIdentifier("home.quickDictation")
    }

    private var importButton: some View {
        Button {
            services.router.sheet = .importPicker
        } label: {
            Label("Import audio", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(SecondaryButtonStyle())
        .accessibilityIdentifier("home.importAudio")
    }

    @ViewBuilder
    private var recentSection: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack {
                Text("Recent").font(TypeRole.section).accessibilityAddTraits(.isHeader)
                Spacer()
                if !recents.isEmpty {
                    Button("See all") { services.router.tab = .library }
                        .frame(minHeight: minTouchTarget)
                        .accessibilityIdentifier("home.seeAll")
                }
            }
            if recents.isEmpty && didLoad {
                sampleCard
            } else {
                VStack(spacing: 0) {
                    ForEach(recents) { recording in
                        Button { open(recording) } label: { RecordingRow(recording: recording) }
                            .buttonStyle(.plain)
                        if recording.id != recents.last?.id { Divider().padding(.leading, Space.md) }
                    }
                }
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
            }
        }
    }

    private var sampleCard: some View {
        Button {
            services.router.open(.recording(SampleContent.recordingID))
        } label: {
            VStack(alignment: .leading, spacing: Space.xs) {
                Label("Sample", systemImage: "sparkles").font(TypeRole.metadata).foregroundStyle(Palette.accent)
                Text("Explore a sample meeting").font(TypeRole.bodyEmphasis).foregroundStyle(Palette.textPrimary)
                Text("See notes, decisions and actions linked to the transcript. No microphone needed.")
                    .font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
            }
            .padding(Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("home.sample")
    }

    // MARK: - Data

    private func open(_ recording: Recording) {
        if recording.status.isProcessing || recording.status == .finalized {
            services.router.open(.processing(recording.id))
        } else if recording.kind == .dictation {
            services.router.open(.dictationResult(recording.id))
        } else {
            services.router.open(.recording(recording.id))
        }
    }

    private func loadRecents() async {
        do {
            recents = try await services.library.recordings(filter: .all, limit: 5)
        } catch {
            Logger.warning("Home recents load failed", subsystem: .ui)
        }
        didLoad = true
    }
}

/// One library row: kind icon, title, status, duration, date. Reusable by Library.
struct RecordingRow: View {
    let recording: Recording
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Image(systemName: Self.symbol(for: recording.kind))
                .foregroundStyle(Palette.textSecondary)
                .frame(minWidth: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(recording.title)
                    .font(TypeRole.body)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.xs) { meta }
                    VStack(alignment: .leading, spacing: 2) { meta }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .frame(minHeight: minTouchTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recording.row.\(recording.id.uuidString)")
    }

    @ViewBuilder
    private var meta: some View {
        StatusBadge(status: recording.status)
        Text(Formatters.shortDuration(recording.duration))
            .font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
        Text(recording.createdAt, format: .relative(presentation: .named))
            .font(TypeRole.metadata).foregroundStyle(Palette.textSecondary)
    }

    static func symbol(for kind: RecordingKind) -> String {
        switch kind {
        case .meeting: "person.2.wave.2"
        case .dictation: "mic"
        case .imported: "square.and.arrow.down"
        }
    }
}

#Preview("Home") {
    NavigationStack { HomeView() }
        .environment(AppServices.preview())
}

#Preview("Empty") {
    NavigationStack { HomeView() }
        .environment(AppServices.preview(seed: false))
}

//
//  DetailTranscriptTab.swift
//  WhispererIOS
//
//  Segment list with timestamps and speakers, search within, tap-to-seek, and a
//  current-segment highlight that follows playback — but never scrolls while the
//  user is scrolling (or for a few seconds after).
//

import SwiftUI

struct DetailTranscriptTab: View {
    let model: MeetingDetailModel
    let player: RecordingPlayer
    @Binding var scrollRequest: TranscriptScrollRequest?
    let captureActive: Bool
    let onEdit: () -> Void

    @State private var query = ""
    @State private var isUserScrolling = false
    @State private var lastInteraction = Date.distantPast
    @State private var flashedKey: SegmentKey?

    private var currentKey: SegmentKey? {
        guard player.isPlaying || player.currentTime > 0 else { return nil }
        let t = player.currentTime
        return model.segments.last(where: { $0.start <= t && t < max($0.end, $0.start + 0.5) })?.key
    }

    private var matches: [TranscriptSegment] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.segments }
        return model.segments.filter { $0.text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            if !query.isEmpty {
                Text("\(matches.count) matches")
                    .font(TypeRole.metadata)
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.md)
            }
            if model.segments.isEmpty {
                ContentUnavailableView("No transcript yet", systemImage: "text.alignleft",
                                       description: Text("The transcript appears here when processing finishes."))
            } else if matches.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                list
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: Space.sm) {
            HStack(spacing: Space.xs) {
                Image(systemName: "magnifyingglass").foregroundStyle(Palette.textSecondary)
                TextField("Search transcript", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .foregroundStyle(Palette.textSecondary)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, Space.sm)
            .frame(minHeight: minTouchTarget)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
            Button("Edit", action: onEdit)
                .font(TypeRole.bodyEmphasis)
                .frame(minHeight: minTouchTarget)
                .disabled(model.segments.isEmpty)
        }
        .padding(.horizontal, Space.md)
        .padding(.bottom, Space.xs)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.xs) {
                    ForEach(matches) { segment in
                        row(segment)
                            .id(segment.key)
                    }
                }
                .padding(.horizontal, Space.md)
                .padding(.vertical, Space.md)
            }
            .onScrollPhaseChange { _, phase in
                isUserScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
                if isUserScrolling { lastInteraction = Date() }
            }
            .onChange(of: currentKey) { _, key in
                guard let key, player.isPlaying, query.isEmpty, !isUserScrolling,
                      Date().timeIntervalSince(lastInteraction) > 4 else { return }
                withAnimation(Motion.standard) { proxy.scrollTo(key, anchor: .center) }
            }
            .onChange(of: scrollRequest) { _, request in
                guard let request else { return }
                query = ""
                flashedKey = request.key
                Task { @MainActor in
                    // Let the full list lay out after clearing the query.
                    try? await Task.sleep(for: .milliseconds(50))
                    withAnimation(Motion.standard) { proxy.scrollTo(request.key, anchor: .top) }
                    try? await Task.sleep(for: .seconds(2))
                    if flashedKey == request.key { flashedKey = nil }
                }
                scrollRequest = nil
            }
            .onAppear {
                if let request = scrollRequest {
                    flashedKey = request.key
                    proxy.scrollTo(request.key, anchor: .top)
                    scrollRequest = nil
                }
            }
        }
    }

    private func row(_ segment: TranscriptSegment) -> some View {
        let isCurrent = segment.key == currentKey
        let isFlashed = segment.key == flashedKey
        return Button {
            player.seek(to: segment.start)
            if !query.isEmpty {
                query = ""
                scrollRequest = TranscriptScrollRequest(key: segment.key)
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                Text(Formatters.duration(segment.start))
                    .font(TypeRole.metadata.monospacedDigit())
                    .foregroundStyle(isCurrent ? Palette.accent : Palette.textSecondary)
                    .frame(minWidth: 48, alignment: .leading)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    if let speaker = model.speakerName(segment) {
                        Text(speaker).font(TypeRole.metadata.weight(.semibold)).foregroundStyle(Palette.textSecondary)
                    }
                    Text(segment.text)
                        .font(TypeRole.body)
                        .foregroundStyle(Palette.textPrimary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .naturalTextDirection(segment.text)
                    if segment.editedText != nil {
                        Label("Edited", systemImage: "pencil").font(.caption2).foregroundStyle(Palette.textSecondary)
                    }
                }
            }
            .padding(Space.sm)
            .background((isCurrent || isFlashed) ? Palette.accent.opacity(0.1) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Radius.small, style: .continuous))
            .overlay(alignment: .leading) {
                if isCurrent {
                    Capsule().fill(Palette.accent).frame(width: 3).padding(.vertical, Space.xs)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Plays from \(Formatters.duration(segment.start))")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .contextMenu {
            Button { UIPasteboard.general.string = segment.text; Haptics.copied() } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            Button { player.play(from: segment.start, captureActive: captureActive) } label: {
                Label("Play from here", systemImage: "play")
            }
        }
    }
}

#Preview {
    NavigationStack { MeetingDetailView(recordingID: SampleContent.recordingID) }
        .environment(AppServices.preview())
}

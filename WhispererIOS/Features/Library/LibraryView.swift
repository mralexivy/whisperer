//
//  LibraryView.swift
//  WhispererIOS
//
//  S12 Library: everything recorded or imported, grouped by day, with filters,
//  favorites, and full-text search (title, transcript, notes) grouped by
//  recording. Lives inside the shell's NavigationStack (or split-view detail on
//  iPad) — it doesn't create its own.
//

import SwiftUI

struct LibraryView: View {
    @Environment(AppServices.self) private var services
    @State private var filter: LibraryFilter = .all
    @State private var favoritesOnly = false
    @State private var query = ""
    @State private var recordings: [Recording] = []
    @State private var hits: [SearchHit] = []
    @State private var isLoaded = false
    @State private var isSearching = false
    @State private var pendingDelete: Recording?
    @FocusState private var searchFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var handledSearchRequest = 0

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visible: [Recording] { recordings.filter { !favoritesOnly || $0.isFavorite } }
    private var byID: [UUID: Recording] { Dictionary(recordings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }

    var body: some View {
        content
            .readableContentWidth()
            .canvasBackground()
            .navigationTitle("Library")
            .searchable(text: $query, prompt: "Search titles, transcripts and notes")
            .searchFocused($searchFocused)
            .toolbar { toolbar }
            .onChange(of: services.router.searchFocusRequest) { searchFocused = true }
            .onAppear {
                // ⌘F from another tab switches here first; the change above fired before this view existed.
                if services.router.searchFocusRequest != handledSearchRequest { searchFocused = true }
                handledSearchRequest = services.router.searchFocusRequest
            }
            .task(id: ReloadKey(version: services.libraryVersion, filter: filter)) { await reload() }
            .task(id: SearchKey(query: trimmedQuery, filter: filter, version: services.libraryVersion)) { await search() }
            .confirmationDialog("Delete “\(pendingDelete?.title ?? "")”?",
                                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible, presenting: pendingDelete) { rec in
                Button("Delete permanently", role: .destructive) { Task { await delete(rec) } }
            } message: { _ in
                Text("The audio, transcript and notes are removed from this device. This can't be undone.")
            }
    }

    @ViewBuilder private var content: some View {
        if !trimmedQuery.isEmpty {
            searchResults
        } else if !isLoaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if recordings.isEmpty && filter == .all {
            emptyLibrary
        } else {
            List {
                filterBar
                if visible.isEmpty {
                    Text(favoritesOnly ? String(localized: "No favorites here yet. Swipe right on a recording to add one.") : String(localized: "Nothing in \(filter.title) yet."))
                        .font(TypeRole.body)
                        .foregroundStyle(Palette.textSecondary)
                        .listRowBackground(Color.clear)
                }
                ForEach(LibrarySections.group(visible), id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.recordings) { rec in
                            row(rec)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
        }
    }

    // MARK: Filters

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.xs) {
                ForEach(LibraryFilter.allCases) { item in
                    chip(item.title, id: item.rawValue, selected: filter == item) { filter = item }
                }
                chip(String(localized: "Favorites"), id: "favorites", systemImage: favoritesOnly ? "star.fill" : "star", selected: favoritesOnly) {
                    favoritesOnly.toggle()
                }
            }
            .padding(.vertical, Space.xxs)
        }
        .listRowInsets(EdgeInsets(top: 0, leading: Space.md, bottom: 0, trailing: Space.md))
        .listRowBackground(Color.clear)
    }

    private func chip(_ title: String, id: String, systemImage: String? = nil, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Space.xxs) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title)
            }
            .font(TypeRole.metadata.weight(.semibold))
            .padding(.horizontal, Space.sm)
            .frame(minHeight: 36)
            .background(selected ? Palette.accent : Palette.surface, in: Capsule())
            .foregroundStyle(selected ? Color(uiColor: .systemBackground) : Palette.textPrimary)
            .overlay(Capsule().strokeBorder(selected ? Color.clear : Palette.separator))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("library.filter.\(id)")
        .frame(minHeight: minTouchTarget)
    }

    // MARK: Rows

    private func row(_ rec: Recording) -> some View {
        Button { open(rec, at: nil) } label: {
            HStack(spacing: Space.sm) {
                Image(systemName: icon(rec.kind))
                    .foregroundStyle(Palette.accent)
                    .frame(minWidth: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.xxs) {
                        Text(rec.title).font(TypeRole.bodyEmphasis).foregroundStyle(Palette.textPrimary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        if rec.isFavorite {
                            Image(systemName: "star.fill").font(.caption).foregroundStyle(Palette.warning)
                                .accessibilityLabel("Favorite")
                        }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Space.xs) { rowMeta(rec) }
                        VStack(alignment: .leading, spacing: 2) { rowMeta(rec) }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Palette.surface)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recording.row.\(rec.id.uuidString)")
        .swipeActions(edge: .leading) {
            Button { Task { await toggleFavorite(rec) } } label: {
                Label(rec.isFavorite ? "Unfavorite" : "Favorite", systemImage: rec.isFavorite ? "star.slash" : "star")
            }
            .tint(Palette.warning)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { pendingDelete = rec } label: { Label("Delete", systemImage: "trash") }
        }
        .contextMenu {
            Button { Task { await toggleFavorite(rec) } } label: {
                Label(rec.isFavorite ? "Unfavorite" : "Favorite", systemImage: "star")
            }
            Button(role: .destructive) { pendingDelete = rec } label: { Label("Delete…", systemImage: "trash") }
        }
    }

    @ViewBuilder private func rowMeta(_ rec: Recording) -> some View {
        StatusBadge(status: rec.status)
        Text(Formatters.duration(rec.duration))
            .font(TypeRole.metadata.monospacedDigit())
            .foregroundStyle(Palette.textSecondary)
        Text(rec.createdAt.formatted(date: .omitted, time: .shortened))
            .font(TypeRole.metadata)
            .foregroundStyle(Palette.textSecondary)
    }

    private func icon(_ kind: RecordingKind) -> String {
        switch kind {
        case .meeting: "person.2.wave.2"
        case .dictation: "mic"
        case .imported: "square.and.arrow.down"
        }
    }

    // MARK: Search

    @ViewBuilder private var searchResults: some View {
        let groups = LibrarySections.groupHits(hits, recordings: byID, favoritesOnly: favoritesOnly)
        if isSearching && hits.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if groups.isEmpty {
            ContentUnavailableView {
                Label("No results for “\(trimmedQuery)”", systemImage: "magnifyingglass")
            } description: {
                Text(filter == .all && !favoritesOnly
                     ? String(localized: "Try a different word or a shorter search.")
                     : String(localized: "Try a different word, or search All instead of \(favoritesOnly ? String(localized: "Favorites") : filter.title)."))
            } actions: {
                if filter != .all || favoritesOnly {
                    Button("Search all") { filter = .all; favoritesOnly = false }
                }
            }
        } else {
            List {
                filterBar
                ForEach(groups, id: \.recording.id) { group in
                    Section {
                        ForEach(group.hits) { hit in
                            Button { open(group.recording, at: hit.segmentKey) } label: {
                                HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                                    Text(hit.time.map { Formatters.duration($0) } ?? String(localized: "Title"))
                                        .font(TypeRole.metadata.monospacedDigit())
                                        .foregroundStyle(Palette.textSecondary)
                                        .frame(minWidth: 48, alignment: .leading)
                                    Text(highlighted(hit.snippet))
                                        .font(TypeRole.body)
                                        .foregroundStyle(Palette.textPrimary)
                                        .lineLimit(3)
                                }
                                .frame(minHeight: minTouchTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Palette.surface)
                        }
                    } header: {
                        HStack {
                            Text(group.recording.title)
                            Spacer()
                            Text(group.recording.createdAt.formatted(date: .abbreviated, time: .omitted))
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
        }
    }

    private func highlighted(_ snippet: String) -> AttributedString {
        var text = AttributedString(snippet)
        let q = trimmedQuery
        guard !q.isEmpty else { return text }
        var searchRange = text.startIndex..<text.endIndex
        while let range = text[searchRange].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
            text[range].inlinePresentationIntent = .stronglyEmphasized
            text[range].foregroundColor = Palette.accent
            searchRange = range.upperBound..<text.endIndex
        }
        return text
    }

    // MARK: Empty

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label("Nothing here yet", systemImage: "waveform")
        } description: {
            Text("Record a meeting or import an audio or video file. Everything is transcribed on this device.")
        } actions: {
            Button("Record a meeting") { services.router.sheet = .newMeeting }
                .buttonStyle(PrimaryButtonStyle())
            Button("Import a file") { services.router.sheet = .importPicker }
                .buttonStyle(SecondaryButtonStyle())
        }
        .frame(maxWidth: 420)
    }

    // MARK: Toolbar & keyboard

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button { services.router.sheet = .newMeeting } label: { Label("New meeting", systemImage: "record.circle") }
                Button { services.router.sheet = .dictation } label: { Label("Quick dictation", systemImage: "mic") }
                Button { services.router.sheet = .importPicker } label: { Label("Import file", systemImage: "square.and.arrow.down") }
            } label: {
                Label("New", systemImage: "plus")
            }
        }
    }

    // MARK: Data

    private struct ReloadKey: Equatable { var version: Int; var filter: LibraryFilter }
    private struct SearchKey: Equatable { var query: String; var filter: LibraryFilter; var version: Int }

    private func reload() async {
        do {
            recordings = try await services.library.recordings(filter: filter, limit: nil)
        } catch {
            Logger.error("Library load failed: \(type(of: error))", subsystem: .ui)
        }
        isLoaded = true
    }

    private func search() async {
        let q = trimmedQuery
        guard !q.isEmpty else { hits = []; return }
        isSearching = true
        defer { isSearching = false }
        try? await Task.sleep(for: .milliseconds(250))   // debounce
        guard !Task.isCancelled else { return }
        do {
            let found = try await services.library.search(q, filter: filter)
            guard !Task.isCancelled else { return }
            hits = found
        } catch {
            Logger.warning("Search failed: \(type(of: error))", subsystem: .ui)
            hits = []
        }
    }

    private func open(_ rec: Recording, at key: SegmentKey?) {
        if rec.status.isProcessing {
            services.router.open(.processing(rec.id))
        } else if rec.kind == .dictation {
            services.router.open(.dictationResult(rec.id))
        } else {
            services.router.showRecording(rec.id, at: key)
        }
    }

    private func toggleFavorite(_ rec: Recording) async {
        // Narrow update: `rec` may be stale (a job can finish while the row is on screen) and a
        // whole-row upsert would write its old status back.
        do { try await services.library.setFavorite(rec.id, !rec.isFavorite) } catch {
            Logger.error("Favorite failed: \(type(of: error))", subsystem: .ui)
        }
    }

    private func delete(_ rec: Recording) async {
        do {
            try await services.library.delete(rec.id)
            Logger.info("Recording deleted from library", subsystem: .ui)
        } catch {
            Logger.error("Delete failed: \(type(of: error))", subsystem: .ui)
        }
    }
}

// MARK: - Grouping (pure)

enum LibrarySections {
    struct DaySection { var title: String; var recordings: [Recording] }
    struct HitGroup { var recording: Recording; var hits: [SearchHit] }

    static func group(_ recordings: [Recording], now: Date = Date(), calendar: Calendar = .current) -> [DaySection] {
        let order = [String(localized: "Today"), String(localized: "Yesterday"), String(localized: "This week"), String(localized: "Earlier")]
        var buckets: [String: [Recording]] = [:]
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: calendar.startOfDay(for: now)) ?? now
        for rec in recordings.sorted(by: { $0.createdAt > $1.createdAt }) {
            let title: String
            if calendar.isDate(rec.createdAt, inSameDayAs: now) { title = String(localized: "Today") }
            else if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(rec.createdAt, inSameDayAs: y) { title = String(localized: "Yesterday") }
            else if rec.createdAt >= weekAgo { title = String(localized: "This week") }
            else { title = String(localized: "Earlier") }
            buckets[title, default: []].append(rec)
        }
        return order.compactMap { title in buckets[title].map { DaySection(title: title, recordings: $0) } }
    }

    static func groupHits(_ hits: [SearchHit], recordings: [UUID: Recording], favoritesOnly: Bool) -> [HitGroup] {
        var order: [UUID] = []
        var grouped: [UUID: [SearchHit]] = [:]
        for hit in hits {
            guard let rec = recordings[hit.recordingID], !favoritesOnly || rec.isFavorite else { continue }
            if grouped[hit.recordingID] == nil { order.append(hit.recordingID) }
            grouped[hit.recordingID, default: []].append(hit)
        }
        return order.compactMap { id in
            guard let rec = recordings[id], let list = grouped[id] else { return nil }
            // Title hit first, then transcript hits in time order.
            let sorted = list.sorted { ($0.time ?? -1) < ($1.time ?? -1) }
            return HitGroup(recording: rec, hits: sorted)
        }
    }
}

#Preview("Library") {
    NavigationStack { LibraryView() }
        .environment(AppServices.preview())
}

#Preview("Empty") {
    NavigationStack { LibraryView() }
        .environment(AppServices.preview(seed: false))
}

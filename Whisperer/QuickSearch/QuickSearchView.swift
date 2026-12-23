//
//  QuickSearchView.swift
//  Whisperer
//

import SwiftUI

extension QuickKind {
    var icon: String {
        switch self {
        case .meeting: return "person.2.fill"
        case .dictation: return "mic.fill"
        case .file: return "waveform"
        case .action: return "bolt.fill"
        }
    }

    var color: Color {
        switch self {
        case .meeting: return WhispererColors.accentPurple
        case .dictation: return WhispererColors.accentBlue
        case .file: return Color(hex: "06B6D4")
        case .action: return Color(hex: "10B981")
        }
    }

    var tabTitle: String { sectionTitle.capitalized }
}

private enum QuickColors {
    static let background = Color(hex: "0C0C1A")
    static let preview = Color(hex: "101022")
    static let hairline = Color.white.opacity(0.08)
    static let dim = Color.white.opacity(0.55)
}

struct QuickSearchView: View {
    @ObservedObject var model: QuickSearchModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            switch model.mode {
            case .search: search
            case .ask: ask
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(QuickColors.background)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1).allowsHitTesting(false))
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.88), value: model.mode)
        .onAppear { focused = true }
        .onChange(of: model.focusToken) { _, _ in DispatchQueue.main.async { focused = true } }
    }

    // MARK: Search

    private var search: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "magnifyingglass").font(.system(size: 19, weight: .medium))
                    .foregroundColor(WhispererColors.accentBlue)
                TextField("Search dictations, meetings, files…", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 21, weight: .light))
                    .focused($focused)
                    .accessibilityLabel("Search Whisperer")
                QuickKeyCap("esc")
            }
            .padding(.horizontal, 20).frame(height: 62)

            HStack(spacing: 6) {
                ForEach(QuickSearchModel.tabs, id: \.self) { tab in tabButton(tab) }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.bottom, 12)
            divider

            if model.canAsk { askRow }

            HStack(spacing: 0) {
                results.frame(width: 480)
                Rectangle().fill(QuickColors.hairline).frame(width: 1)
                preview.frame(maxWidth: .infinity, maxHeight: .infinity).background(QuickColors.preview)
            }

            divider
            footer
        }
    }

    private var divider: some View { Rectangle().fill(QuickColors.hairline).frame(height: 1) }

    private func tabButton(_ tab: QuickKind?) -> some View {
        let on = model.tab == tab
        return Button { model.choose(tab: tab) } label: {
            HStack(spacing: 6) {
                Text(tab?.tabTitle ?? "All").font(.system(size: 13, weight: .semibold))
                if !model.query.isEmpty {
                    let count = model.count(tab)
                    Text(count >= QuickSearchIndex.limitPerKind && tab != nil ? "\(QuickSearchIndex.limitPerKind)+" : "\(count)")
                        .font(.system(size: 11)).opacity(0.75)
                }
            }
            .foregroundColor(on ? .white : .white.opacity(0.65))
            .padding(.horizontal, 13).frame(height: 30)
            .background(Capsule().fill(on ? WhispererColors.accentDark : Color.white.opacity(0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .uiTestFrame("quicksearch.tab.\(tab?.rawValue ?? "all")")
    }

    private var askRow: some View {
        Button { model.startAsking() } label: {
            HStack(spacing: 10) {
                Image(systemName: "sparkles").font(.system(size: 13, weight: .semibold))
                Text("Ask AI about “\(model.query)”").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text("across your meetings").font(.system(size: 13)).foregroundColor(.white.opacity(0.7))
                Spacer()
                QuickKeyCap("⌘↩")
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12).frame(height: 42)
            .background(RoundedRectangle(cornerRadius: 12).fill(WhispererColors.accentPurple.opacity(0.18)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WhispererColors.accentPurple.opacity(0.45))
                .allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10).padding(.top, 8)
        .uiTestFrame("quicksearch.ask")
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let visible = model.visible
                    if visible.isEmpty {
                        Text(model.query.isEmpty ? "Nothing here yet." : "Nothing matches “\(model.query)”. Try another word or another tab.")
                            .font(.system(size: 13)).foregroundColor(QuickColors.dim)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity).padding(.top, 50).padding(.horizontal, 24)
                    }
                    ForEach(Array(visible.enumerated()), id: \.element.id) { offset, hit in
                        if offset == 0 || visible[offset - 1].kind != hit.kind {
                            Text(model.query.isEmpty && hit.kind != .action ? "RECENT \(hit.kind.sectionTitle)" : hit.kind.sectionTitle)
                                .font(.system(size: 11, weight: .semibold)).tracking(1.2)
                                .foregroundColor(.white.opacity(0.4))
                                .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 4)
                        }
                        row(hit, at: offset).id(hit.id)
                    }
                }
                .padding(8)
            }
            .onChange(of: model.index) { _, _ in if let id = model.selected?.id { proxy.scrollTo(id) } }
        }
    }

    private func row(_ hit: QuickHit, at offset: Int) -> some View {
        let on = offset == model.index
        return Button { model.index = offset } label: {
            HStack(spacing: 12) {
                Image(systemName: hit.kind.icon).font(.system(size: 14, weight: .semibold))
                    .foregroundColor(hit.kind.color)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(hit.kind.color.opacity(0.16)))
                VStack(alignment: .leading, spacing: 3) {
                    Text(hit.title).font(.system(size: 14, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                    Text(RecordingSnippet.highlighted(hit.snippet, query: highlightWord(in: hit.snippet)))
                        .font(.system(size: 12)).foregroundColor(.white.opacity(0.65)).lineLimit(1)
                }
                Spacer(minLength: 8)
                if let date = hit.date {
                    Text(date, format: Calendar.current.isDateInToday(date)
                         ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day())
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12).fill(on ? WhispererColors.accentBlue.opacity(0.2) : .clear))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(on ? WhispererColors.accentBlue.opacity(0.6) : .clear).allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.open(hit) })
        .uiTestFrame("quicksearch.row.\(offset)")
    }

    private func highlightWord(in text: String) -> String? {
        QuickSearchIndex.terms(model.query).first { RecordingSnippet.contains(text, $0) }
    }

    @ViewBuilder private var preview: some View {
        if let hit = model.selected {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(hit.kind.sectionTitle.dropLast()).font(.system(size: 11, weight: .semibold)).tracking(1.2)
                        .foregroundColor(hit.kind.color)
                    Text(hit.title).font(.system(size: 19, weight: .medium)).foregroundColor(.white).lineLimit(3)
                    if let meta = meta(hit) {
                        Text(meta).font(.system(size: 12)).foregroundColor(QuickColors.dim)
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let time = hit.time {
                            Text(String(format: "%d:%02d", Int(time) / 60, Int(time) % 60))
                                .font(.system(size: 11, design: .monospaced)).foregroundColor(WhispererColors.accentBlue)
                        }
                        let body = hit.action == nil ? hit.text : hit.snippet
                        Text(RecordingSnippet.highlighted(String(body.prefix(4_000)), query: highlightWord(in: body)))
                            .font(.system(size: 13)).lineSpacing(4).foregroundColor(.white.opacity(0.85))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                }
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: "14142B")))
                primaryButton(hit.action != nil ? "Run  ↩" : "Open in Whisperer  ↩") { model.open(hit) }
                    .uiTestFrame("quicksearch.open")
                if hit.action == nil {
                    secondaryButton("Copy text  ⌘C") { model.copy() }
                }
            }
            .padding(18)
        }
    }

    private func meta(_ hit: QuickHit) -> String? {
        guard let date = hit.date else { return nil }
        var parts = [date.formatted(date: .abbreviated, time: .shortened)]
        if hit.duration >= 60 { parts.append("\(Int(hit.duration) / 60) min") }
        else if hit.duration >= 1 { parts.append("\(Int(hit.duration)) sec") }
        return parts.joined(separator: " · ")
    }

    private var footer: some View {
        HStack(spacing: 18) {
            Text("↑↓ Move")
            Text("⇥ Next type")
            Text("↩ Open")
            if AskSession.isAvailable { Text("⌘↩ Ask AI") }
            #if APP_STORE
            Text("⇧↩ Copy and close")
            #else
            Text("⇧↩ Paste into current app")
            #endif
            Spacer()
            if let status = model.status {
                Text(status).foregroundColor(Color(hex: "10B981"))
            }
        }
        .font(.system(size: 11, weight: .medium)).foregroundColor(QuickColors.dim)
        .padding(.horizontal, 18).frame(height: 38)
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                .frame(maxWidth: .infinity).frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 8).fill(WhispererColors.accentGradient))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13)).foregroundColor(.white)
                .frame(maxWidth: .infinity).frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: "1C1C3A")))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Ask

    private var ask: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { model.backToSearch() } label: {
                    Label("Search", systemImage: "chevron.left").font(.system(size: 13))
                        .padding(.horizontal, 11).frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .uiTestFrame("quicksearch.back")
                Text("Ask your meetings").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { QuickSearchController.shared.showWorkspace(.ask) } label: {
                    Label("Continue in Whisperer", systemImage: "arrow.up.forward").font(.system(size: 12))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundColor(.white.opacity(0.7))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 16).frame(height: 56)
            divider
            AskConversationView(session: model.ask, focus: $focused)
        }
    }
}

struct QuickKeyCap: View {
    let label: String
    init(_ label: String) { self.label = label }

    var body: some View {
        Text(label).font(.system(size: 11, weight: .semibold))
            .foregroundColor(.white.opacity(0.7))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))
    }
}

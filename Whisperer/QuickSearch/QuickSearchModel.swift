//
//  QuickSearchModel.swift
//  Whisperer
//
//  State and keyboard behaviour of the Quick Search panel.
//

import AppKit
import Combine

@MainActor
final class QuickSearchModel: ObservableObject {
    enum Mode: Equatable { case search, ask }
    enum Key: Equatable {
        case up, down, tab(backwards: Bool), enter(command: Bool, shift: Bool), escape, copy
    }

    @Published var query = "" { didSet { if query != oldValue { queryChanged() } } }
    @Published private(set) var tab: QuickKind?
    @Published private(set) var hits: [QuickHit] = []
    @Published var index = 0
    @Published private(set) var mode: Mode = .search
    @Published private(set) var status: String?
    /// Bumped to put the cursor back in the text field.
    @Published private(set) var focusToken = 0

    let ask: AskSession
    private let database: HistoryDatabase
    private var searchTask: Task<Void, Never>?

    var onClose: () -> Void = {}
    var onOpen: (QuickHit, [String]) -> Void = { _, _ in }
    var onPaste: (String) -> Void = { _ in }

    init(ask: AskSession = .shared, database: HistoryDatabase = .shared) {
        self.ask = ask
        self.database = database
    }

    static var tabs: [QuickKind?] { [nil, .dictation, .meeting, .file, .action] }

    var visible: [QuickHit] { tab.map { kind in hits.filter { $0.kind == kind } } ?? hits }
    var selected: QuickHit? { visible.indices.contains(index) ? visible[index] : nil }
    func count(_ kind: QuickKind?) -> Int { kind.map { k in hits.filter { $0.kind == k }.count } ?? hits.count }

    var canAsk: Bool { AskSession.isAvailable && !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// A fresh panel: empty search, recents showing.
    func reset() {
        mode = .search
        tab = nil
        status = nil
        query = ""
        index = 0
        focusToken += 1
        reload(delay: 0)
    }

    func choose(tab: QuickKind?) {
        self.tab = tab
        index = 0
        status = nil
    }

    private func queryChanged() {
        index = 0
        status = nil
        reload(delay: 120_000_000)
    }

    private func reload(delay: UInt64) {
        searchTask?.cancel()
        let query = query
        searchTask = Task { [weak self, database] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled else { return }
            let found = await QuickSearchIndex.search(query, database: database)
            guard !Task.isCancelled, let self else { return }
            self.hits = found
            self.index = min(self.index, max(0, self.visible.count - 1))
        }
    }

    #if DEBUG
    func waitForResults() async { await searchTask?.value }
    #endif

    // MARK: Actions

    func startAsking() {
        guard canAsk else { return }
        let question = query
        ask.newThread(scope: ask.scope)
        ask.refreshProviderName()
        mode = .ask
        focusToken += 1
        ask.ask(question)
    }

    func backToSearch() {
        mode = .search
        focusToken += 1
    }

    func open(_ hit: QuickHit) {
        onOpen(hit, QuickSearchIndex.terms(query))
    }

    func copy() {
        guard let hit = selected, hit.action == nil, !hit.text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hit.text, forType: .string)
        status = "Copied"
    }

    /// True when the key was used, so the text field never sees it.
    func handle(_ key: Key) -> Bool {
        switch mode {
        case .ask:
            switch key {
            case .escape: backToSearch(); return true
            case .enter(_, let shift):
                if shift { return false }
                if ask.consent != nil { ask.allowAndContinue() } else { ask.ask(ask.draft) }
                return true
            default: return false
            }
        case .search:
            switch key {
            case .escape: onClose()
            case .up, .down:
                let count = visible.count
                if count > 0 { index = (index + (key == .down ? 1 : count - 1)) % count; status = nil }
            case .tab(let backwards):
                let tabs = Self.tabs
                let current = tabs.firstIndex(of: tab) ?? 0
                choose(tab: tabs[(current + (backwards ? tabs.count - 1 : 1)) % tabs.count])
            case .enter(let command, let shift):
                if command { startAsking() }
                else if let hit = selected {
                    if shift { if hit.action == nil { onPaste(hit.text) } } else { open(hit) }
                } else { startAsking() }
            case .copy:
                guard selected?.action == nil, selected != nil else { return false }
                copy()
            }
            return true
        }
    }
}

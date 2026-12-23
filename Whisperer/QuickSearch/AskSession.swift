//
//  AskSession.swift
//  Whisperer
//
//  The conversation across meetings, shared by the Quick Search panel and Workspace → Ask, and the saved
//  threads behind it.
//

import Combine
import Foundation

nonisolated struct AskTurn: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var question: String
    var answer: String = ""
    var sources: [AskPassage] = []
    var passageCount = 0
    var recordingCount = 0
    var answeredBy: String?
    var failed = false
}

nonisolated struct AskThread: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var created = Date()
    var scope: AskScope = .allMeetings
    var turns: [AskTurn] = []

    var title: String { turns.first?.question ?? "New question" }
}

/// Saved conversations, one JSON file. Answers quote the user's meetings, so it lives with them.
nonisolated struct AskThreadStore {
    static let limit = 50
    var url: URL

    static var standard: AskThreadStore {
        AskThreadStore(url: URL.applicationSupportDirectory.appending(path: "Whisperer/Ask/threads.json"))
    }

    func load() -> [AskThread] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([AskThread].self, from: data)) ?? []
    }

    func save(_ threads: [AskThread]) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(threads.prefix(Self.limit))).write(to: url, options: .atomic)
        } catch {
            Logger.warning("Ask threads not saved: \(error.localizedDescription)", subsystem: .app)
        }
    }
}

@MainActor
final class AskSession: ObservableObject {
    static let shared = AskSession()

    /// Characters of passages sent to a connected provider; enough for dozens of passages, quick to answer.
    private static let cloudBudget = 60_000
    /// What the built-in model is given, which answers from far less.
    private static let localBudget = 6_000
    nonisolated static let consentKey = "quickSearch.askConsent"

    struct Consent: Equatable {
        var provider: AIProviderID
        var passages: Int
        var recordings: Int
        var turnID: UUID
    }

    @Published private(set) var threads: [AskThread]
    @Published private(set) var thread = AskThread()
    @Published var draft = ""
    @Published private(set) var stage: String?
    @Published private(set) var consent: Consent?
    @Published private(set) var providerName = "On this Mac"

    var isBusy: Bool { stage != nil }

    /// Hidden where the market has no AI chat; a user without Pro sees it and is told what it needs.
    static var isAvailable: Bool { MarketPolicy.allows(.askAIChat) }

    private let store: AskThreadStore
    private let database: HistoryDatabase
    private let defaults: UserDefaults
    private var work: Task<Void, Never>?

    init(store: AskThreadStore = .standard, database: HistoryDatabase = .shared, defaults: UserDefaults = .standard) {
        self.store = store
        self.database = database
        self.defaults = defaults
        threads = store.load()
    }

    var scope: AskScope {
        get { thread.scope }
        set { thread.scope = newValue }
    }

    func refreshProviderName() {
        providerName = ConnectedAIStore.shared.activeProviderID?.displayName ?? "On this Mac"
    }

    // MARK: Threads

    func newThread(scope: AskScope = .allMeetings) {
        stop()
        thread = AskThread(scope: scope)
        draft = ""
    }

    func open(_ id: UUID) {
        guard let found = threads.first(where: { $0.id == id }), found.id != thread.id else { return }
        stop()
        thread = found
    }

    func delete(_ id: UUID) {
        threads.removeAll { $0.id == id }
        store.save(threads)
        if thread.id == id { newThread() }
    }

    /// A deleted recording takes the answers that quoted it with it.
    func forget(recording uuid: UUID) {
        func quotes(_ turn: AskTurn) -> Bool { turn.sources.contains { $0.uuid == uuid } }
        guard threads.contains(where: { $0.turns.contains(where: quotes) }) else { return }
        for index in threads.indices { threads[index].turns.removeAll(where: quotes) }
        threads.removeAll { $0.turns.isEmpty }
        thread.turns.removeAll(where: quotes)
        store.save(threads)
    }

    func deleteAll() {
        newThread()
        threads = []
        store.save([])
    }

    private func persist() {
        guard !thread.turns.isEmpty else { return }
        threads.removeAll { $0.id == thread.id }
        threads.insert(thread, at: 0)
        store.save(threads)
    }

    // MARK: Asking

    func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isBusy, consent == nil, Self.isAvailable else { return }
        draft = ""
        let turn = AskTurn(question: question)
        thread.turns.append(turn)
        guard ProAccess.allows(.ai) else {
            finish(turn.id) { $0.answer = ProAccess.lockedMessage(for: .ai); $0.failed = true }
            return
        }
        start(turn.id, choice: .automatic)
    }

    func allowAndContinue() {
        guard let pending = consent else { return }
        var allowed = Set(defaults.stringArray(forKey: Self.consentKey) ?? [])
        allowed.insert(pending.provider.rawValue)
        defaults.set(allowed.sorted(), forKey: Self.consentKey)
        consent = nil
        start(pending.turnID, choice: .automatic)
    }

    func answerOnThisMac(turn id: UUID? = nil) {
        guard let turnID = id ?? consent?.turnID else { return }
        consent = nil
        finish(turnID, persisting: false) { $0.answer = ""; $0.failed = false }
        start(turnID, choice: .local)
    }

    func stop() {
        work?.cancel()
        work = nil
        stage = nil
        consent = nil
        // A question with no answer yet is dropped, not saved as an empty bubble.
        thread.turns.removeAll { $0.answer.isEmpty }
    }

    private func start(_ turnID: UUID, choice: ProviderChoice) {
        stage = "Looking through your meetings…"
        work = Task { [weak self] in await self?.run(turnID, choice: choice) }
    }

    private func run(_ turnID: UUID, choice: ProviderChoice) async {
        guard let index = thread.turns.firstIndex(where: { $0.id == turnID }) else { return }
        let question = thread.turns[index].question
        let history = thread.turns[..<index].filter { !$0.failed }.map { (question: $0.question, answer: $0.answer) }
        let scope = thread.scope

        let provider = await MeetingIntelligenceRouter.activeProvider(choice)
        let documents = await AskRetriever.documents(scope: scope, database: database)
        guard !Task.isCancelled else { return }
        guard !documents.isEmpty else {
            finish(turnID) { $0.answer = "There are no meetings to look in for “\(scope.title)”."; $0.failed = true }
            return
        }
        let budget = provider.map { min($0.maxTranscriptChars, Self.cloudBudget) } ?? Self.localBudget
        // A follow-up such as "and who owns it?" needs the words of the question before it.
        var terms = AskRetriever.terms(question + " " + (history.last?.question ?? ""))
        var passages = AskRetriever.select(documents, terms: terms, characterBudget: budget)

        if let provider, provider.id.leavesTheMac,
           !(defaults.stringArray(forKey: Self.consentKey) ?? []).contains(provider.id.rawValue) {
            stage = nil
            consent = Consent(provider: provider.id, passages: passages.count,
                              recordings: Set(passages.map(\.uuid)).count, turnID: turnID)
            return
        }

        if let provider, provider.id.leavesTheMac {
            // Word search misses "how much we charge" for "pricing", so ask for the other wordings.
            stage = "Thinking about what to look for…"
            let extra = (try? await provider.complete(
                instructions: "List up to 12 single words people might say in a meeting when discussing the subject of the question: synonyms, related words, and translations into Hebrew and Russian. Reply with the words only, separated by commas.",
                input: question, jsonSchema: nil)) ?? ""
            guard !Task.isCancelled else { return }
            terms += AskRetriever.terms(String(extra.prefix(600)))
            passages = AskRetriever.select(documents, terms: terms, characterBudget: budget)
        }

        let recordings = Set(passages.map(\.uuid)).count
        stage = "Reading \(passages.count) passages from \(recordings) \(recordings == 1 ? "recording" : "recordings")…"
        let input = AskRetriever.input(question: question, passages: passages, history: history)
        do {
            let reply: String
            if let provider {
                reply = try await provider.complete(instructions: AskRetriever.instructions, input: input, jsonSchema: nil)
            } else {
                reply = try await MeetingAIService.shared.localComplete(instructions: AskRetriever.instructions, input: input)
            }
            guard !Task.isCancelled else { return }
            let answer = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            finish(turnID) {
                $0.answer = answer.isEmpty ? "The AI returned an empty answer. Try asking again." : answer
                $0.failed = answer.isEmpty
                $0.sources = AskRetriever.cited(in: answer, from: passages)
                $0.passageCount = passages.count
                $0.recordingCount = recordings
                $0.answeredBy = provider?.id.displayName ?? "This Mac"
            }
        } catch {
            guard !Task.isCancelled else { return }
            Logger.warning("Ask across meetings failed (provider=\(provider?.id.rawValue ?? "local")): \(error)", subsystem: .transcription)
            finish(turnID) {
                $0.answer = (error as? LocalizedError)?.errorDescription ?? "Couldn't get an answer. Try again."
                $0.failed = true
                $0.answeredBy = provider?.id.displayName
            }
        }
    }

    private func finish(_ turnID: UUID, persisting: Bool = true, _ change: (inout AskTurn) -> Void) {
        guard let index = thread.turns.firstIndex(where: { $0.id == turnID }) else { return }
        change(&thread.turns[index])
        stage = nil
        if persisting { persist() }
    }

    #if DEBUG
    /// Test seam: waits for the question in flight.
    func waitForAnswer() async { await work?.value }
    #endif
}
